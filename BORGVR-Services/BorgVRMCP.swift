import BorgVRTF1DEditor
import BorgVRTF2D
import Foundation
import simd
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum BorgVRMCPDefaults {
  static let port = 8765
  static let enabled = false
  static let allowRemoteConnections = false
  static let accessToken = ""
}

struct BorgVRMCPConfiguration: Equatable, Sendable {
  var enabled: Bool
  var port: Int
  var allowRemoteConnections: Bool
  var accessToken: String
  var tlsCertificateData: Data = Data()
  var tlsCertificatePassword: String = ""

  var normalizedPort: UInt16 {
    UInt16(clamping: min(max(port, 1), 65_535))
  }

  var usesTLS: Bool {
    allowRemoteConnections
  }

  var scheme: String {
    usesTLS ? "https" : "http"
  }

  func hasSameListenerConfiguration(as other: Self) -> Bool {
    enabled == other.enabled
      && normalizedPort == other.normalizedPort
      && allowRemoteConnections == other.allowRemoteConnections
      && tlsCertificateData == other.tlsCertificateData
      && tlsCertificatePassword == other.tlsCertificatePassword
  }
}

struct BorgVRMCPDatasetState: Codable, Sendable {
  var id: String
  var description: String
  var dimensions: [Int]?
  var physicalExtentMeters: [Float]?
}

struct BorgVRMCPDatasetMetadata: Codable, Sendable {
  var longDescription: String
  var dimensions: [Int]
  var voxelSpacingMeters: [Float]
  var physicalExtentMeters: [Float]
  var componentCount: Int
  var bytesPerComponent: Int
  var bitsPerComponent: Int
  var valueRange: [Double]
  var componentRanges: [[Double]]
  var valueType: String
  var channelInterpretation: String
  var provenance: [BORGVRProvenanceEntry]
  var meta: String
  var brickSize: Int
  var overlap: Int
  var levelCount: Int
  var brickCount: Int
  var compressed: Bool
  var histogram1D: [UInt64]?

  init(_ metadata: BORGVRMetaData) {
    longDescription = metadata.metaDescription
    dimensions = [metadata.width, metadata.height, metadata.depth]
    voxelSpacingMeters = [
      metadata.voxelSpacingX,
      metadata.voxelSpacingY,
      metadata.voxelSpacingZ
    ]
    physicalExtentMeters = metadata.physicalExtentMeters.mcpArray
    componentCount = metadata.componentCount
    bytesPerComponent = metadata.bytesPerComponent
    bitsPerComponent = metadata.bytesPerComponent * 8
    valueRange = [metadata.valueRange.minimum, metadata.valueRange.maximum]
    componentRanges = metadata.componentRanges.map { [$0.minimum, $0.maximum] }
    valueType = metadata.componentType.valueTypeName
    channelInterpretation = metadata.channelInterpretation.name
    provenance = metadata.provenance
    meta = metadata.meta
    brickSize = metadata.brickSize
    overlap = metadata.overlap
    levelCount = metadata.levelMetadata.count
    brickCount = metadata.catalogBrickCount
    histogram1D = metadata.histogram?.binnedCounts(channel: 0, valueBins: 32, gradientBins: 1)
    compressed = metadata.compression
  }
}

struct BorgVRMCPDatasetSource: Codable, Equatable, Sendable {
  var kind: String
  var address: String?
  var port: Int?
  var passwordProtected: Bool
}

struct BorgVRMCPDatasetCatalogEntry: Codable, Sendable {
  var id: String
  var description: String
  var metadata: BorgVRMCPDatasetMetadata?
  var metadataError: String?
  var sources: [BorgVRMCPDatasetSource]
}

enum BorgVRMCPDatasetLocation: Sendable {
  case local(URL)
  case builtIn(URL)
  case remote(address: String, port: Int, password: String)

  var source: BorgVRMCPDatasetSource {
    switch self {
      case .local:
        return BorgVRMCPDatasetSource(
          kind: "local", address: nil, port: nil, passwordProtected: false
        )
      case .builtIn:
        return BorgVRMCPDatasetSource(
          kind: "built_in", address: nil, port: nil, passwordProtected: false
        )
      case .remote(let address, let port, let password):
        return BorgVRMCPDatasetSource(
          kind: "remote",
          address: address,
          port: port,
          passwordProtected: !password.isEmpty
        )
    }
  }

  fileprivate var priority: Int {
    switch self {
      case .local: 0
      case .builtIn: 1
      case .remote: 2
    }
  }
}

struct BorgVRMCPDatasetRecord: Sendable {
  var catalogEntry: BorgVRMCPDatasetCatalogEntry
  var preferredLocation: BorgVRMCPDatasetLocation
}

enum BorgVRMCPCatalogError: Error, LocalizedError {
  case timeout, tooManyEntries, tooLarge
  var errorDescription: String? {
    switch self {
      case .timeout: "The dataset catalog query exceeded its 60-second deadline."
      case .tooManyEntries: "The MCP dataset catalog exceeds the 2000-entry limit."
      case .tooLarge: "The MCP dataset catalog exceeds the 16 MiB data limit."
    }
  }
}

final class BorgVRMCPCatalogBudget: @unchecked Sendable {
  static let maximumEntries = 2000
  private let maximumResponseBytes = 16 * 1024 * 1024
  private let cancellation = RemoteRequestCancellation()
  private let deadline = DispatchTime.now() + 60
  private let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
  // Only the detached catalog worker accesses the response accounting.
  private var encodedSizes: [String: Int] = [:]
  private var encodedBytes = 2

  init() {
    timer.schedule(deadline: deadline)
    timer.setEventHandler { [cancellation] in cancellation.cancel() }
    timer.resume()
  }

  deinit { timer.cancel() }
  func cancel() { cancellation.cancel() }
  func finish() { timer.cancel(); cancellation.cancel() }

  func onCancellation(_ handler: @escaping @Sendable (Error) -> Void) -> UUID {
    cancellation.register { [weak self] in
      if let self, DispatchTime.now() >= self.deadline { handler(BorgVRMCPCatalogError.timeout) }
      else { handler(CancellationError()) }
    }
  }

  func removeCancellation(_ id: UUID) { cancellation.remove(id) }

  func check() throws {
    guard DispatchTime.now() < deadline else { throw BorgVRMCPCatalogError.timeout }
    try cancellation.check()
  }

  func operationTimeout(_ requested: TimeInterval) throws -> TimeInterval {
    try check()
    let now = DispatchTime.now()
    guard now < deadline else { throw BorgVRMCPCatalogError.timeout }
    let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
    return min(max(requested.isFinite ? requested : 5, 0.1), remaining)
  }

  func withConnection<T>(to server: StoredServer, timeout: TimeInterval,
                         _ operation: (BORGVRRemoteDataManager) throws -> T) throws -> T {
    try check()
    guard (1...65535).contains(server.port) else {
      throw BorgVRMCPCommandError.invalidArgument("Invalid dataset server port.")
    }
    let manager = BORGVRRemoteDataManager(host: server.address, port: UInt16(server.port),
      authSecret: server.password, logger: nil)
    let registration = cancellation.register { [weak manager] in manager?.cancel() }
    defer { cancellation.remove(registration); manager.cancel() }
    do {
      try check()
      try manager.connect(timeout: operationTimeout(timeout))
      try check()
      let value = try operation(manager)
      try check()
      return value
    } catch {
      // Preserve cancellation/deadline errors instead of treating them as unreachable servers.
      try check()
      throw error
    }
  }

  func store(_ record: BorgVRMCPDatasetRecord, in records: inout [String: BorgVRMCPDatasetRecord]) throws {
    try check()
    let id = record.catalogEntry.id
    guard records[id] != nil || records.count < Self.maximumEntries else { throw BorgVRMCPCatalogError.tooManyEntries }
    let size = try JSONEncoder().encode(record.catalogEntry).count + 1
    let previous = encodedSizes[id] ?? 0
    guard size <= maximumResponseBytes - (encodedBytes - previous) else { throw BorgVRMCPCatalogError.tooLarge }
    encodedBytes += size - previous
    encodedSizes[id] = size
    records[id] = record
  }
}

enum DatasetCatalogRequest: Sendable {
  case overview
  case selected(Set<String>, histogram: Bool)
  case all

  func includes(_ id: String) -> Bool {
    if case .selected(let ids, _) = self { return ids.contains(id) }
    return true
  }

  var mode: DatasetMetadataMode? {
    switch self {
    case .overview: nil
    case .selected(_, true): .hist
    default: .basic
    }
  }
}

enum BorgVRMCPDatasetCatalog {
  static func load(
    localDirectory: URL?,
    servers: [StoredServer],
    request: DatasetCatalogRequest = .all,
    timeout: TimeInterval
  ) async throws -> [BorgVRMCPDatasetRecord] {
    let budget = BorgVRMCPCatalogBudget()
    defer { budget.finish() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let gate = BorgVRMCPContinuationGate<[BorgVRMCPDatasetRecord]>(continuation)
        let registration = budget.onCancellation { gate.resume(with: .failure($0)) }
        Task.detached(priority: .userInitiated) {
          defer { budget.removeCancellation(registration) }
          do {
            let records = try build(localDirectory: localDirectory, servers: servers, request: request, timeout: timeout, budget: budget)
            gate.resume(with: .success(records))
          } catch { gate.resume(with: .failure(error)) }
        }
      }
    } onCancel: { budget.cancel() }
  }

  private static func build(localDirectory: URL?, servers: [StoredServer], request: DatasetCatalogRequest, timeout: TimeInterval,
                            budget: BorgVRMCPCatalogBudget) throws -> [BorgVRMCPDatasetRecord] {
    try budget.check()
    var records: [String: BorgVRMCPDatasetRecord] = [:]

    if let localDirectory {
      let urls = FileManager.default.enumerator(at: localDirectory,
        includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants])
      while let url = urls?.nextObject() as? URL {
        try budget.check()
        if url.pathExtension.lowercased() == "data" {
          try addLocalDataset(at: url, location: .local(url), request: request, to: &records, budget: budget)
        }
      }
    }

    for url in Bundle.main.urls(forResourcesWithExtension: "data", subdirectory: nil) ?? [] {
      try addLocalDataset(at: url, location: .builtIn(url), request: request, to: &records, budget: budget)
    }

    for server in servers where server.isEnabled && !server.address.isEmpty {
      // Selected detail requests need one source per ID, not the full list of mirrors.
      if case .selected(let ids, _) = request, ids.allSatisfy({ records[$0]?.catalogEntry.metadata != nil }) {
        break
      }
      try budget.check()
      let location = BorgVRMCPDatasetLocation.remote(
        address: server.address,
        port: server.port,
        password: server.password
      )
      do {
        try budget.withConnection(to: server, timeout: timeout) { manager in
          let datasets = try manager.requestDatasetList(maximumEntries: BorgVRMCPCatalogBudget.maximumEntries,
            timeout: budget.operationTimeout(timeout))
          var pending: [String] = []
          for dataset in datasets where request.includes(dataset.id) {
            try budget.check()
            if var record = records[dataset.id] {
              appendSource(location.source, to: &record.catalogEntry.sources)
              try budget.store(record, in: &records)
              if request.mode != nil && record.catalogEntry.metadata == nil { pending.append(dataset.id) }
            } else {
              let entry = BorgVRMCPDatasetCatalogEntry(id: dataset.id, description: dataset.description,
                metadata: nil, metadataError: request.mode == nil ? nil : "Metadata unavailable", sources: [location.source])
              try budget.store(.init(catalogEntry: entry, preferredLocation: location), in: &records)
              if request.mode != nil { pending.append(dataset.id) }
            }
          }
          guard let mode = request.mode else { return }
          try DatasetMetadataService.shared.read(pending, from: .connected(manager), mode: mode,
            timeout: { try budget.operationTimeout(timeout) }) { metadata in
            guard var record = records[metadata.uniqueID] else { return }
            record.catalogEntry.metadata = BorgVRMCPDatasetMetadata(metadata)
            record.catalogEntry.metadataError = nil
            try budget.store(record, in: &records)
          }
        }
      } catch {
        try budget.check()
        if error is BorgVRMCPCatalogError { throw error }
        if let textError = error as? BorgVRTextResponseError {
          switch textError {
            case .tooLarge, .tooManyEntries: throw textError
            default: break
          }
        }
        continue
      }
    }

    try budget.check()
    let sorted = records.values.sorted { lhs, rhs in
      let a = lhs.catalogEntry, b = rhs.catalogEntry
      let order = a.description.localizedCaseInsensitiveCompare(b.description)
      return order == .orderedSame ? a.id < b.id : order == .orderedAscending
    }
    try budget.check()
    return sorted
  }

  private static func addLocalDataset(
    at url: URL,
    location: BorgVRMCPDatasetLocation,
    request: DatasetCatalogRequest,
    to records: inout [String: BorgVRMCPDatasetRecord],
    budget: BorgVRMCPCatalogBudget
  ) throws {
    try budget.check()
    guard let header = try? BORGVRMetaData.readListHeader(at: url), request.includes(header.uniqueID) else { return }
    let source = location.source
    if var record = records[header.uniqueID] {
      appendSource(source, to: &record.catalogEntry.sources)
      if location.priority < record.preferredLocation.priority { record.preferredLocation = location }
      try budget.store(record, in: &records)
      return
    }
    let metadata = request.mode.flatMap { try? DatasetMetadataService.shared.read(header.uniqueID, from: .file(url), mode: $0) }
    guard metadata == nil || metadata?.uniqueID == header.uniqueID else { return }
    let entry = BorgVRMCPDatasetCatalogEntry(id: header.uniqueID, description: header.datasetDescription,
      metadata: metadata.map(BorgVRMCPDatasetMetadata.init),
      metadataError: request.mode != nil && metadata == nil ? "Metadata unavailable" : nil, sources: [source])
    try budget.store(.init(catalogEntry: entry, preferredLocation: location), in: &records)
  }

  private static func appendSource(
    _ source: BorgVRMCPDatasetSource,
    to sources: inout [BorgVRMCPDatasetSource]
  ) {
    guard !sources.contains(source) else { return }
    sources.append(source)
  }
}

struct BorgVRMCPTransformState: Codable, Sendable {
  var rotation: [Float]
  var translation: [Float]
  var scale: [Float]
}

struct BorgVRMCPLightingState: Codable, Sendable {
  var direction: [Float]
  var ambient: [Float]
  var diffuse: [Float]
  var specular: [Float]
}

struct BorgVRMCPAnnotationVisibilityState: Codable, Sendable {
  var objects: Bool
  var measurements: Bool
}

struct BorgVRMCPRenderingOptions: Codable, Sendable {
  var brickVisualizationEnabled: Bool
  var residentBricksVisible: Bool
  var emptyBricksVisible: Bool
  var missingBricksVisible: Bool
  var subbrickSkipping: Bool
  var opacityAdaptiveSampling: Bool
  var alphaEpsilon: Float
  var screenFieldOfViewDegrees: Float? = nil
  var parallelProjection: Bool? = nil
  var datasetBoundingBoxVisible: Bool = false
}

struct BorgVRMCPApplicationState: Codable, Sendable {
  var applicationVersion: String
  var platform: String
  var dataset: BorgVRMCPDatasetState?
  var rendererReady: Bool
  var completedFrame: UInt64
  var renderMode: String
  var normalizedIsoValue: Float
  var transform: BorgVRMCPTransformState
  var clipMinimum: [Float]
  var clipMaximum: [Float]
  var lighting: BorgVRMCPLightingState
  var annotationVisibility: BorgVRMCPAnnotationVisibilityState
  var objectCount: Int
  var measurementCount: Int
  var renderingOptions: BorgVRMCPRenderingOptions
  var volumeEditing: BorgVRVolumeEditingState? = nil
  var transferFunctionCount: Int = 0
  var background: BorgVRMCPBackgroundState? = nil
}

struct BorgVRMCPImage: Sendable {
  var pngData: Data
  var width: Int
  var height: Int
  var renderedFrame: UInt64
  var screenshotID: UUID? = nil
}

struct BorgVRMCPIsoSurfaceExport: Codable, Sendable {
  var outputPath: String
  var vertexCount: Int
  var triangleCount: Int
  var normalizedIsoValue: Float
}

enum BorgVRMCPResetScope: String, CaseIterable, Sendable {
  case all
  case transform
  case clipping
  case transferFunction = "transfer_function"
  case lighting
}

enum BorgVRMCPCommandError: LocalizedError {
  case invalidArgument(String)
  case noDataset
  case rendererUnavailable
  case isoSurfaceUnavailable
  case screenshotUnavailable
  case timeout
  case unsupported(String)
  case datasetNotFound(String)

  var errorDescription: String? {
    switch self {
      case .invalidArgument(let message): return message
      case .noDataset: return "No dataset is open."
      case .rendererUnavailable: return "The renderer is not available."
      case .isoSurfaceUnavailable: return "Isosurface extraction is not available."
      case .screenshotUnavailable: return "Screenshot capture is not available."
      case .timeout: return "The renderer did not finish before the timeout."
      case .unsupported(let message): return message
      case .datasetNotFound(let id): return "No dataset with ID '\(id)' was found."
    }
  }
}

final class BorgVRMCPContinuationGate<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Value, Error>?

  init(_ continuation: CheckedContinuation<Value, Error>) {
    self.continuation = continuation
  }

  func resume(with result: Result<Value, Error>) {
    lock.lock()
    let continuation = continuation
    self.continuation = nil
    lock.unlock()
    continuation?.resume(with: result)
  }
}

@MainActor
protocol BorgVRMCPCommandService: AnyObject {
  var commandExecutor: (any BorgVRCommandExecuting)? { get }
  var windowAutomation: (any BorgVRWindowAutomation)? { get }
  var volumeEditing: any BorgVRVolumeEditingCommands { get }
  func activateVolumeEditing()
  func listDatasets(_ request: DatasetCatalogRequest) async throws -> [BorgVRMCPDatasetCatalogEntry]
  func openDataset(id: String) async throws
  func openDataset(id: String, validateContext: @escaping () throws -> Void) async throws
  func openDataset(id: String, validateContext: @escaping () throws -> Void,
                   didBegin: @escaping () throws -> Void) async throws
  func closeDataset() async throws
  func applicationState() -> BorgVRMCPApplicationState
  func setRenderMode(_ mode: String) throws
  var transferFunctionCount: Int { get }
  var transferFunctions1D: [TransferFunction1D] { get }
  var transferFunctions2D: [TransferFunction2D] { get }
  func settingsStore() -> BorgVRSettingsStore
  func transferFunction(channel: Int) throws -> BorgVRMCPTransferFunction
  func setTransferFunction(_ value: BorgVRMCPTransferFunction) throws
  func background() -> BorgVRMCPBackgroundState
  func setBackground(_ value: BorgVRMCPBackgroundState) throws
  func datasetViewStateData() throws -> Data
  var localVolumeURL: URL? { get }
  func restoreDatasetViewState(_ data: Data) throws
  func setBrickVisualization(enabled: Bool?, resident: Bool?, empty: Bool?, missing: Bool?) throws
  func setRenderOptimizations(subbrickSkipping: Bool?, opacityAdaptiveSampling: Bool?, alphaEpsilon: Float?) throws
  func setScreenProjection(fieldOfView: Float?, parallel: Bool?) throws
  func setBoundingBox(visible: Bool) throws
  func focus(on point: SIMD3<Float>, zoom: Float) throws -> Bool
  func zoomToFit() throws -> Bool
  func rotate(around point: SIMD3<Float>, degrees: Float) throws -> Bool
  func setTransform(
    rotation: SIMD4<Float>?,
    translation: SIMD3<Float>?,
    scale: SIMD3<Float>?
  ) throws
  func rotate(axis: SIMD3<Float>, degrees: Float) throws
  func setNormalizedIsoValue(_ value: Float) throws
  func setClipping(minimum: SIMD3<Float>, maximum: SIMD3<Float>) throws
  func setLighting(
    direction: SIMD3<Float>?,
    ambient: SIMD3<Float>?,
    diffuse: SIMD3<Float>?,
    specular: SIMD3<Float>?
  ) throws
  func setAnnotationVisibility(objects: Bool?, measurements: Bool?) throws
  func listMeshAssets() -> [BorgVRMeshAssetCommandState]
  func listObjects() -> [BorgVRObjectCommandState]
  func upsertObject(_ object: BorgVRObjectCommandState) throws
  func removeObject(id: UUID) throws
  func clearObjects() throws
  func listMeasurements() -> [BorgVRMeasurementCommandState]
  func upsertMeasurement(_ measurement: BorgVRMeasurementCommandState) throws
  func removeMeasurement(id: UUID) throws
  func clearMeasurements() throws
  func reset(_ scope: BorgVRMCPResetScope) throws
  func waitUntilRendered(after frame: UInt64, timeout: TimeInterval) async throws
  func exportIsoSurface(
    to outputURL: URL,
    normalizedIsoValue: Float?
  ) async throws -> BorgVRMCPIsoSurfaceExport
  func captureScreenshot(includeAlpha: Bool, maxWidth: Int?) async throws -> BorgVRMCPImage
  func screenshotPositions(id: UUID) -> BorgVRScreenshotPositions?
}

extension BorgVRMCPCommandService {
  var localVolumeURL: URL? { nil }
  func listDatasets() async throws -> [BorgVRMCPDatasetCatalogEntry] { try await listDatasets(.all) }
  func screenshotPositions(id: UUID) -> BorgVRScreenshotPositions? { nil }

  func captureExtendedScreenshot(to outputURL: URL?, includeAlpha: Bool, overwrite: Bool) async throws
    -> (image: BorgVRMCPImage, id: UUID, archive: Data?) {
    if let commandExecutor, !BorgVRCommandExecutionContext.executingAction {
      return try await commandExecutor.performAction(
        .captureExtendedScreenshot(path: outputURL?.path, includeAlpha: includeAlpha),
        source: BorgVRCommandExecutionContext.source
      ) {
        try await self.captureExtendedScreenshot(to: outputURL, includeAlpha: includeAlpha, overwrite: overwrite)
      }
    }
    let image = try await captureScreenshot(includeAlpha: includeAlpha)
    guard let id = image.screenshotID, let positions = screenshotPositions(id: id),
          positions.width == image.width, positions.height == image.height else {
      throw MetalScreenshotError.positionBufferUnavailable
    }
    let encoding = Task.detached(priority: .userInitiated) { () throws -> Data? in
      let archive = try positions.archive(png: image.pngData, maximumBytes: outputURL == nil ? 12 * 1024 * 1024 : nil)
      try Task.checkCancellation()
      if let outputURL {
        try BorgVRAutomationFile.write(archive, to: outputURL, overwrite: overwrite)
        return nil
      }
      return archive
    }
    let archive = try await withTaskCancellationHandler {
      try await encoding.value
    } onCancel: {
      encoding.cancel()
    }
    return (image, id, archive)
  }

  func openDataset(id: String, validateContext: @escaping () throws -> Void,
                   didBegin: @escaping () throws -> Void) async throws {
    try await openDataset(id: id, validateContext: validateContext)
    try didBegin()
  }
  func openDataset(id: String, validateContext: @escaping () throws -> Void) async throws {
    try validateContext()
    try await openDataset(id: id)
  }
  var commandExecutor: (any BorgVRCommandExecuting)? { nil }

  func replayCommandRecording(_ data: Data) async throws {
    let commands = try BorgVRRecordedGSC.commands(in: data)
    for command in commands {
      try Task.checkCancellation()
      try await executeRecordedCommand(command)
    }
  }

  func captureScreenshot(includeAlpha: Bool) async throws -> BorgVRMCPImage {
    try await captureScreenshot(includeAlpha: includeAlpha, maxWidth: nil)
  }

  func captureScreenshot(to outputURL: URL?, includeAlpha: Bool, overwrite: Bool,
                         maxWidth: Int? = nil) async throws -> BorgVRMCPImage {
    if let maxWidth, !(1...MetalScreenshotEncoder.maximumPreviewWidth).contains(maxWidth) {
      throw BorgVRMCPCommandError.invalidArgument("max_width must be a positive integer up to \(MetalScreenshotEncoder.maximumPreviewWidth).")
    }
    if let commandExecutor, !BorgVRCommandExecutionContext.executingAction {
      return try await commandExecutor.performAction(.captureScreenshot(path: outputURL?.path, includeAlpha: includeAlpha, maxWidth: maxWidth),
        source: BorgVRCommandExecutionContext.source) {
        try await self.captureScreenshot(to: outputURL, includeAlpha: includeAlpha, overwrite: overwrite, maxWidth: maxWidth)
      }
    }
    let image = try await captureScreenshot(includeAlpha: includeAlpha, maxWidth: maxWidth)
    if let outputURL { try BorgVRAutomationFile.write(image.pngData, to: outputURL, overwrite: overwrite) }
    return image
  }

  func executeRecordedCommand(_ command: BorgVRCommand) async throws {
    guard let commandExecutor else { throw BorgVRMCPCommandError.unsupported("No command executor is available.") }
    switch command {
      case .action(.purgeAtlas), .action(.captureRotation):
        try commandExecutor.perform(command, source: .gsc)
        return
      default: break
    }
    guard case .action(let action) = command else {
      try commandExecutor.perform(command, source: .gsc)
      return
    }
    try await commandExecutor.performAction(action, source: .gsc) {
      switch action {
        case .configureBrush(let mode, let radius, let projection, let channels):
          try volumeEditing.configureVolumeBrush(mode: mode, radiusFraction: radius, projectsOntoVolume: projection)
          try volumeEditing.setVolumeBrushChannels(channels)
        case .editVolume(let mode, let samples, let channels):
          activateVolumeEditing()
          try volumeEditing.setVolumeBrushChannels(channels)
          try await volumeEditing.editVolume(mode: mode, samples: samples)
          try await volumeEditing.waitForVolumeEdits(timeout: 300)
        case .discardVolumeEdits:
          try await volumeEditing.discardVolumeEdits()
        case .restoreEditState(let snapshot, let state, let workingStateID):
          guard let brush = volumeEditing as? VolumeBrushModel else { throw BorgVRVolumeEditingCommandError.unavailable }
          try await brush.restoreRecordingSnapshot(snapshot, state: state, workingStateID: workingStateID)
        case .installSavedEditState(let snapshot, let state):
          guard let brush = volumeEditing as? VolumeBrushModel else { throw BorgVRVolumeEditingCommandError.unavailable }
          try await brush.installRecordedSavedState(snapshot, state: state)
        case .selectEditState(let id): try await volumeEditing.selectState(id)
        case .duplicateEditState(let name, let empty): try await volumeEditing.duplicateState(name: name, empty: empty)
        case .renameEditState(let id, let name): try volumeEditing.renameState(id, name: name)
        case .deleteEditState(let id): try volumeEditing.deleteState(id)
        case .openDataset(let id): try await openDataset(id: id)
        case .closeDataset: try await closeDataset()
        case .captureScreenshot(let path, let alpha, let maxWidth):
          _ = try await captureScreenshot(to: path.map { URL(fileURLWithPath: $0) }, includeAlpha: alpha,
                                          overwrite: true, maxWidth: maxWidth)
        case .captureExtendedScreenshot(let path, let alpha):
          _ = try await captureExtendedScreenshot(to: path.map { URL(fileURLWithPath: $0) },
            includeAlpha: alpha, overwrite: true)
        case .resizeWindow(let width, let height, let units, let area):
          _ = try await resizeWindow(width: width, height: height, units: units, area: area)
        case .setFullscreen(let enabled): _ = try await setFullscreen(enabled)
        case .saveTransferFunction(let channel, let path):
          try saveTransferFunction(channel: channel, to: URL(fileURLWithPath: path), overwrite: true)
        case .saveVisualizationState(let path):
          try saveVisualizationState(to: URL(fileURLWithPath: path), overwrite: true)
        case .saveSettings(let path, let credentials):
          try saveSettings(to: URL(fileURLWithPath: path), includeCredentials: credentials, overwrite: true)
        case .writeFiles(let files):
          for file in files {
            let url = URL(fileURLWithPath: file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try BorgVRAutomationFile.write(file.data, to: url, overwrite: true)
          }
        case .exportVolume(let path, let name, let description):
          let job = try volumeEditing.startVolumeExport(to: URL(fileURLWithPath: path), name: name, description: description)
          let result = try await volumeEditing.waitForVolumeExport(id: job.id)
          guard result.status == .completed else { throw BorgVRVolumeEditingCommandError.exportFailed(result.error ?? "Export failed.") }
        case .exportIsoSurface(let path, let iso):
          _ = try await exportIsoSurface(to: URL(fileURLWithPath: path), normalizedIsoValue: iso)
        case .purgeAtlas, .captureRotation:
          throw BorgVRMCPCommandError.unsupported("This profiling action is not available on this platform.")
      }
    }
  }
}

struct BorgVRMCPWindowState: Codable, Sendable {
  var contentSizePoints: [Double]
  var contentSizePixels: [Int]
  var framePoints: [Double]
  var frameSizePixels: [Int]
  var backingScaleFactor: Double
  var fullscreen: Bool
  var transitioning: Bool
}

@MainActor
protocol BorgVRWindowAutomation: AnyObject {
  func windowState() throws -> BorgVRMCPWindowState
  func resize(width: Int, height: Int, units: String, area: String) async throws -> BorgVRMCPWindowState
  func setFullscreen(_ enabled: Bool) async throws -> BorgVRMCPWindowState
}

struct BorgVRMCPHistogram: Encodable {
  enum Dimension: Int, CaseIterable { case one = 1, two = 2 }

  let channel: Int
  let valueBins: Int
  let gradientBins: Int
  let available: Bool
  let counts: [UInt64]
}

struct BorgVRMCPTransferFunction2D: Encodable {
  let channel: Int
  let primitives: [TF2DPrimitive]
}

struct BorgVRMCPTransferFunction: Codable, Equatable, Sendable {
  var channel: Int
  /// Straight RGBA bytes, ordered from scalar zero to scalar one.
  var samples: [[UInt8]]

  init(channel: Int, samples: [SIMD4<UInt8>]) {
    self.channel = channel
    self.samples = samples.map { [$0.x, $0.y, $0.z, $0.w] }
  }

  init(channel: Int, samples: [[UInt8]]) {
    self.channel = channel
    self.samples = samples
  }

  func validatedSamples(count: Int? = nil) throws -> [SIMD4<UInt8>] {
    guard channel >= 0, channel < 4, !samples.isEmpty,
          samples.count <= TransferFunction1D.maximumEntryCount,
          samples.allSatisfy({ $0.count == 4 }) else {
      throw BorgVRMCPCommandError.invalidArgument("Provide 1...65536 RGBA byte entries and a valid zero-based channel.")
    }
    let source = samples.map { SIMD4<UInt8>($0[0], $0[1], $0[2], $0[3]) }
    guard let count, count != source.count else { return source }
    // Allow compact color ramps; the renderer keeps its existing TF resolution.
    return (0..<count).map { index in
      let position = Float(index) * Float(source.count - 1) / Float(max(count - 1, 1))
      let lower = Int(position), upper = min(lower + 1, source.count - 1)
      let t = position - Float(lower)
      let value = SIMD4<Float>(source[lower]) * (1-t) + SIMD4<Float>(source[upper]) * t
      return SIMD4<UInt8>(value.rounded(.toNearestOrAwayFromZero))
    }
  }
}

struct BorgVRMCPBackgroundState: Codable, Equatable, Sendable {
  var mode: String
  var primary: [Float]
  var secondary: [Float]

  static let passthrough = Self(mode: "passthrough", primary: [0, 0, 0, 0], secondary: [0, 0, 0, 0])

  func validate() throws {
    guard ["system", "solid", "gradient", "passthrough"].contains(mode),
          primary.count == 4, secondary.count == 4,
          (primary + secondary).allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
      throw BorgVRMCPCommandError.invalidArgument("Background requires a known mode and RGBA colors in 0...1.")
    }
  }
}

/// A single portable picture configuration; viewState uses the same validated
/// document as the native UI, including head-relative positioning on visionOS.
struct BorgVRMCPVisualizationDocument: Codable {
  var format = "borgvr.visualization"
  var version = 1
  var viewState: Data
  var transferFunctions: [BorgVRMCPTransferFunction]
  var transferFunctions2D: [[TF2DPrimitive]]?
  var background: BorgVRMCPBackgroundState
  var fieldOfViewDegrees: Float?
  var parallelProjection: Bool?
}

extension BorgVRMCPCommandService {
  var windowAutomation: (any BorgVRWindowAutomation)? { nil }

  func windowState() throws -> BorgVRMCPWindowState {
    guard let windowAutomation else {
      throw BorgVRMCPCommandError.unsupported("Window automation is available only on macOS.")
    }
    return try windowAutomation.windowState()
  }

  func resizeWindow(width: Int, height: Int, units: String = "points", area: String = "content") async throws -> BorgVRMCPWindowState {
    guard let windowAutomation else {
      throw BorgVRMCPCommandError.unsupported("Window automation is available only on macOS.")
    }
    if let commandExecutor {
      return try await commandExecutor.performAction(.resizeWindow(width: width, height: height, units: units, area: area),
        source: .mcp) { try await windowAutomation.resize(width: width, height: height, units: units, area: area) }
    }
    return try await windowAutomation.resize(width: width, height: height, units: units, area: area)
  }

  func setFullscreen(_ enabled: Bool) async throws -> BorgVRMCPWindowState {
    guard let windowAutomation else {
      throw BorgVRMCPCommandError.unsupported("Window automation is available only on macOS.")
    }
    if let commandExecutor {
      return try await commandExecutor.performAction(.setFullscreen(enabled), source: .mcp) {
        try await windowAutomation.setFullscreen(enabled)
      }
    }
    return try await windowAutomation.setFullscreen(enabled)
  }

  func saveSettings(to url: URL, includeCredentials: Bool, overwrite: Bool = false) throws {
    if let commandExecutor, !BorgVRCommandExecutionContext.executingAction {
      return try commandExecutor.performAction(.saveSettings(path: url.path, includeCredentials: includeCredentials), source: .mcp) {
        try self.saveSettings(to: url, includeCredentials: includeCredentials, overwrite: overwrite)
      }
    }
    try BorgVRAutomationFile.write(settingsStore().export(includeCredentials: includeCredentials),
      to: url, overwrite: overwrite)
    if includeCredentials { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
  }

  func loadSettings(from url: URL) throws {
    let data = try BorgVRAutomationFile.read(url, maximumBytes: BorgVRSettingsStore.maximumFileSize)
    if let commandExecutor {
      try commandExecutor.mutateSettings(source: .mcp) { try settingsStore().importForAutomation(data) }
    } else { try settingsStore().importForAutomation(data) }
  }

  func resetSettings() throws {
    if let commandExecutor {
      try commandExecutor.mutateSettings(source: .mcp) { try settingsStore().resetForAutomation() }
    } else { try settingsStore().resetForAutomation() }
  }

  private func validateScalarChannel(_ channel: Int) throws {
    guard applicationState().rendererReady else { throw BorgVRMCPCommandError.noDataset }
    guard (0..<transferFunctionCount).contains(channel) else {
      throw BorgVRMCPCommandError.invalidArgument("Select a valid zero-based scalar channel, not RGB/RGBA.")
    }
  }

  func histogram(_ dimension: BorgVRMCPHistogram.Dimension, channel: Int,
                 bins: Int = BorgVRHistogram2D.resolution) throws -> BorgVRMCPHistogram {
    try validateScalarChannel(channel)
    guard bins > 0, BorgVRHistogram2D.resolution % bins == 0 else {
      throw BorgVRMCPCommandError.invalidArgument("bins must be a power of two from 1 through 256.")
    }
    let rows = dimension == .one ? 1 : bins
    let counts = volumeEditing.histogramSnapshot?.binnedCounts(channel: channel, valueBins: bins, gradientBins: rows)
    return .init(channel: channel, valueBins: bins, gradientBins: rows, available: counts != nil, counts: counts ?? [])
  }

  private func editableTF(_ channel: Int) throws -> TransferFunction1D {
    try validateScalarChannel(channel)
    guard transferFunctions1D.indices.contains(channel) else { throw BorgVRMCPCommandError.rendererUnavailable }
    return transferFunctions1D[channel]
  }

  func transferFunction(channel: Int, original: Bool) throws -> BorgVRMCPTransferFunction {
    if original, let base = try editableTF(channel).mixerRecipe?.baseSamples {
      return .init(channel: channel, samples: base)
    }
    return try transferFunction(channel: channel)
  }

  func transferFunctionMixer(channel: Int) throws -> TF1DMix.Settings {
    try editableTF(channel).mixerRecipe?.settings ?? .empty
  }

  @discardableResult
  func setTransferFunctionMixer(channel: Int, json: Data, source: BorgVRCommandSource = .mcp) throws -> Bool {
    let tf = try editableTF(channel)
    let previous = tf.mixerRecipe
    guard json.count <= TF1DMix.maximumFileBytes,
          let settings = try? JSONDecoder().decode(TF1DMix.Settings.self, from: json),
          let mix = try? settings.applying(to: tf.data, previous: previous) else {
      throw BorgVRMCPCommandError.invalidArgument("Expected up to 64 pulse, smooth or gaussian bands: center, width (>0), opacity and RGB color in 0...1.")
    }
    let recipe = settings.count == 0 ? nil : mix
    guard recipe?.settings != previous?.settings else { return false }
    guard let commandExecutor else { throw BorgVRMCPCommandError.rendererUnavailable }
    try commandExecutor.perform(.setTransferFunction(.init(channel: channel, samples: mix.samples(),
                                                            mixerRecipe: recipe)), source: source)
    return true
  }

  func transferFunction2D(channel: Int) throws -> TransferFunction2D {
    try validateScalarChannel(channel)
    guard transferFunctions2D.indices.contains(channel) else { throw BorgVRMCPCommandError.rendererUnavailable }
    return transferFunctions2D[channel]
  }

  @discardableResult
  func setTransferFunction2D(channel: Int, function: TransferFunction2D,
                             source: BorgVRCommandSource = .mcp) throws -> Bool {
    guard try transferFunction2D(channel: channel) != function else { return false }
    guard let commandExecutor else { throw BorgVRMCPCommandError.rendererUnavailable }
    try commandExecutor.perform(.setTransferFunction2D(channel: channel, function: function), source: source)
    return true
  }

  @discardableResult
  func setTransferFunction2D(channel: Int, primitives: [[String: Any]],
                             source: BorgVRCommandSource = .mcp) throws -> Bool {
    let current = try transferFunction2D(channel: channel)
    guard let function = try? current.replacingPrimitives(with: primitives) else {
      throw BorgVRMCPCommandError.invalidArgument("Invalid 2D TF. Check shapes, ranges, unique IDs and polygon vertices.")
    }
    return try setTransferFunction2D(channel: channel, function: function, source: source)
  }

  func loadTransferFunction(channel: Int, from url: URL) throws {
    if url.pathExtension.lowercased() == "tf2d" {
      let data = try BorgVRAutomationFile.read(url, maximumBytes: TransferFunction2D.maximumFileByteCount)
      try setTransferFunction2D(channel: channel, function: TransferFunction2D(data: data))
      return
    }
    let data = try BorgVRAutomationFile.read(url, maximumBytes: TransferFunction1D.maximumFileByteCount)
    let tf = try TransferFunction1D(from: data)
    tf.loadMixerRecipe(beside: url)
    let current = try editableTF(channel)
    if let recipe = tf.mixerRecipe, let commandExecutor {
      let base = try BorgVRMCPTransferFunction(channel: channel, samples: recipe.baseSamples)
        .validatedSamples(count: current.data.count)
      let mix = recipe.replacingBase(base)
      let samples = current.data.count == tf.data.count ? tf.data : mix.samples()
      try commandExecutor.perform(.setTransferFunction(.init(channel: channel, samples: samples,
                                                              mixerRecipe: mix)), source: .mcp)
    } else {
      try setTransferFunction(.init(channel: channel, samples: tf.data))
    }
  }

  @discardableResult
  func setTransferFunctionComponent(channel: Int, component: Int, points: [[Double]]) throws -> (sampleCount: Int, changed: Bool) {
    guard (0...3).contains(component), !points.isEmpty,
          points.count <= TransferFunction1D.maximumEntryCount else {
      throw BorgVRMCPCommandError.invalidArgument("Provide a component in 0...3 and 1...65536 control points.")
    }
    var previous = -1.0
    for point in points {
      guard point.count == 2, (0...1).contains(point[0]), (0...1).contains(point[1]), point[0] > previous else {
        throw BorgVRMCPCommandError.invalidArgument("Each point must be [position, value] in 0...1, with strictly increasing positions.")
      }
      previous = point[0]
    }

    var samples = try transferFunction(channel: channel).validatedSamples()
    let end = points.count - 1
    var upper = 1
    var changed = false
    for index in samples.indices {
      let position = Double(index) / Double(max(1, samples.count - 1))
      let value: Double
      if position <= points[0][0] {
        value = points[0][1]
      } else if position >= points[end][0] {
        value = points[end][1]
      } else {
        while points[upper][0] < position { upper += 1 }
        let a = points[upper - 1], b = points[upper]
        let weight = (position - a[0]) / (b[0] - a[0])
        value = a[1] + (b[1] - a[1]) * weight
      }
      let sample = UInt8((value * 255).rounded())
      if samples[index][component] != sample {
        samples[index][component] = sample
        changed = true
      }
    }
    if changed { try setTransferFunction(.init(channel: channel, samples: samples)) }
    return (samples.count, changed)
  }

  func saveTransferFunction(channel: Int, to url: URL, overwrite: Bool = false) throws {
    if let commandExecutor, !BorgVRCommandExecutionContext.executingAction {
      return try commandExecutor.performAction(.saveTransferFunction(channel: channel, path: url.path), source: .mcp) {
        try self.saveTransferFunction(channel: channel, to: url, overwrite: overwrite)
      }
    }
    if url.pathExtension.lowercased() == "tf2d" {
      try BorgVRAutomationFile.write(transferFunction2D(channel: channel).encoded(), to: url, overwrite: overwrite)
    } else {
      let tf = try editableTF(channel)
      let access = url.startAccessingSecurityScopedResource()
      defer { if access { url.stopAccessingSecurityScopedResource() } }
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try tf.save(to: url, overwrite: overwrite)
    }
  }

  func saveVisualizationState(to url: URL, overwrite: Bool = false) throws {
    if let commandExecutor, !BorgVRCommandExecutionContext.executingAction {
      return try commandExecutor.performAction(.saveVisualizationState(path: url.path), source: .mcp) {
        try self.saveVisualizationState(to: url, overwrite: overwrite)
      }
    }
    let state = applicationState()
    guard state.dataset != nil, state.rendererReady else { throw BorgVRMCPCommandError.noDataset }
    var functions: [BorgVRMCPTransferFunction] = []
    // Full-color volumes have no transfer functions to save.
    for channel in 0..<transferFunctionCount { functions.append(try transferFunction(channel: channel)) }
    let document = try BorgVRMCPVisualizationDocument(viewState: datasetViewStateData(),
      transferFunctions: functions, transferFunctions2D: transferFunctions2D.prefix(transferFunctionCount).map(\.primitives),
      background: background(),
      fieldOfViewDegrees: state.renderingOptions.screenFieldOfViewDegrees,
      parallelProjection: state.renderingOptions.parallelProjection)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try BorgVRAutomationFile.write(encoder.encode(document), to: url, overwrite: overwrite)
  }

  func loadVisualizationState(from url: URL, allow2D: Bool = true, beforeApplying: () throws -> Void = {}) throws {
    let data = try BorgVRAutomationFile.read(url, maximumBytes: 16_000_000)
    let document = try JSONDecoder().decode(BorgVRMCPVisualizationDocument.self, from: data)
    let view = try DatasetViewStateDocument.decode(from: document.viewState)
    guard document.format == "borgvr.visualization", document.version == 1,
          view.datasetID == applicationState().dataset?.id,
          document.transferFunctions.count == transferFunctionCount,
          document.transferFunctions2D == nil || document.transferFunctions2D?.count == transferFunctionCount,
          Set(document.transferFunctions.map(\.channel)).count == document.transferFunctions.count else {
      throw BorgVRMCPCommandError.invalidArgument("Invalid visualization configuration, or a different dataset is open.")
    }
    try document.background.validate()
    guard (background().mode == "passthrough") == (document.background.mode == "passthrough") else {
      throw BorgVRMCPCommandError.unsupported("This background mode is not available on this platform.")
    }
    if let fov = document.fieldOfViewDegrees, !fov.isFinite || !(10...120).contains(fov) {
      throw BorgVRMCPCommandError.invalidArgument("Field of view must be in 10...120 degrees.")
    }
    // Validate all channels before changing the live visualization.
    for value in document.transferFunctions {
      _ = try transferFunction(channel: value.channel)
      _ = try value.validatedSamples()
    }
    // A saved 1D view may include inactive 2D channels. Check before committing any changes.
    if !allow2D {
      guard !view.common.renderMode.is2D,
            document.transferFunctions2D.map({ $0 == transferFunctions2D.prefix(transferFunctionCount).map(\.primitives) }) ?? true
      else { throw BorgVRMCPCommandError.unsupported("Loading this view would select or replace a 2D transfer function.") }
    }
    let functions2D = try (allow2D ? document.transferFunctions2D ?? [] : []).map { try TransferFunction2D(validating: $0) }
    try beforeApplying()
    try restoreDatasetViewState(document.viewState)
    for value in document.transferFunctions { try setTransferFunction(value) }
    for (channel, tf) in functions2D.enumerated() { try setTransferFunction2D(channel: channel, function: tf) }
    try setBackground(document.background)
    if document.fieldOfViewDegrees != nil || document.parallelProjection != nil,
       applicationState().platform != "visionOS" {
      try setScreenProjection(fieldOfView: document.fieldOfViewDegrees, parallel: document.parallelProjection)
    }
  }

  func captureScreenshot() async throws -> BorgVRMCPImage {
    try await captureScreenshot(includeAlpha: true)
  }
}

enum BorgVRAutomationFile {
  static func read(_ url: URL, maximumBytes: Int) throws -> Data {
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
          size <= maximumBytes else {
      throw BorgVRMCPCommandError.invalidArgument("The configuration file is too large.")
    }
    let data = try Data(contentsOf: url)
    guard data.count <= maximumBytes else { throw BorgVRMCPCommandError.invalidArgument("The file is too large.") }
    return data
  }

  static func write(_ data: Data, to url: URL, overwrite: Bool) throws {
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: overwrite ? .atomic : .withoutOverwriting)
  }
}

extension BorgVRMCPImage {
  func composited(over background: BorgVRMCPBackgroundState) throws -> Self {
    try background.validate()
    guard let source = CGImageSourceCreateWithData(pngData as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
      throw BorgVRMCPCommandError.screenshotUnavailable
    }
    let rect = CGRect(x: 0, y: 0, width: width, height: height)
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.fill(rect)
    func color(_ components: [Float]) -> CGColor {
      CGColor(colorSpace: context.colorSpace!, components: components.map(CGFloat.init))!
    }
    if background.mode == "gradient" {
      let colors = [color(background.primary), color(background.secondary)] as CFArray
      if let gradient = CGGradient(colorsSpace: context.colorSpace, colors: colors, locations: [0, 1]) {
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: height), end: .zero, options: [])
      }
    } else if background.mode != "passthrough" {
      context.setFillColor(color(background.primary))
      context.fill(rect)
    }
    context.draw(image, in: rect)
    let result = NSMutableData()
    guard let output = context.makeImage(),
          let destination = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil) else {
      throw BorgVRMCPCommandError.screenshotUnavailable
    }
    CGImageDestinationAddImage(destination, output, nil)
    guard CGImageDestinationFinalize(destination) else { throw BorgVRMCPCommandError.screenshotUnavailable }
    return Self(pngData: result as Data, width: width, height: height,
                renderedFrame: renderedFrame, screenshotID: screenshotID)
  }
}

extension SIMD3 where Scalar == Float {
  var mcpArray: [Float] { [x, y, z] }
}

extension SIMD4 where Scalar == Float {
  var mcpArray: [Float] { [x, y, z, w] }
}

/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of
 Duisburg-Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of
 this software and associated documentation files (the "Software"), to deal in
 the Software without restriction, including without limitation the rights to
 use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
 the Software, and to permit persons to whom the Software is furnished to do so,
 subject to the following conditions:

 The above copyright notice and this permission notice shall be included in all
 copies or substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
 FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
 COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
 IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
 WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */
