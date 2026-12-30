import BorgVRRenderTiming
import BorgVRTF2D
import Foundation
import RealityKit
import simd

final class VisionMCPRenderBridge: @unchecked Sendable {
  typealias Completion = (Result<BorgVRMCPImage, Error>) -> Void

  struct Request {
    let id: UUID
    let maxWidth: Int?
    let completion: Completion
  }

  private let lock = NSLock()
  private var pendingRequest: Request?
  private var frameCount: UInt64 = 0
  struct FocusView {
    let eye: SIMD3<Float>
    let forward: SIMD3<Float>
    let worldToClip: [simd_float4x4]
  }
  private var lastView: FocusView?
  var focusView: FocusView? { lock.withLock { lastView } }
  let screenshotCache = BorgVRScreenshotCache()

  func requestScreenshot(id: UUID, maxWidth: Int?, completion: @escaping Completion) {
    lock.lock()
    defer { lock.unlock() }
    guard pendingRequest == nil else {
      completion(.failure(BorgVRMCPCommandError.screenshotUnavailable))
      return
    }
    screenshotCache.begin(id)
    pendingRequest = Request(id: id, maxWidth: maxWidth, completion: completion)
  }

  func invalidateScreenshot() {
    lock.lock()
    lastView = nil
    let request = pendingRequest
    pendingRequest = nil
    screenshotCache.begin(nil)
    lock.unlock()
    request?.completion(.failure(BorgVRMCPCommandError.screenshotUnavailable))
  }

  func cancelScreenshot(id: UUID, error: Error) {
    lock.lock()
    guard pendingRequest?.id == id else {
      lock.unlock()
      return
    }
    let request = pendingRequest
    pendingRequest = nil
    lock.unlock()
    request?.completion(.failure(error))
  }

  func screenshotRequest(pagingComplete: Bool) -> Request? {
    guard pagingComplete else { return nil }
    return lock.withLock { pendingRequest }
  }

  func completeScreenshot(id: UUID) -> Request? {
    lock.withLock {
      guard let request = pendingRequest, request.id == id else { return nil }
      pendingRequest = nil
      return request
    }
  }

  @discardableResult
  func recordFrame(eye: SIMD3<Float>, forward: SIMD3<Float>, worldToClip: [simd_float4x4]) -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    lastView = FocusView(eye: eye, forward: forward, worldToClip: worldToClip)
    frameCount &+= 1
    return frameCount
  }

  var completedFrameCount: UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return frameCount
  }
}

@MainActor
final class VisionBorgVRCommandService: BorgVRMCPCommandService {
  typealias DatasetListProvider = (DatasetCatalogRequest) async throws -> [BorgVRMCPDatasetCatalogEntry]
  typealias DatasetOpener = (String, @escaping () throws -> Void, @escaping () throws -> Void) async throws -> Void
  typealias DatasetCloser = () async throws -> Void

  private let session: VisionBorgVRSession
  var commandExecutor: (any BorgVRCommandExecuting)? { session }
  private let datasetListProvider: DatasetListProvider
  private let datasetOpener: DatasetOpener
  private let datasetCloser: DatasetCloser

  init(
    session: VisionBorgVRSession,
    datasetListProvider: @escaping DatasetListProvider,
    datasetOpener: @escaping DatasetOpener,
    datasetCloser: @escaping DatasetCloser
  ) {
    self.session = session
    self.datasetListProvider = datasetListProvider
    self.datasetOpener = datasetOpener
    self.datasetCloser = datasetCloser
  }

  func listDatasets(_ request: DatasetCatalogRequest) async throws -> [BorgVRMCPDatasetCatalogEntry] {
    try await datasetListProvider(request)
  }

  func openDataset(id: String) async throws {
    try await openDataset(id: id, validateContext: { try Task.checkCancellation() })
  }

  func openDataset(id: String, validateContext: @escaping () throws -> Void) async throws {
    try await openDataset(id: id, validateContext: validateContext, didBegin: {})
  }

  func openDataset(id: String, validateContext: @escaping () throws -> Void, didBegin: @escaping () throws -> Void) async throws {
    try validateContext()
    if session.runtimeState.activeDataset?.uniqueId == id, applicationState().rendererReady {
      session.runtimeState.useDeterministicAutomationState()
      try didBegin()
      return
    }
    try await session.performAction(.openDataset(id), source: .mcp) { try await datasetOpener(id, validateContext, didBegin) }
  }

  func closeDataset() async throws {
    try await session.performAction(.closeDataset, source: .mcp) { try await datasetCloser() }
  }

  func settingsStore() -> BorgVRSettingsStore { session.settingsState.settingsStore() }

  var transferFunctionCount: Int {
    session.runtimeState.activeDatasetInfo?.channelInterpretation == .independentChannels
      ? session.visualizationState.componentCount : 0
  }

  var transferFunctions1D: [TransferFunction1D] { session.visualizationState.transferFunctions }
  var transferFunctions2D: [TransferFunction2D] { session.visualizationState.transferFunctions2D }

  func transferFunction(channel: Int) throws -> BorgVRMCPTransferFunction {
    guard applicationState().rendererReady else { throw BorgVRMCPCommandError.noDataset }
    guard (0..<transferFunctionCount).contains(channel) else {
      throw BorgVRMCPCommandError.invalidArgument("Invalid channel, or this is an RGB/RGBA volume without TFs.")
    }
    return .init(channel: channel, samples: session.visualizationState.transferFunctions[channel].data)
  }

  func setTransferFunction(_ value: BorgVRMCPTransferFunction) throws {
    let current = try transferFunction(channel: value.channel)
    try session.perform(.setTransferFunction(.init(channel: value.channel,
      samples: value.validatedSamples(count: current.samples.count))), source: .mcp)
  }

  func background() -> BorgVRMCPBackgroundState { .passthrough }

  func setBackground(_ value: BorgVRMCPBackgroundState) throws {
    try session.perform(.setBackground(value), source: .mcp)
  }

  var localVolumeURL: URL? {
    guard let entry = session.runtimeState.activeDataset else { return nil }
    if case .remote = entry.source { return nil }
    return entry.identifier.hasPrefix("/") ? URL(fileURLWithPath: entry.identifier)
      : URL.documentsDirectory.appendingPathComponent(entry.identifier)
  }

  func datasetViewStateData() throws -> Data {
    guard let dataset = session.runtimeState.activeDataset else { throw BorgVRMCPCommandError.noDataset }
    return try DatasetViewStateDocument.encode(session.visualizationState.makeDatasetViewState(datasetID: dataset.uniqueId))
  }

  func restoreDatasetViewState(_ data: Data) throws {
    try session.perform(.restoreDatasetViewState(data), source: .mcp)
  }

  func applicationState() -> BorgVRMCPApplicationState {
    let runtime = session.runtimeState
    let state = session.currentSnapshot()
    let settings = session.frameSnapshot().settings
    let info = runtime.activeDatasetInfo
    let dataset = runtime.activeDataset.map {
      BorgVRMCPDatasetState(
        id: $0.uniqueId,
        description: $0.description,
        dimensions: info.map { [$0.width, $0.height, $0.depth] },
        physicalExtentMeters: info.map { $0.physicalExtentMeters.mcpArray }
      )
    }
    return BorgVRMCPApplicationState(
      applicationVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown",
      platform: "visionOS",
      dataset: dataset,
      rendererReady: runtime.immersiveSpaceState == .open && info != nil,
      completedFrame: runtime.mcpRenderBridge.completedFrameCount,
      renderMode: mcpName(for: state.renderMode),
      normalizedIsoValue: state.normalizedIsoValue,
      transform: BorgVRMCPTransformState(
        rotation: state.transform.rotation.mcpArray,
        translation: state.transform.translation.mcpArray,
        scale: state.transform.scale.mcpArray
      ),
      clipMinimum: state.clipMinimum.mcpArray,
      clipMaximum: state.clipMaximum.mcpArray,
      lighting: BorgVRMCPLightingState(
        direction: state.lighting.direction.mcpArray,
        ambient: state.lighting.ambient.mcpArray,
        diffuse: state.lighting.diffuse.mcpArray,
        specular: state.lighting.specular.mcpArray
      ),
      annotationVisibility: BorgVRMCPAnnotationVisibilityState(
        objects: state.objectsVisible,
        measurements: state.measurementsVisible
      ),
      objectCount: state.objectCount,
      measurementCount: state.measurementCount,
      renderingOptions: BorgVRMCPRenderingOptions(
        brickVisualizationEnabled: state.brickVisualization,
        residentBricksVisible: state.brickVisualizationMask & 1 != 0,
        emptyBricksVisible: state.brickVisualizationMask & 2 != 0,
        missingBricksVisible: state.brickVisualizationMask & 4 != 0,
        subbrickSkipping: settings.subbrickSkipping,
        opacityAdaptiveSampling: settings.opacityAdaptiveSampling,
        alphaEpsilon: settings.alphaEpsilon,
        datasetBoundingBoxVisible: settings.showDatasetBoundingBox
      ),
      volumeEditing: volumeEditing.volumeEditingState(),
      transferFunctionCount: transferFunctionCount,
      background: background()
    )
  }

  var volumeEditing: any BorgVRVolumeEditingCommands { session.runtimeState.volumeBrush }

  func setBrickVisualization(enabled: Bool?, resident: Bool?, empty: Bool?, missing: Bool?) throws {
    try session.perform(.setBrickVisualization(enabled: enabled, resident: resident, empty: empty, missing: missing), source: .mcp)
  }

  func setRenderOptimizations(subbrickSkipping: Bool?, opacityAdaptiveSampling: Bool?, alphaEpsilon: Float?) throws {
    try session.perform(.setRenderOptimizations(subbrickSkipping: subbrickSkipping,
      opacityAdaptiveSampling: opacityAdaptiveSampling, alphaEpsilon: alphaEpsilon), source: .mcp)
  }

  func activateVolumeEditing() {
    session.runtimeState.interactionMode = .volumeEditing
  }

  func setScreenProjection(fieldOfView: Float?, parallel: Bool?) throws {
    throw BorgVRMCPCommandError.unsupported("Screen projection is only available on macOS and iOS.")
  }

  func setBoundingBox(visible: Bool) throws {
    try session.perform(.setBoundingBox(visible), source: .mcp)
  }

  func setRenderMode(_ mode: String) throws {
    let renderMode: RenderMode = switch mode.lowercased() {
      case "tf", "transfer", "transfer_function", "transferfunction", "transferfunction1d":
        .transferFunction1D
      case "tf2d", "transfer_function_2d":
        .transferFunction2D
      case "lighting2d", "transfer_function_2d_lighting":
        .transferFunction2DLighting
      case "lighting", "transfer_function_lighting", "tflighting", "transferfunction1dlighting":
        .transferFunction1DLighting
      case "iso", "isovalue":
        .isoValue
      default:
        throw BorgVRMCPCommandError.invalidArgument("Unknown render mode.")
    }
    try session.perform(.setRenderMode(renderMode), source: .mcp)
  }

  func focus(on point: SIMD3<Float>, zoom: Float) throws -> Bool {
    try session.focus(on: point, zoom: zoom, source: .mcp)
  }

  func zoomToFit() throws -> Bool {
    guard let extent = session.runtimeState.activeDatasetInfo?.volumeScale,
          let view = session.runtimeState.mcpRenderBridge.focusView else { return false }
    let anchor = session.visualizationState.originFromWorldAnchorMatrix
    let current = session.currentSnapshot().transform
    let world = anchor * SIMD4(current.translation, 1)
    let distance = simd_distance(view.eye, SIMD3(world.x, world.y, world.z))
    let center = anchor.inverse * SIMD4(view.eye + simd_normalize(view.forward) * distance, 1)
    guard let transform = current.fittingVolume(
      extent: extent, center: SIMD3(center.x, center.y, center.z),
      projections: view.worldToClip.map { $0 * anchor }
    ) else { return false }
    try session.perform(.setTransform(transform), source: .mcp)
    return true
  }

  func rotate(around point: SIMD3<Float>, degrees: Float) throws -> Bool {
    guard let extent = session.runtimeState.activeDatasetInfo?.volumeScale,
          let view = session.runtimeState.mcpRenderBridge.focusView else { return false }
    let local = session.visualizationState.originFromWorldAnchorMatrix.inverse * SIMD4(view.forward, 0)
    let forward = SIMD3(local.x, local.y, local.z)
    guard simd_length_squared(forward).isFinite, simd_length_squared(forward) > 0 else { return false }
    var transform = session.currentSnapshot().transform
    transform.rotate(around: point, extent: extent, forward: forward, degrees: degrees)
    try session.perform(.setTransform(transform), source: .mcp)
    return true
  }

  func setTransform(
    rotation: SIMD4<Float>?,
    translation: SIMD3<Float>?,
    scale: SIMD3<Float>?
  ) throws {
    var transform = session.currentSnapshot().transform
    if let rotation { transform.rotation = rotation }
    if let translation { transform.translation = translation }
    if let scale { transform.scale = scale }
    try session.perform(.setTransform(transform), source: .mcp)
  }

  func rotate(axis: SIMD3<Float>, degrees: Float) throws {
    try session.perform(.rotate(axis: axis, degrees: degrees), source: .mcp)
  }

  func setNormalizedIsoValue(_ value: Float) throws {
    try session.perform(.setNormalizedIsoValue(value), source: .mcp)
  }

  func setClipping(minimum: SIMD3<Float>, maximum: SIMD3<Float>) throws {
    try session.perform(
      .setClipping(minimum: minimum, maximum: maximum),
      source: .mcp
    )
  }

  func setLighting(
    direction: SIMD3<Float>?,
    ambient: SIMD3<Float>?,
    diffuse: SIMD3<Float>?,
    specular: SIMD3<Float>?
  ) throws {
    try session.perform(
      .setLighting(
        direction: direction,
        ambient: ambient,
        diffuse: diffuse,
        specular: specular
      ),
      source: .mcp
    )
  }

  func setAnnotationVisibility(objects: Bool?, measurements: Bool?) throws {
    try session.perform(
      .setAnnotationVisibility(objects: objects, measurements: measurements),
      source: .mcp
    )
  }

  func listMeshAssets() -> [BorgVRMeshAssetCommandState] {
    let shared = session.visualizationState
    shared.refreshSceneMeshCatalog()
    return shared.sceneMeshAssets.values
      .map(BorgVRMeshAssetCommandState.init)
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  func listObjects() -> [BorgVRObjectCommandState] {
    let shared = session.visualizationState
    return shared.volumeMarkers.map { .marker(BorgVRMarkerCommandState($0)) }
      + shared.sceneMeshInstances.map { .mesh(BorgVRMeshInstanceCommandState($0)) }
  }

  func upsertObject(_ object: BorgVRObjectCommandState) throws {
    try session.perform(.upsertObject(object), source: .mcp)
  }

  func removeObject(id: UUID) throws {
    try session.perform(.removeObject(id), source: .mcp)
  }

  func clearObjects() throws {
    try session.perform(.clearObjects, source: .mcp)
  }

  func listMeasurements() -> [BorgVRMeasurementCommandState] {
    session.visualizationState.volumeMeasurementsSnapshot()
      .map(BorgVRMeasurementCommandState.init)
  }

  func upsertMeasurement(_ measurement: BorgVRMeasurementCommandState) throws {
    try session.perform(.upsertMeasurement(measurement), source: .mcp)
  }

  func removeMeasurement(id: UUID) throws {
    try session.perform(.removeMeasurement(id), source: .mcp)
  }

  func clearMeasurements() throws {
    try session.perform(.clearMeasurements, source: .mcp)
  }

  func reset(_ scope: BorgVRMCPResetScope) throws {
    let sessionScope: BorgVRStateResetScope = switch scope {
      case .all: .all
      case .transform: .transform
      case .clipping: .clipping
      case .transferFunction: .transferFunction
      case .lighting: .lighting
    }
    try session.perform(.reset(sessionScope), source: .mcp)
  }

  func waitUntilRendered(after frame: UInt64, timeout: TimeInterval) async throws {
    let bridge = session.runtimeState.mcpRenderBridge
    let clock = ContinuousClock()
    let start = clock.now
    let deadline = start + .seconds(timeout)
    defer { RenderOperationTiming.current?.record(.frameWait, duration: start.duration(to: clock.now)) }
    while bridge.completedFrameCount <= frame {
      if clock.now >= deadline { throw BorgVRMCPCommandError.timeout }
      try Task.checkCancellation()
      try await Task.sleep(for: .milliseconds(16))
    }
  }

  func exportIsoSurface(
    to outputURL: URL,
    normalizedIsoValue: Float?
  ) async throws -> BorgVRMCPIsoSurfaceExport {
    throw BorgVRMCPCommandError.isoSurfaceUnavailable
  }

  func captureRenderPreview(maxWidth: Int, previous: RenderPreviewFrame?) async throws -> RenderPreviewFrame? {
    try await session.runtimeState.renderPreviewCapture.next(maxWidth: maxWidth, previous: previous, wake: {})
  }

  func captureScreenshot(includeAlpha: Bool, maxWidth: Int?) async throws -> BorgVRMCPImage {
    if !BorgVRCommandExecutionContext.executingAction {
      return try await session.performAction(.captureScreenshot(path: nil, includeAlpha: includeAlpha, maxWidth: maxWidth), source: .mcp) {
        try await self.captureScreenshot(includeAlpha: includeAlpha, maxWidth: maxWidth)
      }
    }
    let runtime = session.runtimeState
    guard runtime.activeDataset != nil else { throw BorgVRMCPCommandError.noDataset }
    let requestID = UUID()
    let bridge = runtime.mcpRenderBridge
    let image: BorgVRMCPImage = try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        let gate = BorgVRMCPContinuationGate(continuation)
        let timeout = Task {
          do { try await Task.sleep(for: .seconds(10)) }
          catch { return }
          bridge.cancelScreenshot(id: requestID, error: BorgVRMCPCommandError.timeout)
          gate.resume(with: .failure(BorgVRMCPCommandError.timeout))
        }
        bridge.requestScreenshot(id: requestID, maxWidth: maxWidth) {
          timeout.cancel()
          gate.resume(with: $0)
        }
      }
    } onCancel: {
      Task { @MainActor in bridge.cancelScreenshot(id: requestID, error: CancellationError()) }
    }
    try Task.checkCancellation()
    return includeAlpha ? image : try image.composited(over: .passthrough)
  }

  func screenshotPositions(id: UUID) -> BorgVRScreenshotPositions? {
    session.runtimeState.mcpRenderBridge.screenshotCache.lookup(id)?.positions
  }

  private func mcpName(for mode: RenderMode) -> String {
    switch mode {
      case .transferFunction2D: "transfer_function_2d"
      case .transferFunction2DLighting: "transfer_function_2d_lighting"
      case .transferFunction1D: "transfer_function"
      case .transferFunction1DLighting: "transfer_function_lighting"
      case .isoValue: "isovalue"
    }
  }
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
