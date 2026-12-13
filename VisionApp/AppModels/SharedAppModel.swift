import BorgVRTF2D
import Foundation
import Metal
import RealityKit

enum ScreenViewPresentation {
  static let sharedColor = SIMD4<Float>(0.05, 0.85, 1, 1)

  static func color(for participant: BorgVRSharePlayParticipant) -> SIMD4<Float> {
    participant.info.sharesScreenView ? sharedColor : detachedColor(for: participant.id)
  }

  static func detachedColor(for participantID: UUID) -> SIMD4<Float> {
    var hash: UInt32 = 2_166_136_261
    withUnsafeBytes(of: participantID.uuid) { bytes in
      for byte in bytes {
        hash = (hash ^ UInt32(byte)) &* 16_777_619
      }
    }

    let hue = Float(hash % 360) / 360
    let sector = hue * 6
    let index = Int(floor(sector)) % 6
    let fraction = sector - floor(sector)
    let saturation: Float = 0.72
    let minimum = 1 - saturation
    let rising = minimum + saturation * fraction
    let falling = 1 - saturation * fraction
    let rgb: SIMD3<Float>
    switch index {
      case 0: rgb = SIMD3<Float>(1, rising, minimum)
      case 1: rgb = SIMD3<Float>(falling, 1, minimum)
      case 2: rgb = SIMD3<Float>(minimum, 1, rising)
      case 3: rgb = SIMD3<Float>(minimum, falling, 1)
      case 4: rgb = SIMD3<Float>(rising, minimum, 1)
      default: rgb = SIMD3<Float>(1, minimum, falling)
    }
    return SIMD4<Float>(rgb, 1)
  }
}

// MARK: - SharedAppModel

struct VisionSharePlayTransformUpdate {
  let datasetID: String
  let anchorID: UUID
  let revision: UInt64
  let modelTransform: Transform
  let lastModelTransform: Transform
}

/**
 Contains all collaborative state that must be synchronized across multiple instances of the app in
 multi-user scenarios. It provides serialization and deserialization logic for network synchronization,
 ensuring that shared data is consistent between devices. Use this model for any state that belongs
 to the shared workspace, rather than a single user or device.
*/
@Observable
class SharedAppModel {
  static let maximumTransferFunctionCount = 4
  static func saturatedStrokeColor(preservingHueOf color: SIMD4<Float>) -> SIMD4<Float> {
    let maximum = max(color.x, color.y, color.z)
    let minimum = min(color.x, color.y, color.z)
    let delta = maximum - minimum
    let hue: Float
    if delta <= 0.000_001 {
      hue = 0
    } else if maximum == color.x {
      hue = (color.y - color.z) / delta / 6
    } else if maximum == color.y {
      hue = ((color.z - color.x) / delta + 2) / 6
    } else {
      hue = ((color.x - color.y) / delta + 4) / 6
    }

    let wrappedHue = hue - floor(hue)
    let sector = wrappedHue * 6
    let index = Int(floor(sector)) % 6
    let fraction = sector - floor(sector)
    let rgb: SIMD3<Float>
    switch index {
      case 0: rgb = SIMD3<Float>(1, fraction, 0)
      case 1: rgb = SIMD3<Float>(1 - fraction, 1, 0)
      case 2: rgb = SIMD3<Float>(0, 1, fraction)
      case 3: rgb = SIMD3<Float>(0, 1 - fraction, 1)
      case 4: rgb = SIMD3<Float>(fraction, 0, 1)
      default: rgb = SIMD3<Float>(1, 0, 1 - fraction)
    }
    return SIMD4<Float>(rgb, 1)
  }

  /// Current world transformation matrix.
  var originFromWorldAnchorMatrix: simd_float4x4
  /// Latest tracked head transform in the immersive-space origin.
  @ObservationIgnored private var originFromHeadMatrix: simd_float4x4
  @ObservationIgnored private var hasValidHeadPose: Bool
  @ObservationIgnored private var pendingSpatialViewState: DatasetSpatialViewState?
  @ObservationIgnored private var currentSpatialAnchorID: UUID?
  @ObservationIgnored private var pendingVisionSharePlayTransform: VisionSharePlayTransformUpdate?
  /// Current model transform.
  var modelTransform: Transform
  /// Last model transform.
  var lastModelTransform: Transform

  /// Minimum clipping bounds.
  var clipMin: SIMD3<Float>
  /// Maximum clipping bounds.
  var clipMax: SIMD3<Float>
  /// last translationvector used when the previous event ended
  var lastTranslationClipping: SIMD3<Float>

  /// One independently editable 1D transfer function per volume component.
  let transferFunctions: [TransferFunction1D]
  var transferFunctions2D = Array(repeating: TransferFunction2D.initial, count: 4)
  private(set) var componentCount: Int
  func transferFunction(channel: Int) -> TransferFunction1D {
    transferFunctions[min(max(channel, 0), componentCount - 1)]
  }
  var activeTransferFunctions: ArraySlice<TransferFunction1D> {
    transferFunctions.prefix(componentCount)
  }

  /// Normalized isovalue between 0.0 and 1.0.
  var normIsoValue: Float
  /// Computed isovalue in data units.
  var isoValue: Float {
    return normIsoValue * Float(maxValue) / Float(rangeMax)
  }

  /// The selected rendering mode.
  var renderMode: RenderMode
  /// Flag to show or hide bricks.
  var brickVis: Bool
  var brickVisResident = true
  var brickVisEmpty = true
  var brickVisMissing = true
  var brickVisualizationMask: UInt32 {
    (brickVisResident ? 1 : 0) | (brickVisEmpty ? 2 : 0) | (brickVisMissing ? 4 : 0)
  }
  /// Directional light in view space.
  var lightDirection: SIMD3<Float>
  /// Ambient, diffuse, and specular light colors.
  var ambientLightColor: SIMD3<Float>
  var diffuseLightColor: SIMD3<Float>
  var specularLightColor: SIMD3<Float>
  /// Minimum data value for ISO and TF mapping (presently unused).
  var minValue: Int = 0
  /// Maximum data value for ISO and TFmapping.
  var maxValue: Int = 1
  /// Maximum range value for scaling isovalue.
  var rangeMax: Int = 1
  private(set) var componentRanges = [BORGVRComponentRange(minValue: 0, maxValue: 1)]
  var transferBiases: SIMD4<Float> {
    var result = SIMD4<Float>(repeating: 1)
    for channel in 0..<min(componentCount, 4) {
      result[channel] = transferFunctions[channel].textureBias
    }
    return result
  }
  /// A flag indicating that the atas should be emptied
  var purgeAtlas: Bool
  /// Opaque markers placed in normalized dataset coordinates.
  var volumeMarkers: [VolumeMarker]
  var sceneMeshAssets: [UUID: SceneMeshAsset]
  var sceneMeshInstances: [SceneMeshInstance]
  var objectsHidden: Bool
  var selectedSceneMeshInstanceID: UUID?
  /// Local object catalog selection and optional accessory placement request. Neither is synchronized.
  var selectedSceneObjectPrototype: SceneObjectPrototype
  var armedSceneObjectPrototype: SceneObjectPrototype?
  /// Locally selected markers. These are intentionally not synchronized.
  var selectedVolumeMarkerIDs: Set<UUID>
  /// Primary local marker used for direct manipulation.
  var selectedVolumeMarkerID: UUID? {
    didSet {
      guard let selectedVolumeMarkerID else {
        selectedVolumeMarkerIDs.removeAll()
        return
      }
      if !selectedVolumeMarkerIDs.contains(selectedVolumeMarkerID) {
        selectedVolumeMarkerIDs = [selectedVolumeMarkerID]
      }
    }
  }
  /// Short-lived tool-tip previews received from other SharePlay participants.
  var remoteSpatialToolPreviews: [UUID: [SpatialToolPreview]]
  /// Participants announced in the current SharePlay session.
  var sharePlayParticipants: [BorgVRSharePlayParticipant]
  /// Shared camera used by all iOS and macOS participants.
  var screenSharePlayViewState: BorgVRScreenViewState?
  /// Private cameras of iOS and macOS participants that left shared-view synchronization.
  var detachedScreenSharePlayViewStates: [UUID: BorgVRScreenViewState]
  /// Whether spatial labels are shown above shared and detached screen views.
  var screenViewNamesVisible: Bool
  /// Local-only pinch state for the shared screen camera visualization.
  var screenViewInteractionActive: Bool
  /// Radius used for markers created locally during the current dataset session.
  var defaultVolumeMarkerRadius: Float
  /// Direction visibility used for sphere markers created later in this session.
  var defaultVolumeMarkerShowsDirection: Bool
  /// Radius used for stylus strokes; intentionally independent from sphere markers.
  var defaultVolumeStrokeRadius: Float
  /// Color used for stylus strokes; locally adjustable without changing sphere markers.
  var defaultVolumeStrokeColor: SIMD4<Float>
  /// Measurements placed in normalized dataset coordinates.
  @ObservationIgnored private let volumeMeasurementsLock = NSLock()
  @ObservationIgnored private var storedVolumeMeasurements: [VolumeMeasurement] = []
  var volumeMeasurements: [VolumeMeasurement] {
    get {
      access(keyPath: \.volumeMeasurements)
      volumeMeasurementsLock.lock()
      defer { volumeMeasurementsLock.unlock() }
      return storedVolumeMeasurements
    }
    set {
      withMutation(keyPath: \.volumeMeasurements) {
        volumeMeasurementsLock.lock()
        storedVolumeMeasurements = newValue
        volumeMeasurementsLock.unlock()
      }
    }
  }
  var measurementsHidden: Bool
  /// Measurement type used when the next measurement is created.
  var measurementKind: VolumeMeasurementKind
  /// Locally selected measurement and control point.
  var selectedVolumeMeasurementID: UUID?
  var selectedVolumeMeasurementPointID: UUID?

  // Initialize after self is fully initialized to avoid using self too early.
  private var groupActivityHelper: GroupActivityHelper?

  /**
   Default initializer sets up placeholders, then calls `reset` and `updateRanges`
   to apply actual default parameters.
   */
  init() {
    originFromWorldAnchorMatrix = matrix_identity_float4x4
    originFromHeadMatrix = matrix_identity_float4x4
    hasValidHeadPose = false
    pendingSpatialViewState = nil
    currentSpatialAnchorID = nil
    pendingVisionSharePlayTransform = nil
    modelTransform = .init()
    lastModelTransform = .init()
    clipMin = .zero
    clipMax = .zero
    lastTranslationClipping = .zero
    transferFunctions = (0..<Self.maximumTransferFunctionCount).map { _ in TransferFunction1D() }
    componentCount = 1
    normIsoValue = 0
    renderMode = .transferFunction1D
    brickVis = false
    lightDirection = BorgVRLightingState.default.direction
    ambientLightColor = BorgVRLightingState.default.ambientColor
    diffuseLightColor = BorgVRLightingState.default.diffuseColor
    specularLightColor = BorgVRLightingState.default.specularColor
    purgeAtlas = false
    volumeMarkers = []
    sceneMeshAssets = [:]
    sceneMeshInstances = []
    objectsHidden = false
    selectedSceneObjectPrototype = .sphere
    armedSceneObjectPrototype = nil
    selectedSceneMeshInstanceID = nil
    selectedVolumeMarkerIDs = []
    selectedVolumeMarkerID = nil
    remoteSpatialToolPreviews = [:]
    sharePlayParticipants = []
    screenSharePlayViewState = nil
    detachedScreenSharePlayViewStates = [:]
    screenViewNamesVisible = true
    screenViewInteractionActive = false
    defaultVolumeMarkerRadius = VolumeMarkerRadius.sphereDefault
    defaultVolumeMarkerShowsDirection = false
    defaultVolumeStrokeRadius = VolumeMarkerRadius.strokeDefault
    defaultVolumeStrokeColor = SIMD4<Float>(1, 0, 0, 1)
    storedVolumeMeasurements = []
    measurementsHidden = false
    measurementKind = .length
    selectedVolumeMeasurementID = nil
    selectedVolumeMeasurementPointID = nil
    groupActivityHelper = GroupActivityHelper(self)

    reset()
    refreshSceneMeshCatalog()
    updateRanges(minValue: 0, maxValue: 1, rangeMax: 1)
  }

  func configureGroupActivities(runtimeAppModel: RuntimeAppModel, storedAppModel: StoredAppModel) async {
    await groupActivityHelper?.configureSession(
      runtimeAppModel: runtimeAppModel,
      storedAppModel: storedAppModel
    )
  }

  func synchronize(kind: UpdateKind) {
    groupActivityHelper?.synchronize(kind: kind)
  }

  @MainActor
  func resumePendingDatasetLoad() {
    groupActivityHelper?.resumePendingDatasetLoad()
  }

  func flushSynchronization() {
    groupActivityHelper?.flushSynchronization()
  }

  func synchronizeMarkers() {
    groupActivityHelper?.synchronizeMarkers()
  }

  func synchronizeMeasurements() {
    groupActivityHelper?.synchronizeMeasurements()
  }

  func synchronizeScreenView() {
    guard let screenSharePlayViewState else { return }
    groupActivityHelper?.synchronizeScreenView(screenSharePlayViewState)
  }

  func sharePlayDisplayNameChanged() {
    groupActivityHelper?.participantInfoChanged()
  }

  func synchronizeSpatialToolPreviews(
    points: [VolumeMarkerPoint],
    color: SIMD4<Float>
  ) {
    groupActivityHelper?.synchronizeSpatialToolPreviews(points: points, color: color)
  }

  func updateRemoteSpatialToolPreviews(
    _ previews: [SpatialToolPreview],
    participantID: UUID
  ) {
    remoteSpatialToolPreviews[participantID] = previews
  }

  func activeRemoteSpatialToolPreviews() -> [SpatialToolPreview] {
    remoteSpatialToolPreviews.values.flatMap { $0.filter(\.isActive) }
  }

  func clearRemoteSpatialToolPreviews() {
    remoteSpatialToolPreviews.removeAll()
  }

  func nextVolumeMarkerName(for kind: VolumeMarkerKind = .sphere) -> String {
    let baseName = switch kind {
      case .sphere: String(localized: "Marker")
      case .stroke: String(localized: "Stroke")
    }
    let usedNames = Set(volumeMarkers.map(\.name))
    var markerIndex = volumeMarkers.count(where: { $0.kind == kind }) + 1
    while usedNames.contains("\(baseName) \(markerIndex)") {
      markerIndex += 1
    }
    return "\(baseName) \(markerIndex)"
  }

  @MainActor func leaveGroupActivity() {
    groupActivityHelper?.leaveGroupActivity()
  }

  @MainActor func takeOverSharePlayHostRole() {
    groupActivityHelper?.takeOverHostRole()
  }

  @MainActor func ignoreSharePlayHostDeparture() {
    groupActivityHelper?.ignoreHostDeparture()
  }

  @MainActor var isInGroupSession: Bool {
    groupActivityHelper?.isInGroupSession ?? false
  }

  @MainActor func markLocalActivityStarter() {
    groupActivityHelper?.markLocalActivityStarter()
  }

  @MainActor func shutdownGroupsession() async {
    await groupActivityHelper?.shutdownGroupsession()
  }

  func openSharedView() {
    Task { @MainActor in
      await groupActivityHelper?.sendInitialData()
    }
  }

  func datasetRendererDidLoad() {
    Task { @MainActor in
      groupActivityHelper?.datasetRendererDidLoad()
    }
  }

  /**
   Updates the min/max/range values and applies them to the transfer function.

   - Parameters:
   - minValue: The new minimum data value.
   - maxValue: The new maximum data value.
   - rangeMax: The overall maximum range value.
   */
  func updateRanges(minValue: Int,
                    maxValue: Int,
                    rangeMax: Int,
                    componentCount: Int = 1,
                    componentRanges: [BORGVRComponentRange]? = nil) {
    self.minValue = minValue
    self.maxValue = maxValue
    self.rangeMax = rangeMax
    self.componentCount = min(max(componentCount, 1), Self.maximumTransferFunctionCount)
    self.componentRanges = normalizedComponentRanges(componentRanges)
    updateTransferFunctionRanges()
  }

  func loadTransferFunction(from url: URL, channel: Int = 0) throws {
    let transferFunction = transferFunction(channel: channel)
    try transferFunction.load(from: url)
    let range = componentRange(for: channel)
    transferFunction.updateRanges(
      minValue: range.minValue,
      maxValue: range.maxValue,
      rangeMax: rangeMax
    )
  }

  func loadTransferFunction(from data: Data, channel: Int = 0) throws {
    let transferFunction = transferFunction(channel: channel)
    try transferFunction.load(from: data)
    let range = componentRange(for: channel)
    transferFunction.updateRanges(
      minValue: range.minValue,
      maxValue: range.maxValue,
      rangeMax: rangeMax
    )
  }

  func saveDatasetTransferFunctions(to urls: [URL], description: String = "") throws {
    if renderMode.is2D {
      try DatasetTransferFunctionStorage.save2D(transferFunctions2D.prefix(componentCount), to: urls)
    } else {
      guard urls.allSatisfy({ $0.pathExtension != "tf2d" }) else { throw CocoaError(.fileWriteInvalidFileName) }
      try DatasetTransferFunctionStorage.save(Array(activeTransferFunctions), to: urls, description: description)
    }
  }

  func saveDatasetTransferFunctions(to baseURL: URL, description: String = "") throws {
    try saveDatasetTransferFunctions(to: DatasetTransferFunctionStorage.fileURLs(
      baseURL: baseURL, componentCount: componentCount, twoDimensional: renderMode.is2D), description: description)
  }

  @discardableResult
  func loadDatasetTransferFunctions(from baseURL: URL) throws -> Bool {
    let loaded = try DatasetTransferFunctionStorage.load(Array(activeTransferFunctions), from:
      DatasetTransferFunctionStorage.fileURLs(baseURL: baseURL, componentCount: componentCount))
    if loaded { updateTransferFunctionRanges() }
    let loaded2D = try DatasetTransferFunctionStorage.load2D(
      &transferFunctions2D, from: baseURL, componentCount: componentCount)
    return loaded || loaded2D
  }

  @MainActor
  func loadAutomaticallyManagedDatasetState(
    datasetID: String,
    physicalExtent: SIMD3<Float>,
    storedAppModel: StoredAppModel,
    brush: VolumeBrushModel,
    logger: LoggerBase
  ) {
    if storedAppModel.autoloadRenderState,
       let url = DatasetStateStorage.viewStateFileURL(datasetID: datasetID, logger: logger) {
      do {
        if FileManager.default.fileExists(atPath: url.path) {
          applyDatasetViewState(
            try DatasetStateStorage.loadViewState(datasetID: datasetID, from: url)
          )
        }
        try loadPanelParameters(beside: url, brush: brush)
      } catch {
        logger.warning("Automatically loading dataset state failed: \(error.localizedDescription)")
      }
    }

    if storedAppModel.autoloadObjects,
       let url = DatasetStateStorage.objectFileURL(datasetID: datasetID, logger: logger),
       FileManager.default.fileExists(atPath: url.path) {
      do {
        let contents = try DatasetStateStorage.loadObjects(datasetID: datasetID, from: url)
        volumeMarkers = contents.markers
        replaceSceneMeshInstances(contents.meshInstances)
      } catch {
        logger.warning("Automatically loading objects failed: \(error.localizedDescription)")
      }
    }

    if storedAppModel.autoloadMeasurements,
       let url = DatasetStateStorage.measurementFileURL(datasetID: datasetID, logger: logger),
       FileManager.default.fileExists(atPath: url.path) {
      do {
        volumeMeasurements = try DatasetStateStorage.loadMeasurements(
          datasetID: datasetID,
          physicalExtent: physicalExtent,
          from: url
        )
      } catch {
        logger.warning("Automatically loading measurements failed: \(error.localizedDescription)")
      }
    }
  }

  @MainActor
  func saveAutomaticallyManagedDatasetState(
    datasetID: String,
    storedAppModel: StoredAppModel,
    brush: VolumeBrushModel,
    logger: LoggerBase
  ) {
    if storedAppModel.autoloadRenderState,
       let url = DatasetStateStorage.viewStateFileURL(datasetID: datasetID, logger: logger) {
      do {
        let state = try makeDatasetViewState(datasetID: datasetID)
        try DatasetStateStorage.saveViewState(
          state,
          to: url
        )
        try PanelParameterStorage.saveDataset(common: state.common, brush: brush, beside: url)
      } catch {
        logger.warning("Automatically saving dataset state failed: \(error.localizedDescription)")
      }
    }

    if storedAppModel.autoloadObjects,
       let url = DatasetStateStorage.objectFileURL(datasetID: datasetID, logger: logger) {
      do {
        if volumeMarkers.isEmpty && sceneMeshInstances.isEmpty {
          try DatasetStateStorage.removeFileIfPresent(at: url)
        } else {
          try DatasetStateStorage.saveObjects(
            datasetID: datasetID,
            markers: volumeMarkers,
            meshInstances: sceneMeshInstances,
            to: url
          )
        }
      } catch {
        logger.warning("Automatically saving objects failed: \(error.localizedDescription)")
      }
    }

    if storedAppModel.autoloadMeasurements,
       let url = DatasetStateStorage.measurementFileURL(datasetID: datasetID, logger: logger) {
      do {
        let measurements = volumeMeasurementsSnapshot().filter { !$0.points.isEmpty }
        if measurements.isEmpty {
          try DatasetStateStorage.removeFileIfPresent(at: url)
        } else {
          try DatasetStateStorage.saveMeasurements(
            datasetID: datasetID,
            measurements: measurements,
            to: url
          )
        }
      } catch {
        logger.warning("Automatically saving measurements failed: \(error.localizedDescription)")
      }
    }
  }

  func loadTransform(from url: URL) throws {
    let transform = try Transform.load(from:url)
    self.modelTransform = transform
    self.lastModelTransform = transform
  }

  func updateSpatialReference(
    originFromHead: simd_float4x4,
    originFromWorldAnchor: simd_float4x4,
    worldAnchorID: UUID?
  ) {
    guard originFromHead.isFiniteAffine, originFromWorldAnchor.isFiniteAffine else { return }
    originFromHeadMatrix = originFromHead
    originFromWorldAnchorMatrix = originFromWorldAnchor
    currentSpatialAnchorID = worldAnchorID
    hasValidHeadPose = true

    if let pendingVisionSharePlayTransform {
      guard pendingVisionSharePlayTransform.anchorID == worldAnchorID else { return }
      applyVisionSharePlayTransform(pendingVisionSharePlayTransform)
      self.pendingVisionSharePlayTransform = nil
      pendingSpatialViewState = nil
      return
    }

    guard let pendingSpatialViewState else { return }
    #if !targetEnvironment(simulator)
    // The first compositor frames can arrive before ARKit has activated the local
    // WorldAnchor. Applying the saved pose against identity here would bake in a
    // second offset once the real anchor appears a few frames later.
    guard worldAnchorID != nil else { return }
    #endif
    let worldAnchorFromDataset = simd_inverse(originFromWorldAnchor) *
      originFromHead * pendingSpatialViewState.headFromDataset
    guard worldAnchorFromDataset.isFiniteAffine else { return }
    let transform = Transform(matrix: worldAnchorFromDataset)
    modelTransform = transform
    lastModelTransform = transform
    self.pendingSpatialViewState = nil
  }

  func makeDatasetViewState(datasetID: String) throws -> DatasetViewState {
    guard hasValidHeadPose else {
      throw DatasetViewStateDocumentError.spatialPoseUnavailable
    }
    #if !targetEnvironment(simulator)
    guard currentSpatialAnchorID != nil else {
      throw DatasetViewStateDocumentError.spatialPoseUnavailable
    }
    #endif
    let originFromDataset = originFromWorldAnchorMatrix * modelTransform.matrix
    let headFromDataset = simd_inverse(originFromHeadMatrix) * originFromDataset
    guard headFromDataset.isFiniteAffine else {
      throw DatasetViewStateDocumentError.invalidState
    }
    return DatasetViewState(
      datasetID: datasetID,
      common: DatasetViewCommonState(
        renderMode: renderMode,
        normalizedIsoValue: normIsoValue,
        clipMin: clipMin,
        clipMax: clipMax,
        lighting: BorgVRLightingState(
          direction: lightDirection,
          ambientColor: ambientLightColor,
          diffuseColor: diffuseLightColor,
          specularColor: specularLightColor
        )
      ),
      screenView: nil,
      spatialView: DatasetSpatialViewState(headFromDataset: headFromDataset)
    )
  }

  func applyDatasetViewState(_ state: DatasetViewState) {
    renderMode = state.common.renderMode
    normIsoValue = state.common.normalizedIsoValue
    clipMin = state.common.clipMin
    clipMax = state.common.clipMax
    lastTranslationClipping = Self.translation(
      fromClipMin: state.common.clipMin,
      clipMax: state.common.clipMax
    )
    applyLightingState(state.common.lighting)
    if let spatialView = state.spatialView {
      pendingSpatialViewState = spatialView
      if hasValidHeadPose {
        updateSpatialReference(
          originFromHead: originFromHeadMatrix,
          originFromWorldAnchor: originFromWorldAnchorMatrix,
          worldAnchorID: currentSpatialAnchorID
        )
      }
    }
  }

  @discardableResult
  @MainActor
  private func loadPanelParameters(beside url: URL, brush: VolumeBrushModel) throws -> Bool {
    let parameters = try PanelParameterStorage.loadDataset(beside: url)
    try parameters.brush?.apply(to: brush)
    if let lighting = parameters.lighting { applyLightingState(lighting.state) }
    if let iso = parameters.iso { normIsoValue = iso.value }
    return !parameters.isEmpty
  }

  @discardableResult
  @MainActor
  func restoreSavedDatasetState(
    datasetID: String,
    physicalExtent: SIMD3<Float>,
    channelInterpretation: BORGVRChannelInterpretation,
    brush: VolumeBrushModel,
    logger: LoggerBase
  ) throws -> Bool {
    var restored = false
    let documentsDirectory = FileManager.default.urls(
      for: .documentDirectory,
      in: .userDomainMask
    ).first

    if channelInterpretation == .independentChannels, let url = documentsDirectory?
      .appendingPathComponent(datasetID)
      .appendingPathExtension("tf1d") {
      restored = try loadDatasetTransferFunctions(from: url)
    }
    if let url = DatasetStateStorage.viewStateFileURL(datasetID: datasetID, logger: logger) {
      if FileManager.default.fileExists(atPath: url.path) {
        applyDatasetViewState(try DatasetStateStorage.loadViewState(datasetID: datasetID, from: url))
        restored = true
      }
      if try loadPanelParameters(beside: url, brush: brush) { restored = true }
    }
    if let url = DatasetStateStorage.objectFileURL(datasetID: datasetID, logger: logger),
       FileManager.default.fileExists(atPath: url.path) {
      let contents = try DatasetStateStorage.loadObjects(datasetID: datasetID, from: url)
      volumeMarkers = contents.markers
      replaceSceneMeshInstances(contents.meshInstances)
      restored = true
    }
    if let url = DatasetStateStorage.measurementFileURL(datasetID: datasetID, logger: logger),
       FileManager.default.fileExists(atPath: url.path) {
      volumeMeasurements = try DatasetStateStorage.loadMeasurements(
        datasetID: datasetID,
        physicalExtent: physicalExtent,
        from: url
      )
      restored = true
    }
    return restored
  }

  /**
   Resets all rendering parameters to default values.

   - Transforms are reset to identity.
   - Clipping bounds set to full volume.
   - Transfer function reset.
   - Isovalue set to 0.1.
   - Render mode set to `.transferFunction1D`.
   - Brick visibility disabled.
   */
  func reset() {
    resetModel()
    resetClipBoundsToVolume()
    transferFunctions2D = Array(repeating: .initial, count: transferFunctions.count)
    for transferFunction in transferFunctions {
      transferFunction.reset()
    }
    resetIsoValue()
    renderMode = .transferFunction1D
    brickVis = false
    applyLightingState(.default)
    purgeAtlas = false
    volumeMarkers = []
    sceneMeshInstances = []
    selectedSceneObjectPrototype = .sphere
    armedSceneObjectPrototype = nil
    selectedSceneMeshInstanceID = nil
    selectedVolumeMarkerID = nil
    remoteSpatialToolPreviews = [:]
    screenViewInteractionActive = false
    defaultVolumeMarkerRadius = VolumeMarkerRadius.sphereDefault
    defaultVolumeMarkerShowsDirection = false
    defaultVolumeStrokeRadius = VolumeMarkerRadius.strokeDefault
    defaultVolumeStrokeColor = SIMD4<Float>(1, 0, 0, 1)
    volumeMeasurements = []
    selectedVolumeMeasurementID = nil
    selectedVolumeMeasurementPointID = nil
    hasValidHeadPose = false
    pendingSpatialViewState = nil
    currentSpatialAnchorID = nil
    pendingVisionSharePlayTransform = nil
  }

  func resetModel() {
    let defaultTranslation = SIMD3<Float>(-0.5, 0.0, -1.0)
    let defaultScale = SIMD3<Float>(1, 1, 1)
    let defaultRotation: simd_quatf = simd_quatf(.identity)
    let defaultTransform = Transform(
      scale: defaultScale,
      rotation: defaultRotation,
      translation: defaultTranslation
    )
    originFromWorldAnchorMatrix = matrix_identity_float4x4
    modelTransform = defaultTransform
    lastModelTransform = defaultTransform
  }

  func setVolumeMarkerSelection(_ ids: Set<UUID>, primary: UUID? = nil) {
    let availableIDs = Set(volumeMarkers.map(\.id))
    let validIDs = ids.intersection(availableIDs)
    selectedVolumeMarkerIDs = validIDs
    selectedVolumeMarkerID = primary.flatMap { validIDs.contains($0) ? $0 : nil }
      ?? selectedVolumeMarkerID.flatMap { validIDs.contains($0) ? $0 : nil }
      ?? volumeMarkers.first(where: { validIDs.contains($0.id) })?.id
  }

  func clearVolumeMarkerSelection() {
    selectedVolumeMarkerID = nil
  }

  func registerSceneMeshAsset(_ asset: SceneMeshAsset, persist: Bool = true) throws {
    sceneMeshAssets[asset.id] = asset
    if persist {
      try SceneMeshAssetCatalog.store(asset)
    }
  }

  func refreshSceneMeshCatalog() {
    let documentsURLs = FileManager.default.urls(
      for: .documentDirectory,
      in: .userDomainMask
    )
    for asset in SceneMeshAssetCatalog.allAssets(
      additionalDirectoryURLs: documentsURLs
    ) {
      sceneMeshAssets[asset.id] = asset
    }
    validateSelectedSceneObjectPrototype()
  }

  @discardableResult
  func validateSelectedSceneObjectPrototype() -> SceneObjectPrototype {
    guard case .mesh(let assetID) = selectedSceneObjectPrototype else {
      return selectedSceneObjectPrototype
    }
    if sceneMeshAssets[assetID] == nil,
       let asset = SceneMeshAssetCatalog.load(assetID: assetID) {
      sceneMeshAssets[assetID] = asset
    }
    guard sceneMeshAssets[assetID] != nil else {
      selectedSceneObjectPrototype = .sphere
      return .sphere
    }
    return selectedSceneObjectPrototype
  }

  func armSelectedSceneObjectForPlacement() {
    armedSceneObjectPrototype = validateSelectedSceneObjectPrototype()
  }

  func cancelSceneObjectPlacement() {
    armedSceneObjectPrototype = nil
  }

  func selectNextSceneObjectPrototype() {
    refreshSceneMeshCatalog()
    let meshPrototypes = sceneMeshAssets.values
      .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      .map { SceneObjectPrototype.mesh($0.id) }
    let prototypes: [SceneObjectPrototype] = [.sphere] + meshPrototypes
    let currentIndex = prototypes.firstIndex(of: selectedSceneObjectPrototype) ?? -1
    selectedSceneObjectPrototype = prototypes[(currentIndex + 1) % prototypes.count]
  }

  @discardableResult
  func addSceneMeshInstance(for asset: SceneMeshAsset) throws -> SceneMeshInstance {
    try registerSceneMeshAsset(asset)
    let instance = SceneMeshInstance(
      name: nextSceneMeshInstanceName(assetName: asset.name),
      asset: asset.reference
    )
    sceneMeshInstances.append(instance)
    selectedSceneMeshInstanceID = instance.id
    return instance
  }

  func replaceSceneMeshInstances(_ instances: [SceneMeshInstance]) {
    sceneMeshInstances = instances
    resolveSceneMeshAssets()
    if let selectedSceneMeshInstanceID,
       !instances.contains(where: { $0.id == selectedSceneMeshInstanceID }) {
      self.selectedSceneMeshInstanceID = nil
    }
  }

  func resolveSceneMeshAssets() {
    for assetID in Set(sceneMeshInstances.map(\.asset.assetID)) where sceneMeshAssets[assetID] == nil {
      if let asset = SceneMeshAssetCatalog.load(assetID: assetID) {
        sceneMeshAssets[assetID] = asset
      }
    }
  }

  @discardableResult
  func removeSceneMeshInstance(id: UUID) -> Bool {
    let previousCount = sceneMeshInstances.count
    sceneMeshInstances.removeAll { $0.id == id }
    guard sceneMeshInstances.count != previousCount else { return false }
    if selectedSceneMeshInstanceID == id { selectedSceneMeshInstanceID = nil }
    return true
  }

  func nextSceneMeshInstanceName(assetName: String) -> String {
    let usedNames = Set(sceneMeshInstances.map(\.name))
    if !usedNames.contains(assetName) { return assetName }
    var index = 2
    while usedNames.contains("\(assetName) \(index)") { index += 1 }
    return "\(assetName) \(index)"
  }

  @discardableResult
  func removeVolumeMarkers(withIDs markerIDs: Set<UUID>) -> Bool {
    guard !markerIDs.isEmpty else { return false }
    let previousCount = volumeMarkers.count
    volumeMarkers.removeAll { markerIDs.contains($0.id) }
    guard volumeMarkers.count != previousCount else { return false }
    setVolumeMarkerSelection(
      selectedVolumeMarkerIDs.subtracting(markerIDs),
      primary: selectedVolumeMarkerID
    )
    return true
  }

  @discardableResult
  func removeLastVolumeMarker() -> Bool {
    guard let markerID = volumeMarkers.last?.id else { return false }
    return removeVolumeMarkers(withIDs: [markerID])
  }

  @discardableResult
  func removeLastSceneObject() -> Bool {
    if let selectedSceneMeshInstanceID,
       removeSceneMeshInstance(id: selectedSceneMeshInstanceID) {
      return true
    }
    if let selectedVolumeMarkerID,
       removeVolumeMarkers(withIDs: [selectedVolumeMarkerID]) {
      return true
    }
    if removeLastVolumeMarker() { return true }
    guard let instanceID = sceneMeshInstances.last?.id else { return false }
    return removeSceneMeshInstance(id: instanceID)
  }

  @discardableResult
  func removeAllVolumeMarkers() -> Bool {
    guard !volumeMarkers.isEmpty else { return false }
    volumeMarkers.removeAll()
    clearVolumeMarkerSelection()
    return true
  }

  func nextVolumeMeasurementName() -> String {
    let prefix: String
    switch measurementKind {
      case .length: prefix = String(localized: "measurement_kind_length")
      case .area: prefix = String(localized: "measurement_kind_area")
      case .volume: prefix = String(localized: "measurement_kind_volume")
    }
    let matchingCount = volumeMeasurements.filter { $0.kind == measurementKind }.count
    return "\(prefix) \(matchingCount + 1)"
  }

  @discardableResult
  func createVolumeMeasurement() -> UUID {
    removeEmptyVolumeMeasurements()
    let measurement = VolumeMeasurement(
      name: nextVolumeMeasurementName(),
      kind: measurementKind
    )
    mutateVolumeMeasurements { $0.append(measurement) }
    selectedVolumeMeasurementID = measurement.id
    selectedVolumeMeasurementPointID = nil
    return measurement.id
  }

  func selectedVolumeMeasurementIndex() -> Int? {
    guard let selectedVolumeMeasurementID else { return nil }
    return volumeMeasurementsSnapshot().firstIndex { $0.id == selectedVolumeMeasurementID }
  }

  @discardableResult
  func removeSelectedVolumeMeasurementPoint() -> Bool {
    guard let selectedVolumeMeasurementID,
          let selectedVolumeMeasurementPointID else { return false }
    return removeVolumeMeasurementPoint(
      measurementID: selectedVolumeMeasurementID,
      pointID: selectedVolumeMeasurementPointID
    )
  }

  @discardableResult
  func removeLastVolumeMeasurementPoint() -> Bool {
    let preferredID = selectedVolumeMeasurementID
    let result: (
      removed: Bool,
      measurementID: UUID?,
      pointID: UUID?,
      removedMeasurement: Bool,
      nextID: UUID?
    ) = mutateVolumeMeasurements { measurements in
      let index = preferredID.flatMap { id in
        measurements.firstIndex { $0.id == id }
      } ?? measurements.indices.last
      guard let index,
            let pointID = measurements[index].points.last?.id else {
        return (false, nil, nil, false, nil)
      }
      let measurementID = measurements[index].id
      guard measurements[index].removePoint(id: pointID) else {
        return (false, nil, nil, false, nil)
      }
      if measurements[index].points.isEmpty {
        measurements.remove(at: index)
        return (true, measurementID, pointID, true, measurements.last?.id)
      }
      return (true, measurementID, pointID, false, measurementID)
    }
    guard result.removed else { return false }
    if selectedVolumeMeasurementPointID == result.pointID {
      selectedVolumeMeasurementPointID = nil
    }
    if result.removedMeasurement,
       selectedVolumeMeasurementID == result.measurementID {
      selectedVolumeMeasurementID = result.nextID
    }
    return true
  }

  @discardableResult
  func removeVolumeMeasurementPoint(measurementID: UUID, pointID: UUID) -> Bool {
    let result: (removed: Bool, removedMeasurement: Bool, nextID: UUID?) =
      mutateVolumeMeasurements { measurements in
        guard let index = measurements.firstIndex(where: {
          $0.id == measurementID
        }), measurements[index].removePoint(id: pointID) else {
          return (false, false, nil)
        }
        if measurements[index].points.isEmpty {
          measurements.remove(at: index)
          return (true, true, measurements.last?.id)
        }
        return (true, false, measurementID)
      }
    guard result.removed else { return false }
    if selectedVolumeMeasurementPointID == pointID {
      selectedVolumeMeasurementPointID = nil
    }
    if result.removedMeasurement, selectedVolumeMeasurementID == measurementID {
      selectedVolumeMeasurementID = result.nextID
    }
    return true
  }

  @discardableResult
  func removeEmptyVolumeMeasurements() -> Bool {
    let selectedID = selectedVolumeMeasurementID
    let result: (removed: Bool, selectedStillExists: Bool, nextID: UUID?) =
      mutateVolumeMeasurements { measurements in
        let previousCount = measurements.count
        measurements.removeAll { $0.points.isEmpty }
        return (
          measurements.count != previousCount,
          selectedID.map { id in measurements.contains { $0.id == id } } ?? false,
          measurements.last?.id
        )
      }
    guard result.removed else { return false }
    if !result.selectedStillExists {
      selectedVolumeMeasurementID = result.nextID
      selectedVolumeMeasurementPointID = nil
    }
    return true
  }

  @discardableResult
  func removeSelectedVolumeMeasurement() -> Bool {
    guard let selectedVolumeMeasurementID else { return false }
    let result: (removed: Bool, nextID: UUID?) = mutateVolumeMeasurements { measurements in
      let previousCount = measurements.count
      measurements.removeAll { $0.id == selectedVolumeMeasurementID }
      return (measurements.count != previousCount, measurements.last?.id)
    }
    guard result.removed else { return false }
    self.selectedVolumeMeasurementID = result.nextID
    selectedVolumeMeasurementPointID = nil
    return true
  }

  func clearVolumeMeasurementSelection() {
    selectedVolumeMeasurementID = nil
    selectedVolumeMeasurementPointID = nil
  }

  func volumeMeasurementsSnapshot() -> [VolumeMeasurement] {
    volumeMeasurements
  }

  @discardableResult
  func removeAllVolumeMeasurements() -> Bool {
    let removed = mutateVolumeMeasurements { measurements in
      guard !measurements.isEmpty else { return false }
      measurements.removeAll()
      return true
    }
    clearVolumeMeasurementSelection()
    return removed
  }

  func renameVolumeMeasurement(id: UUID, to name: String) {
    mutateVolumeMeasurements { measurements in
      guard let index = measurements.firstIndex(where: { $0.id == id }) else { return }
      measurements[index].name = name
    }
  }

  @discardableResult
  func mutateVolumeMeasurements<Result>(
    _ mutation: (inout [VolumeMeasurement]) -> Result
  ) -> Result {
    let result = withMutation(keyPath: \.volumeMeasurements) {
      volumeMeasurementsLock.lock()
      defer { volumeMeasurementsLock.unlock() }
      return mutation(&storedVolumeMeasurements)
    }
    synchronizeMeasurements()
    return result
  }

  func resetIsoValue() {
    normIsoValue = 0.1
  }

  func resetClipBoundsToVolume() {
    clipMin = .init(0, 0, 0)
    clipMax = .init(1, 1, 1)
    lastTranslationClipping = .zero
  }

  // MARK: - RenderingParamaters Binary I/O for multi-user data exchange

  /// Magic identifier for serialized RenderingParamaters blobs.
  private static let streamMagic: UInt32 = 0x5250_414D // "RPAM"
  /// Protocl format version.
  private static let streamVersion: UInt16 = 5

  enum UpdateKind {
    case full          // includes TF
    case stateOnly     // no TF
    case transformOnly // only transforms

    // Bit positions
    private static let includesTF: UInt16    = 1 << 0
    private static let transformOnlyFlag: UInt16 = 1 << 1

    /// Encode to flags.
    var flags: UInt16 {
      switch self {
        case .full:
          return Self.includesTF
        case .stateOnly:
          return 0
        case .transformOnly:
          return Self.transformOnlyFlag
      }
    }

    /// Decode from flags.
    static func from(flags: UInt16) -> UpdateKind {
      if (flags & transformOnlyFlag) != 0 {
        return .transformOnly
      }
      return (flags & includesTF) != 0 ? .full : .stateOnly
    }
  }

  func serialize(kind: UpdateKind) -> Data {
    var w = DataWriter()

    // Header
    w.write(Self.streamMagic)
    w.write(Self.streamVersion)
    w.write(kind.flags)

    // Transform (translation, rotation, scale)
    w.writeSIMD3(modelTransform.translation)
    w.writeQuat(modelTransform.rotation)
    w.writeSIMD3(modelTransform.scale)

    // LastTransform
    w.writeSIMD3(lastModelTransform.translation)
    w.writeQuat(lastModelTransform.rotation)
    w.writeSIMD3(lastModelTransform.scale)

    // Minimal packet ends here.
    if case .transformOnly = kind { return w.data }

    // Clip bounds
    w.writeSIMD3(clipMin)
    w.writeSIMD3(clipMax)
    w.writeSIMD3(lastTranslationClipping)

    // Scalar fields
    w.write(normIsoValue)
    w.write(renderMode.serialize())
    w.write(UInt8(brickVis ? 1 : 0))
    w.write(Int64(minValue))
    w.write(Int64(maxValue))
    w.write(Int64(rangeMax))
    w.write(UInt8(purgeAtlas ? 1 : 0))
    w.writeSIMD3(lightDirection)
    w.writeSIMD3(ambientLightColor)
    w.writeSIMD3(diffuseLightColor)
    w.writeSIMD3(specularLightColor)

    // Optional transfer function block
    if case .full = kind {
      writeTransferFunctions(to: &w)
    }

    return w.data
  }

  func serializeCommonSharePlayState(includeTransferFunction: Bool) -> Data {
    var w = DataWriter()

    w.write(BorgVRSharePlayProtocol.magic)
    w.write(BorgVRSharePlayProtocol.PacketKind.commonRenderState.rawValue)
    w.write(UInt8(includeTransferFunction ? 1 : 0))

    w.writeSIMD3(clipMin)
    w.writeSIMD3(clipMax)
    w.write(normIsoValue)
    w.write(renderMode.serialize())
    w.write(UInt8(brickVis ? 1 : 0))
    w.write(Int64(minValue))
    w.write(Int64(maxValue))
    w.write(Int64(rangeMax))
    w.writeSIMD3(lightDirection)
    w.writeSIMD3(ambientLightColor)
    w.writeSIMD3(diffuseLightColor)
    w.writeSIMD3(specularLightColor)

    if includeTransferFunction {
      writeTransferFunctions(to: &w)
    }

    return w.data
  }

  func serializeVisionSharePlayTransform(
    datasetID: String,
    anchorID: UUID,
    revision: UInt64
  ) -> Data {
    var w = DataWriter()

    w.write(BorgVRSharePlayProtocol.magic)
    w.write(BorgVRSharePlayProtocol.PacketKind.visionTransform.rawValue)
    w.write(UInt8(1))
    w.writeString(datasetID, maxCharacterCount: 128)
    w.writeUUID(anchorID)
    w.write(revision)

    w.writeSIMD3(modelTransform.translation)
    w.writeQuat(modelTransform.rotation)
    w.writeSIMD3(modelTransform.scale)
    w.writeSIMD3(lastModelTransform.translation)
    w.writeQuat(lastModelTransform.rotation)
    w.writeSIMD3(lastModelTransform.scale)

    return w.data
  }

  static func decodeVisionSharePlayTransformIfPresent(
    _ data: Data
  ) throws -> VisionSharePlayTransformUpdate? {
    var r = DataReader(data)
    let magic: UInt32 = try r.read()
    guard magic == BorgVRSharePlayProtocol.magic else { return nil }
    let packetKindRaw: UInt8 = try r.read()
    let flags: UInt8 = try r.read()
    guard packetKindRaw == BorgVRSharePlayProtocol.PacketKind.visionTransform.rawValue else {
      return nil
    }
    guard flags == 1 else { throw SharedAppModelError.unsupportedPacket(packetKindRaw) }

    let datasetID = try r.readString(maxByteCount: 256)
    let anchorID = try r.readUUID()
    let revision: UInt64 = try r.read()
    let translation = try r.readSIMD3()
    let rotation = try r.readQuat()
    let scale = try r.readSIMD3()
    let lastTranslation = try r.readSIMD3()
    let lastRotation = try r.readQuat()
    let lastScale = try r.readSIMD3()
    guard r.isAtEnd else { throw SharedAppModelError.trailingBytes(r.remainingCount) }
    return VisionSharePlayTransformUpdate(
      datasetID: datasetID,
      anchorID: anchorID,
      revision: revision,
      modelTransform: Transform(scale: scale, rotation: rotation, translation: translation),
      lastModelTransform: Transform(
        scale: lastScale,
        rotation: lastRotation,
        translation: lastTranslation
      )
    )
  }

  func receiveVisionSharePlayTransform(
    _ update: VisionSharePlayTransformUpdate,
    activeDatasetID: String,
    activeAnchorID: UUID?
  ) {
    guard update.datasetID == activeDatasetID else { return }
    guard update.anchorID == activeAnchorID else {
      pendingVisionSharePlayTransform = update
      return
    }
    applyVisionSharePlayTransform(update)
    pendingVisionSharePlayTransform = nil
  }

  private func applyVisionSharePlayTransform(_ update: VisionSharePlayTransformUpdate) {
    modelTransform = update.modelTransform
    lastModelTransform = update.lastModelTransform
  }

  func serializeVolumeMarkersSharePlayState() -> Data {
    VolumeMarkerSharePlayCodec.encode(volumeMarkers, meshInstances: sceneMeshInstances)
  }

  func serializeVolumeMeasurementsSharePlayState() -> Data {
    VolumeMeasurementSharePlayCodec.encode(volumeMeasurementsSnapshot())
  }

  /// Deserialize from a Data blob created by `serialize`.
  /// Initializes a fresh instance and populates all fields.
  convenience init(from data: Data) throws {
    self.init()
    _ = try applyUpdate(from: data) // reuse the in-place logic
  }

  // MARK: - In-place update (fast path for per-frame)

  /// Applies the serialized update to `self`. Returns the detected `UpdateKind`.
  @discardableResult
  func applyUpdate(from data: Data) throws -> UpdateKind {
    var r = DataReader(data)

    // Header
    let magic: UInt32 = try r.read()
    guard magic == Self.streamMagic else { throw SharedAppModelError.badMagic }
    let version: UInt16 = try r.read()
    guard version == 2 || version == 3 || version == Self.streamVersion else {
      throw SharedAppModelError.unsupportedVersion(version)
    }
    let flags: UInt16 = try r.read()
    let kind = UpdateKind.from(flags: flags)

    // Transforms (always present)
    let tTranslation = try r.readSIMD3()
    let tRotation    = try r.readQuat()
    let tScale       = try r.readSIMD3()
    let lTranslation = try r.readSIMD3()
    let lRotation    = try r.readQuat()
    let lScale       = try r.readSIMD3()

    // Assign transforms first (so consumers can react early if needed)
    self.modelTransform = Transform(scale: tScale, rotation: tRotation, translation: tTranslation)
    self.lastModelTransform = Transform(scale: lScale, rotation: lRotation, translation: lTranslation)

    // Early return for transform-only packets
    if case .transformOnly = kind {
      return kind
    }

    // State (no TF yet)
    self.clipMin = try r.readSIMD3()
    self.clipMax = try r.readSIMD3()
    self.lastTranslationClipping = try r.readSIMD3()
    self.normIsoValue = try r.read()
    self.renderMode = RenderMode.deserialize(try r.read())
    self.brickVis = (try r.read() as UInt8) != 0
    if version >= 3 {
      self.minValue = Int(try r.read() as Int64)
      self.maxValue = Int(try r.read() as Int64)
      self.rangeMax = Int(try r.read() as Int64)
    } else {
      self.minValue = Int(try r.read() as Int32)
      self.maxValue = Int(try r.read() as Int32)
      self.rangeMax = Int(try r.read() as Int32)
    }
    self.purgeAtlas = (try r.read() as UInt8) != 0
    applyLightingState(BorgVRLightingState(
      direction: try r.readSIMD3(),
      ambientColor: try r.readSIMD3(),
      diffuseColor: try r.readSIMD3(),
      specularColor: try r.readSIMD3()
    ))

    // Optional TF
    if case .full = kind {
      if version >= 4 {
        try readTransferFunctions(from: &r)
      } else {
        let tfLen: UInt32 = try r.read()
        let tfData = try r.readRaw(Int(tfLen))
        try? transferFunctions[0].update(from: tfData)
      }
    }

    updateTransferFunctionRanges()

    // Strictness check
    if !r.isAtEnd { throw SharedAppModelError.trailingBytes(r.remainingCount) }

    return kind
  }

  @discardableResult
  func applySharePlayUpdate(from data: Data) throws -> Bool {
    if let annotations = try VolumeMarkerSharePlayCodec.decodeIfPresent(data) {
      volumeMarkers = annotations.markers
      sceneMeshInstances = annotations.meshInstances
      resolveSceneMeshAssets()
      setVolumeMarkerSelection(selectedVolumeMarkerIDs, primary: selectedVolumeMarkerID)
      return true
    }

    if let screenViewState = try BorgVRScreenViewStateCodec.decodeIfPresent(data) {
      screenSharePlayViewState = screenViewState
      return true
    }

    var r = DataReader(data)
    let magic: UInt32 = try r.read()
    guard magic == BorgVRSharePlayProtocol.magic else { return false }
    let packetKindRaw: UInt8 = try r.read()
    let flags: UInt8 = try r.read()

    guard let packetKind = BorgVRSharePlayProtocol.PacketKind(rawValue: packetKindRaw) else {
      throw SharedAppModelError.unsupportedPacket(packetKindRaw)
    }

    switch packetKind {
      case .commonRenderState:
        try applyCommonSharePlayState(from: &r, includesTransferFunction: (flags & 1) != 0)
      case .screenTransform:
        throw SharedAppModelError.unsupportedPacket(packetKindRaw)
      case .visionTransform:
        throw SharedAppModelError.unsupportedPacket(packetKindRaw)
      case .volumeMarkers, .spatialToolPreview, .volumeMeasurements:
        throw SharedAppModelError.unsupportedPacket(packetKindRaw)
    }

    if !r.isAtEnd { throw SharedAppModelError.trailingBytes(r.remainingCount) }

    return true
  }

  private func applyCommonSharePlayState(from r: inout DataReader, includesTransferFunction: Bool) throws {
    clipMin = try r.readSIMD3()
    clipMax = try r.readSIMD3()
    lastTranslationClipping = Self.translation(fromClipMin: clipMin, clipMax: clipMax)
    normIsoValue = try r.read()
    renderMode = RenderMode.deserialize(try r.read())
    brickVis = (try r.read() as UInt8) != 0
    minValue = Int(try r.read() as Int64)
    maxValue = Int(try r.read() as Int64)
    rangeMax = Int(try r.read() as Int64)
    applyLightingState(BorgVRLightingState(
      direction: try r.readSIMD3(),
      ambientColor: try r.readSIMD3(),
      diffuseColor: try r.readSIMD3(),
      specularColor: try r.readSIMD3()
    ))

    if includesTransferFunction {
      try readTransferFunctions(from: &r)
    }

    updateTransferFunctionRanges()
  }

  func initTransferFunctionMetal(device: MTLDevice) {
    for transferFunction in transferFunctions {
      transferFunction.initMetal(device: device)
    }
  }

  func bindTransferFunctions(to encoder: MTLRenderCommandEncoder) throws {
    let indices = [
      TextureIndex.transferFunction.rawValue,
      TextureIndex.transferFunction2.rawValue,
      TextureIndex.transferFunction3.rawValue,
      TextureIndex.transferFunction4.rawValue
    ]
    for index in transferFunctions.indices {
      try transferFunctions[index].bind(to: encoder, index: indices[index])
    }
  }

  private func writeTransferFunctions(to writer: inout DataWriter) {
    // The selected editor channel is local UI state and must not be synchronized.
    writer.write(UInt8(componentCount))
    for transferFunction in activeTransferFunctions {
      let data = transferFunction.serialize()
      writer.write(UInt32(data.count))
      writer.writeRaw(data)
    }
    // Optional trailing block: original 1D-only full packets remain readable.
    let functions = transferFunctions2D.prefix(componentCount)
    if renderMode.is2D || functions.contains(where: { $0 != .initial }),
       let blocks = try? functions.map({ try JSONEncoder().encode($0) }) {
      for data in blocks {
        writer.write(UInt32(data.count))
        writer.writeRaw(data)
      }
    }
  }

  private func readTransferFunctions(from reader: inout DataReader) throws {
    let count = Int(try reader.read() as UInt8)
    guard (1...Self.maximumTransferFunctionCount).contains(count) else {
      throw SharedAppModelError.unsupportedTransferFunctionCount(count)
    }
    componentCount = count
    for index in 0..<count {
      let length: UInt32 = try reader.read()
      let data = try reader.readRaw(Int(length))
      try transferFunctions[index].update(from: data)
    }
    var functions = Array(repeating: TransferFunction2D.initial, count: transferFunctions.count)
    if !reader.isAtEnd {
      for index in 0..<count {
        let length = Int(try reader.read() as UInt32)
        guard length <= TransferFunction2D.maximumFileByteCount else { throw CocoaError(.fileReadTooLarge) }
        functions[index] = try TransferFunction2D(data: reader.readRaw(length))
      }
    }
    if transferFunctions2D != functions { transferFunctions2D = functions }
  }

  private func updateTransferFunctionRanges() {
    for (channel, transferFunction) in transferFunctions.enumerated() {
      let range = componentRange(for: channel)
      transferFunction.updateRanges(
        minValue: range.minValue,
        maxValue: range.maxValue,
        rangeMax: rangeMax
      )
    }
  }

  private func normalizedComponentRanges(
    _ ranges: [BORGVRComponentRange]?
  ) -> [BORGVRComponentRange] {
    let fallback = BORGVRComponentRange(minValue: minValue, maxValue: maxValue)
    guard let ranges, ranges.count >= componentCount else {
      return Array(repeating: fallback, count: componentCount)
    }
    return Array(ranges.prefix(componentCount))
  }

  private func componentRange(for channel: Int) -> BORGVRComponentRange {
    guard componentRanges.indices.contains(channel) else {
      return BORGVRComponentRange(minValue: minValue, maxValue: maxValue)
    }
    return componentRanges[channel]
  }

  private func applyLightingState(_ state: BorgVRLightingState) {
    let state = state.sanitized
    lightDirection = state.direction
    ambientLightColor = state.ambientColor
    diffuseLightColor = state.diffuseColor
    specularLightColor = state.specularColor
  }

  private static func translation(fromClipMin clipMin: SIMD3<Float>, clipMax: SIMD3<Float>) -> SIMD3<Float> {
    var translation = SIMD3<Float>(0, 0, 0)
    for axis in 0..<3 {
      if clipMin[axis] > 0 {
        translation[axis] = clipMin[axis]
      } else if clipMax[axis] < 1 {
        translation[axis] = clipMax[axis] - 1
      }
    }
    return translation
  }
}

// MARK: - Errors

enum SharedAppModelError: Error, CustomStringConvertible {
  case badMagic
  case unsupportedVersion(UInt16)
  case unsupportedPacket(UInt8)
  case outOfBounds
  case invalidString
  case trailingBytes(Int)
  case unsupportedTransferFunctionCount(Int)

  var description: String {
    switch self {
      case .badMagic: return "Invalid magic header."
      case .unsupportedVersion(let v): return "Unsupported version \(v)."
      case .unsupportedPacket(let p): return "Unsupported packet \(p)."
      case .outOfBounds: return "Unexpected end of data."
      case .invalidString: return "Invalid string data."
      case .trailingBytes(let n): return "Trailing \(n) byte(s) after record."
      case .unsupportedTransferFunctionCount(let count):
        return "Unsupported transfer-function count \(count)."
    }
  }
}

private struct DataWriter {
  private(set) var data: Data

  init(capacity: Int = 256) {
    self.data = Data()
    self.data.reserveCapacity(capacity)
  }

  // MARK: - Primitives

  mutating func write<T: FixedWidthInteger>(_ v: T) {
    var le = v.littleEndian
    withUnsafeBytes(of: &le) { raw in
      data.append(contentsOf: raw)
    }
  }

  mutating func write(_ f: Float) {
    var bits = f.bitPattern.littleEndian
    withUnsafeBytes(of: &bits) { raw in
      data.append(contentsOf: raw)
    }
  }

  mutating func writeRaw(_ d: Data) {
    data.append(d) // already a byte blob
  }

  // MARK: - Convenience

  mutating func writeSIMD3(_ v: SIMD3<Float>) {
    write(v.x); write(v.y); write(v.z)
  }

  mutating func writeSIMD4(_ v: SIMD4<Float>) {
    write(v.x); write(v.y); write(v.z); write(v.w)
  }

  mutating func writeUUID(_ uuid: UUID) {
    var value = uuid.uuid
    withUnsafeBytes(of: &value) { raw in
      data.append(contentsOf: raw)
    }
  }

  mutating func writeString(_ string: String, maxCharacterCount: Int) {
    let limitedString = String(string.prefix(maxCharacterCount))
    let bytes = Data(limitedString.utf8)
    write(UInt16(bytes.count))
    writeRaw(bytes)
  }

  mutating func writeQuat(_ q: simd_quatf) {
    let v = q.vector
    write(v.x); write(v.y); write(v.z); write(v.w)
  }
}

// MARK: - Reader

private struct DataReader {
  private let data: Data
  private var offset: Int = 0
  init(_ data: Data) { self.data = data }

  var isAtEnd: Bool { offset >= data.count }
  var remainingCount: Int { max(0, data.count - offset) }

  @inline(__always)
  private mutating func copyBytes<T>(into value: inout T) throws {
    let sz = MemoryLayout<T>.size
    guard offset + sz <= data.count else { throw SharedAppModelError.outOfBounds }
    _ = withUnsafeMutableBytes(of: &value) { dst in
      data.copyBytes(to: dst, from: offset ..< offset + sz)
    }
    offset += sz
  }

  @inline(__always)
  mutating func read<T: FixedWidthInteger>() throws -> T {
    var raw = T.zero
    try copyBytes(into: &raw)
    return T(littleEndian: raw)
  }

  mutating func read() throws -> Float {
    var bits = UInt32(0)
    try copyBytes(into: &bits)
    bits = bits.littleEndian
    return Float(bitPattern: bits)
  }

  mutating func readRaw(_ count: Int) throws -> Data {
    guard count >= 0, offset + count <= data.count else { throw SharedAppModelError.outOfBounds }
    let d = data.subdata(in: offset ..< offset + count)
    offset += count
    return d
  }

  mutating func readSIMD3() throws -> SIMD3<Float> {
    let x: Float = try read()
    let y: Float = try read()
    let z: Float = try read()
    return SIMD3<Float>(x, y, z)
  }

  mutating func readSIMD4() throws -> SIMD4<Float> {
    let x: Float = try read()
    let y: Float = try read()
    let z: Float = try read()
    let w: Float = try read()
    return SIMD4<Float>(x, y, z, w)
  }

  mutating func readUUID() throws -> UUID {
    guard offset + 16 <= data.count else { throw SharedAppModelError.outOfBounds }
    let bytes = data[offset ..< offset + 16]
    offset += 16
    let tuple = (
      bytes[bytes.startIndex],
      bytes[bytes.index(bytes.startIndex, offsetBy: 1)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 2)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 3)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 4)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 5)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 6)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 7)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 8)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 9)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 10)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 11)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 12)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 13)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 14)],
      bytes[bytes.index(bytes.startIndex, offsetBy: 15)]
    )
    return UUID(uuid: tuple)
  }

  mutating func readString(maxByteCount: Int) throws -> String {
    let byteCount: UInt16 = try read()
    guard Int(byteCount) <= maxByteCount else { throw SharedAppModelError.invalidString }
    let stringData = try readRaw(Int(byteCount))
    guard let string = String(data: stringData, encoding: .utf8) else {
      throw SharedAppModelError.invalidString
    }
    return string
  }

  mutating func readQuat() throws -> simd_quatf {
    let x: Float = try read()
    let y: Float = try read()
    let z: Float = try read()
    let w: Float = try read()
    return simd_quatf(ix: x, iy: y, iz: z, r: w)
  }
}


extension Transform {
  func save(to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .prettyPrinted
    let data = try encoder.encode(self)
    try data.write(to: url)
  }

  static func load(from url: URL) throws -> Transform {
    let data = try Data(contentsOf: url)
    let decoder = JSONDecoder()
    return try decoder.decode(Transform.self, from: data)
  }

  mutating func load(from url: URL) throws {
    let loaded = try Transform.load(from: url)
    self = loaded
  }
}

/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of Duisburg-
 Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of this
 software and associated documentation files (the "Software"), to deal in the Software
 without restriction, including without limitation the rights to use, copy, modify,
 merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
 permit persons to whom the Software is furnished to do so, subject to the following
 conditions:

 The above copyright notice and this permission notice shall be included in all copies
 or substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
 INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
 PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
 HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
 CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR
 THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */
