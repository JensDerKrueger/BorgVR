import CompositorServices
import Foundation
import Metal
import MetalKit
import Observation
import RealityKit
import simd
import Spatial

// MARK: Custom Error

/**
 An error type representing failures in the renderer.
 */
enum VisionVolumeRendererError: Error {
  /// Indicates that the provided vertex descriptor is invalid.
  case badVertexDescriptor

  /// A localized description of the error.
  var errorDescription: String? {
    switch self {
      case .badVertexDescriptor:
        return "Vertex Descriptor is invalid"
    }
  }
}

private final class VisionRendererPerformanceMailbox: @unchecked Sendable {
  struct Pending {
    let slowdownSteps: Int
    let recoverySteps: Int
  }

  private let lock = NSLock()
  private var slowdownSteps = 0
  private var recoverySteps = 0
  private var recoveryFinished = false

  func requestSlowdown() {
    lock.lock()
    slowdownSteps += 1
    recoverySteps = 0
    recoveryFinished = false
    lock.unlock()
  }

  func requestRecovery() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if recoveryFinished {
      recoveryFinished = false
      return false
    }
    recoverySteps += 1
    return true
  }

  func takePending() -> Pending {
    lock.lock()
    let pending = Pending(
      slowdownSteps: slowdownSteps,
      recoverySteps: recoverySteps
    )
    slowdownSteps = 0
    recoverySteps = 0
    lock.unlock()
    return pending
  }

  func markRecoveryFinished() {
    lock.lock()
    recoverySteps = 0
    recoveryFinished = true
    lock.unlock()
  }
}


/**
 An actor responsible for rendering volume data with Metal.

 The VisionVolumeRenderer actor creates and manages Metal objects such as buffers,
 pipeline states, and command queues. It also manages volume data and
 transfers data between CPU and GPU for rendering. The renderer uses an
 ARKit session for spatial tracking and integrates with a volume atlas.
 */
final actor VisionVolumeRenderer {

  // MARK: Variables

  /// The Metal device used for rendering.
  let device: MTLDevice
  /// The command queue for issuing rendering commands.
  let commandQueue: MTLCommandQueue
  /// A dynamic buffer for vertex uniforms.
  var uniformBufferVertex: AlignedBuffer<VertexUniformsArray>
  /// A dynamic buffer for fragment uniforms.
  var uniformBufferFragment: AlignedBuffer<FragmentUniformsArray>
  private struct FramePipeline {
    let state: VolumeSamplingPipeline
    var volumeOnly: VolumeSamplingPipeline? = nil
  }
  private let pipelineStateTF: FramePipeline
  private let pipelineStateTFL: FramePipeline
  var pipelineStateTF2D: VolumeSamplingPipeline
  var pipelineStateTF2DLit: VolumeSamplingPipeline
  private let renderTF2D = RenderTransferFunction2DSet()
  /// Render pipeline state for isosurface rendering.
  var pipelineStateIso: VolumeSamplingPipeline
  /// Render pipeline state for visualizing bricks.
  var pipelineStateBrickVis: VolumeSamplingPipeline
  private let pipelineStateBoundingBoxDepth: MTLRenderPipelineState
  private let pipelinePeripheralFilter: VisionPeripheralFilter?
  private let opaqueGeometryRenderer: VisionOpaqueGeometryRenderer
  /// Depth stencil state for volume rendering.
  var depthState: MTLDepthStencilState

  // Updated each frame in updateRenderState
  var lastOriginFromDevice: simd_float4x4 = matrix_identity_float4x4
  var lastModelMatrix: simd_float4x4 = matrix_identity_float4x4
  var lastUnscaledModelMatrix: simd_float4x4 = matrix_identity_float4x4
  var lastClipMatrix: simd_float4x4 = matrix_identity_float4x4
  var lastHeadPosition: SIMD3<Float> = .zero
  var lastSpatialAnchorID: UUID?

  /// The BorgVR dataset.
  var borgData: BORGVRDatasetProtocol
  private let datasetID: String
  private let datasetRequestID: UUID
  private var reportedFirstVolumeFrame = false
  private var screenshotPagingComplete = false
  /// The volume atlas used for managing brick data.
  var volumeAtlas: VolumeAtlas
  /// A matrix representing the scale applied to the volume.
  var volumeScale: float4x4
  /// A GPU hashtable for indexing volume bricks.
  var hashTable: GPUHashtable
  /// The number of samples per pixel used during rasterization.
  let rasterSampleCount: Int
  private let frameResources: VisionFrameResources
  /// Matrices matching the interaction texture currently being rendered.
  var currentTextureToClipMatrices: [simd_float4x4] = []
  var currentWorldToClipMatrices: [simd_float4x4] = []

  /// An ARKit session for augmented reality tracking.
  let borgARProvider : BorgARProvider
  private var speechGesture = VisionSpeechGesture()
  private var speechHandler: VisionSpeechGesture.Handler?

  /// Current rotation value for the scene.
  var rotation: Float = 0

  /// A buffer containing vertex data for a cube.
  let cubeBuffer: MTLBuffer
  /// The number of vertices in the cube buffer.
  let vertexCount: Int
  /// Stroke currently created by a connected spatial stylus.
  var activeSpatialStylusStrokeID: UUID?
  /// Smoothed surface-writing input from the pressure-sensitive stylus tip.
  var spatialStylusTipFilterState: (
    position: SIMD3<Float>,
    pressure: Float
  )?
  /// Local-only preview sphere shown at the tracked stylus tip.
  var spatialStylusPreviewPoint: VolumeMarkerPoint?
  /// Local-only tool glyph shown at the stylus tip while measuring.
  var spatialStylusMeasurementPreviewMarkers: [VolumeMarker] = []
  /// Controller poses sampled for the current frame and rendered as local-only pointers.
  var spatialControllerSamples: [BorgSpatialInputSample] = []
  /// Local-only spheres at the tracked controller tips.
  var spatialControllerPreviewPoints: [VolumeMarkerPoint] = []
  /// Local-only previews of the selected imported object at controller or stylus tips.
  var spatialSceneObjectPreviewInstances: [SceneMeshInstance] = []
  /// Local-only glyphs that show each controller's independently selected tool.
  var spatialControllerModePreviewMarkers: [VolumeMarker] = []
  private var spatialPreviewThrottle = SpatialPreviewThrottle()
  /// Initial state while the primary stylus button adjusts stroke radius.
  var spatialStylusRadiusAdjustmentStart: (
    position: SIMD3<Float>,
    radius: Float,
    hue: Float
  )?

  /// The layer renderer used for rendering.
  let layerRenderer: LayerRenderer
  /// The application model containing global settings.
  let session: VisionBorgVRSession
  /// Immutable state used by every rendering decision in the current frame.
  var frameSnapshot: BorgVRFrameSnapshot
  private var waitingForDevicePose = true
  var frameState: BorgVRVisualizationSnapshot
  /// VisionVolumeRenderer-owned TF objects; synchronized only when a snapshot revision changes.
  let renderTransferFunctions: RenderTransferFunctionSet
  var atlasPurgeHandled = false
  /// Temporary runtime state for the active app process.
  let runtimeAppModel: RuntimeAppModel
  /// Application settings.
  let storedAppModel: StoredAppModel
  /// Rendering parameters such as transfer functions and isosurface values.
  let sharedAppModel: SharedAppModel
  /// Shared semantic interaction layer for hands, styli, and spatial controllers.
  let immersiveInteraction: ImmersiveInteraction
  /// Thread-safe snapshot of UI-owned interaction state.
  let spatialInputContext: SpatialInputRuntimeContext
  /// A GPU frame timer with a completion-time fallback.
  let timer: GPUFrameTimer
  /// The initial oversampling factor.
  let initialOversampling: Float
  /// The drop FPS threshold.
  let dropFPS: Int
  /// The recovery FPS threshold.
  let recoveryFPS: Int
  /// A flag indicating whether dynamic oversampling is enabled.
  let dynamicOverSampling: Bool
  /// An optional logger for debug and error messages.
  let logger: LoggerBase?

  var autoRotationAngle: Float
  var autoRotationStartTime: CFTimeInterval
  var lastRotationCaptureRequestID: UInt64

  /// Performance callbacks enqueue requests here; only the renderer actor changes the factor.
  private let performanceAdjustmentMailbox: VisionRendererPerformanceMailbox
  private let lodSelection: VolumeLODSelection
  var activeOversampling: Float
  private var sessionQuality: LayerRenderer.RenderQuality?
  private var requestedQuality: Float?
  private var volumeSampleCounter: MTLBuffer?
  private var qualitySettings = ""

  // MARK: Init

  /**
   Initializes a new VisionVolumeRenderer with the given parameters.

   This initializer creates all necessary Metal objects, pages in initial volume bricks,
   configures uniform buffers, builds render pipelines, and sets up AR and spatial
   tracking using ARKit.

   - Parameters:
   - layerRenderer: The layer renderer to be used.
   - runtimeAppModel: The global application model.
   - storedAppModel: Application settings.
   - sharedAppModel: Rendering parameters including transfer function and
   isosurface value.
   - timer: A GPU frame timer with a completion-time fallback.
   - dataset: The BorgVR dataset.
   - logger: An optional logger.
   */
  init(_ layerRenderer: LayerRenderer,
       session: VisionBorgVRSession,
       timer: GPUFrameTimer,
       dataset: BORGVRDatasetProtocol,
       datasetID: String,
       requestID: UUID,
       progress: VolumeLoadingProgress,
       initialFrameSnapshot: BorgVRFrameSnapshot,
       mixedImmersion: Bool,
       immersiveInteraction: ImmersiveInteraction,
       logger: LoggerBase? = nil) throws {

    let runtimeAppModel = session.runtimeState
    let storedAppModel = session.settingsState
    let sharedAppModel = session.visualizationState

    logger?.info("Loading dataset \(dataset.getMetadata().datasetDescription)")
    logger?
      .info(
        "  dimensions: \(dataset.getMetadata().width) x \(dataset.getMetadata().height) x \(dataset.getMetadata().depth)"
      )
    logger?.info("  voxel spacing: \(dataset.getMetadata().voxelSpacingX) x \(dataset.getMetadata().voxelSpacingY) x \(dataset.getMetadata().voxelSpacingZ)")
    logger?.info("  brickSize: \(dataset.getMetadata().brickSize)")


    self.timer = timer
    self.initialOversampling = Float(storedAppModel.oversampling)
    self.activeOversampling = self.initialOversampling
    self.dropFPS = storedAppModel.dropFPS
    self.recoveryFPS = storedAppModel.recoveryFPS
    self.dynamicOverSampling = storedAppModel.oversamplingMode ==
    OversamplingMode.dynamicMode.rawValue
    self.logger = logger

    let renderTransferFunctions = RenderTransferFunctionSet(device: layerRenderer.device)
    let metadata = dataset.getMetadata()
    let shaderConfiguration = VolumeShaderConfiguration(
      screenSpaceError: StoredAppModel.float("screenSpaceError"),
      maximumProbingAttempts: StoredAppModel.int("maxProbingAttempts"),
      requestsLowResolutionLOD: StoredAppModel.bool("requestLowResLOD"),
      stopsOnMissingBrick: StoredAppModel.bool("stopOnMiss"),
      fieldOfViewRadians: 1.663,
      drawableWidth: 1888
    )
    self.lodSelection = shaderConfiguration.lodSelection(for: metadata)
    if metadata.channelInterpretation == .independentChannels {
      try renderTransferFunctions.synchronize(
        with: initialFrameSnapshot.visibilityFunctions,
        visibility2D: initialFrameSnapshot.visibilityPixels2D(overlap: metadata.overlap),
        componentRanges: metadata.componentRanges,
        rangeMax: metadata.rangeMax,
        alphaEpsilon: initialFrameSnapshot.settings.alphaEpsilon
      )
    }

    self.layerRenderer = layerRenderer
    self.session = session
    self.frameSnapshot = initialFrameSnapshot
    self.frameState = initialFrameSnapshot.visualization
    self.renderTransferFunctions = renderTransferFunctions
    self.device = layerRenderer.device
    self.commandQueue = self.device.makeCommandQueue()!
    self.runtimeAppModel = runtimeAppModel
    self.sharedAppModel = sharedAppModel
    self.immersiveInteraction = immersiveInteraction
    self.spatialInputContext = runtimeAppModel.spatialInputContext

    self.autoRotationAngle = 0
    self.autoRotationStartTime = 0
    self.lastRotationCaptureRequestID = initialFrameSnapshot.settings.rotationCaptureRequestID
    self.performanceAdjustmentMailbox = VisionRendererPerformanceMailbox()
    self.activeSpatialStylusStrokeID = nil
    self.spatialStylusTipFilterState = nil
    self.spatialStylusPreviewPoint = nil
    self.spatialStylusMeasurementPreviewMarkers = []
    self.spatialSceneObjectPreviewInstances = []
    self.spatialControllerModePreviewMarkers = []
    self.spatialStylusRadiusAdjustmentStart = nil
    self.sharedAppModel.defaultVolumeStrokeColor = SharedAppModel.saturatedStrokeColor(
      preservingHueOf: storedAppModel.markerDefaultColorSIMD
    )

    self.borgData = dataset
    self.datasetID = datasetID
    self.datasetRequestID = requestID

    let atlasSizeMB = StoredAppModel.int("atlasSizeMB")

    do {
      volumeAtlas = try VolumeAtlas(
        device: device,
        maxMemory: atlasSizeMB * 1024 * 1024,
        borgData: borgData,
        transferFunctions: renderTransferFunctions.activeTransferFunctions,
        isoValue: initialFrameSnapshot.visualization.isoValue,
        astcBlockSize: StoredAppModel.int("atlasCompression"),
        startup: progress,
        logger: logger
      )
      logger?.dev("VolumeAtlas created successfully.")
    } catch {
      logger?.error("Failed to create volume atlas: \(error)")
      throw error
    }

    let maxInitialBricks = StoredAppModel.int("initialBricks")
    do {
      try VolumeRenderResources.pageInInitialBricks(
        atlas: volumeAtlas,
        dataset: borgData,
        maximumCount: maxInitialBricks,
        progress: progress
      )
      logger?.dev("Initial bricks paged in successfully.")
    } catch {
      logger?.warning("Failed to page in all of the initial bricks: \(error)")
    }

    let minHashTableSize = StoredAppModel.int("minHashTableSize")
    let minTableElementCount = VolumeRenderResources.minimumHashTableElementCount(
      metadata: metadata,
      representedMemoryMB: minHashTableSize
    )

    logger?.dev("Size of Bricks represented by the Hash Table is \(minHashTableSize) MB. That means a minimum of \(minTableElementCount) table elements.")

    self.hashTable = GPUHashtable(minTableElementCount: minTableElementCount, device: device, logger: logger)

    self.volumeScale = VolumeRenderResources.volumeScale(for: metadata)


    let device = self.device
    if runtimeAppModel.useMultisamplingIfAvailable && device.supports32BitMSAA &&
        device.supportsTextureSampleCount(4) {
      self.rasterSampleCount = 4
    } else {
      self.rasterSampleCount = 1
    }

    self.frameResources = VisionFrameResources(device: device, rasterSampleCount: rasterSampleCount,
      bufferCount: runtimeAppModel.maxBuffersInFlight)

    self.uniformBufferVertex = try AlignedBuffer<VertexUniformsArray>(
      device: device,
      capacity: runtimeAppModel.maxBuffersInFlight
    )

    self.uniformBufferFragment = try AlignedBuffer<FragmentUniformsArray>(
      device: device,
      capacity: runtimeAppModel.maxBuffersInFlight
    )

    let pipelineStateVolumeMarker: MTLRenderPipelineState
    let pipelineStateSceneMesh: MTLRenderPipelineState
    let pipelineStateMeasurementLine: MTLRenderPipelineState
    let pipelineStateMeasurementPoint: MTLRenderPipelineState
    let pipelineStateScreenViewLabel: MTLRenderPipelineState
    let pipelineStateScreenViewOverlayLabel: MTLRenderPipelineState
    let pipelineStateMarkerComposite: MTLRenderPipelineState
    let pipelineStateMarkerCompositeDepth: MTLRenderPipelineState
    do {
      (pipelineStateTF,
       pipelineStateTFL,
       pipelineStateTF2D,
       pipelineStateTF2DLit,
       pipelineStateIso,
       pipelineStateBrickVis,
       pipelineStateVolumeMarker,
       pipelineStateSceneMesh,
       pipelineStateMeasurementLine,
       pipelineStateMeasurementPoint,
       pipelineStateScreenViewLabel,
       pipelineStateScreenViewOverlayLabel,
       pipelineStateMarkerComposite,
       pipelineStateMarkerCompositeDepth,
       pipelineStateBoundingBoxDepth,
       pipelinePeripheralFilter) =
      try VisionVolumeRenderer.buildRenderPipelinesWithDevice(
        device: device,
        layerRenderer: layerRenderer,
        rasterSampleCount: rasterSampleCount,
        borgVRMetaData: metadata,
        configuration: shaderConfiguration,
        atlasTexture: volumeAtlas.atlasTexture,
        hasTable: hashTable
      )
    } catch {
      fatalError("Unable to compile render pipeline state. Error info: \(error)")
    }

    let depthStateDescriptor = MTLDepthStencilDescriptor()
    // Transparent rays still write interaction depth, with zero compositor depth.
    depthStateDescriptor.depthCompareFunction = .always
    depthStateDescriptor.isDepthWriteEnabled = true
    self.depthState = device.makeDepthStencilState(descriptor: depthStateDescriptor)!

    let cube = Tesselation.genBrick(
      center: SIMD3<Float>(x: 0, y: 0, z: 0),
      size: SIMD3<Float>(x: 1, y: 1, z: 1),
      texScale: SIMD3<Float>(x: 1, y: 1, z: 1)
    ).unpack()

    let alignedVertexDataCount = (cube.vertices.count + 15) & -16
    let vertexDataSize = MemoryLayout<SIMD3<Float>>.stride *
    alignedVertexDataCount

    var alignedVertices = cube.vertices
    let paddingCount = alignedVertexDataCount - cube.vertices.count
    let paddingElement = SIMD3<Float>(0, 0, 0)
    alignedVertices.append(contentsOf: Array(
      repeating: paddingElement, count: paddingCount))
    cubeBuffer = self.device.makeBuffer(
      length: vertexDataSize,
      options: [MTLResourceOptions.storageModeShared]
    )!
    cubeBuffer.contents().copyMemory(from: alignedVertices, byteCount: vertexDataSize)

    vertexCount = cube.vertices.count

    self.opaqueGeometryRenderer = VisionOpaqueGeometryRenderer(
      device: device, layerRenderer: layerRenderer,
      mixedImmersion: mixedImmersion,
      pipelineStateVolumeMarker: pipelineStateVolumeMarker,
      pipelineStateSceneMesh: pipelineStateSceneMesh,
      pipelineStateMeasurementLine: pipelineStateMeasurementLine,
      pipelineStateMeasurementPoint: pipelineStateMeasurementPoint,
      pipelineStateScreenViewLabel: pipelineStateScreenViewLabel,
      pipelineStateScreenViewOverlayLabel: pipelineStateScreenViewOverlayLabel,
      pipelineStateMarkerComposite: pipelineStateMarkerComposite,
      pipelineStateMarkerCompositeDepth: pipelineStateMarkerCompositeDepth
    )

    self.borgARProvider = BorgARProvider(
      logger: logger,
      spatialAnchorSessionState: runtimeAppModel.spatialAnchorSessionState
    )
    self.storedAppModel = storedAppModel

    sharedAppModel.initTransferFunctionMetal(device: device)

    logger?.dev("VisionVolumeRenderer initialized")
  }

  deinit {
    logger?.dev("VisionVolumeRenderer deinitialized")
    borgARProvider.stopARSession()
    let model = runtimeAppModel
    Task { @MainActor in
      // The system can destroy the renderer directly when the user presses Home.
      // Route that through the dataset state machine so SharePlay participants are
      // notified before the dataset selection is shown.
      model.immersiveSpaceWasClosedBySystem(reason: "renderer released")
    }
  }

}



// MARK: - Resource setup

extension VisionVolumeRenderer {

  // MARK: Pipeline Setup

  /**
   Builds and returns three render pipeline states used for rendering volume data.

   This function compiles shader code from the "Shaders.metal" file with custom preprocessor
   macros calculated from the BorgVR metadata and application settings. It returns render
   pipeline states for the transfer function, isosurface, and brick visualization passes.

   - Parameters:
   - device: The Metal device used for creating the pipeline states.
   - layerRenderer: The layer renderer providing configuration information.
   - rasterSampleCount: The raster sample count to be used.
   - borgVRMetaData: The metadata of the BorgVR dataset.
   - hasTable: A GPU hashtable used for indexing volume data.
   - Returns: A tuple containing three render pipeline states:
   - The pipeline state for transfer function (TF) rendering.
   - The pipeline state for isosurface (Iso) rendering.
   - The pipeline state for brick visualization.
   - Throws: An error if the render pipeline state creation fails.
   */
  private static func buildRenderPipelinesWithDevice(device: MTLDevice,
                                             layerRenderer: LayerRenderer,
                                             rasterSampleCount: Int,
                                             borgVRMetaData: BORGVRMetaData,
                                             configuration: VolumeShaderConfiguration,
                                             atlasTexture: MTLTexture,
                                             hasTable: GPUHashtable) throws ->
  (FramePipeline, FramePipeline,
   VolumeSamplingPipeline, VolumeSamplingPipeline, VolumeSamplingPipeline,
   VolumeSamplingPipeline, MTLRenderPipelineState, MTLRenderPipelineState,
   MTLRenderPipelineState, MTLRenderPipelineState, MTLRenderPipelineState,
   MTLRenderPipelineState,
   MTLRenderPipelineState, MTLRenderPipelineState, MTLRenderPipelineState,
   VisionPeripheralFilter?) {
    // Build a render state pipeline object.
    let shaderSource = try RuntimeMetalShaderLoader.loadSource(named: "Shaders")

    let compileOptions = VolumeShaderCompiler.compileOptions(
      metadata: borgVRMetaData,
      atlasTexture: atlasTexture,
      hashTableSize: hasTable.size,
      configuration: configuration
    )
    var preprocessorMacros = compileOptions.preprocessorMacros ?? [:]
    preprocessorMacros["VOLUME_SHADER_USES_RATE_MAP"] = NSNumber(
      value: layerRenderer.configuration.isFoveationEnabled ? 1 : 0
    )
    compileOptions.preprocessorMacros = preprocessorMacros

    let library = try device.makeLibrary(source: shaderSource, options: compileOptions)
    let vertexFunction = library.makeFunction(name: "vertexShader")

    let pipelineDescriptorTF = MTLRenderPipelineDescriptor()
    pipelineDescriptorTF.label = "Render Pipeline for 1D TF"
    pipelineDescriptorTF.vertexFunction = vertexFunction
    let tfName = borgVRMetaData.channelInterpretation == .independentChannels ? "fragmentShaderTF" : "fragmentShaderColor"
    pipelineDescriptorTF.rasterSampleCount = rasterSampleCount
    pipelineDescriptorTF.colorAttachments[0].pixelFormat = layerRenderer.configuration.colorFormat
    pipelineDescriptorTF.colorAttachments[1].pixelFormat = .r32Float
    pipelineDescriptorTF.depthAttachmentPixelFormat = layerRenderer.configuration.depthFormat
    pipelineDescriptorTF.maxVertexAmplificationCount = layerRenderer.properties.viewCount

    let pipelineDescriptorTFL = MTLRenderPipelineDescriptor()
    pipelineDescriptorTFL.label = "Render Pipeline for 1D TF with Lighting"
    pipelineDescriptorTFL.vertexFunction = vertexFunction
    pipelineDescriptorTFL.rasterSampleCount = rasterSampleCount
    pipelineDescriptorTFL.colorAttachments[0].pixelFormat = layerRenderer.configuration.colorFormat
    pipelineDescriptorTFL.colorAttachments[1].pixelFormat = .r32Float
    pipelineDescriptorTFL.depthAttachmentPixelFormat = layerRenderer.configuration.depthFormat
    pipelineDescriptorTFL.maxVertexAmplificationCount = layerRenderer.properties.viewCount

    // Skip the opaque depth pass when there is no geometry to composite.
    let volumeOnly: MTLLibrary?
    if borgVRMetaData.channelInterpretation == .independentChannels {
      preprocessorMacros["VOLUME_SHADER_USES_MARKER_TEXTURES"] = NSNumber(value: 0)
      compileOptions.preprocessorMacros = preprocessorMacros
      volumeOnly = try device.makeLibrary(source: shaderSource, options: compileOptions)
    } else {
      volumeOnly = nil
    }

    func make1DState(_ descriptor: MTLRenderPipelineDescriptor, _ name: String) throws -> FramePipeline {
      func pipeline(_ library: MTLLibrary) throws -> VolumeSamplingPipeline {
        try VolumeSamplingPipeline(library: library, descriptor: descriptor, fragment: name)
      }
      return try FramePipeline(state: pipeline(library),
                               volumeOnly: volumeOnly.map(pipeline))
    }

    func make2DState(_ name: String) throws -> VolumeSamplingPipeline {
      let descriptor = pipelineDescriptorTFL.copy() as! MTLRenderPipelineDescriptor
      descriptor.label = name
      return try VolumeSamplingPipeline(library: library, descriptor: descriptor, fragment: name)
    }

    let pipelineDescriptorIso = MTLRenderPipelineDescriptor()
    pipelineDescriptorIso.label = "Render Pipeline for Lit Isosurfaces"
    pipelineDescriptorIso.vertexFunction = vertexFunction
    pipelineDescriptorIso.rasterSampleCount = rasterSampleCount
    pipelineDescriptorIso.colorAttachments[0].pixelFormat = layerRenderer.configuration.colorFormat
    pipelineDescriptorIso.colorAttachments[1].pixelFormat = .r32Float
    pipelineDescriptorIso.depthAttachmentPixelFormat = layerRenderer.configuration.depthFormat
    pipelineDescriptorIso.maxVertexAmplificationCount = layerRenderer.properties.viewCount

    let pipelineDescriptorBrickVis = MTLRenderPipelineDescriptor()
    pipelineDescriptorBrickVis.label = "Render Pipeline visualizing the brick structure"
    pipelineDescriptorBrickVis.vertexFunction = vertexFunction
    pipelineDescriptorBrickVis.rasterSampleCount = rasterSampleCount
    pipelineDescriptorBrickVis.colorAttachments[0].pixelFormat = layerRenderer.configuration.colorFormat
    pipelineDescriptorBrickVis.colorAttachments[1].pixelFormat = .r32Float
    pipelineDescriptorBrickVis.depthAttachmentPixelFormat = layerRenderer.configuration.depthFormat
    pipelineDescriptorBrickVis.maxVertexAmplificationCount = layerRenderer.properties.viewCount

    let pipelineDescriptorBoundingBoxDepth = pipelineDescriptorTF.copy() as! MTLRenderPipelineDescriptor
    pipelineDescriptorBoundingBoxDepth.label = "Temporary Bounding Box Reprojection Depth"
    pipelineDescriptorBoundingBoxDepth.fragmentFunction = library.makeFunction(name: "fragmentShaderBoundingBoxDepth")
    pipelineDescriptorBoundingBoxDepth.colorAttachments[0].writeMask = []
    pipelineDescriptorBoundingBoxDepth.colorAttachments[1].writeMask = []

    let markerVertexFunction = library.makeFunction(name: "vertexShaderVolumeMarker")
    let markerFragmentFunction = library.makeFunction(name: "fragmentShaderVolumeMarker")
    let sceneMeshVertexFunction = library.makeFunction(name: "vertexShaderSceneMesh")
    let sceneMeshFragmentFunction = library.makeFunction(name: "fragmentShaderSceneMesh")
    let measurementLineVertexFunction = library.makeFunction(name: "vertexShaderMeasurementLine")
    let measurementLineFragmentFunction = library.makeFunction(name: "fragmentShaderMeasurementLine")
    let measurementPointVertexFunction = library.makeFunction(name: "vertexShaderMeasurementPoint")
    let measurementPointFragmentFunction = library.makeFunction(name: "fragmentShaderMeasurementPoint")
    let screenViewLabelVertexFunction = library.makeFunction(name: "vertexShaderScreenViewLabel")
    let screenViewLabelFragmentFunction = library.makeFunction(name: "fragmentShaderScreenViewLabel")
    let markerCompositeVertexFunction = library.makeFunction(name: "vertexShaderMarkerComposite")
    let markerCompositeFragmentFunction = library.makeFunction(name: "fragmentShaderMarkerComposite")

    let peripheralFilter: VisionPeripheralFilter?
    if layerRenderer.configuration.isFoveationEnabled && rasterSampleCount == 1 {
      let descriptor = pipelineDescriptorTF.copy() as! MTLRenderPipelineDescriptor
      descriptor.label = "Foveated volume color filter"
      descriptor.vertexFunction = markerCompositeVertexFunction
      descriptor.colorAttachments[1].writeMask = []
      peripheralFilter = try VisionPeripheralFilter(device: device, library: library, descriptor: descriptor)
    } else {
      peripheralFilter = nil
    }

    let pipelineDescriptorVolumeMarker = MTLRenderPipelineDescriptor()
    pipelineDescriptorVolumeMarker.label = "Render Pipeline for Volume Markers"
    pipelineDescriptorVolumeMarker.vertexFunction = markerVertexFunction
    pipelineDescriptorVolumeMarker.fragmentFunction = markerFragmentFunction
    pipelineDescriptorVolumeMarker.rasterSampleCount = rasterSampleCount
    pipelineDescriptorVolumeMarker.colorAttachments[0].pixelFormat = layerRenderer.configuration.colorFormat
    pipelineDescriptorVolumeMarker.depthAttachmentPixelFormat = layerRenderer.configuration.depthFormat
    pipelineDescriptorVolumeMarker.maxVertexAmplificationCount = layerRenderer.properties.viewCount
    if let colorAttachment = pipelineDescriptorVolumeMarker.colorAttachments[0] {
      colorAttachment.isBlendingEnabled = true
      colorAttachment.rgbBlendOperation = .add
      colorAttachment.alphaBlendOperation = .add
      colorAttachment.sourceRGBBlendFactor = .sourceAlpha
      colorAttachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
      colorAttachment.sourceAlphaBlendFactor = .one
      colorAttachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    }

    let pipelineDescriptorSceneMesh = MTLRenderPipelineDescriptor()
    pipelineDescriptorSceneMesh.label = "Render Pipeline for Opaque Scene Meshes"
    pipelineDescriptorSceneMesh.vertexFunction = sceneMeshVertexFunction
    pipelineDescriptorSceneMesh.fragmentFunction = sceneMeshFragmentFunction
    pipelineDescriptorSceneMesh.rasterSampleCount = rasterSampleCount
    pipelineDescriptorSceneMesh.colorAttachments[0].pixelFormat = layerRenderer.configuration.colorFormat
    pipelineDescriptorSceneMesh.depthAttachmentPixelFormat = layerRenderer.configuration.depthFormat
    pipelineDescriptorSceneMesh.maxVertexAmplificationCount = layerRenderer.properties.viewCount

    let pipelineDescriptorMeasurementLine = MTLRenderPipelineDescriptor()
    pipelineDescriptorMeasurementLine.label = "Render Pipeline for Measurement Lines"
    pipelineDescriptorMeasurementLine.vertexFunction = measurementLineVertexFunction
    pipelineDescriptorMeasurementLine.fragmentFunction = measurementLineFragmentFunction
    pipelineDescriptorMeasurementLine.rasterSampleCount = rasterSampleCount
    pipelineDescriptorMeasurementLine.colorAttachments[0].pixelFormat = layerRenderer.configuration.colorFormat
    pipelineDescriptorMeasurementLine.depthAttachmentPixelFormat = layerRenderer.configuration.depthFormat
    pipelineDescriptorMeasurementLine.maxVertexAmplificationCount = layerRenderer.properties.viewCount
    if let colorAttachment = pipelineDescriptorMeasurementLine.colorAttachments[0] {
      colorAttachment.isBlendingEnabled = true
      colorAttachment.rgbBlendOperation = .add
      colorAttachment.alphaBlendOperation = .add
      colorAttachment.sourceRGBBlendFactor = .sourceAlpha
      colorAttachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
      colorAttachment.sourceAlphaBlendFactor = .one
      colorAttachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    }

    let pipelineDescriptorMeasurementPoint = MTLRenderPipelineDescriptor()
    pipelineDescriptorMeasurementPoint.label = "Render Pipeline for Measurement Points"
    pipelineDescriptorMeasurementPoint.vertexFunction = measurementPointVertexFunction
    pipelineDescriptorMeasurementPoint.fragmentFunction = measurementPointFragmentFunction
    pipelineDescriptorMeasurementPoint.rasterSampleCount = rasterSampleCount
    pipelineDescriptorMeasurementPoint.colorAttachments[0].pixelFormat =
      layerRenderer.configuration.colorFormat
    pipelineDescriptorMeasurementPoint.depthAttachmentPixelFormat =
      layerRenderer.configuration.depthFormat
    pipelineDescriptorMeasurementPoint.maxVertexAmplificationCount =
      layerRenderer.properties.viewCount
    if let colorAttachment = pipelineDescriptorMeasurementPoint.colorAttachments[0] {
      colorAttachment.isBlendingEnabled = true
      colorAttachment.rgbBlendOperation = .add
      colorAttachment.alphaBlendOperation = .add
      colorAttachment.sourceRGBBlendFactor = .sourceAlpha
      colorAttachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
      colorAttachment.sourceAlphaBlendFactor = .one
      colorAttachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    }

    let pipelineDescriptorScreenViewLabel = MTLRenderPipelineDescriptor()
    pipelineDescriptorScreenViewLabel.label = "Render Pipeline for Screen View Labels"
    pipelineDescriptorScreenViewLabel.vertexFunction = screenViewLabelVertexFunction
    pipelineDescriptorScreenViewLabel.fragmentFunction = screenViewLabelFragmentFunction
    pipelineDescriptorScreenViewLabel.rasterSampleCount = rasterSampleCount
    pipelineDescriptorScreenViewLabel.colorAttachments[0].pixelFormat = layerRenderer.configuration.colorFormat
    pipelineDescriptorScreenViewLabel.depthAttachmentPixelFormat = layerRenderer.configuration.depthFormat
    pipelineDescriptorScreenViewLabel.maxVertexAmplificationCount = layerRenderer.properties.viewCount
    if let colorAttachment = pipelineDescriptorScreenViewLabel.colorAttachments[0] {
      colorAttachment.isBlendingEnabled = true
      colorAttachment.rgbBlendOperation = .add
      colorAttachment.alphaBlendOperation = .add
      colorAttachment.sourceRGBBlendFactor = .one
      colorAttachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
      colorAttachment.sourceAlphaBlendFactor = .one
      colorAttachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    }

    let pipelineDescriptorScreenViewOverlayLabel = MTLRenderPipelineDescriptor()
    pipelineDescriptorScreenViewOverlayLabel.label = "Render Pipeline for Screen View Overlay Labels"
    pipelineDescriptorScreenViewOverlayLabel.vertexFunction = screenViewLabelVertexFunction
    pipelineDescriptorScreenViewOverlayLabel.fragmentFunction = screenViewLabelFragmentFunction
    pipelineDescriptorScreenViewOverlayLabel.rasterSampleCount = rasterSampleCount
    pipelineDescriptorScreenViewOverlayLabel.colorAttachments[0].pixelFormat =
      layerRenderer.configuration.colorFormat
    pipelineDescriptorScreenViewOverlayLabel.colorAttachments[1].pixelFormat = .r32Float
    pipelineDescriptorScreenViewOverlayLabel.colorAttachments[1].writeMask = []
    pipelineDescriptorScreenViewOverlayLabel.depthAttachmentPixelFormat =
      layerRenderer.configuration.depthFormat
    pipelineDescriptorScreenViewOverlayLabel.maxVertexAmplificationCount =
      layerRenderer.properties.viewCount
    if let colorAttachment = pipelineDescriptorScreenViewOverlayLabel.colorAttachments[0] {
      colorAttachment.isBlendingEnabled = true
      colorAttachment.rgbBlendOperation = .add
      colorAttachment.alphaBlendOperation = .add
      colorAttachment.sourceRGBBlendFactor = .one
      colorAttachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
      colorAttachment.sourceAlphaBlendFactor = .one
      colorAttachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    }

    let pipelineDescriptorMarkerComposite = MTLRenderPipelineDescriptor()
    pipelineDescriptorMarkerComposite.label = "Render Pipeline for Marker Composite"
    pipelineDescriptorMarkerComposite.vertexFunction = markerCompositeVertexFunction
    pipelineDescriptorMarkerComposite.fragmentFunction = markerCompositeFragmentFunction
    pipelineDescriptorMarkerComposite.rasterSampleCount = rasterSampleCount
    pipelineDescriptorMarkerComposite.colorAttachments[0].pixelFormat = layerRenderer.configuration.colorFormat
    pipelineDescriptorMarkerComposite.colorAttachments[1].pixelFormat = .r32Float
    pipelineDescriptorMarkerComposite.colorAttachments[1].writeMask = []
    pipelineDescriptorMarkerComposite.depthAttachmentPixelFormat = layerRenderer.configuration.depthFormat
    pipelineDescriptorMarkerComposite.maxVertexAmplificationCount = layerRenderer.properties.viewCount

    if let ca = pipelineDescriptorMarkerComposite.colorAttachments[0] {
      ca.isBlendingEnabled = true
      ca.rgbBlendOperation = .add
      ca.alphaBlendOperation = .add
      ca.sourceRGBBlendFactor = .oneMinusDestinationAlpha
      ca.destinationRGBBlendFactor = .one
      ca.sourceAlphaBlendFactor = .oneMinusDestinationAlpha
      ca.destinationAlphaBlendFactor = .one
    }

    let pipelineDescriptorMarkerCompositeDepth = pipelineDescriptorMarkerComposite.copy() as! MTLRenderPipelineDescriptor
    pipelineDescriptorMarkerCompositeDepth.label = "Render Pipeline for Opaque Geometry Depth Composite"
    pipelineDescriptorMarkerCompositeDepth.colorAttachments[0].writeMask = []
    pipelineDescriptorMarkerCompositeDepth.colorAttachments[0].isBlendingEnabled = false

    return (
      try make1DState(pipelineDescriptorTF, tfName),
      try make1DState(pipelineDescriptorTFL, "fragmentShaderTFLighting"),
      try make2DState("volumeFragmentShaderTF2D"),
      try make2DState("volumeFragmentShaderTF2DLighting"),
      try VolumeSamplingPipeline(library: library, descriptor: pipelineDescriptorIso,
                                 fragment: "fragmentShaderIso", sampling: .jitter),
      try VolumeSamplingPipeline(library: library, descriptor: pipelineDescriptorBrickVis,
                                 fragment: "fragmentShaderBrickVis", sampling: .fixed),
      try device.makeRenderPipelineState(descriptor: pipelineDescriptorVolumeMarker),
      try device.makeRenderPipelineState(descriptor: pipelineDescriptorSceneMesh),
      try device.makeRenderPipelineState(descriptor: pipelineDescriptorMeasurementLine),
      try device.makeRenderPipelineState(descriptor: pipelineDescriptorMeasurementPoint),
      try device.makeRenderPipelineState(descriptor: pipelineDescriptorScreenViewLabel),
      try device.makeRenderPipelineState(descriptor: pipelineDescriptorScreenViewOverlayLabel),
      try device.makeRenderPipelineState(descriptor: pipelineDescriptorMarkerComposite),
      try device.makeRenderPipelineState(descriptor: pipelineDescriptorMarkerCompositeDepth),
      try device.makeRenderPipelineState(descriptor: pipelineDescriptorBoundingBoxDepth),
      peripheralFilter
    )
  }

  func initRenderLoop(speechHandler: VisionSpeechGesture.Handler?) async {
    self.speechHandler = speechHandler
    if layerRenderer.configuration.isFoveationEnabled {
      let quality = LayerRenderer.RenderQuality(min(storedAppModel.compositorRenderQuality,
                                                   layerRenderer.configuration.maxRenderQuality.rawValue))
      sessionQuality = quality
      layerRenderer.renderQuality = quality
    }
    initPerformanceTracking()
    await borgARProvider.startARSession(trackHands: storedAppModel.handDisplay == .mesh || speechHandler != nil) {
      [weak runtimeAppModel, datasetRequestID] active in
      runtimeAppModel?.setHandTrackingActive(active, requestID: datasetRequestID)
    }
  }

  /**
   Initializes performance tracking for dynamic oversampling.

   This method sets up the GPU frame timer's thresholds and callback closures so that the renderer
   can dynamically adjust the oversampling factor based on current performance (FPS).
   */
  func initPerformanceTracking() {
    guard self.dynamicOverSampling else { return }

    timer.dropThreshold = Double(self.dropFPS)
    timer.recoveryThreshold = Double(self.recoveryFPS)
    timer.minimumDropDuration = 0.5

    let performanceAdjustmentMailbox = self.performanceAdjustmentMailbox
    timer.onPerformanceTooSlow = { _, _ in
      performanceAdjustmentMailbox.requestSlowdown()
    }

    timer.onPerformanceRecovered = { _, _ in
      performanceAdjustmentMailbox.requestRecovery()
    }
  }

  private func applyPendingPerformanceAdjustments() {
    let pending = performanceAdjustmentMailbox.takePending()
    guard requestedQuality == nil else { return }

    for _ in 0..<pending.slowdownSteps {
      guard activeOversampling >= 0.5 else { break }
      activeOversampling -= 0.1
    }

    for _ in 0..<pending.recoverySteps {
      activeOversampling = min(initialOversampling, activeOversampling + 0.1)
      if activeOversampling >= initialOversampling {
        performanceAdjustmentMailbox.markRecoveryFinished()
        break
      }
    }
  }

  private func prepareRenderQuality() {
    let probe = runtimeAppModel.renderQualityProbe
    let target = probe.withLock { $0.target }
    guard let target else {
      if requestedQuality != nil {
        requestedQuality = nil
        volumeSampleCounter = nil
        if let sessionQuality { layerRenderer.renderQuality = sessionQuality }
      }
      return
    }
    guard target != requestedQuality else { return }
    guard layerRenderer.configuration.isFoveationEnabled,
          layerRenderer.configuration.maxRenderQuality.rawValue >= 1 else {
      probe.withLock { $0.stop("Enable foveation and profiling before opening the immersive space.") }
      return
    }
    if requestedQuality == nil {
      guard let counter = device.makeBuffer(length: MemoryLayout<UInt64>.stride, options: .storageModeShared) else {
        probe.withLock { $0.stop("Could not allocate volume sample counter.") }
        return
      }
      counter.label = "Volume sample count"
      volumeSampleCounter = counter
      let baseline = layerRenderer.renderQuality
      let deviceDefault = probe.withLock { $0.deviceDefault }
      qualitySettings = "Vision Pro · default=\(deviceDefault.map { String($0) } ?? "n/a") start=\(baseline.rawValue) " +
        "sampling=\(activeOversampling) foveation=\(frameSnapshot.settings.foveationSamplingStrength) MSAA=\(rasterSampleCount)x"
    }
    layerRenderer.renderQuality = .init(target)
    requestedQuality = target
  }

  private func physicalViewSizes(_ drawable: LayerRenderer.Drawable) -> [VisionRenderQualityProbe.Eye] {
    let maps = drawable.rasterizationRateMaps
    var eyes: [VisionRenderQualityProbe.Eye] = []
    for view in drawable.views {
      let texture = view.textureMap
      let layer = Int(texture.sliceIndex)
      guard maps.indices.contains(Int(texture.textureIndex)),
            layer < maps[Int(texture.textureIndex)].layerCount else { return [] }
      let map = maps[Int(texture.textureIndex)]
      let viewport = texture.viewport
      let size = map.physicalSize(layer: layer)
      // Only count the active viewport, not alignment padding or the allocation ceiling.
      func edge(_ x: Double, _ y: Double) -> MTLCoordinate2D {
        map.physicalCoordinates(screenCoordinates: .init(x: Float(x), y: Float(y)), layer: layer)
      }
      let a = edge(viewport.originX, viewport.originY)
      let b = edge(viewport.originX + viewport.width, viewport.originY + viewport.height)
      let width = min(size.width, Int(b.x.rounded())) - max(0, Int(a.x.rounded()))
      let height = min(size.height, Int(b.y.rounded())) - max(0, Int(a.y.rounded()))
      guard width > 0, height > 0 else { return [] }
      eyes.append(.init(width: width, height: height))
    }
    return eyes
  }
}



// MARK: - Frame rendering

extension VisionVolumeRenderer {

  private static let stylusMeasurementPreviewMarkerIDs: [UUID] = (1...8).map {
    UUID(uuidString: String(format: "ED000000-0000-0000-0000-%012X", $0))!
  }

  private func measurementVisualizationID(_ base: UUID, _ index: Int) -> UUID {
    var uuid = base.uuid
    withUnsafeMutableBytes(of: &uuid) { bytes in
      bytes[12] ^= 0x4D
      bytes[13] ^= UInt8(truncatingIfNeeded: index >> 16)
      bytes[14] ^= UInt8(truncatingIfNeeded: index >> 8)
      bytes[15] ^= UInt8(truncatingIfNeeded: index)
    }
    return UUID(uuid: uuid)
  }

  private func length3(_ c: SIMD4<Float>) -> Float {
    simd_length(SIMD3<Float>(c.x, c.y, c.z))
  }

  private func translation3(_ m: simd_float4x4) -> SIMD3<Float> {
    SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
  }

  private func clamp(_ x: Float, _ a: Float, _ b: Float) -> Float {
    min(max(x, a), b)
  }

  // MARK: Pre-Frame Setup

  struct ReuseScene: Equatable, Sendable {
    let dataset: UUID
    let anchor: UUID?
    let visualization: BorgVRVisualizationSnapshot
    let revisions2D: [UInt64]
    let revision: UInt64
    let rotation, sampling, jitter, epsilon, foveation, lodBlendWidth: Float
    let adaptive, subbricks: Bool
  }

  private func measureRayReuse(_ viewports: [MTLViewport], valid: Bool, missing: Bool) {
    let probe = runtimeAppModel.rayReuseMeasurement
    guard probe.withLock({ $0 != nil }) else { return }
    guard valid, !frameState.brickVisualization else {
      probe.withLock { $0?.skip() }
      return
    }
    let settings = frameSnapshot.settings
    let scene = ReuseScene(
      dataset: datasetRequestID, anchor: lastSpatialAnchorID, visualization: frameState,
      revisions2D: frameState.renderMode.is2D ? frameSnapshot.transferFunctions2D.map(\.revision) : [],
      revision: volumeAtlas.rayContentRevision, rotation: autoRotationAngle, sampling: activeOversampling,
      jitter: settings.jitterPhaseMode, epsilon: settings.alphaEpsilon, foveation: settings.foveationSamplingStrength,
      lodBlendWidth: uniformBufferFragment.current.uniforms.0.lodBlendWidth,
      adaptive: settings.opacityAdaptiveSampling, subbricks: settings.subbrickSkipping
    )
    let bounds = uniformBufferFragment.current.uniforms.0.cubeBounds
    let matrices = currentTextureToClipMatrices
    let ports = viewports.map { SIMD4(Float($0.originX), Float($0.originY), Float($0.width), Float($0.height)) }
    probe.withLock {
      $0?.record(scene: scene, matrices: matrices, viewports: ports, low: bounds.0, high: bounds.1,
                 time: CACurrentMediaTime(), missing: missing)
    }
  }

  /**
   Updates the render state with view-projection uniforms and clip parameters per view.

   - Parameters:
   - drawable: The drawable from the current frame.
   - anchors: Device and world anchors for the presentation time.
   */
  private func updateRenderState(drawable: LayerRenderer.Drawable, anchors: BorgAnchorSample) {
    if frameSnapshot.settings.purgeAtlas, !atlasPurgeHandled {
      volumeAtlas.purge()
      screenshotPagingComplete = false
      atlasPurgeHandled = true
      Task { @MainActor [weak sharedAppModel] in
        sharedAppModel?.purgeAtlas = false
      }
    } else if !frameSnapshot.settings.purgeAtlas {
      atlasPurgeHandled = false
    }

    let originFromDevice = anchors.originFromDevice ?? matrix_identity_float4x4
    let originFromWorldAnchor = anchors.originFromWorldAnchor ?? matrix_identity_float4x4

    self.lastOriginFromDevice = originFromDevice

    // Compute a head-centered transform by averaging eye translations.
    // originFromView = originFromDevice * view.transform (your existing convention)
    let leftEyeOriginFromView = originFromDevice * drawable.views[0].transform
    var headOriginFromView = leftEyeOriginFromView

    if drawable.views.count > 1 {
      let rightEyeOriginFromView = originFromDevice * drawable.views[1].transform

      let tl = SIMD3<Float>(leftEyeOriginFromView.columns.3.x,
                            leftEyeOriginFromView.columns.3.y,
                            leftEyeOriginFromView.columns.3.z)
      let tr = SIMD3<Float>(rightEyeOriginFromView.columns.3.x,
                            rightEyeOriginFromView.columns.3.y,
                            rightEyeOriginFromView.columns.3.z)

      let tc = 0.5 * (tl + tr)
      headOriginFromView.columns.3 = SIMD4<Float>(tc.x, tc.y, tc.z, 1.0)
    }

    sharedAppModel.updateSpatialReference(
      originFromHead: headOriginFromView,
      originFromWorldAnchor: originFromWorldAnchor,
      worldAnchorID: anchors.worldAnchor?.id
    )

    let spatialAnchorID = anchors.worldAnchor?.id
    runtimeAppModel.spatialAnchorSessionState.publishActiveAnchor(
      id: spatialAnchorID,
      isShared: anchors.worldAnchorIsShared
    )
    if lastSpatialAnchorID != spatialAnchorID {
      lastSpatialAnchorID = spatialAnchorID
      let sessionSnapshot = runtimeAppModel.spatialAnchorSessionState.snapshot()
      if sessionSnapshot.sharePlayIsActive && sessionSnapshot.activeAnchorIsShared {
        sharedAppModel.synchronize(kind: .transformOnly)
      }
    }

    let unscaledModelMatrix : simd_float4x4
    let modelMatrix : simd_float4x4
    let frameModelTransform = Transform(
      scale: frameState.transform.scale,
      rotation: simd_normalize(simd_quatf(vector: frameState.transform.rotation)),
      translation: frameState.transform.translation
    )
    if autoRotationAngle > 0 {
      let autoRotationMatrix = rotationYMatrix(degrees: autoRotationAngle)

      let rot = simd_quatf(vector: frameState.transform.rotation)
      let trans = frameState.transform.translation
      let scale = frameState.transform.scale

      let model = Transform(
        scale: scale,
        rotation: simd_quatf(autoRotationMatrix)*rot,
        translation: trans
      ).matrix

      unscaledModelMatrix = originFromWorldAnchor * model
      modelMatrix = unscaledModelMatrix * volumeScale
    } else {
      unscaledModelMatrix = originFromWorldAnchor * frameModelTransform.matrix
      modelMatrix = unscaledModelMatrix * volumeScale
    }

    func pos(_ m: simd_float4x4) -> SIMD3<Float> {
      SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
    }

    let leftEye = originFromDevice * drawable.views[0].transform
    var headPos = pos(leftEye)

    if drawable.views.count > 1 {
      let rightEye = originFromDevice * drawable.views[1].transform
      headPos = 0.5 * (pos(leftEye) + pos(rightEye))
    }
    self.lastHeadPosition = headPos


    // Project the three voxel axes at the clipped volume center. The RMS of
    // the two screen derivatives is rotation invariant for isotropic voxels.
    func projectedVoxelPixels(_ matrix: simd_float4x4, center: SIMD3<Float>,
                              viewport: MTLViewport, metadata: BORGVRMetaData) -> Float {
      let clip = matrix * SIMD4<Float>(center, 1)
      guard clip.w > 0 else { return 0 }
      let ndc = SIMD2(clip.x, clip.y) / clip.w
      let scale = SIMD2(Float(viewport.width), Float(viewport.height)) * (0.5 / clip.w)
      func squaredLength(_ axis: SIMD4<Float>, _ size: Int) -> Float {
        let delta = SIMD2(axis.x, axis.y) - ndc * axis.w
        return simd_length_squared(delta * scale / Float(size))
      }
      let x = squaredLength(matrix.columns.0, metadata.width)
      let y = squaredLength(matrix.columns.1, metadata.height)
      let z = squaredLength(matrix.columns.2, metadata.depth)
      return sqrt((x + y + z) * 0.5)
    }

    func uniforms(forViewIndex viewIndex: Int) -> (VertexUniforms, FragmentUniforms) {
      let view = drawable.views[viewIndex]
      let viewMatrix = (originFromDevice * view.transform).inverse
      let projection = drawable.computeProjection(viewIndex: viewIndex)

      let viewToTexture = Transform(translation: SIMD3<Float>(0.5, 0.5, 0.5)).matrix * simd_inverse(viewMatrix * modelMatrix)
      let viewToTextureVoxelScaled = Transform(translation: SIMD3<Float>(0.5, 0.5, 0.5)).matrix * simd_inverse(viewMatrix * originFromWorldAnchor * frameModelTransform.matrix)

      let metadata = borgData.getMetadata()
      let borderSize = VolumeRenderResources.renderingBorder(for: metadata)
      let clipMin = frameState.clipMinimum + borderSize
      let clipMax = frameState.clipMaximum - borderSize

      let clipScale = (clipMax - clipMin)
      let clipMatrix = Transform(
        scale: clipScale,
        translation: 0.5 * (clipMax + clipMin - 1)
      ).matrix

      self.lastOriginFromDevice = originFromDevice
      self.lastModelMatrix = modelMatrix
      self.lastUnscaledModelMatrix = unscaledModelMatrix
      self.lastClipMatrix = clipMatrix

      let textureToClip = projection * viewMatrix * modelMatrix * Transform(
        translation: SIMD3<Float>(repeating: -0.5)
      ).matrix
      let voxelPixels = projectedVoxelPixels(textureToClip, center: (clipMin + clipMax) * 0.5,
                                             viewport: view.textureMap.viewport, metadata: metadata)

      return (
        VertexUniforms(modelViewProjectionMatrix: projection * viewMatrix * modelMatrix * clipMatrix,
                       clipMatrix: clipMatrix),
        FragmentUniforms(
          isoValue: frameState.isoValue,
          oversampling: activeOversampling,
          sampleJitter: frameSnapshot.settings.jitterPhaseMode,
          opacityAdaptiveSampling: frameSnapshot.settings.opacityAdaptiveSampling ? 1 : 0,
          transferBias: frameState.transferBiases,
          transferMinimum: renderTransferFunctions.lookupMinimum,
          transferMaximum: renderTransferFunctions.lookupMaximum,
          cameraPosInTextureSpace: simd_make_float3(viewToTexture * simd_float4(0, 0, 0, 1)),
          cameraPosInTextureSpaceVoxelScaled: simd_make_float3(viewToTextureVoxelScaled * simd_float4(0, 0, 0, 1)),
          cubeBounds: (clipMin, clipMax),
          lightDirection: SIMD4<Float>(frameState.lighting.direction, 0),
          ambientLightColor: SIMD4<Float>(frameState.lighting.ambient, 0),
          diffuseLightColor: SIMD4<Float>(frameState.lighting.diffuse, 0),
          specularLightColor: SIMD4<Float>(frameState.lighting.specular, 0),
          modelView: viewMatrix * modelMatrix,
          modelViewIT: simd_transpose(simd_inverse(viewMatrix * modelMatrix)),
          textureToClip: textureToClip,
          brickVisualizationMask: frameState.brickVisualizationMask,
          parallelRayDirection: .zero,
          projectionLODScale: 0,
          foveationSamplingStrength: frameSnapshot.settings.foveationSamplingStrength,
          projectedVoxelPixels: voxelPixels,
          lodBlendWidth: 0
        )
      )
    }

    var fragments = FragmentUniformsArray()
    (uniformBufferVertex.current.uniforms.0, fragments.uniforms.0) = uniforms(forViewIndex: 0)
    if drawable.views.count > 1 {
      (uniformBufferVertex.current.uniforms.1, fragments.uniforms.1) = uniforms(forViewIndex: 1)
    }
    let width = lodSelection.width(enabled: frameSnapshot.settings.lodBlending, views: fragments,
                                   stereo: drawable.views.count > 1)
    // The generic pipeline must agree with the specialized one while it compiles.
    fragments.uniforms.0.lodBlendWidth = width
    fragments.uniforms.1.lodBlendWidth = width
    uniformBufferFragment.current = fragments
    currentTextureToClipMatrices = drawable.views.indices.map { index in
      index == 0
        ? uniformBufferFragment.current.uniforms.0.textureToClip
        : uniformBufferFragment.current.uniforms.1.textureToClip
    }
    currentWorldToClipMatrices = drawable.views.indices.map { index in
      let viewMatrix = (originFromDevice * drawable.views[index].transform).inverse
      return drawable.computeProjection(viewIndex: index) * viewMatrix
    }

    if borgData.getMetadata().channelInterpretation != .independentChannels {
      volumeAtlas.updateEmptiness(alphaEpsilon: frameSnapshot.settings.alphaEpsilon)
    } else {
      switch frameState.renderMode {
        case .transferFunction1D, .transferFunction1DLighting, .transferFunction2D, .transferFunction2DLighting:
          volumeAtlas.updateEmptiness(
            transferFunctions: renderTransferFunctions.activeTransferFunctions
          )
        case .isoValue:
          volumeAtlas.updateEmptiness(isoValue: frameState.isoValue)
      }
    }
  }

  func rotationYMatrix(degrees n: Float) -> simd_float4x4 {
    let radians = n * (.pi / 180)
    let cosAngle = cos(radians)
    let sinAngle = sin(radians)

    return simd_float4x4(
      SIMD4<Float>( cosAngle, 0, -sinAngle, 0),
      SIMD4<Float>(       0, 1,        0, 0),
      SIMD4<Float>( sinAngle, 0,  cosAngle, 0),
      SIMD4<Float>(       0, 0,        0, 1)
    )
  }

  /**
   Returns memoryless multisample render targets reused across frames.

   - Parameter drawable: The drawable providing the base textures.
   - Returns: A tuple with a color and depth memoryless MTLTexture.
   */
  /**
   Reads back the GPU hash table and pages in missing bricks.

   - Parameter commandBuffer: The command buffer from the current frame.
   */
  func readBackHashTable(commandBuffer: MTLCommandBuffer) -> Int {
    let missingBricks = hashTable.getValues(from: commandBuffer)

    if !missingBricks.isEmpty {
      let intArray = missingBricks.map { Int($0) }.sorted(by: >)

      try? volumeAtlas.pageIn(IDs: intArray)
    }
    return missingBricks.count
  }


  /**
   Updates performance counters and appends results to the performance model history.
   */
  func updatePerformanceCounters() {
    applyPendingPerformanceAdjustments()

    let last = timer.lastFPS
    let avg = timer.averageFPS
    let smoothed = timer.smoothedFPS

    if autoRotationAngle > 0 {
      if autoRotationAngle == 1 {
        autoRotationStartTime = CACurrentMediaTime()
      }
      autoRotationAngle += 1
      if autoRotationAngle >= 360 {
        let autoRotationEndTime = CACurrentMediaTime()
        let rotationDuration = autoRotationEndTime - autoRotationStartTime
        autoRotationAngle = 0
        self.logger?.info("Rotation Complete. Total time to complete rotation: \(rotationDuration) seconds. Avergage time per frame: \(rotationDuration / 0.360) ms")
      }
    }

    let rotationCaptureRequestID = frameSnapshot.settings.rotationCaptureRequestID
    if rotationCaptureRequestID != lastRotationCaptureRequestID {
      lastRotationCaptureRequestID = rotationCaptureRequestID
      logger?.info("Start Rotation")
      autoRotationAngle = 1
    }

    let runtimeAppModel = self.runtimeAppModel
    let recoveryThreshold = Double(recoveryFPS)
    let dropThreshold = Double(dropFPS)
    let samplingRate = Double(activeOversampling)
    let baseSamplingRate = Double(initialOversampling)
    let renderedBlendWidth = uniformBufferFragment.current.uniforms.0.lodBlendWidth
    let atlasStatistics = volumeAtlas.pagingStatistics
    let timestamp = CACurrentMediaTime()
    DispatchQueue.main.async {
      runtimeAppModel.atlasPagingModel.record(timestamp: timestamp, statistics: atlasStatistics)
      runtimeAppModel.performanceModel.history.recoveryThreshold = recoveryThreshold
      runtimeAppModel.performanceModel.history.dropThreshold = dropThreshold
      runtimeAppModel.performanceModel.history.add(last: last,
                                                    avg: avg,
                                                    smoothed: smoothed,
                                                    samplingRate: samplingRate,
                                                    baseSamplingRate: baseSamplingRate)

      if runtimeAppModel.logPerformance {
        struct State {
          static var lastTime = CACurrentMediaTime()
        }

        let currentTime = CACurrentMediaTime()
        let elapsed = currentTime - State.lastTime

        if elapsed >= 2.0 {
          runtimeAppModel.logger
            .info("Last FPS: \(last), Avg FPS: \(avg), Smoothed FPS: \(smoothed), LOD blend: \(renderedBlendWidth)")
          State.lastTime = currentTime
        }
      }
    }
  }

  // MARK: Render Function

  func updateDynamicBufferState() {
    uniformBufferVertex.advance()
    uniformBufferFragment.advance()
  }

  private func finishSpatialStylusStroke() {
    let completedStroke = activeSpatialStylusStrokeID != nil
    if let activeSpatialStylusStrokeID {
      immersiveInteraction.endStrokeProjectionFreeze(token: activeSpatialStylusStrokeID)
    }
    activeSpatialStylusStrokeID = nil
    spatialStylusTipFilterState = nil
    if completedStroke {
      sharedAppModel.synchronizeMarkers()
    }
  }

  private func filteredSpatialStylusTip(
    position: SIMD3<Float>,
    pressure: Float?
  ) -> (position: SIMD3<Float>, pressure: Float?) {
    guard let pressure else {
      spatialStylusTipFilterState = nil
      return (position, nil)
    }
    guard let previous = spatialStylusTipFilterState else {
      spatialStylusTipFilterState = (position, pressure)
      return (position, pressure)
    }

    let movement = simd_distance(position, previous.position)
    let positionBlend = min(0.7, max(0.18, movement / 0.003))
    let filteredPosition = previous.position +
      (position - previous.position) * positionBlend
    let pressureBlend: Float = 0.22
    let filteredPressure = previous.pressure +
      (pressure - previous.pressure) * pressureBlend
    spatialStylusTipFilterState = (filteredPosition, filteredPressure)
    return (filteredPosition, filteredPressure)
  }

  private func spatialToolPreviewPoint(
    worldPosition: SIMD3<Float>,
    radius: Float
  ) -> VolumeMarkerPoint? {
    let volumeFromOrigin = simd_inverse(lastUnscaledModelMatrix * volumeScale)
    let local = volumeFromOrigin * SIMD4<Float>(worldPosition, 1)
    guard abs(local.w) > 0.000_001 else { return nil }
    let position = SIMD3<Float>(local.x, local.y, local.z) / local.w +
      SIMD3<Float>(repeating: 0.5)
    let modelScale = simd_abs(frameState.transform.scale)
    let averageModelScale = max(
      (modelScale.x + modelScale.y + modelScale.z) / 3,
      0.000_001
    )
    return VolumeMarkerPoint(
      position: simd_clamp(
        position,
        SIMD3<Float>(repeating: -8),
        SIMD3<Float>(repeating: 8)
      ),
      // Preview points originate in world space. Compensate the model scale so
      // scaling the volume does not also resize the controller or stylus tip.
      radius: radius / averageModelScale
    )
  }

  private func spatialToolGlyphPosition(
    aimTransform: simd_float4x4,
    distanceBehindTip: Float
  ) -> SIMD3<Float> {
    let position = aimTransform * SIMD4<Float>(0, 0, distanceBehindTip, 1)
    return SIMD3<Float>(position.x, position.y, position.z)
  }

  private func spatialControllerGlyphPosition(
    aimTransform: simd_float4x4
  ) -> SIMD3<Float> {
    let bodyCenter = spatialToolGlyphPosition(
      aimTransform: aimTransform,
      distanceBehindTip: 0.055
    )
    let devicePosition = SIMD3<Float>(
      lastOriginFromDevice.columns.3.x,
      lastOriginFromDevice.columns.3.y,
      lastOriginFromDevice.columns.3.z
    )
    let towardDevice = devicePosition - bodyCenter
    guard simd_length_squared(towardDevice) > 0.000_001 else { return bodyCenter }
    return bodyCenter + simd_normalize(towardDevice) * 0.017
  }

  private func stylusMeasurementPreviewMarkers(
    worldPosition: SIMD3<Float>,
    kind: VolumeMeasurementKind,
    showsPlus: Bool,
    markerIDs: [UUID]
  ) -> [VolumeMarker] {
    let right = simd_normalize(SIMD3<Float>(
      lastOriginFromDevice.columns.0.x,
      lastOriginFromDevice.columns.0.y,
      lastOriginFromDevice.columns.0.z
    ))
    let up = simd_normalize(SIMD3<Float>(
      lastOriginFromDevice.columns.1.x,
      lastOriginFromDevice.columns.1.y,
      lastOriginFromDevice.columns.1.z
    ))
    let forward = -simd_normalize(SIMD3<Float>(
      lastOriginFromDevice.columns.2.x,
      lastOriginFromDevice.columns.2.y,
      lastOriginFromDevice.columns.2.z
    ))
    let size: Float = 0.011
    var worldVertices: [SIMD3<Float>]
    var paths: [[Int]]
    switch kind {
      case .length:
        worldVertices = [worldPosition - right * size, worldPosition + right * size]
        paths = [[0, 1]]
      case .area:
        worldVertices = [
          worldPosition + up * size,
          worldPosition - up * size * 0.7 - right * size,
          worldPosition - up * size * 0.7 + right * size
        ]
        paths = [[0, 1, 2, 0]]
      case .volume:
        worldVertices = [
          worldPosition + up * size,
          worldPosition - up * size * 0.65 - right * size,
          worldPosition - up * size * 0.65 + right * size,
          worldPosition - forward * size * 1.25
        ]
        paths = [[0, 1], [0, 2], [0, 3], [1, 2], [1, 3], [2, 3]]
    }
    if showsPlus {
      let center = worldPosition + right * size * 1.55 + up * size * 1.15
      let arm = size * 0.34
      let startIndex = worldVertices.count
      worldVertices.append(contentsOf: [
        center - right * arm,
        center + right * arm,
        center - up * arm,
        center + up * arm
      ])
      paths.append([startIndex, startIndex + 1])
      paths.append([startIndex + 2, startIndex + 3])
    }
    let points = worldVertices.compactMap {
      spatialToolPreviewPoint(worldPosition: $0, radius: 0.0018)
    }
    guard points.count == worldVertices.count else { return [] }
    let color = VisionRenderMath.measurementColor(for: kind, selected: true)
    return paths.enumerated().map { index, path in
      VolumeMarker(
        id: markerIDs[index],
        name: "Stylus measurement preview",
        color: color,
        geometry: .stroke(path.map { points[$0] })
      )
    }
  }

  private func spatialControllerToolPreviewMarkers(
    sample: BorgSpatialInputSample,
    mode: SpatialToolMode
  ) -> [VolumeMarker] {
    let markerIDs = (0..<8).map {
      measurementVisualizationID(sample.id, 0x100 + $0)
    }
    if let kind = mode.measurementKind {
      return stylusMeasurementPreviewMarkers(
        worldPosition: spatialControllerGlyphPosition(
          aimTransform: sample.aimTransform
        ),
        kind: kind,
        showsPlus: immersiveInteraction.spatialControllerWillExtendMeasurement(
          sourceID: sample.id,
          kind: kind
        ),
        markerIDs: markerIDs
      )
    }

    let right = simd_normalize(SIMD3<Float>(
      lastOriginFromDevice.columns.0.x,
      lastOriginFromDevice.columns.0.y,
      lastOriginFromDevice.columns.0.z
    ))
    let up = simd_normalize(SIMD3<Float>(
      lastOriginFromDevice.columns.1.x,
      lastOriginFromDevice.columns.1.y,
      lastOriginFromDevice.columns.1.z
    ))
    let forward = -simd_normalize(SIMD3<Float>(
      lastOriginFromDevice.columns.2.x,
      lastOriginFromDevice.columns.2.y,
      lastOriginFromDevice.columns.2.z
    ))
    let center = sample.source == .stylus
      ? spatialToolGlyphPosition(aimTransform: sample.aimTransform, distanceBehindTip: 0.05)
      : spatialControllerGlyphPosition(aimTransform: sample.aimTransform)
    let size: Float = 0.011
    let worldVertices: [SIMD3<Float>]
    let paths: [[Int]]
    let color: SIMD4<Float>
    switch mode {
      case .erase, .restore:
        let sign = center + right * size * 1.7 + up * size * 0.75
        let arm = size * 0.34
        worldVertices = [
          center - right * size * 0.9 - up * size * 0.25,
          center - right * size * 0.35 - up * size * 0.8,
          center + right * size * 0.2 - up * size * 0.8,
          center + right * size,
          center + right * size * 0.2 + up * size * 0.8,
          center - right * size * 0.35 + up * size * 0.15,
          center + right * size * 0.45 - up * size * 0.55,
          sign - right * arm, sign + right * arm,
          sign - up * arm, sign + up * arm
        ]
        paths = mode == .restore
          ? [[0, 1, 2, 3, 4, 0], [5, 6], [7, 8], [9, 10]]
          : [[0, 1, 2, 3, 4, 0], [5, 6], [7, 8]]
        color = mode == .erase ? SIMD4(1, 0.2, 0.2, 1) : SIMD4(0.2, 1, 0.5, 1)
      case .model:
        worldVertices = [
          center - right * size, center + right * size,
          center - up * size, center + up * size,
          center - forward * size, center + forward * size
        ]
        paths = [[0, 1], [2, 3], [4, 5]]
        color = SIMD4<Float>(0.15, 0.8, 1, 1)
      case .clipping:
        worldVertices = [
          center - right * size - up * size,
          center + right * size - up * size,
          center + right * size + up * size,
          center - right * size + up * size,
          center - right * size * 1.25,
          center + right * size * 1.25
        ]
        paths = [[0, 1, 2, 3, 0], [4, 5]]
        color = SIMD4<Float>(1, 0.55, 0.1, 1)
      case .marker:
        worldVertices = [
          center - right * size - up * size * 0.55,
          center - right * size * 0.25 + up * size * 0.4,
          center + right * size * 0.35 - up * size * 0.25,
          center + right * size + up * size * 0.65
        ]
        paths = [[0, 1, 2, 3]]
        color = sharedAppModel.defaultVolumeStrokeColor
      case .objectPlacement:
        return []
      case .screenView:
        worldVertices = [
          center - right * size * 1.25 - up * size * 0.75,
          center + right * size * 1.25 - up * size * 0.75,
          center + right * size * 1.25 + up * size * 0.75,
          center - right * size * 1.25 + up * size * 0.75
        ]
        paths = [[0, 1, 2, 3, 0]]
        color = SIMD4<Float>(0.2, 1, 0.55, 1)
      case .lengthMeasurement, .areaMeasurement, .volumeMeasurement:
        return []
    }
    let points = worldVertices.compactMap {
      spatialToolPreviewPoint(worldPosition: $0, radius: 0.0018)
    }
    guard points.count == worldVertices.count else { return [] }
    return paths.enumerated().map { index, path in
      VolumeMarker(
        id: markerIDs[index],
        name: "Controller tool preview",
        color: color,
        geometry: .stroke(path.map { points[$0] })
      )
    }
  }

  private func updateSpatialStylusStroke(
    sample: BorgSpatialStylusSample?
  ) {
    guard let sample else {
      finishSpatialStylusStroke()
      spatialStylusPreviewPoint = nil
      spatialStylusRadiusAdjustmentStart = nil
      return
    }
    let filteredTip = filteredSpatialStylusTip(
      position: sample.tipPosition,
      pressure: sample.drawingPressure
    )
    guard let previewPoint = spatialToolPreviewPoint(
      worldPosition: filteredTip.position,
      radius: sharedAppModel.defaultVolumeStrokeRadius
    ) else {
      finishSpatialStylusStroke()
      spatialStylusPreviewPoint = nil
      spatialStylusRadiusAdjustmentStart = nil
      return
    }
    let position = previewPoint.position

    if sample.isAdjustingRadius {
      finishSpatialStylusStroke()
      if spatialStylusRadiusAdjustmentStart == nil {
        let hsv = rgbToHSV(sharedAppModel.defaultVolumeStrokeColor)
        spatialStylusRadiusAdjustmentStart = (
          position: sample.tipPosition,
          radius: sharedAppModel.defaultVolumeStrokeRadius,
          hue: hsv.hue
        )
      }
      if let start = spatialStylusRadiusAdjustmentStart {
        let deviceUp = simd_normalize(SIMD3<Float>(
          lastOriginFromDevice.columns.1.x,
          lastOriginFromDevice.columns.1.y,
          lastOriginFromDevice.columns.1.z
        ))
        let deviceRight = simd_normalize(SIMD3<Float>(
          lastOriginFromDevice.columns.0.x,
          lastOriginFromDevice.columns.0.y,
          lastOriginFromDevice.columns.0.z
        ))
        let movement = sample.tipPosition - start.position
        let verticalMovement = simd_dot(movement, deviceUp)
        let horizontalMovement = simd_dot(movement, deviceRight)
        sharedAppModel.defaultVolumeStrokeRadius = VolumeMarkerRadius.clamp(
          start.radius * exp(verticalMovement * 8),
          for: .stroke
        )
        sharedAppModel.defaultVolumeStrokeColor = hsvToRGB(
          hue: start.hue + horizontalMovement * 3,
          saturation: 1,
          value: 1
        )
      }
      spatialStylusPreviewPoint = VolumeMarkerPoint(
        position: position,
        radius: sharedAppModel.defaultVolumeStrokeRadius
      )
      return
    }

    spatialStylusRadiusAdjustmentStart = nil
    guard sample.isDrawing else {
      finishSpatialStylusStroke()
      spatialStylusPreviewPoint = VolumeMarkerPoint(
        position: position,
        radius: sharedAppModel.defaultVolumeStrokeRadius
      )
      return
    }

    spatialStylusPreviewPoint = nil
    let previousPosition = activeSpatialStylusStrokeID.flatMap { strokeID in
      sharedAppModel.volumeMarkers.first(where: { $0.id == strokeID })?.points.last?.position
    }
    let strokePosition = storedAppModel.projectObjectsOntoVolume
      ? immersiveInteraction.projectedVolumePosition(
          toward: filteredTip.position,
          smoothingDepthFrom: previousPosition
        ) ?? position
      : position
    let pointRadius = filteredTip.pressure.map {
      VolumeMarkerRadius.pressureAdjustedStrokeRadius(
        maximumRadius: sharedAppModel.defaultVolumeStrokeRadius,
        pressure: $0
      )
    } ?? sharedAppModel.defaultVolumeStrokeRadius
    let point = VolumeMarkerPoint(
      position: strokePosition,
      radius: pointRadius
    )

    if let activeSpatialStylusStrokeID,
       let markerIndex = sharedAppModel.volumeMarkers.firstIndex(where: {
         $0.id == activeSpatialStylusStrokeID
       }) {
      let modelScale = simd_abs(frameState.transform.scale)
      _ = sharedAppModel.volumeMarkers[markerIndex].appendStrokePoint(
        point,
        coordinateScale: SIMD3<Float>(
          volumeScale.columns.0.x,
          volumeScale.columns.1.y,
          volumeScale.columns.2.z
        ) * modelScale
      )
      return
    }

    let marker = VolumeMarker.stroke(
      name: sharedAppModel.nextVolumeMarkerName(for: .stroke),
      firstPoint: point,
      color: sharedAppModel.defaultVolumeStrokeColor
    )
    if storedAppModel.projectObjectsOntoVolume {
      immersiveInteraction.beginStrokeProjectionFreeze(token: marker.id)
    }
    sharedAppModel.volumeMarkers.append(marker)
    sharedAppModel.selectedVolumeMarkerID = marker.id
    activeSpatialStylusStrokeID = marker.id
    sharedAppModel.synchronizeMarkers()
  }

  private func updateSpatialAccessoryInteractions(at timestamp: TimeInterval) {
    let samples = borgARProvider.getSpatialInputSamples(atTimestamp: timestamp)
    immersiveInteraction.volumeBrushContext.pruneDevicePreviews(activeIDs: Set(samples.map { $0.id.uuidString }))
    let inputContext = spatialInputContext.snapshot()
    immersiveInteraction.updateVolumeBrushSources(activeIDs: Set(samples.map { $0.id.uuidString }),
                                                  handMode: inputContext.mode)
    let placementConsumesAccessories = immersiveInteraction.handleArmedSceneObjectPlacement(
      samples: samples,
      datasetInfo: inputContext.datasetInfo
    )
    let stylusSample = placementConsumesAccessories ? nil : immersiveInteraction.spatialStylusSample(
      from: samples,
      datasetInfo: inputContext.datasetInfo,
      timestamp: timestamp
    )
    if !placementConsumesAccessories {
      immersiveInteraction.handleSpatialInputSamples(
        samples,
        datasetInfo: inputContext.datasetInfo,
        timestamp: timestamp
      )
    }
    spatialControllerSamples = samples.filter { $0.source == .controller }
    let selectedPrototype = sharedAppModel.validateSelectedSceneObjectPrototype()
    var objectPreviewInstances: [SceneMeshInstance] = []
    spatialControllerPreviewPoints = spatialControllerSamples.compactMap { sample in
      let tool = storedAppModel.controllerTool(for: sample.chirality)
      if tool == .erase || tool == .restore { return nil }
      guard storedAppModel.controllerTool(for: sample.chirality) == .objectPlacement else {
        return spatialToolPreviewPoint(
          worldPosition: sample.aimOrigin,
          radius: sharedAppModel.defaultVolumeStrokeRadius
        )
      }
      guard !sample.primaryPressed, let datasetInfo = inputContext.datasetInfo else {
        return nil
      }
      switch immersiveInteraction.sceneObjectPreview(
        prototype: selectedPrototype,
        worldTransform: sample.aimTransform,
        datasetInfo: datasetInfo,
        id: sample.id
      ) {
        case .sphere(let point):
          return point
        case .mesh(let instance):
          objectPreviewInstances.append(instance)
          return nil
        case nil:
          return nil
      }
    }
    spatialControllerModePreviewMarkers = spatialControllerSamples.flatMap { sample in
      spatialControllerToolPreviewMarkers(
        sample: sample,
        mode: storedAppModel.controllerTool(for: sample.chirality)
      )
    }
    if storedAppModel.stylusTool == .erase || storedAppModel.stylusTool == .restore {
      finishSpatialStylusStroke()
      spatialStylusPreviewPoint = nil
      spatialStylusMeasurementPreviewMarkers = samples.filter { $0.source == .stylus }.flatMap {
        spatialControllerToolPreviewMarkers(sample: $0, mode: storedAppModel.stylusTool)
      }
    } else if storedAppModel.stylusTool == .objectPlacement {
      finishSpatialStylusStroke()
      spatialStylusRadiusAdjustmentStart = nil
      spatialStylusMeasurementPreviewMarkers = []
      immersiveInteraction.handleSpatialStylusMeasurement(
        nil,
        datasetInfo: nil,
        kind: .length
      )
      spatialStylusPreviewPoint = nil
      if let sample = samples.first(where: { $0.source == .stylus }),
         !sample.primaryPressed,
         let datasetInfo = inputContext.datasetInfo {
        switch immersiveInteraction.sceneObjectPreview(
          prototype: selectedPrototype,
          worldTransform: sample.aimTransform,
          datasetInfo: datasetInfo,
          id: sample.id
        ) {
          case .sphere(let point):
            spatialStylusPreviewPoint = point
          case .mesh(let instance):
            objectPreviewInstances.append(instance)
          case nil:
            break
        }
      }
    } else if let stylusMeasurementKind = storedAppModel.stylusTool.measurementKind {
      finishSpatialStylusStroke()
      spatialStylusRadiusAdjustmentStart = nil
      immersiveInteraction.handleSpatialStylusMeasurement(
        stylusSample,
        datasetInfo: inputContext.datasetInfo,
        kind: stylusMeasurementKind
      )
      spatialStylusPreviewPoint = stylusSample.flatMap {
        spatialToolPreviewPoint(worldPosition: $0.tipPosition, radius: 0.008)
      }
      spatialStylusMeasurementPreviewMarkers = stylusSample.map {
        stylusMeasurementPreviewMarkers(
          worldPosition: spatialToolGlyphPosition(
            aimTransform: $0.aimTransform,
            distanceBehindTip: 0.05
          ),
          kind: stylusMeasurementKind,
          showsPlus: immersiveInteraction.spatialStylusWillExtendMeasurement,
          markerIDs: Self.stylusMeasurementPreviewMarkerIDs
        )
      } ?? []
    } else {
      spatialStylusMeasurementPreviewMarkers = []
      immersiveInteraction.handleSpatialStylusMeasurement(
        nil,
        datasetInfo: nil,
        kind: .length
      )
      updateSpatialStylusStroke(sample: stylusSample)
    }
    spatialSceneObjectPreviewInstances = objectPreviewInstances
  }

  private func shareSpatialPreviews(_ meshes: [VisionHandPose], at timestamp: TimeInterval) {
    guard runtimeAppModel.spatialAnchorSessionState.snapshot().sharePlayIsActive else { return }
    let sample = SpatialPreviewSample(
      hands: meshes, controllers: spatialControllerPreviewPoints, stylus: spatialStylusPreviewPoint,
      toolColor: sharedAppModel.defaultVolumeStrokeColor
    ).permitted(sharing: storedAppModel.shareHandAndToolPositions,
                trackHands: storedAppModel.handDisplay == .mesh)
    guard spatialPreviewThrottle.shouldSend(sample, at: timestamp) else { return }
    let sequence = DispatchTime.now().uptimeNanoseconds
    Task { @MainActor [weak sharedAppModel, lastUnscaledModelMatrix, datasetID] in
      await sharedAppModel?.synchronizeSpatialPreviews(
        sample, modelMatrix: lastUnscaledModelMatrix, datasetID: datasetID, sequence: sequence)
    }
  }

  private func rgbToHSV(_ color: SIMD4<Float>) -> (
    hue: Float,
    saturation: Float,
    value: Float
  ) {
    let maximum = max(color.x, color.y, color.z)
    let minimum = min(color.x, color.y, color.z)
    let delta = maximum - minimum
    let saturation = maximum > 0 ? delta / maximum : 0
    guard delta > 0.000_001 else {
      return (0, saturation, maximum)
    }

    let hue: Float
    if maximum == color.x {
      hue = (color.y - color.z) / delta / 6
    } else if maximum == color.y {
      hue = ((color.z - color.x) / delta + 2) / 6
    } else {
      hue = ((color.x - color.y) / delta + 4) / 6
    }
    return (hue - floor(hue), saturation, maximum)
  }

  private func hsvToRGB(
    hue: Float,
    saturation: Float,
    value: Float
  ) -> SIMD4<Float> {
    let wrappedHue = hue - floor(hue)
    let sector = wrappedHue * 6
    let index = Int(floor(sector)) % 6
    let fraction = sector - floor(sector)
    let p = value * (1 - saturation)
    let q = value * (1 - saturation * fraction)
    let t = value * (1 - saturation * (1 - fraction))
    let rgb: SIMD3<Float>
    switch index {
      case 0: rgb = SIMD3<Float>(value, t, p)
      case 1: rgb = SIMD3<Float>(q, value, p)
      case 2: rgb = SIMD3<Float>(p, value, t)
      case 3: rgb = SIMD3<Float>(p, q, value)
      case 4: rgb = SIMD3<Float>(t, p, value)
      default: rgb = SIMD3<Float>(value, p, q)
    }
    return SIMD4<Float>(rgb, 1)
  }

  private func volumePipelineForFrame() -> FramePipeline {
    if frameState.brickVisualization { return FramePipeline(state: pipelineStateBrickVis) }
    guard borgData.getMetadata().channelInterpretation == .independentChannels else { return pipelineStateTF }
    switch frameState.renderMode {
      case .isoValue: return FramePipeline(state: pipelineStateIso)
      case .transferFunction2D: return FramePipeline(state: pipelineStateTF2D)
      case .transferFunction2DLighting: return FramePipeline(state: pipelineStateTF2DLit)
      case .transferFunction1D: return pipelineStateTF
      case .transferFunction1DLighting: return pipelineStateTFL
    }
  }

  /**
   Renders a single frame. This function manages frame lifecycle, timing, command buffer setup,
   resource binding, and final drawing and presentation.
   */
  func renderFrame(foregroundSession: UInt64) -> VisionRenderLoopLifecycle.FrameResult {
    guard !Task.isCancelled, layerRenderer.state == .running else { return .next }
    prepareRenderQuality()
    guard let frame = layerRenderer.queryNextFrame() else {
      Thread.sleep(forTimeInterval: 0.001)
      return .next
    }
    guard let timing = frame.predictTiming() else { return .next }

    frame.startUpdate()
    updateDynamicBufferState()
    frameSnapshot = session.displayFrame()
    frameState = frameSnapshot.visualization
    do {
      let metadata = borgData.getMetadata()
      if metadata.channelInterpretation == .independentChannels {
        try renderTransferFunctions.synchronize(
          with: frameSnapshot.visibilityFunctions,
          visibility2D: frameSnapshot.visibilityPixels2D(overlap: metadata.overlap),
          componentRanges: metadata.componentRanges,
          rangeMax: metadata.rangeMax,
          alphaEpsilon: frameSnapshot.settings.alphaEpsilon
        )
      }
    } catch {
      logger?.error("Failed to update render transfer functions: \(error.localizedDescription)")
    }
    frame.endUpdate()

    LayerRenderer.Clock().wait(until: timing.optimalInputTime)

    // Closing an immersive space can happen while waiting for the predicted
    // input time. Do not submit that now-obsolete frame to the GPU.
    guard !Task.isCancelled, layerRenderer.state == .running,
          BorgVRVolumeEditGPUAvailability.foregroundSession == foregroundSession else { return .next }
    // Don't acquire a drawable until ARKit can supply a pose after wake.
    guard let predictedAnchor = borgARProvider.deviceAnchor(at: timing.presentationTime) else {
      waitingForDevicePose = true
      return .next
    }
    waitingForDevicePose = false

    let desc = MTLCommandBufferDescriptor()
    desc.errorOptions = .encoderExecutionStatus
    guard let commandBuffer = commandQueue.makeCommandBuffer(descriptor: desc) else {
      logger?.error("Failed to create render command buffer.")
      return .failed
    }
    commandBuffer.label = "BorgVR Command Buffer"

    frame.startSubmission()
    // An empty array cancels the frame; endSubmission is invalid in that case.
    guard let drawable = frame.queryDrawables().first else { return .next }
    guard !Task.isCancelled, layerRenderer.state == .running, drawable.state == .rendering else { return .next }
    let presentation = drawable.frameTiming.presentationTime
    let anchor = presentation == timing.presentationTime ? predictedAnchor :
      (borgARProvider.deviceAnchor(at: presentation) ?? predictedAnchor)
    drawable.deviceAnchor = anchor
    self.updateRenderState(drawable: drawable, anchors: borgARProvider.getAnchors(for: anchor))
    let trackingTime = LayerRenderer.Clock.Instant.epoch
      .duration(to: drawable.frameTiming.trackableAnchorTime).timeInterval
    self.updateSpatialAccessoryInteractions(at: trackingTime)
    volumeAtlas.prepareFrame(commandBuffer: commandBuffer)
    let pipeline = volumePipelineForFrame()
    do {
      try volumeAtlas.prepareSubbrickSkipping(commandBuffer: commandBuffer,
        transferFunctions: renderTransferFunctions.activeTransferFunctions,
        enabled: frameSnapshot.settings.subbrickSkipping,
        isoValue: frameState.renderMode == .isoValue ? frameState.isoValue : nil,
        alphaEpsilon: frameSnapshot.settings.alphaEpsilon)
    } catch {
      logger?.error("Subbrick skipping unavailable: \(error.localizedDescription)")
    }

    let rasterizationRateMap = drawable.rasterizationRateMaps.first
    let trackedHands = borgARProvider.handPoses(at: trackingTime)
    if let speechHandler, let event = speechGesture.update(trackedHands, at: trackingTime) {
      Task { @MainActor in speechHandler(event) }
    }
    let hands = storedAppModel.handDisplay == .mesh ? trackedHands : []
    let eyedropper = frameState.renderMode.is2D ? session.tf2DProbe.updateFingertips(
      left: hands.first { $0.side == .left && $0.index.isValid }?.index.tip,
      right: hands.first { $0.side == .right && $0.index.isValid }?.index.tip,
      worldFromVolume: lastModelMatrix
    ) : nil
    let opaqueGeometryTargets = opaqueGeometryRenderer.render(
      frame: .init(
        snapshot: frameSnapshot, volumeScale: volumeScale,
        boundingBoxExtent: VolumeRenderResources.unclippedRenderingExtent(for: borgData.getMetadata()),
        modelMatrix: lastUnscaledModelMatrix, originFromDevice: lastOriginFromDevice,
        headPosition: lastHeadPosition, physicalExtentMeters: borgData.getMetadata().physicalExtentMeters,
        pendingProjectionCaptureMarkerIDs: immersiveInteraction.pendingStrokeProjectionCaptureMarkerIDs(),
        brushPreviewMarkers: immersiveInteraction.volumeBrushContext.previewMarkers(),
        hands: hands,
        eyedropper: eyedropper,
        stylusPreviewPoint: spatialStylusPreviewPoint,
        stylusMeasurementPreviewMarkers: spatialStylusMeasurementPreviewMarkers,
        controllerModePreviewMarkers: spatialControllerModePreviewMarkers,
        objectPreviewInstances: spatialSceneObjectPreviewInstances,
        controllerPreviewPoints: spatialControllerPreviewPoints,
        controllerSamples: spatialControllerSamples
      ),
      commandBuffer: commandBuffer,
      drawable: drawable,
      rasterizationRateMap: rasterizationRateMap,
      skipEmptyPass: pipeline.volumeOnly != nil
    )

    shareSpatialPreviews(opaqueGeometryTargets?.localHandMeshes ?? [], at: trackingTime)
    let renderPassDescriptor = MTLRenderPassDescriptor()
    if let volumeSampleCounter {
      volumeSampleCounter.contents().storeBytes(of: UInt64(0), as: UInt64.self)
      renderPassDescriptor.visibilityResultBuffer = volumeSampleCounter
    }
    let interactionDepthTexture = frameResources.interactionDepthTexture(drawable: drawable)
    let filterSource: MTLTexture?
    if pipelinePeripheralFilter != nil, let rasterizationRateMap,
       rasterizationRateMap.layerCount >= drawable.views.count,
       drawable.colorTextures[0].arrayLength >= drawable.views.count,
       frameSnapshot.settings.peripheralFilter {
      filterSource = frameResources.filterSource(for: drawable.colorTextures[0])
    } else {
      filterSource = nil
    }

    if rasterSampleCount > 1 {
      let renderTargets = frameResources.memorylessRenderTargets(
        drawable: drawable,
        interactionDepthResolveTexture: interactionDepthTexture
      )
      renderPassDescriptor.colorAttachments[0].resolveTexture = drawable.colorTextures[0]
      renderPassDescriptor.colorAttachments[0].texture = renderTargets.color
      renderPassDescriptor.colorAttachments[1].resolveTexture = interactionDepthTexture
      renderPassDescriptor.colorAttachments[1].texture = renderTargets.interactionDepth
      renderPassDescriptor.depthAttachment.resolveTexture = drawable.depthTextures[0]
      renderPassDescriptor.depthAttachment.texture = renderTargets.depth
      renderPassDescriptor.colorAttachments[0].storeAction = .multisampleResolve
      renderPassDescriptor.colorAttachments[1].storeAction = .multisampleResolve
      renderPassDescriptor.depthAttachment.storeAction = .multisampleResolve
      renderPassDescriptor.depthAttachment.depthResolveFilter = .max
    } else {
      renderPassDescriptor.colorAttachments[0].texture = filterSource ?? drawable.colorTextures[0]
      renderPassDescriptor.colorAttachments[1].texture = interactionDepthTexture
      renderPassDescriptor.depthAttachment.texture = drawable.depthTextures[0]
      renderPassDescriptor.colorAttachments[0].storeAction = .store
      renderPassDescriptor.colorAttachments[1].storeAction = .store
      renderPassDescriptor.depthAttachment.storeAction = .store
    }

    renderPassDescriptor.colorAttachments[0].loadAction = .clear
    renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
    renderPassDescriptor.colorAttachments[1].loadAction = .clear
    renderPassDescriptor.colorAttachments[1].clearColor = MTLClearColorMake(-1, 0, 0, 0)
    renderPassDescriptor.depthAttachment.loadAction = .clear
    renderPassDescriptor.depthAttachment.clearDepth = 0.0
    renderPassDescriptor.rasterizationRateMap = rasterizationRateMap
    if layerRenderer.configuration.layout == .layered {
      renderPassDescriptor.renderTargetArrayLength = drawable.views.count
    }

    guard var renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
      logger?.error("Failed to create render command encoder.")
      return .failed
    }

    renderEncoder.label = "BorgVR Render Encoder"
    renderEncoder.pushDebugGroup("Raycast volume")
    renderEncoder.setCullMode(.front)
    renderEncoder.setFrontFacing(.counterClockwise)

    let volumePipeline = opaqueGeometryTargets == nil ? (pipeline.volumeOnly ?? pipeline.state) : pipeline.state
    renderEncoder.setRenderPipelineState(volumePipeline.state(
      jitter: frameSnapshot.settings.jitterPhaseMode, adaptive: frameSnapshot.settings.opacityAdaptiveSampling,
      lodBlendWidth: uniformBufferFragment.current.uniforms.0.lodBlendWidth
    ))
    renderEncoder.setDepthStencilState(depthState)

    uniformBufferVertex.bindVertex(to: renderEncoder, index: VertexBufferIndex.uniforms.rawValue)
    uniformBufferFragment.bindFragment(to: renderEncoder, index: FragmentBufferIndex.uniforms.rawValue)
    frameResources.bindRasterizationRateMap(rasterizationRateMap, to: renderEncoder)

    let viewports = drawable.views.map { $0.textureMap.viewport }
    let tracked = drawable.deviceAnchor?.isTracked == true
    func configureViews(_ renderEncoder: MTLRenderCommandEncoder) {
      renderEncoder.setViewports(viewports)

      if drawable.views.count > 1 {
        var viewMappings = (0..<drawable.views.count).map {
          MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: UInt32($0),
                                            renderTargetArrayIndexOffset: UInt32($0))
        }
        renderEncoder.setVertexAmplificationCount(viewports.count, viewMappings: &viewMappings)
      }
    }
    configureViews(renderEncoder)

    renderEncoder.setVertexBuffer(cubeBuffer, offset: 0, index: VertexBufferIndex.meshPositions.rawValue)

    do {
      if frameState.renderMode.is2D && borgData.getMetadata().channelInterpretation == .independentChannels {
        try renderTF2D.bind(frameSnapshot.transferFunctions2D, to: renderEncoder)
      } else {
        try renderTransferFunctions.bind(to: renderEncoder)
      }
    } catch {
      logger?.error("Failed to bind transfer function texture: \(error)")
    }

    volumeAtlas.bind(to: renderEncoder,
                     atlasIndex: TextureIndex.volumeAtlas.rawValue,
                     metaIndex: FragmentBufferIndex.brickMeta.rawValue,
                     levelIndex: FragmentBufferIndex.levelTable.rawValue)

    hashTable.bind(to: renderEncoder, index: FragmentBufferIndex.hashTable.rawValue)
    renderEncoder.setFragmentTexture(
      opaqueGeometryRenderer.blueNoise.texture(device: renderEncoder.device) ?? opaqueGeometryRenderer.sceneMeshWhiteTexture,
      index: TextureIndex.blueNoise.rawValue
    )
    renderEncoder.setFragmentTexture(
      opaqueGeometryTargets?.depth,
      index: TextureIndex.markerDepth.rawValue
    )

    let volumeWasDrawn = volumeAtlas.isContentReady && vertexCount > 0
    if volumeWasDrawn {
      if volumeSampleCounter != nil { renderEncoder.setVisibilityResultMode(.counting, offset: 0) }
      renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: self.vertexCount)
      if volumeSampleCounter != nil { renderEncoder.setVisibilityResultMode(.disabled, offset: 0) }
    }

    renderEncoder.popDebugGroup()

    if let filterSource, let pipelinePeripheralFilter {
      renderEncoder.endEncoding()
      renderPassDescriptor.visibilityResultBuffer = nil
      // Keep both depth attachments intact. Only the resolved volume color is replaced.
      renderPassDescriptor.colorAttachments[0].texture = drawable.colorTextures[0]
      renderPassDescriptor.colorAttachments[1].loadAction = .load
      renderPassDescriptor.depthAttachment.loadAction = .load
      guard let parameters = frameResources.rasterizationRateMapBuffer,
            let filtered = pipelinePeripheralFilter.encode(
              command: commandBuffer, pass: renderPassDescriptor, source: filterSource,
              viewports: viewports, parameters: parameters, configureViews: configureViews
            ) else {
        logger?.error("Failed to create peripheral filter encoder.")
        return .failed
      }
      renderEncoder = filtered
    }

    if let opaqueGeometryTargets {
      opaqueGeometryRenderer.composite(
        renderEncoder,
        colorTexture: opaqueGeometryTargets.color,
        depthTexture: opaqueGeometryTargets.depth
      )
      opaqueGeometryRenderer.drawMeasurementLabelsOnScreen(
        frame: opaqueGeometryTargets.frame,
        opaqueGeometryTargets.measurementLabels,
        renderEncoder: renderEncoder,
        drawable: drawable
      )
    }

    // Temporary test: overwrite final compositor depth with the same bounding-box
    // back faces used by the raycaster. Color and interaction depth are write-masked.
    renderEncoder.pushDebugGroup("Temporary Bounding Box Reprojection Depth")
    renderEncoder.setRenderPipelineState(pipelineStateBoundingBoxDepth)
    renderEncoder.setDepthStencilState(depthState)
    renderEncoder.setCullMode(.front)
    renderEncoder.setFrontFacing(.counterClockwise)
    renderEncoder.setViewports(viewports)
    uniformBufferVertex.bindVertex(to: renderEncoder, index: VertexBufferIndex.uniforms.rawValue)
    renderEncoder.setVertexBuffer(cubeBuffer, offset: 0, index: VertexBufferIndex.meshPositions.rawValue)
    renderEncoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
    renderEncoder.popDebugGroup()

    renderEncoder.endEncoding()

    // The immersive space can be suspended while this frame is being encoded.
    // Dropping an uncommitted command buffer is safe; submitting it after GPU
    // access has been revoked terminates the process on visionOS.
    guard !Task.isCancelled, layerRenderer.state == .running else { return .next }

    let screenshotBridge = runtimeAppModel.mcpRenderBridge
    let previewCapture = runtimeAppModel.renderPreviewCapture
    let preview = previewCapture.encode(from: drawable.colorTextures[0], on: commandBuffer,
                                        pagingComplete: screenshotPagingComplete && volumeWasDrawn)
    let mcpScreenshotRequest = screenshotBridge.screenshotRequest(pagingComplete: screenshotPagingComplete && volumeWasDrawn)
    var mcpScreenshotReadback: MetalPairedScreenshotReadback?
    var mcpScreenshotError: Error?
    if mcpScreenshotRequest != nil {
      do {
        guard let textureToClip = currentTextureToClipMatrices.first,
              let viewport = viewports.first else { throw MetalScreenshotError.positionBufferUnavailable }
        mcpScreenshotReadback = try MetalScreenshotEncoder.encodePairedReadback(
          color: drawable.colorTextures[0], depth: interactionDepthTexture, textureToClip: textureToClip,
          viewport: viewport, rateMap: rasterizationRateMap, commandBuffer: commandBuffer)
      } catch {
        mcpScreenshotError = error
      }
    }

    // Serialize the last permission check with scenePhase changes. Don't hold
    // the lock for GPU execution, only until Metal has scheduled the work.
    let qualityEyes = volumeSampleCounter != nil ? physicalViewSizes(drawable) : []
    guard !Task.isCancelled, layerRenderer.state == .running, drawable.state == .rendering,
          BorgVRVolumeEditGPUAvailability.submit(session: foregroundSession, {
            drawable.encodePresent(commandBuffer: commandBuffer)
            commandBuffer.commit()
            frame.endSubmission()
            commandBuffer.waitUntilScheduled()
          }) else {
      screenshotPagingComplete = false
      previewCapture.complete(preview, succeeded: false, pagingComplete: false)
      return .next
    }
    commandBuffer.waitUntilCompleted()

    if let error = commandBuffer.error as NSError? {
      screenshotPagingComplete = false
      previewCapture.complete(preview, succeeded: false, pagingComplete: false)
      if let id = mcpScreenshotRequest?.id {
        screenshotBridge.completeScreenshot(id: id)?.completion(.failure(error))
      }
      let submissionWasNotPermitted = error.domain == MTLCommandBufferErrorDomain &&
        error.code == MTLCommandBufferError.notPermitted.rawValue
      if submissionWasNotPermitted || Task.isCancelled || layerRenderer.state != .running {
        logger?.info("Render submission stopped because the immersive scene was suspended.")
        immersiveInteraction.updateVolumeInteractionDepthSnapshot(nil)
        return submissionWasNotPermitted ? .permissionDenied : .next
      }
      logger?.error("Render command failed: \(error.localizedDescription)")
      if let info = error.userInfo[MTLCommandBufferEncoderInfoErrorKey] {
        logger?.error("Encoder info: \(String(describing: info))")
      }
      return .failed
    }

    if commandBuffer.status == .completed, volumeWasDrawn, !reportedFirstVolumeFrame,
       !Task.isCancelled, layerRenderer.state == .running {
      reportedFirstVolumeFrame = true
      let runtimeAppModel = self.runtimeAppModel
      let datasetID = self.datasetID
      let requestID = datasetRequestID
      Task { @MainActor in
        runtimeAppModel.markDatasetRendererReady(uniqueID: datasetID, requestID: requestID)
      }
    }

    guard !Task.isCancelled, layerRenderer.state == .running,
          BorgVRVolumeEditGPUAvailability.foregroundSession == foregroundSession,
          borgARProvider.isTrackingRunning else {
      previewCapture.complete(preview, succeeded: false, pagingComplete: false)
      screenshotPagingComplete = false
      return .next
    }
    timer.recordCompletedFrame(commandBuffer)

    let missingBrickCount = readBackHashTable(commandBuffer: commandBuffer)
    if let volumeSampleCounter, let requestedQuality {
      let samples = volumeSampleCounter.contents().load(as: UInt64.self)
      let quality = layerRenderer.renderQuality.rawValue
      let gpuMS = (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000
      let valid = tracked && volumeWasDrawn && commandBuffer.status == .completed && missingBrickCount == 0
      let settings = qualitySettings
      runtimeAppModel.renderQualityProbe.withLock { probe in
        guard probe.target == requestedQuality else { return }
        probe.record(time: CACurrentMediaTime(), quality: quality, eyes: qualityEyes,
                     volumeSamples: samples, gpuMS: gpuMS, valid: valid, settings: settings)
      }
    }
    measureRayReuse(viewports, valid: tracked && volumeWasDrawn && commandBuffer.status == .completed,
                    missing: missingBrickCount > 0)
    screenshotPagingComplete = commandBuffer.status == .completed && volumeWasDrawn && missingBrickCount == 0
    previewCapture.complete(preview, succeeded: commandBuffer.status == .completed,
                            pagingComplete: screenshotPagingComplete)
    let z = lastOriginFromDevice.columns.2
    let completedFrame = screenshotBridge.recordFrame(
      eye: lastHeadPosition, forward: -SIMD3(z.x, z.y, z.z), worldToClip: currentWorldToClipMatrices
    )
    if screenshotPagingComplete, let id = mcpScreenshotRequest?.id, let request = screenshotBridge.completeScreenshot(id: id) {
      do {
        if let error = mcpScreenshotError { throw error }
        guard let readback = mcpScreenshotReadback else { throw MetalScreenshotError.readbackFailed }
        let png = try MetalScreenshotEncoder.pngImage(from: readback.color, maxWidth: request.maxWidth)
        let positions = readback.positionReadback?.positions()
        if let positions {
          screenshotBridge.screenshotCache.store(positions, id: request.id, renderedFrame: completedFrame)
        }
        request.completion(.success(BorgVRMCPImage(
          pngData: png.data,
          width: png.width,
          height: png.height,
          renderedFrame: completedFrame,
          screenshotID: positions == nil ? nil : request.id
        )))
      } catch {
        request.completion(.failure(error))
      }
    }

    immersiveInteraction.updateVolumeInteractionDepthSnapshot(
      VolumeInteractionDepthSnapshot(
        texture: interactionDepthTexture,
        textureToClip: currentTextureToClipMatrices,
        worldToClip: currentWorldToClipMatrices,
        worldFromVolume: lastModelMatrix,
        headPosition: lastHeadPosition,
        rasterizationRateMap: rasterizationRateMap
      )
    )

    updatePerformanceCounters()

    return .next
  }

  // MARK: Actual Loop

  /**
   The main render loop. Handles immersive space state transitions and repeatedly calls `renderFrame()`.
   */
  func renderLoop() async {
    defer {
      cancelSpeechGesture()
      runtimeAppModel.renderQualityProbe.withLock {
        if $0.target != nil { $0.stop("Render quality: renderer stopped.") }
      }
    }
    VisionRenderLoopLifecycle.run(
      layerState: { self.layerRenderer.state },
      waitForLayer: { self.layerRenderer.waitUntilRunning() },
      foregroundSession: { BorgVRVolumeEditGPUAvailability.foregroundSession },
      trackingRunning: {
        guard self.borgARProvider.isTrackingRunning else { return false }
        // On wake the provider can be running before the first pose is available.
        // Probe only during recovery, never on the steady-state rendering path.
        return !self.waitingForDevicePose || self.borgARProvider.deviceAnchor(at: LayerRenderer.Clock().now) != nil
      },
      renderFrame: { session in autoreleasepool { self.renderFrame(foregroundSession: session) } },
      stateChanged: { state in
        if state != .running {
          self.runtimeAppModel.renderQualityProbe.withLock {
            if $0.target != nil { $0.stop("Render quality: renderer paused.") }
          }
          self.cancelSpeechGesture()
          self.waitingForDevicePose = true
          self.screenshotPagingComplete = false
          self.immersiveInteraction.updateVolumeInteractionDepthSnapshot(nil)
        } else {
          self.timer.reset()
          // A reset starts in .normal, so no recovery callback is pending.
          self.activeOversampling = self.initialOversampling
        }
        Task { @MainActor in
          switch state {
            case .invalidated:
              runtimeAppModel.immersiveSpaceWasClosedBySystem(reason: "compositor layer invalidated")
            case .paused:
              if runtimeAppModel.immersiveSpaceState != .closed {
                runtimeAppModel.immersiveSpaceState = .inTransition
              }
            case .running:
              runtimeAppModel.markImmersiveSpaceOpened()
            @unknown default:
              break
          }
        }
      },
      frameFailed: {
        Task { @MainActor in runtimeAppModel.renderLoopFailed() }
      }
    )
  }

  private func cancelSpeechGesture() {
    if let speechHandler, let event = speechGesture.reset() {
      Task { @MainActor in speechHandler(event) }
    }
  }
}



// MARK: - Render-loop startup

// MARK: - LayerRenderer.Clock.Instant.Duration Extension

/**
 An extension on `LayerRenderer.Clock.Instant.Duration` that provides a computed
 property to convert the duration into a `TimeInterval`.

 The conversion accounts for the attoseconds and seconds components of the
 duration.
 */
extension LayerRenderer.Clock.Instant.Duration {
  var timeInterval: TimeInterval {
    let nanoseconds = TimeInterval(components.attoseconds / 1_000_000_000)
    return TimeInterval(components.seconds) + (nanoseconds /
                                               TimeInterval(NSEC_PER_SEC))
  }
}

// MARK: - VisionVolumeRendererTaskExecutor

/**
 A task executor for rendering tasks that executes jobs on a dedicated serial
 dispatch queue.

 This executor conforms to the `TaskExecutor` protocol and is used to run
 rendering jobs on a high-priority, user-interactive queue.
 */
final class VisionVolumeRendererTaskExecutor: TaskExecutor {
  /// A serial dispatch queue dedicated to rendering tasks.
  private let queue = DispatchQueue(label: "RenderThreadQueue", qos: .userInteractive)

  /**
   Enqueues a job for execution on the render thread.

   - Parameter job: The unowned job to be executed.
   */
  func enqueue(_ job: UnownedJob) {
    queue.async {
      job.runSynchronously(on: self.asUnownedSerialExecutor())
    }
  }

  /**
   Converts the current executor into an unowned serial task executor.

   - Returns: An `UnownedTaskExecutor` that wraps this executor.
   */
  func asUnownedSerialExecutor() -> UnownedTaskExecutor {
    return UnownedTaskExecutor(ordinary: self)
  }

  /// A shared singleton instance of `VisionVolumeRendererTaskExecutor`.
  static var shared: VisionVolumeRendererTaskExecutor = VisionVolumeRendererTaskExecutor()
}

// MARK: - VisionVolumeRenderer Extension for AR Session and Render Loop

/**
 An extension on `VisionVolumeRenderer` that provides methods for starting the AR session and
 the render loop.
 */
extension VisionVolumeRenderer {
  /**
   Starts the render loop for the renderer.

   This method creates a rendering task using the shared
   `VisionVolumeRendererTaskExecutor`. It performs the following:
   - Instantiates a `VisionVolumeRenderer` with the provided parameters.
   - Initializes performance tracking.
   - Starts the AR session.
   - Begins the render loop.

   - Parameters:
   - layerRenderer: The layer renderer instance used for rendering.
   - runtimeAppModel: The shared application model.
   - appSetings: The application settings.
   - sharedAppModel: The parameters used for rendering.
   - timer: A GPU frame timer with a completion-time fallback.
   - dataset: The dataset to be rendered.
   */
  @MainActor
  static func startRenderLoop(_ layerRenderer: LayerRenderer,
                              session: VisionBorgVRSession,
                              timer: GPUFrameTimer,
                              dataset: BORGVRDatasetProtocol,
                              datasetID: String,
                              immersiveInteraction: ImmersiveInteraction,
                              speechGesture: VisionSpeechGesture.Handler?,
                              logger: LoggerBase? = nil) {
    let runtimeAppModel = session.runtimeState
    guard case .opening(let activeDataset, let requestID) = runtimeAppModel.datasetSessionState,
          activeDataset.uniqueId == datasetID else { return }
    let initialFrameSnapshot = session.currentFrameSnapshot()
    let mixedImmersion = runtimeAppModel.mixedImmersionStyle
    let progress = VolumeLoadingProgress()
    runtimeAppModel.setDatasetBufferingPhase(.volume(progress), requestID: requestID)
    runtimeAppModel.renderTask?.cancel()
    runtimeAppModel.renderTask = Task(executorPreference: VisionVolumeRendererTaskExecutor.shared) {
      do {
        guard !Task.isCancelled else { return }
        let renderer = try VisionVolumeRenderer(
          layerRenderer,
          session: session,
          timer: timer,
          dataset: dataset,
          datasetID: datasetID,
          requestID: requestID,
          progress: progress,
          initialFrameSnapshot: initialFrameSnapshot,
          mixedImmersion: mixedImmersion,
          immersiveInteraction: immersiveInteraction,
          logger: logger
        )

        guard !Task.isCancelled else { return }
        await runtimeAppModel.setDatasetBufferingPhase(.preparingRenderer, requestID: requestID)
        await renderer.initRenderLoop(speechHandler: speechGesture)
        guard !Task.isCancelled else { return }
        await runtimeAppModel.setDatasetBufferingPhase(.renderingFirstFrame, requestID: requestID)
        await renderer.renderLoop()
      } catch {
        guard !Task.isCancelled else { return }
        logger?.error("Failed to start render loop: \(error)")
        await runtimeAppModel.renderLoopFailed(requestID: requestID)
      }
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
