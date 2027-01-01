import SwiftUI
import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum OversamplingMode: String {
  case staticMode = "static"
  case dynamicMode = "dynamic"
}

enum RenderBackgroundMode: String, CaseIterable, Identifiable {
  case system
  case solid
  case gradient

  var id: String { rawValue }

  var label: String {
    switch self {
      case .system: return String(localized: "System color")
      case .solid: return String(localized: "Custom color")
      case .gradient: return String(localized: "Vertical gradient")
    }
  }
}

enum AppLogLevel: String, CaseIterable, Identifiable {
  case dev
  case progress
  case info
  case warning
  case error

  var id: String { rawValue }

  var level: LogLevel {
    switch self {
      case .dev: return .dev
      case .progress: return .progress
      case .info: return .info
      case .warning: return .warning
      case .error: return .error
    }
  }

  var label: LocalizedStringKey {
    switch self {
      case .dev: return "log_level_dev"
      case .progress: return "log_level_progress"
      case .info: return "log_level_info"
      case .warning: return "log_level_warning"
      case .error: return "log_level_error"
    }
  }
}


final class AppSettings: ObservableObject, InterfaceVisibilitySettings {
  private static let maximum3DTextureDimension = 2048
#if os(iOS)
  // iOS can fail to map very large shared 3D texture allocations even on
  // 64-bit devices. Keep the default/settings cap below that practical limit.
  private static let maximumSingleAtlasAllocationMB = 2048
#endif

  static var physicalMemoryMB: Int {
    Int(ProcessInfo.processInfo.physicalMemory / 1024 / 1024)
  }

  static var maximumAtlasTextureSizeMB: Int {
    let dimension = Int64(maximum3DTextureDimension)
    let bytes = dimension * dimension * dimension
    return Int(bytes / 1024 / 1024)
  }

  static var maximumAtlasSizeMB: Int {
#if os(iOS)
    max(128, min(physicalMemoryMB, maximumAtlasTextureSizeMB, maximumSingleAtlasAllocationMB))
#else
    max(128, min(physicalMemoryMB, maximumAtlasTextureSizeMB))
#endif
  }

  static var defaultAtlasSizeMB: Int {
#if os(iOS)
    max(128, min(1024, maximumAtlasSizeMB))
#else
    max(128, min(physicalMemoryMB / 2, maximumAtlasSizeMB))
#endif
  }

  private static var defaultAtlasCompression: Int {
#if os(iOS)
    8
#else
    0
#endif
  }

  private static var defaultOversampling: Double {
#if os(iOS) || os(macOS)
    2.0
#else
    1.0
#endif
  }

  private static var defaultDropFPS: Int {
#if os(iOS) || os(macOS)
    10
#else
    20
#endif
  }

  private static var defaultRecoveryFPS: Int {
#if os(iOS) || os(macOS)
    40
#else
    100
#endif
  }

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
    "normalizeIsoSurfaceExport": false,
    "screenSpaceError": 0.25,
    "initialBricks": 4000,
    "minHashTableSize": 16,
    "maxProbingAttempts": 32,
    "maxBricksPerGetRequest": BorgVRSharedDefaults.maximumBricksPerRequest,
    "atlasSizeMB": defaultAtlasSizeMB,
    "oversampling": defaultOversampling,
    "screenFieldOfView": 45.0,
    "parallelProjection": false,
    "showDatasetBoundingBox": false,
    "sampleJitter": true,
    "blueNoiseJitter": true,
    "lodBlending": true,
    "alphaEpsilon": 0.0,
    "subbrickSkipping": true,
    "atlasCompression": defaultAtlasCompression,
    "opacityAdaptiveSampling": true,
    "showBrickVisualization": false,
    "showLogButton": false,
    "showPerformanceButton": true,
    "uiRenderModes": InterfaceVisibility.defaultRenderModes,
    "uiInteractionModes": InterfaceVisibility.allInteractions,
    "uiPanelButtons": InterfaceVisibility.allPanels,
    "showModeResetButtons": true,
    "showPanelButtons": true,
    "hideBuiltInDatasets": false,
    "oversamplingMode": OversamplingMode.dynamicMode.rawValue,
    "dropFPS": defaultDropFPS,
    "recoveryFPS": defaultRecoveryFPS,
    "enableDatasetServer": false,
    "autoStartServer": false,
    "serverPort": BorgVRSharedDefaults.datasetServerPort,
    "serverPassword": "",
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
    "requestLowResLOD": true,
    "stopOnMiss": false,
    "renderBackgroundMode": RenderBackgroundMode.gradient.rawValue,
    "renderBackgroundPrimaryRed": 0.2156862745,
    "renderBackgroundPrimaryGreen": 0.8274509804,
    "renderBackgroundPrimaryBlue": 0.9411764706,
    "renderBackgroundPrimaryAlpha": 1.0,
    "renderBackgroundSecondaryRed": 0.0705882353,
    "renderBackgroundSecondaryGreen": 0.1960784314,
    "renderBackgroundSecondaryBlue": 0.3294117647,
    "renderBackgroundSecondaryAlpha": 1.0,
    "sharePlayDisplayName": "",
    "logLevel": AppLogLevel.warning.rawValue
  ]

  @AppStorage("serversData") private var serversData: Data = Data()
  private var isLoadingServers = false

  @Published var servers: [StoredServer] = [] {
    didSet {
      guard !isLoadingServers else { return }
      saveServers()
    }
  }

  @AppStorage("timeout") var timeout: Double = AppSettings.double("timeout")
  @AppStorage("makeLocalCopy") var makeLocalCopy: Bool = AppSettings.bool("makeLocalCopy")
  @AppStorage("metadataCacheMB") var metadataCacheMB: Int = AppSettings.int("metadataCacheMB")
  @AppStorage("progressiveLoading") var progressiveLoading: Bool = AppSettings.bool("progressiveLoading")
  @AppStorage("brickSize") var brickSize: Int = AppSettings.int("brickSize")
  @AppStorage("brickOverlap") var brickOverlap: Int = AppSettings.int("brickOverlap")
  @AppStorage("enableCompression") var enableCompression: Bool = AppSettings.bool("enableCompression")
  @AppStorage("quantizeImportsTo8Bit") var quantizeImportsTo8Bit = false
  @AppStorage("importColorCompression") var importColorCompression = 0
  @AppStorage("dicomResamplingFilter") var dicomResamplingFilter = BorgVRVolumeResamplingFilter.trilinear
  @AppStorage("borderMode") var borderMode: String = AppSettings.string("borderMode")
  @AppStorage("normalizeIsoSurfaceExport")
  var normalizeIsoSurfaceExport: Bool = AppSettings.bool("normalizeIsoSurfaceExport")
  @AppStorage("screenSpaceError") var screenSpaceError: Double = AppSettings.double("screenSpaceError")
  @AppStorage("initialBricks") var initialBricks: Int = AppSettings.int("initialBricks")
  @AppStorage("minHashTableSize") var minHashTableSize: Int = AppSettings.int("minHashTableSize")
  @AppStorage("maxProbingAttempts") var maxProbingAttempts: Int = AppSettings.int("maxProbingAttempts")
  @AppStorage("maxBricksPerGetRequest") var maxBricksPerGetRequest: Int = AppSettings.int("maxBricksPerGetRequest")
  @AppStorage("atlasSizeMB") var atlasSizeMB: Int = AppSettings.int("atlasSizeMB")
  @AppStorage("oversampling") var oversampling: Double = AppSettings.double("oversampling")
  @AppStorage("screenFieldOfView") var screenFieldOfView: Double = AppSettings.double("screenFieldOfView")
  @AppStorage("parallelProjection") var parallelProjection: Bool = AppSettings.bool("parallelProjection")
  @AppStorage("showDatasetBoundingBox")
  var showDatasetBoundingBox: Bool = AppSettings.bool("showDatasetBoundingBox")
  @AppStorage("sampleJitter") var sampleJitter: Bool = AppSettings.bool("sampleJitter")
  @AppStorage("blueNoiseJitter") var blueNoiseJitter: Bool = AppSettings.bool("blueNoiseJitter")
  @AppStorage("lodBlending") var lodBlending: Bool = AppSettings.bool("lodBlending")
  @AppStorage("atlasCompression") var atlasCompression: Int = AppSettings.int("atlasCompression")
  @AppStorage("alphaEpsilon") var alphaEpsilon: Double = AppSettings.double("alphaEpsilon")
  @AppStorage("subbrickSkipping") var subbrickSkipping: Bool = AppSettings.bool("subbrickSkipping") {
    didSet { objectWillChange.send() }
  }
  @AppStorage("opacityAdaptiveSampling") var opacityAdaptiveSampling: Bool = AppSettings.bool("opacityAdaptiveSampling") {
    didSet { objectWillChange.send() }
  }
  @AppStorage("showBrickVisualization")
  var showBrickVisualization: Bool = AppSettings.bool("showBrickVisualization")
  @AppStorage("showLogButton") var showLogButton: Bool = AppSettings.bool("showLogButton")
  @AppStorage("showPerformanceButton") var showPerformanceButton: Bool = true
  @AppStorage("uiRenderModes") var uiRenderModes: Int = InterfaceVisibility.defaultRenderModes
  @AppStorage("uiInteractionModes") var uiInteractionModes: Int = InterfaceVisibility.allInteractions
  @AppStorage("uiPanelButtons") var uiPanelButtons: Int = InterfaceVisibility.allPanels
  @AppStorage("showModeResetButtons") var showModeResetButtons: Bool = true
  @AppStorage("showPanelButtons") var showPanelButtons: Bool = true
  @AppStorage("hideBuiltInDatasets")
  var hideBuiltInDatasets: Bool = AppSettings.bool("hideBuiltInDatasets")
  @AppStorage("oversamplingMode") var oversamplingMode: String = AppSettings.string("oversamplingMode")
  @AppStorage("dropFPS") var dropFPS: Int = AppSettings.int("dropFPS")
  @AppStorage("recoveryFPS") var recoveryFPS: Int = AppSettings.int("recoveryFPS")
  @AppStorage("enableDatasetServer") var enableDatasetServer: Bool = AppSettings.bool("enableDatasetServer")
  @AppStorage("autoStartServer") var autoStartServer: Bool = AppSettings.bool("autoStartServer")
  @AppStorage("serverPort") var serverPort: Int = AppSettings.int("serverPort")
  @Published private(set) var credentialStorageError: String?
  @Published var serverPassword = DatasetServerPasswordStore.load() {
    didSet { credentialStorageError = DatasetServerPasswordStore.save(serverPassword) }
  }
  @AppStorage("sharePlayServerPort") var sharePlayServerPort: Int = AppSettings.int("sharePlayServerPort")
  @AppStorage("enableWebServer") var enableWebServer: Bool = AppSettings.bool("enableWebServer")
  @AppStorage("webServerPort") var webServerPort: Int = AppSettings.int("webServerPort")
  @AppStorage("webServerUsesTLS") var webServerUsesTLS: Bool = AppSettings.bool("webServerUsesTLS")
  @AppStorage("webServerCertificateData") var webServerCertificateData: Data = AppSettings.data("webServerCertificateData")
  @AppStorage("sharePlayWebServerPort") var sharePlayWebServerPort: Int = AppSettings.int("sharePlayWebServerPort")
  @AppStorage("enableMCPServer") var enableMCPServer: Bool = AppSettings.bool("enableMCPServer")
  @AppStorage("mcpServerPort") var mcpServerPort: Int = AppSettings.int("mcpServerPort")
  @AppStorage("mcpAllowRemoteConnections")
  var mcpAllowRemoteConnections: Bool = AppSettings.bool("mcpAllowRemoteConnections")
  @AppStorage("mcpAccessToken") var mcpAccessToken: String = AppSettings.string("mcpAccessToken")
  @AppStorage("mcpServerCertificateData")
  var mcpServerCertificateData: Data = AppSettings.data("mcpServerCertificateData")
  @AppStorage("autoloadTF") var autoloadTF: Bool = AppSettings.bool("autoloadTF")
  @AppStorage("autoloadObjects") var autoloadObjects: Bool = AppSettings.bool("autoloadObjects")
  @AppStorage("autoloadMeasurements")
  var autoloadMeasurements: Bool = AppSettings.bool("autoloadMeasurements")
  @AppStorage("autoloadRenderState")
  var autoloadRenderState: Bool = AppSettings.bool("autoloadRenderState")
  @AppStorage("requestLowResLOD") var requestLowResLOD: Bool = AppSettings.bool("requestLowResLOD")
  @AppStorage("stopOnMiss") var stopOnMiss: Bool = AppSettings.bool("stopOnMiss")
  @AppStorage("renderBackgroundMode") var renderBackgroundMode: String = AppSettings.string("renderBackgroundMode")
  @AppStorage("renderBackgroundPrimaryRed") private var renderBackgroundPrimaryRed: Double = AppSettings.double("renderBackgroundPrimaryRed")
  @AppStorage("renderBackgroundPrimaryGreen") private var renderBackgroundPrimaryGreen: Double = AppSettings.double("renderBackgroundPrimaryGreen")
  @AppStorage("renderBackgroundPrimaryBlue") private var renderBackgroundPrimaryBlue: Double = AppSettings.double("renderBackgroundPrimaryBlue")
  @AppStorage("renderBackgroundPrimaryAlpha") private var renderBackgroundPrimaryAlpha: Double = AppSettings.double("renderBackgroundPrimaryAlpha")
  @AppStorage("renderBackgroundSecondaryRed") private var renderBackgroundSecondaryRed: Double = AppSettings.double("renderBackgroundSecondaryRed")
  @AppStorage("renderBackgroundSecondaryGreen") private var renderBackgroundSecondaryGreen: Double = AppSettings.double("renderBackgroundSecondaryGreen")
  @AppStorage("renderBackgroundSecondaryBlue") private var renderBackgroundSecondaryBlue: Double = AppSettings.double("renderBackgroundSecondaryBlue")
  @AppStorage("renderBackgroundSecondaryAlpha") private var renderBackgroundSecondaryAlpha: Double = AppSettings.double("renderBackgroundSecondaryAlpha")
  @AppStorage("sharePlayDisplayName") var sharePlayDisplayName: String = AppSettings.string("sharePlayDisplayName")
  @AppStorage("logLevel") var logLevel: String = AppSettings.string("logLevel")

  var selectedLogLevel: AppLogLevel {
    AppLogLevel(rawValue: logLevel) ?? .warning
  }

  var renderBackgroundPrimaryColor: Color {
    get {
      Color(
        red: renderBackgroundPrimaryRed,
        green: renderBackgroundPrimaryGreen,
        blue: renderBackgroundPrimaryBlue,
        opacity: renderBackgroundPrimaryAlpha
      )
    }
    set {
      setPrimaryBackgroundColor(newValue)
    }
  }

  var renderBackgroundSecondaryColor: Color {
    get {
      Color(
        red: renderBackgroundSecondaryRed,
        green: renderBackgroundSecondaryGreen,
        blue: renderBackgroundSecondaryBlue,
        opacity: renderBackgroundSecondaryAlpha
      )
    }
    set {
      setSecondaryBackgroundColor(newValue)
    }
  }

  init() {
    BorgVRSettingsStore.initializeSampleJitter()
    clampAtlasSizeToSupportedRange()
    loadServers()
  }

  @MainActor
  func settingsStore(overrides: [BorgVRSettingsStore.Entry] = [], didImport: @escaping () -> Void = {}) -> BorgVRSettingsStore {
    var values = Self.values
    values["appStoreUpdateChecksEnabled"] = true
    values.merge(ExplanationDialogPreference.defaultValues) { _, value in value }
    let extra = BorgVRSettingsStore.Entry.credentials(serverPassword: Binding(
      get: { self.serverPassword }, set: { self.serverPassword = $0 }
    )) + [SettingsServerRecord.servers(read: { self.servers }, write: { self.servers = $0 })]
    return BorgVRSettingsStore(defaultValues: values, overrides: extra + overrides,
      maximumAtlasSizeMB: Self.maximumAtlasSizeMB, didImport: {
        self.objectWillChange.send()
        didImport()
      })
  }

  static func int(_ key: String) -> Int {
    if let value = UserDefaults.standard.object(forKey: key) as? Int {
      return value
    }
    return values[key] as? Int ?? 0
  }

  static func double(_ key: String) -> Double {
    if let value = UserDefaults.standard.object(forKey: key) as? Double {
      return value
    }
    return values[key] as? Double ?? 0
  }

  static func float(_ key: String) -> Float {
    if let value = UserDefaults.standard.object(forKey: key) as? Double {
      return Float(value)
    }
    return Float(values[key] as? Double ?? 0)
  }

  static func string(_ key: String) -> String {
    if let value = UserDefaults.standard.object(forKey: key) as? String {
      return value
    }
    return values[key] as? String ?? ""
  }

  static func data(_ key: String) -> Data {
    if let value = UserDefaults.standard.object(forKey: key) as? Data {
      return value
    }
    return values[key] as? Data ?? Data()
  }

  static func bool(_ key: String) -> Bool {
    if let value = UserDefaults.standard.object(forKey: key) as? Bool {
      return value
    }
    return values[key] as? Bool ?? false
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

  private func clampAtlasSizeToSupportedRange() {
    atlasSizeMB = min(max(128, atlasSizeMB), Self.maximumAtlasSizeMB)
  }

  func resetGeneralDefaults() {
    autoloadTF = Self.boolDefault("autoloadTF")
    autoloadObjects = Self.boolDefault("autoloadObjects")
    autoloadMeasurements = Self.boolDefault("autoloadMeasurements")
    autoloadRenderState = Self.boolDefault("autoloadRenderState")
    hideBuiltInDatasets = Self.boolDefault("hideBuiltInDatasets")
    logLevel = Self.stringDefault("logLevel")
  }

  func resetInterfaceDefaults() {
    interfaceVisibility = InterfaceVisibility()
    showBrickVisualization = Self.boolDefault("showBrickVisualization")
    showLogButton = Self.boolDefault("showLogButton")
    showPerformanceButton = Self.boolDefault("showPerformanceButton")
  }

  func resetRenderingDefaults() {
    showDatasetBoundingBox = Self.boolDefault("showDatasetBoundingBox")
    screenFieldOfView = Self.doubleDefault("screenFieldOfView")
    parallelProjection = Self.boolDefault("parallelProjection")
    oversampling = Self.doubleDefault("oversampling")
    sampleJitter = Self.boolDefault("sampleJitter")
    blueNoiseJitter = Self.boolDefault("blueNoiseJitter")
    lodBlending = Self.boolDefault("lodBlending")
    atlasCompression = Self.intDefault("atlasCompression")
    alphaEpsilon = Self.doubleDefault("alphaEpsilon")
    subbrickSkipping = Self.boolDefault("subbrickSkipping")
    opacityAdaptiveSampling = Self.boolDefault("opacityAdaptiveSampling")
    oversamplingMode = Self.stringDefault("oversamplingMode")
    dropFPS = Self.intDefault("dropFPS")
    recoveryFPS = Self.intDefault("recoveryFPS")
    renderBackgroundMode = Self.stringDefault("renderBackgroundMode")
    renderBackgroundPrimaryRed = Self.doubleDefault("renderBackgroundPrimaryRed")
    renderBackgroundPrimaryGreen = Self.doubleDefault("renderBackgroundPrimaryGreen")
    renderBackgroundPrimaryBlue = Self.doubleDefault("renderBackgroundPrimaryBlue")
    renderBackgroundPrimaryAlpha = Self.doubleDefault("renderBackgroundPrimaryAlpha")
    renderBackgroundSecondaryRed = Self.doubleDefault("renderBackgroundSecondaryRed")
    renderBackgroundSecondaryGreen = Self.doubleDefault("renderBackgroundSecondaryGreen")
    renderBackgroundSecondaryBlue = Self.doubleDefault("renderBackgroundSecondaryBlue")
    renderBackgroundSecondaryAlpha = Self.doubleDefault("renderBackgroundSecondaryAlpha")
  }

  func resetMiscDefaults() {
    logLevel = Self.stringDefault("logLevel")
  }

  func resetSharePlayDefaults() {
    sharePlayDisplayName = Self.stringDefault("sharePlayDisplayName")
  }

  func resetImportDefaults() {
    importColorCompression = 0
    quantizeImportsTo8Bit = false
    dicomResamplingFilter = .trilinear
    brickSize = Self.intDefault("brickSize")
    brickOverlap = Self.intDefault("brickOverlap")
    enableCompression = Self.boolDefault("enableCompression")
    borderMode = Self.stringDefault("borderMode")
  }

  func resetExportDefaults() {
    normalizeIsoSurfaceExport = Self.boolDefault("normalizeIsoSurfaceExport")
  }

  func resetRemoteDefaults() {
    timeout = Self.doubleDefault("timeout")
    makeLocalCopy = Self.boolDefault("makeLocalCopy")
    metadataCacheMB = Self.intDefault("metadataCacheMB")
    progressiveLoading = Self.boolDefault("progressiveLoading")
    servers = []
  }

  func resetBackgroundServerDefaults() {
    enableDatasetServer = Self.boolDefault("enableDatasetServer")
    autoStartServer = Self.boolDefault("autoStartServer")
    serverPort = Self.intDefault("serverPort")
    serverPassword = Self.stringDefault("serverPassword")
    maxBricksPerGetRequest = Self.intDefault("maxBricksPerGetRequest")
  }

  func resetWebServerDefaults() {
    enableWebServer = Self.boolDefault("enableWebServer")
    webServerPort = Self.intDefault("webServerPort")
    webServerUsesTLS = Self.boolDefault("webServerUsesTLS")
    webServerCertificateData = Self.dataDefault("webServerCertificateData")
    WebServerCertificatePasswordStore.delete()
  }

  func resetAdHocServerDefaults() {
    sharePlayServerPort = Self.intDefault("sharePlayServerPort")
    sharePlayWebServerPort = Self.intDefault("sharePlayWebServerPort")
  }

  func resetMCPDefaults() {
    enableMCPServer = BorgVRMCPDefaults.enabled
    mcpServerPort = BorgVRMCPDefaults.port
    mcpAllowRemoteConnections = BorgVRMCPDefaults.allowRemoteConnections
    mcpAccessToken = BorgVRMCPDefaults.accessToken
    mcpServerCertificateData = Data()
    MCPServerCertificatePasswordStore.delete()
  }

  var webServerCertificatePassword: String {
    get { WebServerCertificatePasswordStore.load() }
    set { try? WebServerCertificatePasswordStore.save(newValue) }
  }

  var mcpServerCertificatePassword: String {
    get { MCPServerCertificatePasswordStore.load() }
    set { try? MCPServerCertificatePasswordStore.save(newValue) }
  }

  func resetLODDefaults(resetOversamplingThresholds: Bool = true) {
    screenSpaceError = Self.doubleDefault("screenSpaceError")
    initialBricks = Self.intDefault("initialBricks")
    maxProbingAttempts = Self.intDefault("maxProbingAttempts")
    if resetOversamplingThresholds {
      dropFPS = Self.intDefault("dropFPS")
      recoveryFPS = Self.intDefault("recoveryFPS")
    }
    requestLowResLOD = Self.boolDefault("requestLowResLOD")
    stopOnMiss = Self.boolDefault("stopOnMiss")
  }

  func resetPerformanceDefaults() {
    atlasSizeMB = Self.intDefault("atlasSizeMB")
    minHashTableSize = Self.intDefault("minHashTableSize")
    resetLODDefaults(resetOversamplingThresholds: false)
  }

  func resetToDefaults() {
    resetGeneralDefaults()
    resetInterfaceDefaults()
    resetRenderingDefaults()
    resetPerformanceDefaults()
    resetImportDefaults()
    resetExportDefaults()
    resetRemoteDefaults()
    resetBackgroundServerDefaults()
    resetWebServerDefaults()
    resetAdHocServerDefaults()
    resetMCPDefaults()
    resetSharePlayDefaults()
  }

  private static func intDefault(_ key: String) -> Int {
    values[key] as? Int ?? 0
  }

  private static func doubleDefault(_ key: String) -> Double {
    values[key] as? Double ?? 0
  }

  private static func stringDefault(_ key: String) -> String {
    values[key] as? String ?? ""
  }

  private static func dataDefault(_ key: String) -> Data {
    values[key] as? Data ?? Data()
  }

  private static func boolDefault(_ key: String) -> Bool {
    values[key] as? Bool ?? false
  }

  private func setPrimaryBackgroundColor(_ color: Color) {
    let components = AppSettings.components(for: color)
    renderBackgroundPrimaryRed = components.red
    renderBackgroundPrimaryGreen = components.green
    renderBackgroundPrimaryBlue = components.blue
    renderBackgroundPrimaryAlpha = components.alpha
  }

  private func setSecondaryBackgroundColor(_ color: Color) {
    let components = AppSettings.components(for: color)
    renderBackgroundSecondaryRed = components.red
    renderBackgroundSecondaryGreen = components.green
    renderBackgroundSecondaryBlue = components.blue
    renderBackgroundSecondaryAlpha = components.alpha
  }

  private static func components(for color: Color) -> (red: Double, green: Double, blue: Double, alpha: Double) {
    #if canImport(UIKit)
    var red: CGFloat = 0
    var green: CGFloat = 0
    var blue: CGFloat = 0
    var alpha: CGFloat = 0
    UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
    return (
      red: Double(red),
      green: Double(green),
      blue: Double(blue),
      alpha: Double(alpha)
    )
    #elseif canImport(AppKit)
    let nsColor = NSColor(color)
    let rgbColor = nsColor.usingColorSpace(.deviceRGB) ?? .black
    return (
      red: Double(rgbColor.redComponent),
      green: Double(rgbColor.greenComponent),
      blue: Double(rgbColor.blueComponent),
      alpha: Double(rgbColor.alphaComponent)
    )
    #else
    return (0, 0, 0, 1)
    #endif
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
