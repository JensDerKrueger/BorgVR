import BorgVRTF2D
import Foundation
import Metal
import MetalKit
import QuartzCore
import simd

#if os(iOS) || os(macOS)

enum ScreenDatasetUpdate {
  case unchanged
  case cleared
  case loaded(String, BORGVRMetaData, UUID)
  case failed(String, Error)
}

struct ScreenVolumeEncodedFrame {
  let datasetKey: String
  let requestID: UUID
  let renderedVolume: Bool
  let commandBuffer: MTLCommandBuffer
  let drawable: CAMetalDrawable
  let interactionDepthTexture: MTLTexture
  let textureToClip: simd_float4x4
  var renderPreview: RenderPreviewCapture.Encoded?
}

@MainActor
final class ScreenVolumeRendererCore {
  private weak var view: MTKView?
  private let session: ScreenBorgVRSession
  private let appModel: AppModel
  private let appSettings: AppSettings
  private let renderingParameters: RenderingParameters
  private let pipelineLabelPrefix: String
  private let loadLocalDataset: (String) throws -> BORGVRDatasetProtocol
  private let remoteCacheFilename: (String) -> String?
  private let releaseDatasetAccess: () -> Void
  private let fallbackDrawableScale: (MTKView) -> CGFloat

  private var device: MTLDevice?
  private var commandQueue: MTLCommandQueue?
  private var pipelineStateTF: VolumeSamplingPipeline?
  private var pipelineStateTFL: VolumeSamplingPipeline?
  private var pipelineStateTF2D: VolumeSamplingPipeline?
  private var pipelineStateTF2DLit: VolumeSamplingPipeline?
  private let renderTF2D = RenderTransferFunction2DSet()
  private var pipelineStateIso: VolumeSamplingPipeline?
  private var pipelineStateBrickVis: VolumeSamplingPipeline?
  private var pipelineStateMarker: MTLRenderPipelineState?
  private var pipelineStateMarkerComposite: MTLRenderPipelineState?
  private var depthState: MTLDepthStencilState?
  private var cubeBuffer: MTLBuffer?
  private var vertexCount = 0
  private var uniformBufferVertex: AlignedBuffer<VertexUniformsArray>?
  private var uniformBufferFragment: AlignedBuffer<FragmentUniformsArray>?
  private var renderTransferFunctions: RenderTransferFunctionSet?

  private var dataset: BORGVRDatasetProtocol?
  private var volumeAtlas: VolumeAtlas?
  private var hashTable: GPUHashtable?
  private var volumeScale = matrix_identity_float4x4
  private(set) var loadedDatasetKey = ""
  private var loadedDatasetRequestID: UUID?
  private var updatingDataset = false
  private var detached = false
  var isAttached: Bool { !detached }
  private var atlasPurgeRequested = false
  private struct RayKey: Equatable {
    let visualization: BorgVRVisualizationSnapshot
    let functions: [BorgVRTransferFunctionSnapshot]
    let functions2D: [TransferFunction2D]
    let revision: UInt64
    let oversampling, fieldOfView, jitter, alphaEpsilon, lodBlendWidth: Float
    let parallel, adaptive, subbricks: Bool
  }
  private let rays = ScreenRayContinuation<RayKey>()
  private var pipelineStopsOnMiss = false
  private var lodSelection: VolumeLODSelection?
  private(set) var screenshotPagingComplete = false

  var atlasPagingStatistics: AtlasPagingStatistics? { volumeAtlas?.pagingStatistics }

  func requestAtlasPurge() {
    guard !detached, volumeAtlas != nil else { return }
    screenshotPagingComplete = false
    atlasPurgeRequested = true
  }
  private(set) var activeOversampling: Float = 1
  private var configuredOversamplingMode = ""
  let timer = GPUFrameTimer()
  private let cameraDistance = BorgVRScreenViewState.cameraDistance
  private var screenProjection: ScreenProjection {
    ScreenProjection(fieldOfView: Float(appSettings.screenFieldOfView), parallel: appSettings.parallelProjection)
  }
  private let minimumPipelineDrawableWidth: Float = 64
  private let opaqueGeometryRenderer = ScreenOpaqueGeometryRenderer()
  private var interactionDepthTextures: [MTLTexture?] = Array(repeating: nil, count: 3)
  private var nextInteractionDepthTextureIndex = 0
  private var interactionDepthSnapshot: VolumeInteractionDepthSnapshot?
  private var frozenStrokeInteractionDepthSnapshot: VolumeInteractionDepthSnapshot?
  private var currentTextureToClip = matrix_identity_float4x4

  init(
    session: ScreenBorgVRSession,
    pipelineLabelPrefix: String,
    loadLocalDataset: @escaping (String) throws -> BORGVRDatasetProtocol,
    remoteCacheFilename: @escaping (String) -> String?,
    releaseDatasetAccess: @escaping () -> Void = {},
    fallbackDrawableScale: @escaping (MTKView) -> CGFloat
  ) {
    let appModel = session.runtimeState
    let appSettings = session.settingsState
    let renderingParameters = session.visualizationState
    self.session = session
    self.appModel = appModel
    self.appSettings = appSettings
    self.renderingParameters = renderingParameters
    self.pipelineLabelPrefix = pipelineLabelPrefix
    self.loadLocalDataset = loadLocalDataset
    self.remoteCacheFilename = remoteCacheFilename
    self.releaseDatasetAccess = releaseDatasetAccess
    self.fallbackDrawableScale = fallbackDrawableScale
    DispatchQueue.main.async { [appModel, timer] in
      appModel.timer = timer
    }
  }

  func attach(to view: MTKView) {
    self.view = view
    self.device = view.device
    self.commandQueue = view.device?.makeCommandQueue()
    renderTransferFunctions = RenderTransferFunctionSet(device: view.device!)

    let depthDescriptor = MTLDepthStencilDescriptor()
    depthDescriptor.depthCompareFunction = .greater
    depthDescriptor.isDepthWriteEnabled = true
    depthState = view.device?.makeDepthStencilState(descriptor: depthDescriptor)

    let cube = Tesselation.genBrick(
      center: SIMD3<Float>(0, 0, 0),
      size: SIMD3<Float>(1, 1, 1),
      texScale: SIMD3<Float>(1, 1, 1)
    ).unpack()
    vertexCount = cube.vertices.count
    cubeBuffer = view.device?.makeBuffer(
      bytes: cube.vertices,
      length: MemoryLayout<SIMD3<Float>>.stride * cube.vertices.count,
      options: .storageModeShared
    )

    uniformBufferVertex = try? AlignedBuffer<VertexUniformsArray>(device: view.device!, capacity: 2)
    uniformBufferFragment = try? AlignedBuffer<FragmentUniformsArray>(device: view.device!, capacity: 2)
    appModel.markerPositionHandler = { [weak self] screenPosition, existingPosition in
      self?.markerPosition(at: screenPosition, preservingDepthOf: existingPosition)
    }
    appModel.focusPositionHandler = { [weak self] screenPosition in
      self?.interactionDepthSnapshot?.normalizedVolumePosition(at: screenPosition, forFocus: true)
    }
    appModel.projectedVolumePositionHandler = { [weak self] screenPosition, existingPosition in
      let snapshot = self?.frozenStrokeInteractionDepthSnapshot ?? self?.interactionDepthSnapshot
      return snapshot?.normalizedVolumePosition(
        at: screenPosition,
        smoothingDepthFrom: self?.frozenStrokeInteractionDepthSnapshot == nil
          ? nil
          : existingPosition
      )
    }
    appModel.beginProjectedStrokeHandler = { [weak self] in
      guard let self, frozenStrokeInteractionDepthSnapshot == nil else { return }
      frozenStrokeInteractionDepthSnapshot = interactionDepthSnapshot?.frozenCopy()
    }
    appModel.endProjectedStrokeHandler = { [weak self] in
      self?.frozenStrokeInteractionDepthSnapshot = nil
    }
    appModel.markerHitTestHandler = { [weak self] screenPosition in
      self?.markerHit(at: screenPosition)
    }
    appModel.sceneObjectHitTestHandler = { [weak self] screenPosition in
      self?.sceneObjectHit(at: screenPosition)
    }
    appModel.markerDirectionOriginHandler = { [weak self] screenPosition in
      self?.markerDirectionOrigin(at: screenPosition)
    }
    appModel.markerDepthAdjustmentHandler = { [weak self] position, worldDistance in
      self?.markerPosition(position, offsetAlongViewRayBy: worldDistance)
    }
    appModel.measurementHitTestHandler = { [weak self] screenPosition in
      self?.measurementHit(at: screenPosition)
    }
  }

  func datasetForReadOnlyOperation() -> BORGVRDatasetProtocol? {
    dataset
  }

  func moveVolumeBrushInDepth(by delta: CGFloat) {
    guard let position = appModel.volumeBrush.context.previewPosition(),
          let shifted = markerPosition(position, offsetAlongViewRayBy: Float(delta) * 0.003) else { return }
    appModel.volumeBrush.context.showPreview(at: shifted, source: "touch")
  }

  func updateIfNeeded(for view: MTKView) async -> ScreenDatasetUpdate {
    guard !detached else { return .unchanged }
    // Presenting the cache alert itself can trigger another SwiftUI update.
    guard appModel.datasetCacheFailure == nil else { return .unchanged }
    guard !updatingDataset else { return .unchanged }
    updatingDataset = true
    defer { updatingDataset = false }
    while true {
      guard !detached else {
        clearDatasetResources(resetSharedState: false)
        return .unchanged
      }
      let requestID: UUID
      switch appModel.datasetSessionState {
        case .opening(_, let id), .rendering(_, let id): requestID = id
        default:
          clearDatasetResources()
          return .cleared
      }
      let key = appModel.activeDatasetRenderKey
      guard key != loadedDatasetKey || requestID != loadedDatasetRequestID else { return .unchanged }
      clearDatasetResources()
      do {
        let metadata = try await loadDataset(for: view, requestID: requestID)
        guard isCurrentDatasetRequest(requestID) else { continue }
        loadedDatasetKey = key
        loadedDatasetRequestID = requestID
        return .loaded(key, metadata, requestID)
      } catch {
        // A close or replacement while buffering must not publish the obsolete result.
        let current = isCurrentDatasetRequest(requestID)
        clearDatasetResources(resetSharedState: current)
        guard current else { continue }
        appModel.logger.error("Renderer setup failed: \(error.localizedDescription)")
        return .failed(key, error)
      }
    }
  }

  private func isCurrentDatasetRequest(_ requestID: UUID) -> Bool {
    guard !detached else { return false }
    switch appModel.datasetSessionState {
      case .opening(_, let id), .rendering(_, let id): return id == requestID
      default: return false
    }
  }

  func detach() {
    detached = true
    appModel.renderPreviewCapture.invalidate()
    // An in-progress worker retains its source and sandbox access until it returns.
    if !updatingDataset { clearDatasetResources(resetSharedState: false) }
  }

  @discardableResult
  func drawableSizeWillChange(_ size: CGSize) -> Bool {
    var aspectRatioChanged = false
    if size.height > 0 {
      aspectRatioChanged = renderingParameters.updateViewportAspectRatio(
        Float(size.width / size.height)
      )
    }
    return aspectRatioChanged
  }

  func encodeFrame(in view: MTKView) -> ScreenVolumeEncodedFrame? {
    guard let requestID = loadedDatasetRequestID, isCurrentDatasetRequest(requestID),
          let activeDataset = dataset,
          let commandQueue,
          let cubeBuffer,
          let volumeAtlas,
          let hashTable,
          let uniformBufferVertex,
          let uniformBufferFragment,
          let depthState else {
      return nil
    }

    guard ensurePipelines(for: view),
          let drawable = view.currentDrawable,
          let renderPassDescriptor = view.currentRenderPassDescriptor,
          let commandBuffer = commandQueue.makeCommandBuffer(),
          let device = view.device else {
      return nil
    }
    appModel.setDatasetBufferingPhase(.renderingFirstFrame, requestID: requestID)

    if view.drawableSize.height > 0 {
      renderingParameters.updateViewportAspectRatio(
        Float(view.drawableSize.width / view.drawableSize.height)
      )
    }
    let frame = session.displayFrame()
    let frameState = frame.visualization
    var validFunctions = true
    do {
      if let metadata = dataset?.getMetadata(), metadata.channelInterpretation == .independentChannels {
        try renderTransferFunctions?.synchronize(
          with: frame.visibilityFunctions,
          visibility2D: frame.visibilityPixels2D(overlap: metadata.overlap),
          componentRanges: metadata.componentRanges,
          rangeMax: metadata.rangeMax,
          alphaEpsilon: frame.settings.alphaEpsilon
        )
      }
    } catch {
      validFunctions = false
      appModel.logger.error("Failed to update render transfer functions: \(error.localizedDescription)")
    }
    updateUniforms(for: view, state: frameState, settings: frame.settings)
    updateEmptiness(state: frameState, alphaEpsilon: frame.settings.alphaEpsilon)
    volumeAtlas.prepareFrame(commandBuffer: commandBuffer)
    do {
      try volumeAtlas.prepareSubbrickSkipping(commandBuffer: commandBuffer,
        transferFunctions: renderTransferFunctions?.activeTransferFunctions ?? [],
        enabled: frame.settings.subbrickSkipping,
        isoValue: frameState.renderMode == .isoValue ? frameState.isoValue : nil,
        alphaEpsilon: frame.settings.alphaEpsilon)
    } catch {
      appModel.logger.error("Subbrick skipping unavailable: \(error.localizedDescription)")
    }

    guard let interactionDepthTexture = interactionDepthTexture(
      device: device,
      drawableSize: view.drawableSize
    ) else { return nil }
    guard let interactionAttachment = renderPassDescriptor.colorAttachments[1] else {
      return nil
    }
    interactionAttachment.texture = interactionDepthTexture
    interactionAttachment.loadAction = .clear
    interactionAttachment.storeAction = .store
    interactionAttachment.clearColor = MTLClearColorMake(-1, 0, 0, 0)

    let markerMatrices = markerFrameMatrices(for: view)
    let brushMarkers = appModel.volumeBrush.context.previewMarkers()
    guard let markerTargets = opaqueGeometryRenderer.render(
      commandBuffer: commandBuffer,
      device: device,
      drawableSize: view.drawableSize,
      colorFormat: view.colorPixelFormat,
      depthFormat: view.depthStencilPixelFormat,
      showsObjects: frameState.objectsVisible || !brushMarkers.isEmpty,
      showsMeasurements: frameState.measurementsVisible,
      showsBoundingBox: frame.settings.showDatasetBoundingBox,
      boundingBoxExtent: VolumeRenderResources.unclippedRenderingExtent(for: activeDataset.getMetadata()),
      markers: (frameState.objectsVisible ? frame.annotations.markers : []) + brushMarkers,
      sceneMeshAssets: frame.annotations.meshAssets,
      sceneMeshInstances: frameState.objectsVisible ? frame.annotations.meshInstances : [],
      remoteSpatialPreviews: frame.annotations.remoteSpatialPreviews,
      selectedMarkerIDs: frame.annotations.selectedMarkerIDs,
      measurements: frame.annotations.measurements,
      selectedMeasurementID: frame.annotations.selectedMeasurementID,
      selectedMeasurementPointID: frame.annotations.selectedMeasurementPointID,
      viewProjection: markerMatrices.projection * markerMatrices.view,
      modelMatrix: markerMatrices.model,
      volumeScale: volumeScale,
      datasetMaximumExtentMeters: frame.annotations.datasetMaximumExtentMeters,
      eyePosition: SIMD3<Float>(0, 0, cameraDistance)
    ),
    let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
      return nil
    }

    renderEncoder.setCullMode(.front)
    renderEncoder.setFrontFacing(.counterClockwise)
    renderEncoder.setDepthStencilState(depthState)

    guard let pipelineState = activePipelineState(for: frameState) else {
      renderEncoder.endEncoding()
      return nil
    }
    let lodBlendWidth = uniformBufferFragment.current.uniforms.0.lodBlendWidth
    renderEncoder.setRenderPipelineState(pipelineState.state(
      jitter: frame.settings.jitterPhaseMode, adaptive: frame.settings.opacityAdaptiveSampling,
      lodBlendWidth: lodBlendWidth
    ))

    renderEncoder.setVertexBuffer(cubeBuffer, offset: 0, index: VertexBufferIndex.meshPositions.rawValue)
    uniformBufferVertex.bindVertex(to: renderEncoder, index: VertexBufferIndex.uniforms.rawValue)
    uniformBufferFragment.bindFragment(to: renderEncoder, index: FragmentBufferIndex.uniforms.rawValue)
    volumeAtlas.bind(
      to: renderEncoder,
      atlasIndex: TextureIndex.volumeAtlas.rawValue,
      metaIndex: FragmentBufferIndex.brickMeta.rawValue,
      levelIndex: FragmentBufferIndex.levelTable.rawValue
    )
    do {
      if frameState.renderMode.is2D && dataset?.getMetadata().channelInterpretation == .independentChannels {
        try renderTF2D.bind(frame.transferFunctions2D, to: renderEncoder)
      } else {
        try renderTransferFunctions?.bind(to: renderEncoder)
      }
    } catch {
      validFunctions = false
      appModel.logger.error("Failed to bind transfer function: \(error.localizedDescription)")
    }
    hashTable.bind(to: renderEncoder, index: FragmentBufferIndex.hashTable.rawValue)
    opaqueGeometryRenderer.bindDepth(markerTargets.depth, to: renderEncoder)

    let renderedVolume = volumeAtlas.isContentReady
    if renderedVolume && !frameState.brickVisualization && !pipelineStopsOnMiss {
      let key = RayKey(visualization: frameState, functions: frame.transferFunctions,
                       functions2D: frame.transferFunctions2D, revision: volumeAtlas.rayContentRevision,
                       oversampling: activeOversampling, fieldOfView: frame.settings.screenFieldOfView,
                       jitter: frame.settings.jitterPhaseMode, alphaEpsilon: frame.settings.alphaEpsilon,
                       lodBlendWidth: lodBlendWidth,
                       parallel: frame.settings.parallelProjection, adaptive: frame.settings.opacityAdaptiveSampling,
                       subbricks: frame.settings.subbrickSkipping)
      rays.bind(to: renderEncoder, width: drawable.texture.width, height: drawable.texture.height,
                iso: pipelineState === pipelineStateIso, key: validFunctions ? key : nil)
    } else {
      rays.reset()
    }
    if renderedVolume {
      renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
    }
    if let color = markerTargets.color, let depth = markerTargets.depth {
      opaqueGeometryRenderer.composite(colorTexture: color, depthTexture: depth, to: renderEncoder)
    }
    renderEncoder.endEncoding()
    updateMeasurementScreenLabels(
      matrices: markerMatrices,
      annotations: frame.annotations,
      measurementsVisible: frameState.measurementsVisible
    )
    let encodedFrame = ScreenVolumeEncodedFrame(
      datasetKey: loadedDatasetKey,
      requestID: requestID,
      renderedVolume: renderedVolume,
      commandBuffer: commandBuffer,
      drawable: drawable,
      interactionDepthTexture: interactionDepthTexture,
      textureToClip: currentTextureToClip
    )
    var previewFrame = encodedFrame
    previewFrame.renderPreview = appModel.renderPreviewCapture.encode(from: drawable.texture, on: commandBuffer,
      pagingComplete: screenshotPagingComplete && renderedVolume)
    return previewFrame
  }

  func completeFrame(_ frame: ScreenVolumeEncodedFrame) -> Int {
    screenshotPagingComplete = false
    defer {
      appModel.renderPreviewCapture.complete(frame.renderPreview,
        succeeded: frame.commandBuffer.status == .completed, pagingComplete: screenshotPagingComplete)
    }
    guard isCurrentDatasetRequest(frame.requestID),
          loadedDatasetRequestID == frame.requestID,
          frame.commandBuffer.status == .completed else {
      rays.reset()
      return 0
    }
    interactionDepthSnapshot = VolumeInteractionDepthSnapshot(
      texture: frame.interactionDepthTexture,
      textureToClip: [frame.textureToClip]
    )
    let purging = atlasPurgeRequested
    let missingBrickCount = readBackHashTable(commandBuffer: frame.commandBuffer)
    if missingBrickCount == 0 { rays.reset() }
    screenshotPagingComplete = frame.renderedVolume && !purging && missingBrickCount == 0
    timer.recordCompletedFrame(frame.commandBuffer)
    return missingBrickCount
  }

  private func activePipelineState(
    for state: BorgVRVisualizationSnapshot
  ) -> VolumeSamplingPipeline? {
    if state.brickVisualization {
      return pipelineStateBrickVis
    }
    if dataset?.getMetadata().channelInterpretation != .independentChannels { return pipelineStateTF }

    switch state.renderMode {
      case .transferFunction1D:
        return pipelineStateTF
      case .transferFunction1DLighting:
        return pipelineStateTFL
      case .transferFunction2D:
        return pipelineStateTF2D
      case .transferFunction2DLighting:
        return pipelineStateTF2DLit
      case .isoValue:
        return pipelineStateIso
    }
  }

  private func clearPipelineStates() {
    lodSelection = nil
    rays.reset()
    pipelineStateTF = nil
    pipelineStateTFL = nil
    pipelineStateTF2D = nil
    pipelineStateTF2DLit = nil
    pipelineStateIso = nil
    pipelineStateBrickVis = nil
    pipelineStateMarker = nil
    pipelineStateMarkerComposite = nil
    opaqueGeometryRenderer.resetTargets()
  }

  private func clearDatasetResources(resetSharedState: Bool = true) {
    screenshotPagingComplete = false
    if resetSharedState {
      appModel.volumeBrush.close()
      appModel.trackDatasetStreaming(nil)
    }
    releaseDatasetAccess()
    dataset = nil
    volumeAtlas = nil
    hashTable = nil
    loadedDatasetKey = ""
    loadedDatasetRequestID = nil
    atlasPurgeRequested = false
    interactionDepthSnapshot = nil
    frozenStrokeInteractionDepthSnapshot = nil
    interactionDepthTextures = Array(repeating: nil, count: interactionDepthTextures.count)
    nextInteractionDepthTextureIndex = 0
    timer.reset()
    clearPipelineStates()
  }

  private func loadDataset(for view: MTKView, requestID: UUID) async throws -> BORGVRMetaData {
    guard let device = view.device else {
      throw BORGVRError.other("Metal device unavailable while loading the dataset.")
    }
    let newDataset: BORGVRDatasetProtocol
    var datasetURL: URL?
    guard let activeDataset = appModel.activeDataset else {
      throw BORGVRError.other("No active dataset is available to load.")
    }
    releaseDatasetAccess()
    switch activeDataset.source {
      case .builtIn:
        newDataset = try BORGVRFileData(filename: activeDataset.identifier)
      case .local:
        newDataset = try loadLocalDataset(activeDataset.identifier)
        datasetURL = URL(fileURLWithPath: activeDataset.identifier)
      case let .remote(address, port, password):
        let primaryOrigin = DatasetOrigin(address: address, port: port, password: password)
        let datasetID = activeDataset.identifier
        let localFilename = remoteCacheFilename(activeDataset.identifier)
        datasetURL = localFilename.map { URL(fileURLWithPath: $0) }
        let cacheFilename = appSettings.makeLocalCopy ? localFilename : nil
        if let cacheFilename {
          appModel.logger.dev("Remote dataset will be cached at \(cacheFilename)")
        }
        appModel.setDatasetBufferingPhase(.connecting, requestID: requestID)
        let remoteDataset = try await InteractiveRemoteDatasetOpen(origin: primaryOrigin, datasetID: datasetID,
          timeout: appSettings.timeout, cacheFilename: cacheFilename, logger: appModel.logger,
          originProvider: {
            DatasetOriginCatalog.deduplicated([primaryOrigin] + DatasetOriginCatalog.shared.origins(for: datasetID))
          }).open { [appModel] in
            appModel.setDatasetBufferingPhase(.openingRemote, requestID: requestID)
          }
        guard isCurrentDatasetRequest(requestID) else {
          remoteDataset.stop()
          throw CancellationError()
        }
        newDataset = remoteDataset
    }

    try newDataset.getMetadata().requireUnsignedProcessing()
    appModel.trackDatasetStreaming(newDataset)
    let editableDataset = newDataset.getMetadata().channelInterpretation.colorInterpretation != .rgb
      ? appModel.volumeBrush.open(newDataset, datasetURL: datasetURL, logger: appModel.logger) : newDataset
    dataset = editableDataset
    timer.reset()
    let metadata = newDataset.getMetadata()
    session.initializeDatasetRendering(metadata)

    activeOversampling = Float(appSettings.oversampling)
    configurePerformanceTracking()
    let progress = VolumeLoadingProgress()
    appModel.setDatasetBufferingPhase(.volume(progress), requestID: requestID)
    let resources = try await ScreenDatasetPreparation(dataset: editableDataset, device: device,
      transferFunctions: renderingParameters.activeTransferFunctions.map { TransferFunction1D(copyFrom: $0) },
      isoValue: renderingParameters.isoValue, atlasSizeMB: appSettings.atlasSizeMB,
      astcBlockSize: appSettings.atlasCompression, initialBricks: appSettings.initialBricks,
      minimumHashTableSizeMB: appSettings.minHashTableSize, logger: appModel.logger).prepare(progress: progress)
    guard isCurrentDatasetRequest(requestID) else { throw CancellationError() }
    volumeAtlas = resources.atlas
    hashTable = resources.hashTable
    volumeScale = VolumeRenderResources.volumeScale(for: metadata)
    return metadata
  }

  private var pipelinesAreBuilt: Bool {
    pipelineStateTF != nil &&
      pipelineStateTFL != nil &&
      pipelineStateTF2D != nil &&
      pipelineStateTF2DLit != nil &&
      pipelineStateIso != nil &&
      pipelineStateBrickVis != nil &&
      pipelineStateMarker != nil &&
      pipelineStateMarkerComposite != nil
  }

  private func effectiveDrawableWidth(for view: MTKView) -> Float {
    let drawableWidth = Float(view.drawableSize.width)
    if drawableWidth >= minimumPipelineDrawableWidth {
      return drawableWidth
    }

    let scaledBoundsWidth = Float(view.bounds.width * fallbackDrawableScale(view))
    if scaledBoundsWidth >= minimumPipelineDrawableWidth {
      return scaledBoundsWidth
    }

    return 0
  }

  private func ensurePipelines(for view: MTKView) -> Bool {
    guard let dataset else { return false }
    let drawableWidth = effectiveDrawableWidth(for: view)
    guard drawableWidth >= minimumPipelineDrawableWidth else { return false }

    if pipelinesAreBuilt, pipelineStopsOnMiss == appSettings.stopOnMiss {
      return true
    }

    do {
      try buildPipelines(for: view, metadata: dataset.getMetadata())
      return true
    } catch {
      clearPipelineStates()
      appModel.logger.error("Pipeline setup failed: \(error.localizedDescription)")
      return false
    }
  }

  private func buildPipelines(for view: MTKView, metadata: BORGVRMetaData) throws {
    guard let device = view.device, let hashTable, let volumeAtlas else { return }
    let configuration = VolumeShaderConfiguration(
      screenSpaceError: Float(appSettings.screenSpaceError),
      maximumProbingAttempts: appSettings.maxProbingAttempts,
      requestsLowResolutionLOD: appSettings.requestLowResLOD,
      stopsOnMissingBrick: appSettings.stopOnMiss,
      fieldOfViewRadians: BorgVRScreenViewState.defaultVerticalFieldOfView,
      rayContinuation: true
    )
    let states = try VolumeRendererPipeline.buildRenderPipelines(
      device: device,
      colorFormat: view.colorPixelFormat,
      depthFormat: view.depthStencilPixelFormat,
      metadata: metadata,
      atlasTexture: volumeAtlas.atlasTexture,
      hashTable: hashTable,
      configuration: configuration,
      labelPrefix: pipelineLabelPrefix
    )
    rays.reset()
    lodSelection = configuration.lodSelection(for: metadata)
    pipelineStopsOnMiss = configuration.stopsOnMissingBrick
    pipelineStateTF = states.tf
    pipelineStateTFL = states.tfl
    pipelineStateTF2D = states.tf2D
    pipelineStateTF2DLit = states.tf2DLit
    pipelineStateIso = states.iso
    pipelineStateBrickVis = states.brick
    pipelineStateMarker = states.marker
    pipelineStateMarkerComposite = states.markerComposite
    opaqueGeometryRenderer.configure(
      device: device,
      markerPipeline: states.marker,
      measurementPointPipeline: states.measurementPoint,
      sceneMeshPipeline: states.sceneMesh,
      compositePipeline: states.markerComposite
    )
  }

  private func markerFrameMatrices(for view: MTKView) -> (
    projection: simd_float4x4,
    view: simd_float4x4,
    model: simd_float4x4
  ) {
    let aspect = Float(max(view.drawableSize.width, 1) / max(view.drawableSize.height, 1))
    let projection = screenProjection.matrix(aspect: aspect)
    let viewMatrix = matrixTranslation(SIMD3<Float>(0, 0, -cameraDistance))
    let modelMatrix =
      matrixTranslation(SIMD3<Float>(renderingParameters.pan.x, renderingParameters.pan.y, 0)) *
      simd_float4x4(renderingParameters.orientation) *
      matrixScale(SIMD3<Float>(repeating: renderingParameters.scale))
    return (projection, viewMatrix, modelMatrix)
  }

  private func markerRay(at normalizedScreenPosition: SIMD2<Float>) -> (
    origin: SIMD3<Float>,
    direction: SIMD3<Float>,
    model: simd_float4x4
  )? {
    guard let view else { return nil }
    let matrices = markerFrameMatrices(for: view)
    let inverseViewProjection = simd_inverse(matrices.projection * matrices.view)
    let clipX = normalizedScreenPosition.x * 2 - 1
    let clipY = normalizedScreenPosition.y * 2 - 1
    var near = inverseViewProjection * SIMD4<Float>(clipX, clipY, 1, 1)
    var far = inverseViewProjection * SIMD4<Float>(clipX, clipY, 0, 1)
    guard abs(near.w) > 0.000001, abs(far.w) > 0.000001 else { return nil }
    near /= near.w
    far /= far.w
    let origin = SIMD3<Float>(near.x, near.y, near.z)
    let direction = simd_normalize(SIMD3<Float>(far.x - near.x, far.y - near.y, far.z - near.z))
    return (origin, direction, matrices.model)
  }

  private func markerPosition(
    at normalizedScreenPosition: SIMD2<Float>,
    preservingDepthOf existingPosition: SIMD3<Float>?
  ) -> SIMD3<Float>? {
    guard let ray = markerRay(at: normalizedScreenPosition) else { return nil }
    let fullModel = ray.model * volumeScale
    let referencePosition = existingPosition ?? SIMD3<Float>(repeating: 0.5)
    let referenceWorld = simd_make_float3(
      fullModel * SIMD4<Float>(referencePosition - SIMD3<Float>(repeating: 0.5), 1)
    )
    let distance = simd_dot(referenceWorld - ray.origin, ray.direction)
    let worldPosition = ray.origin + ray.direction * distance
    let local = simd_make_float3(simd_inverse(fullModel) * SIMD4<Float>(worldPosition, 1))
    return local + SIMD3<Float>(repeating: 0.5)
  }

  private func markerDirectionOrigin(
    at normalizedScreenPosition: SIMD2<Float>
  ) -> SIMD3<Float>? {
    guard let view else { return nil }
    let matrices = markerFrameMatrices(for: view)
    var cameraPosition = simd_make_float3(
      simd_inverse(matrices.view) * SIMD4<Float>(0, 0, 0, 1)
    )
    if screenProjection.parallel, let ray = markerRay(at: normalizedScreenPosition) {
      cameraPosition = ray.origin
    }
    let fullModel = matrices.model * volumeScale
    let local = simd_make_float3(
      simd_inverse(fullModel) * SIMD4<Float>(cameraPosition, 1)
    )
    return local + SIMD3<Float>(repeating: 0.5)
  }

  private func markerHit(at normalizedScreenPosition: SIMD2<Float>) -> UUID? {
    guard let ray = markerRay(at: normalizedScreenPosition) else { return nil }
    var closestHit: (id: UUID, distance: Float)?
    let radiusScale = max(0.0001, renderingParameters.scale)
    for marker in appModel.volumeMarkers {
      for point in marker.points {
        let center = simd_make_float3(
          ray.model * volumeScale * SIMD4<Float>(point.position - SIMD3<Float>(repeating: 0.5), 1)
        )
        let toCenter = center - ray.origin
        let projectedDistance = simd_dot(toCenter, ray.direction)
        guard projectedDistance >= 0 else { continue }
        let closestPoint = ray.origin + ray.direction * projectedDistance
        guard simd_distance(closestPoint, center) <= point.radius * radiusScale else { continue }
        if closestHit == nil || projectedDistance < closestHit!.distance {
          closestHit = (marker.id, projectedDistance)
        }
      }
    }
    return closestHit?.id
  }

  private func sceneObjectHit(at normalizedScreenPosition: SIMD2<Float>) -> UUID? {
    guard let ray = markerRay(at: normalizedScreenPosition),
          let metadata = appModel.activeDatasetMetadata else { return nil }
    let extent = metadata.physicalExtentMeters
    let maximumExtent = max(extent.x, max(extent.y, extent.z))
    guard maximumExtent.isFinite, maximumExtent > 0 else { return nil }

    var nearest: (id: UUID, distance: Float)?
    for instance in appModel.sceneMeshInstances where instance.isVisible {
      let objectToWorld = ray.model *
        matrixScale(SIMD3<Float>(repeating: 1 / maximumExtent)) *
        instance.transformMeters
      let worldToObject = simd_inverse(objectToWorld)
      let localOrigin4 = worldToObject * SIMD4<Float>(ray.origin, 1)
      let localDirection4 = worldToObject * SIMD4<Float>(ray.direction, 0)
      let localOrigin = SIMD3<Float>(localOrigin4.x, localOrigin4.y, localOrigin4.z)
      let localDirection = SIMD3<Float>(localDirection4.x, localDirection4.y, localDirection4.z)
      guard let localDistance = rayBoxIntersection(
        origin: localOrigin,
        direction: localDirection,
        minimum: instance.asset.boundsMinimum,
        maximum: instance.asset.boundsMaximum
      ) else { continue }
      let localHit = localOrigin + localDirection * localDistance
      let worldHit4 = objectToWorld * SIMD4<Float>(localHit, 1)
      let worldHit = SIMD3<Float>(worldHit4.x, worldHit4.y, worldHit4.z)
      let distance = simd_dot(worldHit - ray.origin, ray.direction)
      guard distance >= 0, distance.isFinite else { continue }
      if nearest == nil || distance < nearest!.distance {
        nearest = (instance.id, distance)
      }
    }
    return nearest?.id
  }

  private func rayBoxIntersection(
    origin: SIMD3<Float>,
    direction: SIMD3<Float>,
    minimum: SIMD3<Float>,
    maximum: SIMD3<Float>
  ) -> Float? {
    var nearDistance: Float = -.greatestFiniteMagnitude
    var farDistance: Float = .greatestFiniteMagnitude
    for axis in 0..<3 {
      if abs(direction[axis]) < 0.000_001 {
        guard origin[axis] >= minimum[axis], origin[axis] <= maximum[axis] else { return nil }
        continue
      }
      let inverseDirection = 1 / direction[axis]
      let first = (minimum[axis] - origin[axis]) * inverseDirection
      let second = (maximum[axis] - origin[axis]) * inverseDirection
      nearDistance = max(nearDistance, min(first, second))
      farDistance = min(farDistance, max(first, second))
      guard nearDistance <= farDistance else { return nil }
    }
    guard farDistance >= 0 else { return nil }
    return max(0, nearDistance)
  }

  private func measurementHit(
    at normalizedScreenPosition: SIMD2<Float>
  ) -> AppModel.MeasurementPointHit? {
    guard let ray = markerRay(at: normalizedScreenPosition) else { return nil }
    var closestHit: (hit: AppModel.MeasurementPointHit, distance: Float)?
    let radius = max(0.012, 0.016 * renderingParameters.scale)
    for measurement in appModel.volumeMeasurements {
      for point in measurement.points {
        let center = simd_make_float3(
          ray.model * volumeScale * SIMD4<Float>(point.position - SIMD3<Float>(repeating: 0.5), 1)
        )
        let projectedDistance = simd_dot(center - ray.origin, ray.direction)
        guard projectedDistance >= 0 else { continue }
        let closestPoint = ray.origin + ray.direction * projectedDistance
        guard simd_distance(closestPoint, center) <= radius else { continue }
        if closestHit == nil || projectedDistance < closestHit!.distance {
          closestHit = (
            AppModel.MeasurementPointHit(
              measurementID: measurement.id,
              pointID: point.id
            ),
            projectedDistance
          )
        }
      }
    }
    return closestHit?.hit
  }

  @discardableResult
  func moveSelectedMeasurementPointInDepth(
    by panDelta: CGFloat,
    sensitivity: Float = 0.003
  ) -> Bool {
    guard panDelta != 0,
          let measurementID = appModel.selectedVolumeMeasurementID,
          let pointID = appModel.selectedVolumeMeasurementPointID,
          let measurementIndex = appModel.volumeMeasurements.firstIndex(where: {
            $0.id == measurementID
          }),
          let point = appModel.volumeMeasurements[measurementIndex].points.first(where: {
            $0.id == pointID
          }),
          let position = appModel.markerDepthAdjustmentHandler?(
            point.position,
            Float(panDelta) * sensitivity
          ),
          let extent = appModel.activeDatasetMetadata?.physicalExtentMeters else { return false }
    appModel.volumeMeasurements[measurementIndex].setPoint(
      id: pointID,
      position: position,
      physicalExtent: extent
    )
    return true
  }

  private func updateMeasurementScreenLabels(
    matrices: (projection: simd_float4x4, view: simd_float4x4, model: simd_float4x4),
    annotations: BorgVRRenderAnnotationsSnapshot,
    measurementsVisible: Bool
  ) {
    guard measurementsVisible, !annotations.measurements.isEmpty else {
      appModel.updateMeasurementScreenLabels([])
      return
    }
    let transform = matrices.projection * matrices.view * matrices.model * volumeScale
    let labels = annotations.measurements.compactMap {
      measurement -> AppModel.MeasurementScreenLabel? in
      guard let point = measurement.points.first,
            let text = measurement.formattedValue() else { return nil }
      let clip = transform * SIMD4<Float>(point.position - SIMD3<Float>(repeating: 0.5), 1)
      guard clip.w > 0.000_001 else { return nil }
      let ndc = SIMD2<Float>(clip.x / clip.w, clip.y / clip.w)
      guard ndc.x.isFinite, ndc.y.isFinite else { return nil }
      return AppModel.MeasurementScreenLabel(
        id: measurement.id,
        text: text,
        position: SIMD2<Float>((ndc.x + 1) * 0.5, (1 - ndc.y) * 0.5),
        color: VolumeMeasurementPresentation.color(
          for: measurement.kind,
          selected: annotations.selectedMeasurementID == measurement.id
        )
      )
    }
    appModel.updateMeasurementScreenLabels(labels)
  }

  @discardableResult
  func moveSelectedMarkerInDepth(
    by panDelta: CGFloat,
    sensitivity: Float = 0.003
  ) -> Bool {
    guard panDelta != 0,
          let markerID = appModel.selectedVolumeMarkerID,
          let index = appModel.volumeMarkers.firstIndex(where: { $0.id == markerID }),
          let position = appModel.markerDepthAdjustmentHandler?(
            appModel.volumeMarkers[index].position,
            Float(panDelta) * sensitivity
          ) else { return false }
    let offset = position - appModel.volumeMarkers[index].position
    for selectedIndex in appModel.volumeMarkers.indices
      where appModel.selectedVolumeMarkerIDs.contains(appModel.volumeMarkers[selectedIndex].id) {
      appModel.volumeMarkers[selectedIndex].translate(by: offset)
    }
    return true
  }

  func panModel(by delta: CGPoint, in view: MTKView) {
    let viewWidth = max(1, Float(view.bounds.width))
    let viewHeight = max(1, Float(view.bounds.height))
    let visibleHeight = screenProjection.visibleHeight
    let visibleWidth = visibleHeight * viewWidth / viewHeight

    renderingParameters.pan.x += Float(delta.x) * visibleWidth / viewWidth
    renderingParameters.pan.y -= Float(delta.y) * visibleHeight / viewHeight
  }

  private func markerPosition(
    _ position: SIMD3<Float>,
    offsetAlongViewRayBy worldDistance: Float
  ) -> SIMD3<Float>? {
    guard let view else { return nil }
    let matrices = markerFrameMatrices(for: view)
    let fullModel = matrices.model * volumeScale
    let worldPosition = simd_make_float3(
      fullModel * SIMD4<Float>(position - SIMD3<Float>(repeating: 0.5), 1)
    )
    if screenProjection.parallel {
      let newDepth = min(99, max(0.06, cameraDistance - worldPosition.z + worldDistance))
      let newWorldPosition = SIMD3<Float>(worldPosition.x, worldPosition.y, cameraDistance - newDepth)
      return simd_make_float3(simd_inverse(fullModel) * SIMD4<Float>(newWorldPosition, 1)) + 0.5
    }
    let cameraPosition = simd_make_float3(
      simd_inverse(matrices.view) * SIMD4<Float>(0, 0, 0, 1)
    )
    let cameraToMarker = worldPosition - cameraPosition
    let currentDistance = simd_length(cameraToMarker)
    guard currentDistance > 0.0001 else { return position }

    let newDistance = min(99, max(0.06, currentDistance + worldDistance))
    let newWorldPosition = cameraPosition + cameraToMarker / currentDistance * newDistance
    let localPosition = simd_make_float3(
      simd_inverse(fullModel) * SIMD4<Float>(newWorldPosition, 1)
    )
    return localPosition + SIMD3<Float>(repeating: 0.5)
  }

  private func updateUniforms(
    for view: MTKView,
    state: BorgVRVisualizationSnapshot,
    settings: BorgVRRenderSettingsSnapshot
  ) {
    guard let dataset,
          let uniformBufferVertex,
          let uniformBufferFragment else { return }
    updateActiveOversamplingForCurrentMode()
    updatePerformanceTrackingSettings()
    uniformBufferVertex.advance()
    uniformBufferFragment.advance()

    let metadata = dataset.getMetadata()
    let aspect = Float(max(view.drawableSize.width, 1) / max(view.drawableSize.height, 1))
    let projectionConfiguration = ScreenProjection(
      fieldOfView: settings.screenFieldOfView, parallel: settings.parallelProjection)
    let projection = projectionConfiguration.matrix(aspect: aspect)
    let viewMatrix = matrixTranslation(SIMD3<Float>(0, 0, -cameraDistance))
    let transform = state.transform
    let unscaledModelMatrix =
      matrixTranslation(transform.translation) *
      simd_float4x4(simd_quatf(vector: transform.rotation)) *
      matrixScale(transform.scale)
    let modelMatrix = unscaledModelMatrix * volumeScale

    let textureOffset = matrixTranslation(SIMD3<Float>(0.5, 0.5, 0.5))
    let viewToTexture = textureOffset * simd_inverse(viewMatrix * modelMatrix)
    let viewToNormalizedVolume = textureOffset * simd_inverse(viewMatrix * unscaledModelMatrix)
    let borderSize = VolumeRenderResources.renderingBorder(for: metadata)
    let clipMin = state.clipMinimum + borderSize
    let clipMax = state.clipMaximum - borderSize
    let clipScale = clipMax - clipMin
    let clipMatrix = matrixTranslation(0.5 * (clipMax + clipMin - SIMD3<Float>(repeating: 1))) *
      matrixScale(clipScale)

    var vertexUniforms = VertexUniformsArray()
    vertexUniforms.uniforms.0 = VertexUniforms(
      modelViewProjectionMatrix: projection * viewMatrix * modelMatrix * clipMatrix,
      clipMatrix: clipMatrix
    )
    vertexUniforms.uniforms.1 = vertexUniforms.uniforms.0

    var fragmentUniforms = FragmentUniformsArray()
    fragmentUniforms.uniforms.0 = FragmentUniforms(
      isoValue: state.isoValue,
      oversampling: activeOversampling,
      sampleJitter: settings.jitterPhaseMode,
      opacityAdaptiveSampling: settings.opacityAdaptiveSampling ? 1 : 0,
      transferBias: state.transferBiases,
      transferMinimum: renderTransferFunctions?.lookupMinimum ?? .zero,
      transferMaximum: renderTransferFunctions?.lookupMaximum ?? .init(repeating: .greatestFiniteMagnitude),
      cameraPosInTextureSpace: simd_make_float3(viewToTexture * SIMD4<Float>(0, 0, 0, 1)),
      cameraPosInTextureSpaceVoxelScaled: simd_make_float3(
        viewToNormalizedVolume * SIMD4<Float>(0, 0, 0, 1)
      ),
      cubeBounds: (clipMin, clipMax),
      lightDirection: SIMD4<Float>(state.lighting.direction, 0),
      ambientLightColor: SIMD4<Float>(state.lighting.ambient, 0),
      diffuseLightColor: SIMD4<Float>(state.lighting.diffuse, 0),
      specularLightColor: SIMD4<Float>(state.lighting.specular, 0),
      modelView: viewMatrix * modelMatrix,
      modelViewIT: simd_transpose(simd_inverse(viewMatrix * modelMatrix)),
      textureToClip: projection * viewMatrix * modelMatrix * matrixTranslation(SIMD3<Float>(repeating: -0.5)),
      brickVisualizationMask: state.brickVisualizationMask,
      parallelRayDirection: projectionConfiguration.parallel
        ? SIMD4<Float>(simd_make_float3(viewToTexture * SIMD4<Float>(0, 0, -1, 0)),
          cameraDistance / max(transform.scale.x, 0.0001))
        : .zero,
      projectionLODScale: tan(projectionConfiguration.radians * 0.5) /
        tan(BorgVRScreenViewState.defaultVerticalFieldOfView * 0.5) * aspect / max(effectiveDrawableWidth(for: view), 1),
      foveationSamplingStrength: 0,
      projectedVoxelPixels: 0,
      lodBlendWidth: 0
    )
    let width = lodSelection?.width(enabled: settings.lodBlending, views: fragmentUniforms, stereo: false) ?? 0
    fragmentUniforms.uniforms.0.lodBlendWidth = width
    fragmentUniforms.uniforms.1 = fragmentUniforms.uniforms.0
    currentTextureToClip = fragmentUniforms.uniforms.0.textureToClip

    uniformBufferVertex.current = vertexUniforms
    uniformBufferFragment.current = fragmentUniforms
  }

  private func interactionDepthTexture(
    device: MTLDevice,
    drawableSize: CGSize
  ) -> MTLTexture? {
    let width = max(1, Int(drawableSize.width))
    let height = max(1, Int(drawableSize.height))
    let index = nextInteractionDepthTextureIndex
    nextInteractionDepthTextureIndex = (index + 1) % interactionDepthTextures.count

    if let texture = interactionDepthTextures[index],
       texture.width == width,
       texture.height == height {
      return texture
    }

    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .r32Float,
      width: width,
      height: height,
      mipmapped: false
    )
    descriptor.storageMode = .shared
    descriptor.usage = .renderTarget
    let texture = device.makeTexture(descriptor: descriptor)
    texture?.label = "\(pipelineLabelPrefix) Volume Interaction Depth \(index)"
    interactionDepthTextures[index] = texture
    return texture
  }

  private func updateActiveOversamplingForCurrentMode() {
    let baseOversampling = Float(appSettings.oversampling)
    if appSettings.oversamplingMode == OversamplingMode.dynamicMode.rawValue {
      activeOversampling = min(activeOversampling, baseOversampling)
    } else {
      activeOversampling = baseOversampling
    }
  }

  private func updatePerformanceTrackingSettings() {
    timer.dropThreshold = Double(appSettings.dropFPS)
    timer.recoveryThreshold = Double(appSettings.recoveryFPS)
    timer.minimumDropDuration = 0.5
    if configuredOversamplingMode != appSettings.oversamplingMode {
      configurePerformanceTracking()
    }
  }

  private func configurePerformanceTracking() {
    configuredOversamplingMode = appSettings.oversamplingMode
    timer.dropThreshold = Double(appSettings.dropFPS)
    timer.recoveryThreshold = Double(appSettings.recoveryFPS)
    timer.minimumDropDuration = 0.5

    guard appSettings.oversamplingMode == OversamplingMode.dynamicMode.rawValue else {
      timer.onPerformanceTooSlow = nil
      timer.onPerformanceRecovered = nil
      return
    }

    timer.onPerformanceTooSlow = { [weak self] _, _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        if self.activeOversampling < 0.5 {
          return
        }
        self.activeOversampling -= 0.1
      }
    }

    timer.onPerformanceRecovered = { [weak self] _, _ in
      MainActor.assumeIsolated {
        guard let self else { return false }
        let baseOversampling = Float(self.appSettings.oversampling)
        if self.activeOversampling >= baseOversampling {
          self.activeOversampling = baseOversampling
          return false
        }
        self.activeOversampling += 0.1
        return true
      }
    }
  }

  private func updateEmptiness(state: BorgVRVisualizationSnapshot, alphaEpsilon: Float) {
    guard let volumeAtlas, let renderTransferFunctions else { return }
    if dataset?.getMetadata().channelInterpretation != .independentChannels {
      volumeAtlas.updateEmptiness(alphaEpsilon: alphaEpsilon)
      return
    }
    switch state.renderMode {
      case .transferFunction1D, .transferFunction1DLighting, .transferFunction2D, .transferFunction2DLighting:
        volumeAtlas.updateEmptiness(
          transferFunctions: renderTransferFunctions.activeTransferFunctions
        )
      case .isoValue:
        volumeAtlas.updateEmptiness(isoValue: state.isoValue)
    }
  }

  private func readBackHashTable(commandBuffer: MTLCommandBuffer) -> Int {
    guard let hashTable, let volumeAtlas else { return 0 }
    let missingBricks = hashTable.getValues(from: commandBuffer)
    // Modify atlas residency only after the frame using its page table has completed.
    if atlasPurgeRequested {
      atlasPurgeRequested = false
      volumeAtlas.purge()
      return 0
    }
    guard !missingBricks.isEmpty else { return 0 }
    try? volumeAtlas.pageIn(IDs: missingBricks.map(Int.init).sorted(by: >))
    return missingBricks.count
  }
}

#endif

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
