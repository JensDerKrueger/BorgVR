import SwiftUI

// MARK: - Bundle Extension

extension Bundle {
  /// The app's short version string from the Info.plist.
  var appVersion: String {
    return infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
  }

  /// The app's build number from the Info.plist.
  var appBuild: String {
    return infoDictionary?["CFBundleVersion"] as? String ?? "Unknown"
  }
}

// MARK: - OversamplingMode

/**
 Represents the mode used for oversampling in volume rendering.

 - staticMode: Use a fixed oversampling factor.
 - dynamicMode: Adjust oversampling dynamically based on performance.
 */
enum OversamplingMode: String {
  /// Use a fixed oversampling factor.
  case staticMode = "static"
  /// Adjust oversampling dynamically based on performance.
  case dynamicMode = "dynamic"
}

// MARK: - StoredAppModel

/**
 Manages application settings stored in `UserDefaults` via `@AppStorage`.

 Manages all persistent local state that should survive app restarts but remain private to the device.
 This includes settings, preferences, and session data.
 The model provides functionality for reading and writing to the system’s storage API.
*/
final class StoredAppModel: ObservableObject, InterfaceVisibilitySettings {

  /// Default values for all supported settings keys.
  static let values: [String: Any] = [
    "timeout": 2.0,
    "makeLocalCopy": true,
    "metadataCacheMB": 100,
    "progressiveLoading": true,
    "brickSize": BorgVRSharedDefaults.brickSize,
    "brickOverlap": BorgVRSharedDefaults.brickOverlap,
    "enableCompression": BorgVRSharedDefaults.compressionEnabled,
    "quantizeImportsTo8Bit": false,
    "importColorCompression": 0,
    "dicomResamplingFilter": BorgVRVolumeResamplingFilter.trilinear.rawValue,
    "borderMode": BorgVRSharedDefaults.borderMode,
    "screenSpaceError": 1.0,
    "initialBricks": 4000,
    "minHashTableSize": 16,
    "maxProbingAttempts": 32,
    "atlasSizeMB": 1500,
    "oversampling": 1.0,
    "sampleJitter": true,
    "blueNoiseJitter": true,
    "showDatasetBoundingBox": false,
    "alphaEpsilon": 0.0,
    "subbrickSkipping": true,
    "atlasCompression": 4,
    "opacityAdaptiveSampling": true,
    "oversamplingMode": OversamplingMode.dynamicMode.rawValue,
    "dropFPS": 20,
    "recoveryFPS": 100,
    "enableDatasetServer": false,
    "autoStartServer": false,
    "serverPort": BorgVRSharedDefaults.datasetServerPort,
    "serverPassword": "",
    "maxBricksPerGetRequest": BorgVRSharedDefaults.maximumBricksPerRequest,
    "sharePlayServerPort": BorgVRSharedDefaults.sharePlayServerPort,
    "enableWebServer": false,
    "webServerPort": BorgVRSharedDefaults.webServerPort,
    "webServerUsesTLS": true,
    "webServerCertificateData": Data(),
    "sharePlayWebServerPort": BorgVRSharedDefaults.sharePlayWebServerPort,
    "enableMCPServer": BorgVRMCPDefaults.enabled,
    "mcpServerPort": BorgVRMCPDefaults.port,
    "mcpAllowRemoteConnections": BorgVRMCPDefaults.allowRemoteConnections,
    "mcpAccessToken": BorgVRMCPDefaults.accessToken,
    "mcpServerCertificateData": Data(),
    "autoloadTF": false,
    "autoloadObjects": false,
    "autoloadMeasurements": false,
    "autoloadRenderState": false,
    "disableFoveation": false,
    "peripheralFilter": true,
    "renderQuality": 0.0,
    "foveationSamplingStrength": 1.0,
    "requestLowResLOD": true,
    "stopOnMiss": false,
    "showProfiling": false,
    "uiRenderModes": InterfaceVisibility.defaultRenderModes,
    "uiInteractionModes": InterfaceVisibility.allInteractions,
    "uiPanelButtons": InterfaceVisibility.allPanels,
    "showModeResetButtons": true,
    "showPanelButtons": true,
    "showNotifications": false,
    "hideBuiltInDatasets": false,
    "enableVoiceInput": false,
    "autostartVoiceInput": false,
    "enableVoiceOutput": false,
    "quickMarker": false,
    "quickMarkerDoublePinchInterval": 0.25,
    "showHandsAndAccessories": HandDisplayMode.defaultMode == .system,
    "showHandMeshes": HandDisplayMode.defaultMode == .mesh,
    "shareSpatialStylusPosition": true,
    "sharePlayDisplayName": "",
    "markerSpawnAtGaze": false,
    "projectObjectsOntoVolume": false,
    "projectMeasurementsOntoVolume": false,
    "markerDefaultRed": 1.0,
    "markerDefaultGreen": 0.08,
    "markerDefaultBlue": 0.02,
    "markerDefaultColorInitialized": false,
    "stylusStartFunction": SpatialStylusStartFunction.lastMode.rawValue,
    "stylusToolMode": SpatialToolMode.marker.rawValue,
    "leftControllerToolMode": SpatialToolMode.model.rawValue,
    "rightControllerToolMode": SpatialToolMode.model.rawValue,
    "controllerButtonAAction": SpatialControllerButtonAction.nextRenderMode.rawValue,
    "controllerButtonBAction": SpatialControllerButtonAction.nextControllerTool.rawValue,
    "controllerButtonXAction": SpatialControllerButtonAction.toggleCurrentEditor.rawValue,
    "controllerButtonYAction": SpatialControllerButtonAction.toggleMarkerWindow.rawValue,
    "leftControllerThumbstickXAction": SpatialControllerThumbstickAction.rotateY.rawValue,
    "leftControllerThumbstickYAction": SpatialControllerThumbstickAction.translateZ.rawValue,
    "rightControllerThumbstickXAction": SpatialControllerThumbstickAction.rotateY.rawValue,
    "rightControllerThumbstickYAction": SpatialControllerThumbstickAction.translateZ.rawValue
  ]

  init() {
    BorgVRSettingsStore.initializeSampleJitter()
    initializeMarkerDefaultColorIfNeeded()
    loadServers()
  }

  @MainActor
  func settingsStore() -> BorgVRSettingsStore {
    var values = Self.values
    values["appStoreUpdateChecksEnabled"] = true
    values.merge(ExplanationDialogPreference.defaultValues) { _, value in value }
    let extra = BorgVRSettingsStore.Entry.credentials(serverPassword: Binding(
      get: { self.serverPassword }, set: { self.serverPassword = $0 }
    )) + [SettingsServerRecord.servers(read: { self.servers }, write: { self.servers = $0 })]
    let tools = Set(SpatialToolMode.allCases.map(\.rawValue))
    let buttons = Set(SpatialControllerButtonAction.allCases.map(\.rawValue))
    let sticks = Set(SpatialControllerThumbstickAction.allCases.map(\.rawValue))
    return BorgVRSettingsStore(defaultValues: values, overrides: extra,
      maximumAtlasSizeMB: Int(ProcessInfo.processInfo.physicalMemory / 1024 / 1024),
      allowedStrings: [
        "stylusStartFunction": Set(SpatialStylusStartFunction.allCases.map(\.rawValue)),
        "stylusToolMode": tools, "leftControllerToolMode": tools, "rightControllerToolMode": tools,
        "controllerButtonAAction": buttons, "controllerButtonBAction": buttons,
        "controllerButtonXAction": buttons, "controllerButtonYAction": buttons,
        "leftControllerThumbstickXAction": sticks, "leftControllerThumbstickYAction": sticks,
        "rightControllerThumbstickXAction": sticks, "rightControllerThumbstickYAction": sticks
      ], didImport: { self.objectWillChange.send() })
  }

  // MARK: - Network Settings

  /// The address and port of the remote servers
  ///
  @AppStorage("serversData") private var serversData: Data = Data()
  private var isLoadingServers = false

  @Published var servers: [StoredServer] = [] {
    didSet {
      guard !isLoadingServers else { return }
      saveServers()
    }
  }

  /// Network timeout duration in seconds.
  @AppStorage("timeout") var timeout: Double = StoredAppModel.double("timeout")
  /// Whether to make a local copy of downloaded data.
  @AppStorage("makeLocalCopy") var makeLocalCopy: Bool = StoredAppModel.bool("makeLocalCopy")
  @AppStorage("metadataCacheMB") var metadataCacheMB: Int = StoredAppModel.int("metadataCacheMB")
  /// Whether to load the bricks progressively or upfront (false)
  @AppStorage("progressiveLoading") var progressiveLoading: Bool = StoredAppModel.bool("progressiveLoading")


  // MARK: - Brick and Compression Settings

  /// The size of each brick (in voxels).
  @AppStorage("brickSize") var brickSize: Int = StoredAppModel.int("brickSize")
  /// The overlap between adjacent bricks (in voxels).
  @AppStorage("brickOverlap") var brickOverlap: Int = StoredAppModel.int("brickOverlap")
  /// Whether to compress bricks when sending over network.
  @AppStorage("enableCompression") var enableCompression: Bool = StoredAppModel.bool("enableCompression")
  @AppStorage("quantizeImportsTo8Bit") var quantizeImportsTo8Bit = false
  @AppStorage("importColorCompression") var importColorCompression = 0
  @AppStorage("dicomResamplingFilter") var dicomResamplingFilter = BorgVRVolumeResamplingFilter.trilinear
  /// The border mode used for brick edges (e.g., "zeroes" or "clamp").
  @AppStorage("borderMode") var borderMode: String = StoredAppModel.string("borderMode")

  // MARK: - Rendering and Performance Settings

  /// The allowable screen-space error for LOD selection.
  @AppStorage("screenSpaceError") var screenSpaceError: Double = StoredAppModel.double("screenSpaceError")
  /// Initial number of bricks to load.
  @AppStorage("initialBricks") var initialBricks: Int = StoredAppModel.int("initialBricks")
  /// Minimum size (in MB) of the the bricks represented be the internal hash table.
  @AppStorage("minHashTableSize") var minHashTableSize: Int = StoredAppModel.int("minHashTableSize")
  ///  Maximum linear probing attempts in the hash table before giving up
  @AppStorage("maxProbingAttempts") var maxProbingAttempts: Int = StoredAppModel.int("maxProbingAttempts")
  /// Size of the texture atlas in megabytes.
  @AppStorage("atlasSizeMB") var atlasSizeMB: Int = StoredAppModel.int("atlasSizeMB")
  /// The oversampling factor for rendering.
  @AppStorage("oversampling") var oversampling: Double = StoredAppModel.double("oversampling")
  /// Whether to randomize the per-ray sampling phase.
  @AppStorage("sampleJitter") var sampleJitter: Bool = StoredAppModel.bool("sampleJitter")
  @AppStorage("blueNoiseJitter") var blueNoiseJitter: Bool = StoredAppModel.bool("blueNoiseJitter")
  @AppStorage("showDatasetBoundingBox")
  var showDatasetBoundingBox: Bool = StoredAppModel.bool("showDatasetBoundingBox")
  @AppStorage("alphaEpsilon") var alphaEpsilon: Double = StoredAppModel.double("alphaEpsilon")
  @AppStorage("subbrickSkipping") var subbrickSkipping: Bool = StoredAppModel.bool("subbrickSkipping") {
    didSet { objectWillChange.send() }
  }
  @AppStorage("atlasCompression") var atlasCompression: Int = StoredAppModel.int("atlasCompression")
  @AppStorage("opacityAdaptiveSampling") var opacityAdaptiveSampling: Bool = StoredAppModel.bool("opacityAdaptiveSampling") {
    didSet { objectWillChange.send() }
  }
  /// The oversampling mode ("static" or "dynamic").
  @AppStorage("oversamplingMode") var oversamplingMode: String = StoredAppModel.string("oversamplingMode")
  /// Target frames per second below which the step size is increase.
  @AppStorage("dropFPS") var dropFPS: Int = StoredAppModel.int("dropFPS")
  /// FPS at which recovery occurs after step size increment.
  @AppStorage("recoveryFPS") var recoveryFPS: Int = StoredAppModel.int("recoveryFPS")
  /// Whether the persistent dataset server can be started from the main menu.
  @AppStorage("enableDatasetServer") var enableDatasetServer: Bool = StoredAppModel.bool("enableDatasetServer")
  /// Whether the persistent dataset server should start automatically.
  @AppStorage("autoStartServer") var autoStartServer: Bool = StoredAppModel.bool("autoStartServer")
  /// Preferred port for the persistent dataset server.
  @AppStorage("serverPort") var serverPort: Int = StoredAppModel.int("serverPort")
  /// Optional password for the persistent dataset server.
  @Published private(set) var credentialStorageError: String?
  @Published var serverPassword = DatasetServerPasswordStore.load() {
    didSet { credentialStorageError = DatasetServerPasswordStore.save(serverPassword) }
  }
  /// Maximum number of bricks returned by a single get request.
  @AppStorage("maxBricksPerGetRequest") var maxBricksPerGetRequest: Int = StoredAppModel.int("maxBricksPerGetRequest")
  /// Preferred port for the temporary dataset server used by SharePlay hosts.
  @AppStorage("sharePlayServerPort") var sharePlayServerPort: Int = StoredAppModel.int("sharePlayServerPort")
  /// Whether to also expose the WebGPU browser frontend from dataset servers.
  @AppStorage("enableWebServer") var enableWebServer: Bool = StoredAppModel.bool("enableWebServer")
  /// Preferred port for the WebGPU browser frontend.
  @AppStorage("webServerPort") var webServerPort: Int = StoredAppModel.int("webServerPort")
  /// Whether the WebGPU browser frontend should be served over HTTPS.
  @AppStorage("webServerUsesTLS") var webServerUsesTLS: Bool = StoredAppModel.bool("webServerUsesTLS")
  /// Optional PKCS#12 identity used by the WebGPU browser frontend.
  @AppStorage("webServerCertificateData") var webServerCertificateData: Data = StoredAppModel.data("webServerCertificateData")
  /// Preferred port for the temporary WebGPU frontend used by SharePlay hosts.
  @AppStorage("sharePlayWebServerPort") var sharePlayWebServerPort: Int = StoredAppModel.int("sharePlayWebServerPort")
  @AppStorage("enableMCPServer") var enableMCPServer: Bool = StoredAppModel.bool("enableMCPServer")
  @AppStorage("mcpServerPort") var mcpServerPort: Int = StoredAppModel.int("mcpServerPort")
  @AppStorage("mcpAllowRemoteConnections")
  var mcpAllowRemoteConnections: Bool = StoredAppModel.bool("mcpAllowRemoteConnections")
  @AppStorage("mcpAccessToken") var mcpAccessToken: String = StoredAppModel.string("mcpAccessToken")
  @AppStorage("mcpServerCertificateData")
  var mcpServerCertificateData: Data = StoredAppModel.data("mcpServerCertificateData")
  /// Whether to automatically load the transfer function.
  @AppStorage("autoloadTF") var autoloadTF: Bool = StoredAppModel.bool("autoloadTF")
  /// Whether to automatically load and save placed objects and annotations.
  @AppStorage("autoloadObjects")
  var autoloadObjects: Bool = StoredAppModel.bool("autoloadObjects")
  /// Whether to automatically load and save measurements.
  @AppStorage("autoloadMeasurements")
  var autoloadMeasurements: Bool = StoredAppModel.bool("autoloadMeasurements")
  /// Whether to automatically load and save the dataset view and rendering state.
  @AppStorage("autoloadRenderState")
  var autoloadRenderState: Bool = StoredAppModel.bool("autoloadRenderState")
  /// Whether to disable the built-in foveation feature
  @AppStorage("disableFoveation") var disableFoveation: Bool = StoredAppModel.bool("disableFoveation")
  @AppStorage("peripheralFilter") var peripheralFilter: Bool = StoredAppModel.bool("peripheralFilter")
  @AppStorage("renderQuality") var renderQuality: Double = StoredAppModel.double("renderQuality")
  var compositorRenderQuality: Float {
    renderQuality.isFinite ? Float(min(1, max(0, renderQuality))) : 0
  }
  /// Strength of the rate map's sampling-distance adjustment, independent of system foveation.
  @AppStorage("foveationSamplingStrength")
  var foveationSamplingStrength: Double = StoredAppModel.double("foveationSamplingStrength")
  /// Whether to request a low resolution LOD along with the high res
  @AppStorage("requestLowResLOD") var requestLowResLOD: Bool = StoredAppModel.bool("requestLowResLOD")
  /// Whether the raycaster should terminate if a brick is missing
  @AppStorage("stopOnMiss") var stopOnMiss: Bool = StoredAppModel.bool("stopOnMiss")
  /// Whether the Profiling Button should be displayed
  @AppStorage("showProfiling") var showProfiling: Bool = StoredAppModel.bool("showProfiling")
  @AppStorage("uiRenderModes") var uiRenderModes: Int = InterfaceVisibility.defaultRenderModes
  @AppStorage("uiInteractionModes") var uiInteractionModes: Int = InterfaceVisibility.allInteractions
  @AppStorage("uiPanelButtons") var uiPanelButtons: Int = InterfaceVisibility.allPanels
  @AppStorage("showModeResetButtons") var showModeResetButtons: Bool = true
  @AppStorage("showPanelButtons") var showPanelButtons: Bool = true
  /// Whether the app displays notifictaions of background events
  @AppStorage("showNotifications") var showNotifications: Bool = StoredAppModel.bool("showNotifications")
  /// Whether bundled example datasets are omitted from the dataset picker.
  @AppStorage("hideBuiltInDatasets")
  var hideBuiltInDatasets: Bool = StoredAppModel.bool("hideBuiltInDatasets")
  /// Whether the voice input is eabled
  @AppStorage("enableVoiceInput") var enableVoiceInput: Bool = StoredAppModel.bool("enableVoiceInput")
  /// Whether the voice starts automatically when a dataset is opened
  @AppStorage("autostartVoiceInput") var autostartVoiceInput: Bool = StoredAppModel.bool("autostartVoiceInput")
  /// Whether voice output is eabled
  @AppStorage("enableVoiceOutput") var enableVoiceOutput: Bool = StoredAppModel.bool("enableVoiceOutput")
  /// Whether a double pinch can place a temporary marker without switching modes.
  @AppStorage("quickMarker") var quickMarker: Bool = StoredAppModel.bool("quickMarker")
  /// Maximum time between two pinches that should be interpreted as a Quick Marker gesture.
  @AppStorage("quickMarkerDoublePinchInterval") var quickMarkerDoublePinchInterval: Double = StoredAppModel.double("quickMarkerDoublePinchInterval")
  /// Whether visionOS may show the user's hands and tracked accessories in immersive content.
  @AppStorage("showHandsAndAccessories") var showHandsAndAccessories: Bool = StoredAppModel.bool("showHandsAndAccessories")
  @AppStorage("showHandMeshes") private var showHandMeshes: Bool = StoredAppModel.bool("showHandMeshes")
  var handDisplay: HandDisplayMode {
    get { showHandsAndAccessories ? .system : (showHandMeshes ? .mesh : .hidden) }
    set {
      showHandsAndAccessories = newValue == .system
      showHandMeshes = newValue == .mesh
    }
  }
  /// Keep the original key so an explicit decision not to share remains in effect.
  @AppStorage("shareSpatialStylusPosition") var shareHandAndToolPositions: Bool = StoredAppModel.bool("shareSpatialStylusPosition")
  /// Name shown to the other participants in a SharePlay session.
  @AppStorage("sharePlayDisplayName") var sharePlayDisplayName: String = StoredAppModel.string("sharePlayDisplayName")
  /// Whether hand-based object interaction uses the gaze ray instead of the pinch position.
  @AppStorage("markerSpawnAtGaze") var markerSpawnAtGaze: Bool = StoredAppModel.bool("markerSpawnAtGaze")
  /// Whether object placement and drawing should use the visible volume surface.
  @AppStorage("projectObjectsOntoVolume") var projectObjectsOntoVolume: Bool = StoredAppModel.bool("projectObjectsOntoVolume")
  /// Whether measurement points should use the visible volume surface.
  @AppStorage("projectMeasurementsOntoVolume") var projectMeasurementsOntoVolume: Bool = StoredAppModel.bool("projectMeasurementsOntoVolume")
  /// Default marker color components.
  @AppStorage("markerDefaultRed") var markerDefaultRed: Double = StoredAppModel.double("markerDefaultRed")
  @AppStorage("markerDefaultGreen") var markerDefaultGreen: Double = StoredAppModel.double("markerDefaultGreen")
  @AppStorage("markerDefaultBlue") var markerDefaultBlue: Double = StoredAppModel.double("markerDefaultBlue")
  @AppStorage("markerDefaultColorInitialized") private var markerDefaultColorInitialized: Bool = StoredAppModel.bool("markerDefaultColorInitialized")
  /// Tool selected when a dataset is opened and the current tools for spatial accessories.
  @AppStorage("stylusStartFunction") private var stylusStartFunctionValue: String = StoredAppModel.string("stylusStartFunction")
  @AppStorage("stylusToolMode") private var stylusToolMode: String = StoredAppModel.string("stylusToolMode")
  @AppStorage("leftControllerToolMode") private var leftControllerToolMode: String = StoredAppModel.string("leftControllerToolMode")
  @AppStorage("rightControllerToolMode") private var rightControllerToolMode: String = StoredAppModel.string("rightControllerToolMode")
  /// User-configurable shortcuts for spatial-controller face buttons.
  @AppStorage("controllerButtonAAction") var controllerButtonAAction: String = StoredAppModel.string("controllerButtonAAction")
  @AppStorage("controllerButtonBAction") var controllerButtonBAction: String = StoredAppModel.string("controllerButtonBAction")
  @AppStorage("controllerButtonXAction") var controllerButtonXAction: String = StoredAppModel.string("controllerButtonXAction")
  @AppStorage("controllerButtonYAction") var controllerButtonYAction: String = StoredAppModel.string("controllerButtonYAction")
  /// User-configurable model transform actions for each controller thumbstick axis.
  @AppStorage("leftControllerThumbstickXAction") var leftControllerThumbstickXAction: String = StoredAppModel.string("leftControllerThumbstickXAction")
  @AppStorage("leftControllerThumbstickYAction") var leftControllerThumbstickYAction: String = StoredAppModel.string("leftControllerThumbstickYAction")
  @AppStorage("rightControllerThumbstickXAction") var rightControllerThumbstickXAction: String = StoredAppModel.string("rightControllerThumbstickXAction")
  @AppStorage("rightControllerThumbstickYAction") var rightControllerThumbstickYAction: String = StoredAppModel.string("rightControllerThumbstickYAction")

  var stylusStartFunction: SpatialStylusStartFunction {
    get { SpatialStylusStartFunction(rawValue: stylusStartFunctionValue) ?? .lastMode }
    set { stylusStartFunctionValue = newValue.rawValue }
  }

  var stylusTool: SpatialToolMode {
    get { SpatialToolMode(rawValue: stylusToolMode) ?? .marker }
    set { stylusToolMode = newValue.rawValue }
  }

  func controllerTool(for chirality: BorgSpatialInputChirality) -> SpatialToolMode {
    switch chirality {
      case .left:
        SpatialToolMode(rawValue: leftControllerToolMode) ?? .model
      case .right, .unspecified:
        SpatialToolMode(rawValue: rightControllerToolMode) ?? .model
    }
  }

  func setControllerTool(
    _ tool: SpatialToolMode,
    for chirality: BorgSpatialInputChirality
  ) {
    switch chirality {
      case .left:
        leftControllerToolMode = tool.rawValue
      case .right, .unspecified:
        rightControllerToolMode = tool.rawValue
    }
  }

  var markerDefaultColorSIMD: SIMD4<Float> {
    SIMD4<Float>(
      Float(markerDefaultRed),
      Float(markerDefaultGreen),
      Float(markerDefaultBlue),
      1
    )
  }

  func controllerAction(
    for button: SpatialControllerFaceButton,
    chirality: BorgSpatialInputChirality
  ) -> SpatialControllerButtonAction {
    let rawValue: String
    switch (chirality, button.position) {
      case (.left, .primary): rawValue = controllerButtonXAction
      case (.left, .secondary): rawValue = controllerButtonYAction
      case (.right, .primary), (.unspecified, .primary):
        rawValue = controllerButtonAAction
      case (.right, .secondary), (.unspecified, .secondary):
        rawValue = controllerButtonBAction
    }
    return SpatialControllerButtonAction(rawValue: rawValue) ?? .none
  }

  func controllerThumbstickAction(
    for chirality: BorgSpatialInputChirality,
    axis: SpatialControllerThumbstickAxis
  ) -> SpatialControllerThumbstickAction {
    let rawValue: String
    switch (chirality, axis) {
      case (.left, .horizontal): rawValue = leftControllerThumbstickXAction
      case (.left, .vertical): rawValue = leftControllerThumbstickYAction
      case (.right, .horizontal), (.unspecified, .horizontal):
        rawValue = rightControllerThumbstickXAction
      case (.right, .vertical), (.unspecified, .vertical):
        rawValue = rightControllerThumbstickYAction
    }
    return SpatialControllerThumbstickAction(rawValue: rawValue) ??
      (axis == .horizontal ? .rotateY : .translateZ)
  }


  // MARK: - Convenience Accessors

  /**
   Retrieves an `Int` for the given key from `UserDefaults`, or falls back to the default value.

   - Parameter key: The settings key.
   - Returns: The stored or default integer value.
   */
  static func int(_ key: String) -> Int {
    if let value = UserDefaults.standard.object(forKey: key) as? Int {
      return value
    }
    return StoredAppModel.values[key] as? Int ?? 0
  }

  /**
   Retrieves a `Double` for the given key from `UserDefaults`, or falls back to the default value.

   - Parameter key: The settings key.
   - Returns: The stored or default double value.
   */
  static func double(_ key: String) -> Double {
    if let value = UserDefaults.standard.object(forKey: key) as? Double {
      return value
    }
    return StoredAppModel.values[key] as? Double ?? 0.0
  }

  /**
   Retrieves a `Float` for the given key from `UserDefaults`, or falls back to the default value.

   - Parameter key: The settings key.
   - Returns: The stored or default float value.
   */
  static func float(_ key: String) -> Float {
    if let value = UserDefaults.standard.object(forKey: key) as? Double {
      return Float(value)
    }
    return Float(StoredAppModel.values[key] as? Double ?? 0.0)
  }

  /**
   Retrieves a `String` for the given key from `UserDefaults`, or falls back to the default value.

   - Parameter key: The settings key.
   - Returns: The stored or default string.
   */
  static func string(_ key: String) -> String {
    if let value = UserDefaults.standard.object(forKey: key) as? String {
      return value
    }
    return StoredAppModel.values[key] as? String ?? ""
  }

  /**
   Retrieves `Data` for the given key from `UserDefaults`, or falls back to the default value.

   - Parameter key: The settings key.
   - Returns: The stored or default data value.
   */
  static func data(_ key: String) -> Data {
    if let value = UserDefaults.standard.object(forKey: key) as? Data {
      return value
    }
    return StoredAppModel.values[key] as? Data ?? Data()
  }

  /**
   Retrieves a `Bool` for the given key from `UserDefaults`, or falls back to the default value.

   - Parameter key: The settings key.
   - Returns: The stored or default boolean.
   */
  static func bool(_ key: String) -> Bool {
    if let value = UserDefaults.standard.object(forKey: key) as? Bool {
      return value
    }
    return StoredAppModel.values[key] as? Bool ?? false
  }

  /// Password for the optional PKCS#12 identity.
  var webServerCertificatePassword: String {
    get { WebServerCertificatePasswordStore.load() }
    set { try? WebServerCertificatePasswordStore.save(newValue) }
  }

  var mcpServerCertificatePassword: String {
    get { MCPServerCertificatePasswordStore.load() }
    set { try? MCPServerCertificatePasswordStore.save(newValue) }
  }

  private func initializeMarkerDefaultColorIfNeeded() {
    guard !markerDefaultColorInitialized else {
      return
    }
    markerDefaultRed = Double.random(in: 0.2...1.0)
    markerDefaultGreen = Double.random(in: 0.2...1.0)
    markerDefaultBlue = Double.random(in: 0.2...1.0)
    markerDefaultColorInitialized = true
  }

  func resetRenderingDefaults() {
    showDatasetBoundingBox = Self.values["showDatasetBoundingBox"] as? Bool ?? false
    disableFoveation = Self.values["disableFoveation"] as? Bool ?? false
    peripheralFilter = Self.values["peripheralFilter"] as? Bool ?? true
    renderQuality = Self.values["renderQuality"] as? Double ?? 0
    foveationSamplingStrength = Self.values["foveationSamplingStrength"] as? Double ?? 1.0
    oversampling = Self.values["oversampling"] as? Double ?? 1.0
    oversamplingMode = Self.values["oversamplingMode"] as? String ?? OversamplingMode.dynamicMode.rawValue
    sampleJitter = Self.values["sampleJitter"] as? Bool ?? true
    blueNoiseJitter = Self.values["blueNoiseJitter"] as? Bool ?? true
    atlasCompression = Self.values["atlasCompression"] as? Int ?? 4
    alphaEpsilon = Self.values["alphaEpsilon"] as? Double ?? 0.0
    subbrickSkipping = Self.values["subbrickSkipping"] as? Bool ?? true
    opacityAdaptiveSampling = Self.values["opacityAdaptiveSampling"] as? Bool ?? true
    dropFPS = Self.values["dropFPS"] as? Int ?? 20
    recoveryFPS = Self.values["recoveryFPS"] as? Int ?? 100
  }

  func resetBackgroundServerDefaults() {
    enableDatasetServer = Self.values["enableDatasetServer"] as? Bool ?? false
    autoStartServer = Self.values["autoStartServer"] as? Bool ?? false
    serverPort = Self.values["serverPort"] as? Int ?? BorgVRSharedDefaults.datasetServerPort
    serverPassword = Self.values["serverPassword"] as? String ?? ""
    maxBricksPerGetRequest = Self.values["maxBricksPerGetRequest"] as? Int
      ?? BorgVRSharedDefaults.maximumBricksPerRequest
    enableWebServer = Self.values["enableWebServer"] as? Bool ?? false
    webServerPort = Self.values["webServerPort"] as? Int ?? BorgVRSharedDefaults.webServerPort
    webServerUsesTLS = Self.values["webServerUsesTLS"] as? Bool ?? true
    webServerCertificateData = Self.values["webServerCertificateData"] as? Data ?? Data()
    WebServerCertificatePasswordStore.delete()
  }

  func resetAdHocServerDefaults() {
    sharePlayServerPort = Self.values["sharePlayServerPort"] as? Int
      ?? BorgVRSharedDefaults.sharePlayServerPort
    sharePlayWebServerPort = Self.values["sharePlayWebServerPort"] as? Int
      ?? BorgVRSharedDefaults.sharePlayWebServerPort
  }

  func resetMCPDefaults() {
    enableMCPServer = BorgVRMCPDefaults.enabled
    mcpServerPort = BorgVRMCPDefaults.port
    mcpAllowRemoteConnections = BorgVRMCPDefaults.allowRemoteConnections
    mcpAccessToken = BorgVRMCPDefaults.accessToken
    mcpServerCertificateData = Data()
    MCPServerCertificatePasswordStore.delete()
  }

  private func loadServers() {
    isLoadingServers = true
    defer { isLoadingServers = false }

    guard !serversData.isEmpty else { return }
    do { servers = try JSONDecoder().decode([StoredServer].self, from: serversData) }
    catch is DecodingError { serversData = Data() }
    catch { credentialStorageError = error.localizedDescription }
  }

  private func saveServers() {
    do {
      serversData = try JSONEncoder().encode(servers)
      credentialStorageError = nil
    } catch { credentialStorageError = error.localizedDescription }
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
