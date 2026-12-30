import BorgVRRenderTiming
import BorgVRTF2D
import Foundation
import ImageIO
import simd
import SwiftUI

@MainActor
final class BorgVRScreenCommandService: BorgVRMCPCommandService {
  typealias DatasetListProvider = (DatasetCatalogRequest) async throws -> [BorgVRMCPDatasetCatalogEntry]
  typealias DatasetOpener = (String, @escaping () throws -> Void, @escaping () throws -> Void) async throws -> Void
  typealias DatasetCloser = () async throws -> Void

  private let session: ScreenBorgVRSession
  var commandExecutor: (any BorgVRCommandExecuting)? { session }
  private let datasetListProvider: DatasetListProvider
  private let datasetOpener: DatasetOpener
  private let datasetCloser: DatasetCloser
  private let settingsStoreProvider: () -> BorgVRSettingsStore
  let windowAutomation: (any BorgVRWindowAutomation)?

  init(
    session: ScreenBorgVRSession,
    datasetListProvider: @escaping DatasetListProvider = { _ in [] },
    datasetOpener: @escaping DatasetOpener = { _, _, _ in
      throw BorgVRMCPCommandError.unsupported("Opening datasets is not available.")
    },
    settingsStoreProvider: (() -> BorgVRSettingsStore)? = nil,
    windowAutomation: (any BorgVRWindowAutomation)? = nil,
    datasetCloser: @escaping DatasetCloser = {
      throw BorgVRMCPCommandError.unsupported("Closing datasets is not available.")
    }
  ) {
    self.session = session
    self.datasetListProvider = datasetListProvider
    self.datasetOpener = datasetOpener
    self.datasetCloser = datasetCloser
    self.settingsStoreProvider = settingsStoreProvider ?? { session.settingsState.settingsStore() }
    self.windowAutomation = windowAutomation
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
    if session.runtimeState.activeDataset?.uniqueId == id, session.runtimeState.rendererHasActiveDataset {
      session.runtimeState.useDeterministicAutomationState()
      try didBegin()
      return
    }
    try await session.performAction(.openDataset(id), source: .mcp) { try await datasetOpener(id, validateContext, didBegin) }
  }

  func closeDataset() async throws {
    try await session.performAction(.closeDataset, source: .mcp) { try await datasetCloser() }
  }

  func settingsStore() -> BorgVRSettingsStore { settingsStoreProvider() }

  var transferFunctionCount: Int {
    session.runtimeState.activeDatasetMetadata?.channelInterpretation == .independentChannels
      ? session.visualizationState.componentCount : 0
  }

  var transferFunctions1D: [TransferFunction1D] { session.visualizationState.transferFunctions }
  var transferFunctions2D: [TransferFunction2D] { session.visualizationState.transferFunctions2D }

  func transferFunction(channel: Int) throws -> BorgVRMCPTransferFunction {
    guard session.runtimeState.rendererHasActiveDataset else { throw BorgVRMCPCommandError.noDataset }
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

  func background() -> BorgVRMCPBackgroundState { session.settingsState.automationBackground }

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
    let appModel = session.runtimeState
    let state = session.currentSnapshot()
    let settings = session.frameSnapshot().settings
    let dataset = appModel.activeDataset.map { entry in
      let metadata = appModel.activeDatasetMetadata
      return BorgVRMCPDatasetState(
        id: entry.uniqueId,
        description: entry.description,
        dimensions: metadata.map { [$0.width, $0.height, $0.depth] },
        physicalExtentMeters: metadata.map { $0.physicalExtentMeters.mcpArray }
      )
    }
    return BorgVRMCPApplicationState(
      applicationVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown",
      platform: platformName,
      dataset: dataset,
      rendererReady: appModel.rendererHasActiveDataset,
      completedFrame: appModel.completedRenderFrameCount,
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
        screenFieldOfViewDegrees: settings.screenFieldOfView,
        parallelProjection: settings.parallelProjection,
        datasetBoundingBoxVisible: settings.showDatasetBoundingBox
      ),
      volumeEditing: volumeEditing.volumeEditingState(),
      transferFunctionCount: transferFunctionCount,
      background: background()
    )
  }

  var volumeEditing: any BorgVRVolumeEditingCommands { session.runtimeState.volumeBrush }

  func activateVolumeEditing() {
    session.runtimeState.interactionMode = .volumeEditing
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

  func setBrickVisualization(enabled: Bool?, resident: Bool?, empty: Bool?, missing: Bool?) throws {
    try session.perform(.setBrickVisualization(enabled: enabled, resident: resident, empty: empty, missing: missing), source: .mcp)
  }

  func setRenderOptimizations(subbrickSkipping: Bool?, opacityAdaptiveSampling: Bool?, alphaEpsilon: Float?) throws {
    try session.perform(.setRenderOptimizations(subbrickSkipping: subbrickSkipping,
      opacityAdaptiveSampling: opacityAdaptiveSampling, alphaEpsilon: alphaEpsilon), source: .mcp)
  }

  func setScreenProjection(fieldOfView: Float?, parallel: Bool?) throws {
    try session.perform(.setScreenProjection(fieldOfView: fieldOfView, parallel: parallel), source: .mcp)
  }

  func setBoundingBox(visible: Bool) throws {
    try session.perform(.setBoundingBox(visible), source: .mcp)
  }

  func focus(on point: SIMD3<Float>, zoom: Float) throws -> Bool {
    try session.focus(on: point, zoom: zoom, source: .mcp)
  }

  func zoomToFit() throws -> Bool {
    guard let metadata = session.runtimeState.activeDatasetMetadata else { return false }
    let settings = session.settingsState
    let projection = ScreenProjection(fieldOfView: Float(settings.screenFieldOfView), parallel: settings.parallelProjection)
    let view = matrixTranslation(SIMD3<Float>(0, 0, -BorgVRScreenViewState.cameraDistance))
    let aspect = session.visualizationState.viewportAspectRatio
    guard let transform = session.currentSnapshot().transform.fittingVolume(
      extent: VolumeRenderResources.normalizedVolumeExtent(for: metadata), center: .zero,
      projections: [projection.matrix(aspect: aspect) * view]
    ) else { return false }
    try session.perform(.setTransform(transform), source: .mcp)
    return true
  }

  func rotate(around point: SIMD3<Float>, degrees: Float) throws -> Bool {
    guard let metadata = session.runtimeState.activeDatasetMetadata else { return false }
    var transform = session.currentSnapshot().transform
    transform.rotate(around: point, extent: VolumeRenderResources.normalizedVolumeExtent(for: metadata),
                     forward: SIMD3(0, 0, -1), degrees: degrees)
    transform.translation.z = 0 // Screen pan is XY-only, even with floating-point roundoff.
    try session.perform(.setTransform(transform), source: .mcp)
    return true
  }

  func setTransform(
    rotation: SIMD4<Float>?,
    translation: SIMD3<Float>?,
    scale: SIMD3<Float>?
  ) throws {
    let current = session.currentSnapshot().transform
    var updated = current
    if let rotation {
      updated.rotation = rotation
    }
    if let translation {
      updated.translation = translation
    }
    if let scale {
      updated.scale = scale
    }
    try session.perform(.setTransform(updated), source: .mcp)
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
    let appModel = session.runtimeState
    appModel.refreshSceneMeshCatalog()
    return appModel.sceneMeshAssets.values
      .map(BorgVRMeshAssetCommandState.init)
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  func listObjects() -> [BorgVRObjectCommandState] {
    let appModel = session.runtimeState
    return appModel.volumeMarkers.map { .marker(BorgVRMarkerCommandState($0)) }
      + appModel.sceneMeshInstances.map { .mesh(BorgVRMeshInstanceCommandState($0)) }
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
    session.runtimeState.volumeMeasurements.map(BorgVRMeasurementCommandState.init)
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
    let appModel = session.runtimeState
    let clock = ContinuousClock()
    let start = clock.now
    let deadline = start + .seconds(timeout)
    defer { RenderOperationTiming.current?.record(.frameWait, duration: start.duration(to: clock.now)) }
    while appModel.completedRenderFrameCount <= frame ||
          appModel.lastCompletedFrameDatasetKey != appModel.activeDatasetRenderKey {
      if clock.now >= deadline { throw BorgVRMCPCommandError.timeout }
      try Task.checkCancellation()
      try await Task.sleep(for: .milliseconds(16))
    }
  }

  func exportIsoSurface(
    to outputURL: URL,
    normalizedIsoValue: Float?
  ) async throws -> BorgVRMCPIsoSurfaceExport {
    if !BorgVRCommandExecutionContext.executingAction {
      return try await session.performAction(.exportIsoSurface(path: outputURL.path, normalizedIsoValue: normalizedIsoValue), source: .mcp) {
        try await self.exportIsoSurface(to: outputURL, normalizedIsoValue: normalizedIsoValue)
      }
    }
    let appModel = session.runtimeState
    guard appModel.activeDataset != nil else {
      throw BorgVRMCPCommandError.noDataset
    }
    guard let handler = appModel.isoSurfaceExtractionHandler else {
      throw BorgVRMCPCommandError.isoSurfaceUnavailable
    }

    let isoValue = normalizedIsoValue ?? session.currentSnapshot().normalizedIsoValue
    guard isoValue.isFinite, (0...1).contains(isoValue) else {
      throw BorgVRMCPCommandError.invalidArgument(
        "The normalized isovalue must be in the range zero to one."
      )
    }

    let token = BorgVRIsoSurfaceExtractor.CancellationToken()
    let hasSecurityAccess = outputURL.startAccessingSecurityScopedResource()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<BorgVRMCPIsoSurfaceExport, Error>) in
        let gate = BorgVRMCPContinuationGate(continuation)
        handler(outputURL, Double(isoValue), token, { _ in }, { result in
          if hasSecurityAccess {
            outputURL.stopAccessingSecurityScopedResource()
          }
          gate.resume(with: result.map { extraction in
            BorgVRMCPIsoSurfaceExport(
              outputPath: extraction.outputURL.path,
              vertexCount: extraction.vertexCount,
              triangleCount: extraction.triangleCount,
              normalizedIsoValue: isoValue
            )
          })
        })
      }
    } onCancel: {
      token.cancel()
    }
  }

  func captureRenderPreview(maxWidth: Int, previous: RenderPreviewFrame?) async throws -> RenderPreviewFrame? {
    let model = session.runtimeState
    guard let wake = model.wakeRenderPreview else { return nil }
    return try await model.renderPreviewCapture.next(maxWidth: maxWidth, previous: previous, wake: wake)
  }

  func captureScreenshot(includeAlpha: Bool, maxWidth: Int?) async throws -> BorgVRMCPImage {
    if !BorgVRCommandExecutionContext.executingAction {
      return try await session.performAction(.captureScreenshot(path: nil, includeAlpha: includeAlpha, maxWidth: maxWidth), source: .mcp) {
        try await self.captureScreenshot(includeAlpha: includeAlpha, maxWidth: maxWidth)
      }
    }
    let appModel = session.runtimeState
    guard appModel.activeDataset != nil else { throw BorgVRMCPCommandError.noDataset }

    let temporaryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("BorgVR-MCP-\(UUID().uuidString)")
      .appendingPathExtension("png")
    defer { try? FileManager.default.removeItem(at: temporaryURL) }

    let requestID = UUID()
    let url: URL = try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        let gate = BorgVRMCPContinuationGate(continuation)
        let timeout = Task { @MainActor in
          do { try await Task.sleep(for: .seconds(10)) }
          catch { return }
          appModel.cancelRenderScreenshot(id: requestID, error: BorgVRMCPCommandError.timeout)
          gate.resume(with: .failure(BorgVRMCPCommandError.timeout))
        }
        appModel.requestRenderScreenshot(id: requestID, to: temporaryURL, accessURL: nil, maxWidth: maxWidth) {
          timeout.cancel()
          gate.resume(with: $0)
        }
      }
    } onCancel: {
      Task { @MainActor in appModel.cancelRenderScreenshot(id: requestID, error: CancellationError()) }
    }
    try Task.checkCancellation()
    return try RenderOperationTiming.measure(.pngRead) {
      let data = try Data(contentsOf: url)
      guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int else {
        throw BorgVRMCPCommandError.screenshotUnavailable
      }
      let capture = appModel.screenshotCache.lookup(requestID)
      let image = BorgVRMCPImage(
        pngData: data,
        width: width,
        height: height,
        renderedFrame: capture?.renderedFrame ?? appModel.completedRenderFrameCount,
        screenshotID: capture == nil ? nil : requestID
      )
      return includeAlpha ? image : try image.composited(over: session.settingsState.resolvedAutomationBackground)
    }
  }

  func screenshotPositions(id: UUID) -> BorgVRScreenshotPositions? {
    session.runtimeState.screenshotCache.lookup(id)?.positions
  }

  private var platformName: String {
#if os(macOS)
    "macOS"
#else
    "iOS"
#endif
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

extension AppSettings {
  var automationBackground: BorgVRMCPBackgroundState {
    func rgba(_ color: Color) -> [Float] {
#if os(macOS)
      let value = NSColor(color).usingColorSpace(.sRGB) ?? .black
      return [Float(value.redComponent), Float(value.greenComponent), Float(value.blueComponent), Float(value.alphaComponent)]
#else
      var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
      UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
      return [Float(r), Float(g), Float(b), Float(a)]
#endif
    }
    return .init(mode: renderBackgroundMode, primary: rgba(renderBackgroundPrimaryColor),
      secondary: rgba(renderBackgroundSecondaryColor))
  }

  var resolvedAutomationBackground: BorgVRMCPBackgroundState {
    var value = automationBackground
    if value.mode == "system" {
#if os(macOS)
      let color = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? .black
      value.primary = [Float(color.redComponent), Float(color.greenComponent), Float(color.blueComponent), 1]
#else
      let color = UIColor.systemBackground.resolvedColor(with: UIScreen.main.traitCollection)
      var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
      color.getRed(&r, green: &g, blue: &b, alpha: &a)
      value.primary = [Float(r), Float(g), Float(b), Float(a)]
#endif
    }
    return value
  }

  func applyAutomationBackground(_ value: BorgVRMCPBackgroundState) throws {
    try value.validate()
    guard RenderBackgroundMode(rawValue: value.mode) != nil else {
      throw BorgVRMCPCommandError.invalidArgument("Screen backgrounds support system, solid and gradient.")
    }
    renderBackgroundMode = value.mode
    renderBackgroundPrimaryColor = Color(red: Double(value.primary[0]), green: Double(value.primary[1]),
      blue: Double(value.primary[2]), opacity: Double(value.primary[3]))
    renderBackgroundSecondaryColor = Color(red: Double(value.secondary[0]), green: Double(value.secondary[1]),
      blue: Double(value.secondary[2]), opacity: Double(value.secondary[3]))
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
