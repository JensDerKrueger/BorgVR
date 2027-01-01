import Foundation
import SwiftUI
import Combine

@MainActor
final class AppModel: ObservableObject {
  weak var commandExecutor: (any BorgVRActionExecuting)?
  typealias RenderScreenshotHandler = (
    _ id: UUID,
    _ url: URL?,
    _ accessURL: URL?,
    _ maxWidth: Int?,
    _ completion: @escaping (Result<URL, Error>) -> Void
  ) -> Void
  typealias RenderScreenshotCancelHandler = (_ id: UUID, _ error: Error) -> Void
  typealias RenderDisplaySyncHandler = (_ enabled: Bool) -> Void
  typealias IsoSurfaceExtractionHandler = (
    _ outputURL: URL,
    _ normalizedIsoValue: Double,
    _ cancellationToken: BorgVRIsoSurfaceExtractor.CancellationToken,
    _ progress: @escaping @Sendable (Double) -> Void,
    _ completion: @escaping @Sendable (Result<BorgVRIsoSurfaceExtractor.Result, Error>) -> Void
  ) -> Void
  typealias MarkerPositionHandler = (
    _ normalizedScreenPosition: SIMD2<Float>,
    _ positionToPreserveDepth: SIMD3<Float>?
  ) -> SIMD3<Float>?
  typealias MarkerHitTestHandler = (_ normalizedScreenPosition: SIMD2<Float>) -> UUID?
  typealias SceneObjectHitTestHandler = (_ normalizedScreenPosition: SIMD2<Float>) -> UUID?
  typealias MarkerDirectionOriginHandler = (
    _ normalizedScreenPosition: SIMD2<Float>
  ) -> SIMD3<Float>?
  typealias MarkerDepthAdjustmentHandler = (
    _ position: SIMD3<Float>,
    _ worldDistance: Float
  ) -> SIMD3<Float>?

  struct MeasurementPointHit: Equatable {
    let measurementID: UUID
    let pointID: UUID
  }

  struct MeasurementScreenLabel: Identifiable, Equatable {
    let id: UUID
    let text: String
    let position: SIMD2<Float>
    let color: SIMD4<Float>
  }

  typealias MeasurementHitTestHandler = (
    _ normalizedScreenPosition: SIMD2<Float>
  ) -> MeasurementPointHit?

  enum NavigationState {
    case start
    case settings
    case importData
    case selectData
  }

  enum InteractionMode: String, CaseIterable, Identifiable {
    case model
    case clipping
    case transferEditing
    case drawing
    case objectPlacement
    case measurement
    case volumeEditing

    var id: String { rawValue }
  }

  enum DatasetSource: Equatable {
    case local
    case remote(address: String, port: Int, password: String)
    case builtIn
  }

  struct DatasetEntry: Equatable, Identifiable, DatasetListEntry {
    let identifier: String
    let description: String
    let source: DatasetSource
    let uniqueId: String
    let metadataSummary: String?
    var listMetadata: DatasetListMetadata?

    var listID: String { selectionKey }
    var listSource: DatasetListSource {
      switch source {
        case .local: return .local
        case .builtIn: return .builtIn
        case let .remote(address, port, _): return .remote(address: address, port: port)
      }
    }

    var id: String { uniqueId }

    init(
      identifier: String,
      description: String,
      source: DatasetSource,
      uniqueId: String,
      metadataSummary: String? = nil,
      listMetadata: DatasetListMetadata? = nil
    ) {
      self.identifier = identifier
      self.description = description
      self.source = source
      self.uniqueId = uniqueId
      self.metadataSummary = metadataSummary
      self.listMetadata = listMetadata
    }
  }

  enum DatasetCloseDestination: Equatable {
    case start
    case datasetSelection
    case sharePlayWaiting(SharePlayWaitingReason)
  }

  enum DatasetSessionState: Equatable {
    case inactive
    case waitingForSharePlay(SharePlayWaitingReason)
    case resolving(uniqueID: String, description: String)
    case opening(dataset: DatasetEntry, requestID: UUID)
    case rendering(dataset: DatasetEntry, requestID: UUID)
    case closing(dataset: DatasetEntry?, requestID: UUID, destination: DatasetCloseDestination)

    var logDescription: String {
      switch self {
        case .inactive:
          return "inactive"
        case .waitingForSharePlay(let reason):
          return "waiting(\(reason))"
        case .resolving(let uniqueID, _):
          return "resolving(\(uniqueID))"
        case .opening(let dataset, _):
          return "opening(\(dataset.uniqueId))"
        case .rendering(let dataset, _):
          return "rendering(\(dataset.uniqueId))"
        case .closing(let dataset, _, let destination):
          return "closing(\(dataset?.uniqueId ?? "none"), \(destination))"
      }
    }
  }

  @Published var navigationState: NavigationState = .start {
    didSet {
      if navigationState == .importData, backgroundImportID != nil { navigationState = oldValue }
    }
  }
  @Published private(set) var backgroundImportID: UUID?

  func beginBackgroundImport() throws -> UUID {
    guard case .inactive = datasetSessionState, navigationState != .importData, backgroundImportID == nil else {
      throw BorgVRVolumeEditingCommandError.busy
    }
    let id = UUID()
    backgroundImportID = id
    return id
  }

  func finishBackgroundImport(_ id: UUID) {
    if backgroundImportID == id { backgroundImportID = nil }
  }
  @Published private(set) var datasetSessionState = DatasetSessionState.inactive {
    didSet {
      guard oldValue != datasetSessionState else { return }
      logger.dev(
        "Dataset session: \(oldValue.logDescription) -> \(datasetSessionState.logDescription)"
      )
      switch datasetSessionState {
        case .rendering:
          break
        case .inactive, .waitingForSharePlay, .resolving:
          screenshotCache.begin(nil)
          // The render view may already be gone, so its cleanup is not a
          // reliable owner of edit-worker shutdown or the active-state lifetime.
          volumeBrush.close()
          trackDatasetStreaming(nil)
        case .opening, .closing:
          screenshotCache.begin(nil)
      }
    }
  }
  @Published private(set) var activeDatasetMetadata: BORGVRMetaData?
  private(set) var automaticallyLoadsDatasetState = true
  @Published private(set) var datasetBufferingPhase = DatasetBufferingPhase.loadingData
  @Published private(set) var datasetCacheFailure: RemoteCacheMappingFailure?
  let datasetStreaming = DatasetStreamingProgress()
  var isDatasetStreaming: Bool { datasetStreaming.isStreaming }
  private var streamingObservation: AnyCancellable?
  @Published var sharePlayDatasetSource: DatasetOrigin?
  @Published var groupSessionHost = true
  @Published var interactionMode: InteractionMode = .model
  let volumeBrush = VolumeBrushModel()
  @Published var volumeMarkers: [VolumeMarker] = []
  @Published var sceneMeshAssets: [UUID: SceneMeshAsset] = [:]
  @Published var sceneMeshInstances: [SceneMeshInstance] = []
  @Published var objectsHidden = false
  @Published var selectedSceneMeshInstanceID: UUID?
  @Published var selectedSceneObjectPrototype: SceneObjectPrototype = .sphere
  @Published var selectedVolumeMarkerIDs: Set<UUID> = []
  @Published var selectedVolumeMarkerID: UUID? {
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
  @Published var volumeMeasurements: [VolumeMeasurement] = []
  @Published var measurementsHidden = false
  @Published var measurementKind: VolumeMeasurementKind = .length
  @Published var selectedVolumeMeasurementID: UUID?
  @Published var selectedVolumeMeasurementPointID: UUID?
  @Published var projectObjectsOntoVolume: Bool = {
    UserDefaults.standard.object(forKey: "projectObjectsOntoVolume") as? Bool ?? true
  }() {
    didSet {
      UserDefaults.standard.set(projectObjectsOntoVolume, forKey: "projectObjectsOntoVolume")
    }
  }
  @Published var projectMeasurementsOntoVolume: Bool = {
    UserDefaults.standard.object(forKey: "projectMeasurementsOntoVolume") as? Bool ?? true
  }() {
    didSet {
      UserDefaults.standard.set(
        projectMeasurementsOntoVolume,
        forKey: "projectMeasurementsOntoVolume"
      )
    }
  }
  @Published private(set) var measurementScreenLabels: [MeasurementScreenLabel] = []
  @Published var remoteSpatialPreviews = RemoteSpatialPreviews()
  /// Radius used for sphere markers created locally during this app session.
  var defaultVolumeMarkerRadius = VolumeMarkerRadius.sphereDefault
  /// Direction visibility used for sphere markers created later in this app session.
  var defaultVolumeMarkerShowsDirection = false
  @Published var timer: GPUFrameTimer?
  @Published var performanceModel = PerformanceGraphModel()
  let atlasPagingModel = AtlasPagingGraphModel()
  let logger = GUILogger()
  var renderScreenshotHandler: RenderScreenshotHandler?
  let renderPreviewCapture = RenderPreviewCapture()
  var wakeRenderPreview: (() -> Void)?
  let screenshotCache = BorgVRScreenshotCache()
  var renderScreenshotCancelHandler: RenderScreenshotCancelHandler?
  var renderDisplaySyncHandler: RenderDisplaySyncHandler?
  var renderAtlasPurgeHandler: (() -> Void)?
  var isoSurfaceExtractionHandler: IsoSurfaceExtractionHandler?
  var markerPositionHandler: MarkerPositionHandler?
  var projectedVolumePositionHandler: MarkerPositionHandler?
  var focusPositionHandler: ((SIMD2<Float>) -> SIMD3<Float>?)?
  var beginProjectedStrokeHandler: (() -> Void)?
  var endProjectedStrokeHandler: (() -> Void)?
  var markerHitTestHandler: MarkerHitTestHandler?
  var sceneObjectHitTestHandler: SceneObjectHitTestHandler?
  var markerDirectionOriginHandler: MarkerDirectionOriginHandler?
  var markerDepthAdjustmentHandler: MarkerDepthAdjustmentHandler?
  var measurementHitTestHandler: MeasurementHitTestHandler?
  let defaultVolumeMarkerColor = SIMD4<Float>(
    Float.random(in: 0.2...1),
    Float.random(in: 0.2...1),
    Float.random(in: 0.2...1),
    1
  )
  private(set) var renderDisplaySyncEnabled = true
  private(set) var brickReadbackCount: UInt64 = 0
  private(set) var lastMissingBrickCount: Int = 0
  private(set) var consecutiveEmptyBrickReadbacks: UInt64 = 0
  private(set) var renderedDatasetKey = ""
  private(set) var failedRenderedDatasetKey = ""
  private(set) var completedRenderFrameCount: UInt64 = 0
  private(set) var lastCompletedFrameDatasetKey = ""

  init() {
    logger.setMinimumLogLevel(.warning)
    streamingObservation = datasetStreaming.objectWillChange.sink { [weak self] in
      self?.objectWillChange.send()
    }
    refreshSceneMeshCatalog()
  }

  func trackDatasetStreaming(_ source: BORGVRDatasetProtocol?) {
    datasetStreaming.track(source)
  }

  func refreshDatasetStreamingStatus() {
    datasetStreaming.refresh()
  }

  var activeDataset: DatasetEntry? {
    switch datasetSessionState {
      case .opening(let dataset, _), .rendering(let dataset, _), .closing(let dataset?, _, _):
        return dataset
      case .inactive, .waitingForSharePlay, .resolving, .closing(nil, _, _):
        return nil
    }
  }

  var sharePlayWaitingReason: SharePlayWaitingReason? {
    switch datasetSessionState {
      case .waitingForSharePlay(let reason):
        return reason
      case .resolving:
        return .datasetSource
      case .closing(_, _, .sharePlayWaiting(let reason)):
        return reason
      default:
        return nil
    }
  }

  func isOpeningOrRenderingDataset(withUniqueID uniqueID: String) -> Bool {
    switch datasetSessionState {
      case .opening(let dataset, _), .rendering(let dataset, _):
        return dataset.uniqueId == uniqueID
      case .closing(let dataset?, _, _):
        return dataset.uniqueId == uniqueID
      default:
        return false
    }
  }

  func openDataset(_ dataset: DatasetEntry, asGroupSessionHost: Bool? = nil,
                   automaticallyLoadState: Bool = true) {
    guard backgroundImportID == nil else { return }
    if let commandExecutor, !BorgVRCommandExecutionContext.executingAction {
      commandExecutor.performAction(.openDataset(dataset.uniqueId), source: BorgVRCommandExecutionContext.source) {
        self.openDataset(dataset, asGroupSessionHost: asGroupSessionHost, automaticallyLoadState: automaticallyLoadState)
      }
      return
    }
    if let asGroupSessionHost {
      groupSessionHost = asGroupSessionHost
    }
    sharePlayDatasetSource = nil
    objectsHidden = false
    measurementsHidden = false
    automaticallyLoadsDatasetState = automaticallyLoadState
    if !automaticallyLoadState {
      replaceVolumeMarkers([])
      replaceSceneMeshInstances([])
      replaceVolumeMeasurements([])
    }
    resetRenderedDatasetState()
    datasetBufferingPhase = .loadingData
    datasetSessionState = .opening(dataset: dataset, requestID: UUID())
  }

  func useDeterministicAutomationState() {
    automaticallyLoadsDatasetState = false
  }

  func waitForSharePlayDataset(reason: SharePlayWaitingReason) {
    sharePlayDatasetSource = nil
    resetRenderedDatasetState()
    datasetSessionState = .waitingForSharePlay(reason)
  }

  func beginResolvingSharePlayDataset(uniqueID: String, description: String) {
    if case .resolving(let currentID, _) = datasetSessionState,
       currentID == uniqueID {
      return
    }
    resetRenderedDatasetState()
    datasetSessionState = .resolving(uniqueID: uniqueID, description: description)
  }

  func closeDataset(destination: DatasetCloseDestination = .datasetSelection) {
    if let commandExecutor, !BorgVRCommandExecutionContext.executingAction {
      commandExecutor.performAction(.closeDataset, source: BorgVRCommandExecutionContext.source) {
        self.closeDataset(destination: destination)
      }
      return
    }
    let requestID = UUID()
    datasetSessionState = .closing(
      dataset: activeDataset,
      requestID: requestID,
      destination: destination
    )
    sharePlayDatasetSource = nil
    resetRenderedDatasetState()
    switch destination {
      case .start:
        datasetSessionState = .inactive
        navigationState = .start
      case .datasetSelection:
        datasetSessionState = .inactive
        navigationState = .selectData
      case .sharePlayWaiting(let reason):
        datasetSessionState = .waitingForSharePlay(reason)
    }
  }

  func setLogLevel(_ setting: String) {
    let logLevel = AppLogLevel(rawValue: setting) ?? .warning
    logger.setMinimumLogLevel(logLevel.level)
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

  func replaceVolumeMarkers(_ markers: [VolumeMarker]) {
    volumeMarkers = markers
    setVolumeMarkerSelection(selectedVolumeMarkerIDs, primary: selectedVolumeMarkerID)
  }

  func registerSceneMeshAsset(_ asset: SceneMeshAsset, persist: Bool = true) throws {
    sceneMeshAssets[asset.id] = asset
    if persist {
      try SceneMeshAssetCatalog.store(asset, logger: logger)
    }
  }

  func refreshSceneMeshCatalog() {
    let documentsURLs = FileManager.default.urls(
      for: .documentDirectory,
      in: .userDomainMask
    )
    for asset in SceneMeshAssetCatalog.allAssets(
      additionalDirectoryURLs: documentsURLs,
      logger: logger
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
       let asset = SceneMeshAssetCatalog.load(assetID: assetID, logger: logger) {
      sceneMeshAssets[assetID] = asset
    }
    guard sceneMeshAssets[assetID] != nil else {
      selectedSceneObjectPrototype = .sphere
      return .sphere
    }
    return selectedSceneObjectPrototype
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

  func applyLoadedObjects(
    markers: [VolumeMarker], meshInstances: [SceneMeshInstance], replacingExisting: Bool
  ) {
    if replacingExisting {
      volumeMarkers = markers
      replaceSceneMeshInstances(meshInstances)
    } else {
      // Markers and mesh instances share the object ID namespace, not asset IDs.
      var usedIDs = Set(volumeMarkers.map(\.id)).union(sceneMeshInstances.map(\.id))
      func availableID(_ proposed: UUID) -> UUID {
        var id = proposed
        while !usedIDs.insert(id).inserted { id = UUID() }
        return id
      }
      volumeMarkers.append(contentsOf: markers.map { marker in
        var copy = marker
        copy.id = availableID(marker.id)
        return copy
      })
      sceneMeshInstances.append(contentsOf: meshInstances.map { instance in
        var copy = instance
        copy.id = availableID(instance.id)
        return copy
      })
      resolveSceneMeshAssets()
    }
    clearVolumeMarkerSelection()
  }

  func replaceSceneMeshInstances(_ instances: [SceneMeshInstance]) {
    sceneMeshInstances = instances
    resolveSceneMeshAssets(for: instances)
    if let selectedSceneMeshInstanceID,
       !instances.contains(where: { $0.id == selectedSceneMeshInstanceID }) {
      self.selectedSceneMeshInstanceID = nil
    }
  }

  func resolveSceneMeshAssets(for instances: [SceneMeshInstance]? = nil) {
    let instances = instances ?? sceneMeshInstances
    for assetID in Set(instances.map(\.asset.assetID)) where sceneMeshAssets[assetID] == nil {
      if let asset = SceneMeshAssetCatalog.load(assetID: assetID, logger: logger) {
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
    let count = volumeMeasurements.filter { $0.kind == measurementKind }.count
    return "\(prefix) \(count + 1)"
  }

  @discardableResult
  func createVolumeMeasurement() -> UUID {
    removeEmptyVolumeMeasurements()
    let measurement = VolumeMeasurement(
      name: nextVolumeMeasurementName(),
      kind: measurementKind,
      physicalExtent: activeDatasetMetadata?.physicalExtentMeters
    )
    volumeMeasurements.append(measurement)
    selectedVolumeMeasurementID = measurement.id
    selectedVolumeMeasurementPointID = nil
    return measurement.id
  }

  func applyLoadedMeasurements(_ measurements: [VolumeMeasurement], replacingExisting: Bool) {
    if replacingExisting {
      replaceVolumeMeasurements(measurements)
    } else if let extent = activeDatasetMetadata?.physicalExtentMeters {
      var measurementIDs = Set(volumeMeasurements.map(\.id))
      var pointIDs = Set(volumeMeasurements.flatMap { $0.points.map(\.id) })
      func unique(_ proposed: UUID, in ids: inout Set<UUID>) -> UUID {
        var id = proposed
        while !ids.insert(id).inserted { id = UUID() }
        return id
      }
      let copies = measurements.map { measurement in
        let points = measurement.points.map {
          VolumeMeasurementPoint(id: unique($0.id, in: &pointIDs), position: $0.position)
        }
        return VolumeMeasurement(
          id: unique(measurement.id, in: &measurementIDs), name: measurement.name,
          kind: measurement.kind, points: points, physicalExtent: extent
        )
      }
      volumeMeasurements.append(contentsOf: copies)
    }
    clearVolumeMeasurementSelection()
  }

  func replaceVolumeMeasurements(_ measurements: [VolumeMeasurement]) {
    let extent = activeDatasetMetadata?.physicalExtentMeters
    volumeMeasurements = measurements.map { measurement in
      var measurement = measurement
      if let extent { measurement.updatePhysicalExtent(extent) }
      return measurement
    }
    let available = Set(volumeMeasurements.map(\.id))
    if let selectedVolumeMeasurementID,
       !available.contains(selectedVolumeMeasurementID) {
      clearVolumeMeasurementSelection()
    }
  }

  func mutateVolumeMeasurements<Result>(
    _ mutation: (inout [VolumeMeasurement]) -> Result
  ) -> Result {
    mutation(&volumeMeasurements)
  }

  @discardableResult
  func removeVolumeMeasurementPoint(measurementID: UUID, pointID: UUID) -> Bool {
    guard let index = volumeMeasurements.firstIndex(where: { $0.id == measurementID }),
          volumeMeasurements[index].removePoint(id: pointID) else { return false }
    if volumeMeasurements[index].points.isEmpty {
      volumeMeasurements.remove(at: index)
      if selectedVolumeMeasurementID == measurementID {
        selectedVolumeMeasurementID = volumeMeasurements.last?.id
      }
    }
    if selectedVolumeMeasurementPointID == pointID {
      selectedVolumeMeasurementPointID = nil
    }
    return true
  }

  @discardableResult
  func removeSelectedVolumeMeasurementPoint() -> Bool {
    guard let measurementID = selectedVolumeMeasurementID,
          let pointID = selectedVolumeMeasurementPointID else { return false }
    return removeVolumeMeasurementPoint(measurementID: measurementID, pointID: pointID)
  }

  @discardableResult
  func removeLastVolumeMeasurementPoint() -> Bool {
    let index = selectedVolumeMeasurementID.flatMap { selectedID in
      volumeMeasurements.firstIndex { $0.id == selectedID }
    } ?? volumeMeasurements.indices.last
    guard let index, let pointID = volumeMeasurements[index].points.last?.id else {
      return false
    }
    return removeVolumeMeasurementPoint(
      measurementID: volumeMeasurements[index].id,
      pointID: pointID
    )
  }

  @discardableResult
  func removeEmptyVolumeMeasurements() -> Bool {
    let oldCount = volumeMeasurements.count
    volumeMeasurements.removeAll { $0.points.isEmpty }
    guard volumeMeasurements.count != oldCount else { return false }
    if let selectedVolumeMeasurementID,
       !volumeMeasurements.contains(where: { $0.id == selectedVolumeMeasurementID }) {
      self.selectedVolumeMeasurementID = volumeMeasurements.last?.id
      selectedVolumeMeasurementPointID = nil
    }
    return true
  }

  @discardableResult
  func removeSelectedVolumeMeasurement() -> Bool {
    guard let selectedVolumeMeasurementID else { return false }
    let oldCount = volumeMeasurements.count
    volumeMeasurements.removeAll { $0.id == selectedVolumeMeasurementID }
    guard volumeMeasurements.count != oldCount else { return false }
    self.selectedVolumeMeasurementID = volumeMeasurements.last?.id
    selectedVolumeMeasurementPointID = nil
    return true
  }

  @discardableResult
  func removeAllVolumeMeasurements() -> Bool {
    guard !volumeMeasurements.isEmpty else { return false }
    volumeMeasurements.removeAll()
    clearVolumeMeasurementSelection()
    return true
  }

  func renameVolumeMeasurement(id: UUID, to name: String) {
    guard let index = volumeMeasurements.firstIndex(where: { $0.id == id }) else { return }
    volumeMeasurements[index].name = name
  }

  func clearVolumeMeasurementSelection() {
    selectedVolumeMeasurementID = nil
    selectedVolumeMeasurementPointID = nil
  }

  func updateMeasurementScreenLabels(_ labels: [MeasurementScreenLabel]) {
    if measurementScreenLabels != labels {
      measurementScreenLabels = labels
    }
  }

  @discardableResult
  func requestRenderScreenshot(
    id: UUID = UUID(),
    to url: URL?,
    accessURL: URL?,
    maxWidth: Int? = nil,
    completion: @escaping (Result<URL, Error>) -> Void
  ) -> UUID {
    if let commandExecutor, !BorgVRCommandExecutionContext.executingAction {
      Task { @MainActor in
        do {
          var output: URL?
          try await commandExecutor.performResolvedAction(.captureScreenshot(path: url?.path, includeAlpha: true, maxWidth: maxWidth),
            source: BorgVRCommandExecutionContext.source) {
            let saved = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
              self.requestRenderScreenshot(id: id, to: url, accessURL: accessURL, maxWidth: maxWidth) {
                continuation.resume(with: $0)
              }
            }
            output = saved
            return .captureScreenshot(path: saved.path, includeAlpha: true, maxWidth: maxWidth)
          }
          if let output { completion(.success(output)) }
        } catch { completion(.failure(error)) }
      }
      return id
    }
    guard let renderScreenshotHandler else {
      completion(.failure(AppModelError.rendererUnavailable))
      return id
    }
    renderScreenshotHandler(id, url, accessURL, maxWidth, completion)
    return id
  }

  func cancelRenderScreenshot(id: UUID, error: Error) {
    renderScreenshotCancelHandler?(id, error)
  }

  func setRenderDisplaySyncEnabled(_ enabled: Bool) {
    renderDisplaySyncEnabled = enabled
    renderDisplaySyncHandler?(enabled)
  }

  func transferFunctionFileURL(for dataset: DatasetEntry? = nil, componentCount: Int? = nil) -> URL? {
    guard let dataset = dataset ?? activeDataset else { return nil }
    if dataset.uniqueId == activeDataset?.uniqueId,
       let metadata = activeDatasetMetadata, metadata.channelInterpretation != .independentChannels {
      return nil
    }

    switch dataset.source {
      case .local:
        let datasetURL: URL
        if dataset.identifier.hasPrefix("/") {
          datasetURL = URL(fileURLWithPath: dataset.identifier)
        } else if let documentsURL = documentsDirectoryURL() {
          datasetURL = documentsURL.appendingPathComponent(dataset.identifier)
        } else {
          return nil
        }
        let localURL = datasetURL.deletingPathExtension().appendingPathExtension("tf1d")
        movePersistentTransferFunctionIfNeeded(for: dataset, to: localURL,
          componentCount: componentCount ?? min(activeDatasetMetadata?.componentCount ?? 1,
            RenderingParameters.maximumTransferFunctionCount))
        return localURL

      case .builtIn:
        return persistentTransferFunctionFileURL(for: dataset)

      case .remote:
        return persistentTransferFunctionFileURL(for: dataset)
    }
  }

  func objectFileURL(for dataset: DatasetEntry? = nil) -> URL? {
    guard let dataset = dataset ?? activeDataset else { return nil }
    if case .local = dataset.source {
      return localCompanionFileURL(
        for: dataset,
        fileExtension: BorgVRMarkerFormat.fileExtension
      )
    }
    return DatasetStateStorage.objectFileURL(datasetID: dataset.uniqueId, logger: logger)
  }

  func measurementFileURL(for dataset: DatasetEntry? = nil) -> URL? {
    guard let dataset = dataset ?? activeDataset else { return nil }
    if case .local = dataset.source {
      return localCompanionFileURL(
        for: dataset,
        fileExtension: BorgVRMeasurementFormat.fileExtension
      )
    }
    return DatasetStateStorage.measurementFileURL(datasetID: dataset.uniqueId, logger: logger)
  }

  func viewStateFileURL(for dataset: DatasetEntry? = nil) -> URL? {
    guard let dataset = dataset ?? activeDataset else { return nil }
    if case .local = dataset.source {
      return localCompanionFileURL(
        for: dataset,
        fileExtension: BorgVRDatasetViewStateFormat.fileExtension
      )
    }
    return DatasetStateStorage.viewStateFileURL(datasetID: dataset.uniqueId, logger: logger)
  }

  func loadAutomaticallyManagedTransferFunctions(
    appSettings: AppSettings,
    metadata: BORGVRMetaData,
    renderingParameters: RenderingParameters
  ) {
    guard automaticallyLoadsDatasetState, appSettings.autoloadTF,
          metadata.channelInterpretation == .independentChannels,
          let url = transferFunctionFileURL(componentCount: renderingParameters.componentCount) else { return }
    _ = try? renderingParameters.loadDatasetTransferFunctions(from: url)
  }

  func loadAutomaticallyManagedDatasetState(
    appSettings: AppSettings,
    metadata: BORGVRMetaData,
    renderingParameters: RenderingParameters
  ) {
    guard automaticallyLoadsDatasetState, let dataset = activeDataset else { return }

    if appSettings.autoloadRenderState,
       let url = viewStateFileURL(for: dataset) {
      do {
        if FileManager.default.fileExists(atPath: url.path) {
          renderingParameters.applyDatasetViewState(
            try DatasetStateStorage.loadViewState(datasetID: dataset.uniqueId, from: url)
          )
        }
        try renderingParameters.loadPanelParameters(beside: url, brush: volumeBrush)
      } catch {
        logger.warning("Automatically loading dataset state failed: \(error.localizedDescription)")
      }
    }

    if groupSessionHost, metadata.channelInterpretation == .independentChannels,
       !appSettings.interfaceVisibility.renderModeIDs.contains(renderingParameters.renderMode.rawValue),
       let first = appSettings.interfaceVisibility.renderModeIDs.first, let mode = RenderMode(rawValue: first) {
      renderingParameters.renderMode = mode
    }

    if appSettings.autoloadObjects,
       let url = objectFileURL(for: dataset),
       FileManager.default.fileExists(atPath: url.path) {
      do {
        let contents = try DatasetStateStorage.loadObjects(
          datasetID: dataset.uniqueId,
          from: url
        )
        replaceVolumeMarkers(contents.markers)
        replaceSceneMeshInstances(contents.meshInstances)
      } catch {
        logger.warning("Automatically loading objects failed: \(error.localizedDescription)")
      }
    }

    if appSettings.autoloadMeasurements,
       let url = measurementFileURL(for: dataset),
       FileManager.default.fileExists(atPath: url.path) {
      do {
        replaceVolumeMeasurements(try DatasetStateStorage.loadMeasurements(
          datasetID: dataset.uniqueId,
          physicalExtent: metadata.physicalExtentMeters,
          from: url
        ))
      } catch {
        logger.warning("Automatically loading measurements failed: \(error.localizedDescription)")
      }
    }
  }

  func saveAutomaticallyManagedDatasetState(
    appSettings: AppSettings,
    renderingParameters: RenderingParameters
  ) {
    guard let dataset = activeDataset else { return }

    if appSettings.autoloadTF, let url = transferFunctionFileURL(for: dataset) {
      do {
        try renderingParameters.saveDatasetTransferFunctions(to: url)
      } catch {
        logger.warning("Automatically saving transfer functions failed: \(error.localizedDescription)")
      }
    }

    if appSettings.autoloadRenderState, let url = viewStateFileURL(for: dataset) {
      do {
        let state = renderingParameters.makeDatasetViewState(datasetID: dataset.uniqueId)
        try DatasetStateStorage.saveViewState(
          state,
          to: url
        )
        try PanelParameterStorage.saveDataset(common: state.common, brush: volumeBrush, beside: url)
      } catch {
        logger.warning("Automatically saving dataset state failed: \(error.localizedDescription)")
      }
    }

    if appSettings.autoloadObjects, let url = objectFileURL(for: dataset) {
      do {
        if volumeMarkers.isEmpty && sceneMeshInstances.isEmpty {
          try DatasetStateStorage.removeFileIfPresent(at: url)
        } else {
          try DatasetStateStorage.saveObjects(
            datasetID: dataset.uniqueId,
            markers: volumeMarkers,
            meshInstances: sceneMeshInstances,
            to: url
          )
        }
      } catch {
        logger.warning("Automatically saving objects failed: \(error.localizedDescription)")
      }
    }

    if appSettings.autoloadMeasurements, let url = measurementFileURL(for: dataset) {
      do {
        let measurements = volumeMeasurements.filter { !$0.points.isEmpty }
        if measurements.isEmpty {
          try DatasetStateStorage.removeFileIfPresent(at: url)
        } else {
          try DatasetStateStorage.saveMeasurements(
            datasetID: dataset.uniqueId,
            measurements: measurements,
            to: url
          )
        }
      } catch {
        logger.warning("Automatically saving measurements failed: \(error.localizedDescription)")
      }
    }
  }

  @discardableResult
  func restoreSavedDatasetState(renderingParameters: RenderingParameters) throws -> Bool {
    guard let dataset = activeDataset else { return false }
    var restored = false

    if let url = transferFunctionFileURL(for: dataset, componentCount: renderingParameters.componentCount) {
      restored = try renderingParameters.loadDatasetTransferFunctions(from: url)
    }
    if let url = viewStateFileURL(for: dataset) {
      if FileManager.default.fileExists(atPath: url.path) {
        renderingParameters.applyDatasetViewState(
          try DatasetStateStorage.loadViewState(datasetID: dataset.uniqueId, from: url)
        )
        restored = true
      }
      if try renderingParameters.loadPanelParameters(beside: url, brush: volumeBrush) { restored = true }
    }
    if let url = objectFileURL(for: dataset),
       FileManager.default.fileExists(atPath: url.path) {
      let contents = try DatasetStateStorage.loadObjects(datasetID: dataset.uniqueId, from: url)
      replaceVolumeMarkers(contents.markers)
      replaceSceneMeshInstances(contents.meshInstances)
      restored = true
    }
    if let metadata = activeDatasetMetadata,
       let url = measurementFileURL(for: dataset),
       FileManager.default.fileExists(atPath: url.path) {
      replaceVolumeMeasurements(
        try DatasetStateStorage.loadMeasurements(
          datasetID: dataset.uniqueId,
          physicalExtent: metadata.physicalExtentMeters,
          from: url
        )
      )
      restored = true
    }
    return restored
  }

  func datasetRenderKey(for dataset: DatasetEntry?) -> String {
    guard let dataset else { return "" }
    let sourceKey: String
    switch dataset.source {
      case .local:
        sourceKey = "local"
      case .builtIn:
        sourceKey = "builtIn"
      case let .remote(address, port, _):
        sourceKey = "remote:\(address):\(port)"
    }
    return "\(sourceKey)-\(dataset.identifier)"
  }

  var activeDatasetRenderKey: String {
    datasetRenderKey(for: activeDataset)
  }

  var rendererHasActiveDataset: Bool {
    !activeDatasetRenderKey.isEmpty && renderedDatasetKey == activeDatasetRenderKey
  }

  var rendererFailedActiveDataset: Bool {
    !activeDatasetRenderKey.isEmpty && failedRenderedDatasetKey == activeDatasetRenderKey
  }

  func prepareDatasetRenderer(key: String, metadata: BORGVRMetaData, requestID: UUID) {
    guard case .opening(let dataset, let currentRequestID) = datasetSessionState,
          currentRequestID == requestID, datasetRenderKey(for: dataset) == key else { return }
    activeDatasetMetadata = metadata
    datasetBufferingPhase = .preparingRenderer
  }

  func setDatasetBufferingPhase(_ phase: DatasetBufferingPhase, requestID: UUID) {
    guard case .opening(_, let currentRequestID) = datasetSessionState,
          currentRequestID == requestID, datasetBufferingPhase != phase else { return }
    datasetBufferingPhase = phase
  }

  @discardableResult
  func markRenderedDataset(key: String, requestID: UUID? = nil) -> Bool {
    guard !key.isEmpty else {
      renderedDatasetKey = ""
      failedRenderedDatasetKey = ""
      activeDatasetMetadata = nil
      return false
    }
    guard case .opening(let dataset, let currentRequestID) = datasetSessionState,
          currentRequestID == requestID, datasetRenderKey(for: dataset) == key else { return false }
    renderedDatasetKey = key
    failedRenderedDatasetKey = ""
    datasetSessionState = .rendering(dataset: dataset, requestID: currentRequestID)
    DatasetOpenHistory.shared.record(dataset.uniqueId)
    return true
  }

  func markRenderedDatasetFailed(key: String, error: Error) {
    renderedDatasetKey = ""
    failedRenderedDatasetKey = key
    activeDatasetMetadata = nil
    datasetCacheFailure = error as? RemoteCacheMappingFailure
  }

  func dismissDatasetCacheFailure() {
    guard datasetCacheFailure != nil else { return }
    closeDataset(destination: groupSessionHost ? .datasetSelection : .sharePlayWaiting(.datasetSource))
  }

  private func resetRenderedDatasetState() {
    datasetCacheFailure = nil
    datasetStreaming.track(nil)
    renderedDatasetKey = ""
    failedRenderedDatasetKey = ""
    activeDatasetMetadata = nil
    resetBrickReadbackState()
  }

  func resetBrickReadbackState() {
    brickReadbackCount = 0
    lastMissingBrickCount = 0
    consecutiveEmptyBrickReadbacks = 0
    completedRenderFrameCount = 0
    lastCompletedFrameDatasetKey = ""
  }

  func recordCompletedRenderFrame(datasetKey: String, missingBrickCount: Int) {
    completedRenderFrameCount += 1
    lastCompletedFrameDatasetKey = datasetKey
    brickReadbackCount += 1
    lastMissingBrickCount = missingBrickCount
    if missingBrickCount == 0 {
      consecutiveEmptyBrickReadbacks += 1
    } else {
      consecutiveEmptyBrickReadbacks = 0
    }
  }

  private func transferFunctionDirectoryURL() -> URL? {
    TransferFunctionCatalog.storageDirectoryURL(logger: logger)
  }

  private func persistentTransferFunctionFileURL(for dataset: DatasetEntry) -> URL? {
    guard let directoryURL = transferFunctionDirectoryURL() else { return nil }
    let fallbackName = URL(fileURLWithPath: dataset.identifier).deletingPathExtension().lastPathComponent
    let stem = sanitizedTransferFunctionFilename(dataset.uniqueId.isEmpty ? fallbackName : dataset.uniqueId)
    return directoryURL.appendingPathComponent(stem).appendingPathExtension("tf1d")
  }

  private func movePersistentTransferFunctionIfNeeded(for dataset: DatasetEntry, to localURL: URL, componentCount: Int) {
    guard let persistentURL = persistentTransferFunctionFileURL(for: dataset),
          persistentURL != localURL else {
      return
    }

    func companions(_ url: URL) -> [URL] {
      [false, true].flatMap {
        DatasetTransferFunctionStorage.fileURLs(baseURL: url, componentCount: componentCount, twoDimensional: $0)
      }
    }
    let sourceURLs = companions(persistentURL)
    let targetURLs = companions(localURL)
    let fileManager = FileManager.default
    for (source, target) in zip(sourceURLs, targetURLs) {
      guard fileManager.fileExists(atPath: source.path), !fileManager.fileExists(atPath: target.path) else { continue }
      do {
        try fileManager.moveItem(at: source, to: target)
        let recipe = TransferFunction1D.mixerURL(beside: source)
        if source.pathExtension == "tf1d", fileManager.fileExists(atPath: recipe.path) {
          try fileManager.moveItem(at: recipe, to: TransferFunction1D.mixerURL(beside: target))
        }
        logger.info("Transfer function moved to \(target.lastPathComponent)")
      } catch {
        logger.warning("Moving transfer function failed: \(error.localizedDescription)")
      }
    }
  }

  private func documentsDirectoryURL() -> URL? {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
  }

  private func localCompanionFileURL(
    for dataset: DatasetEntry,
    fileExtension: String
  ) -> URL? {
    let datasetURL: URL
    if dataset.identifier.hasPrefix("/") {
      datasetURL = URL(fileURLWithPath: dataset.identifier)
    } else if let documentsURL = documentsDirectoryURL() {
      datasetURL = documentsURL.appendingPathComponent(dataset.identifier)
    } else {
      return nil
    }
    return datasetURL.deletingPathExtension().appendingPathExtension(fileExtension)
  }

  private func sanitizedTransferFunctionFilename(_ filename: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
    let sanitizedScalars = filename.unicodeScalars.map { scalar in
      allowed.contains(scalar) ? Character(scalar) : "_"
    }
    let sanitized = String(sanitizedScalars).trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
    return sanitized.isEmpty ? "transfer-function" : sanitized
  }
}

enum AppModelError: LocalizedError {
  case rendererUnavailable

  var errorDescription: String? {
    switch self {
      case .rendererUnavailable:
        return String(localized: "Renderer is not available.")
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
