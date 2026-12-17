#if !BORGVR_DISABLE_ASSISTANT
import BorgVRAssistant
#endif
import SwiftUI

private let portNumberFormatter: NumberFormatter = {
  let formatter = NumberFormatter()
  formatter.numberStyle = .none
  formatter.usesGroupingSeparator = false
  formatter.minimum = 1
  formatter.maximum = 65535
  return formatter
}()

private let macAppSettingsMaximumContentWidth: CGFloat = 960
private let macAppSettingsSidebarWidth: CGFloat = 220

private enum SettingsResetSection: String, Identifiable {
  case general
  case interface
  case dataSource
  case rendering
  case performance
  case importSettings
  case exportSettings
  case backgroundServer
  case adHocServer
  case externalDataSources
  case mcp

  var id: String { rawValue }

  var title: String {
    switch self {
      case .general: return "General"
      case .interface: return "User Interface"
      case .dataSource: return "Data source"
      case .rendering: return "Rendering"
      case .performance: return "Performance"
      case .importSettings: return "Import"
      case .exportSettings: return "Export"
      case .backgroundServer: return "Background server"
      case .adHocServer: return "Ad-hoc server"
      case .externalDataSources: return "External data sources"
      case .mcp: return "MCP"
    }
  }

  var localizedTitle: String {
    String(localized: String.LocalizationValue(title))
  }
}

private enum SettingsPage: String, CaseIterable, Identifiable {
  case general
  case interface
  case rendering
  case performance
  case dataSource
  case importSettings
  case exportSettings
  case externalDataSources
  case servers
  case sharePlay
  case mcp
#if !BORGVR_DISABLE_ASSISTANT
  case voiceAgent
#endif

  var id: String { rawValue }

  var title: LocalizedStringKey {
    switch self {
#if !BORGVR_DISABLE_ASSISTANT
      case .voiceAgent: return LocalizedStringKey(voiceAgentText("AI Assistant"))
#endif
      case .general: return "General"
      case .interface: return "User Interface"
      case .dataSource: return "Data source"
      case .rendering: return "Rendering"
      case .performance: return "Performance"
      case .importSettings: return "Import"
      case .exportSettings: return "Export"
      case .servers: return "Servers"
      case .externalDataSources: return "External data sources"
      case .sharePlay: return "SharePlay"
      case .mcp: return "MCP"
    }
  }

  var systemImage: String {
    switch self {
#if !BORGVR_DISABLE_ASSISTANT
      case .voiceAgent: return "mic"
#endif
      case .general: return "gearshape"
      case .interface: return "slider.horizontal.3"
      case .dataSource: return "externaldrive"
      case .rendering: return "paintpalette"
      case .performance: return "gauge.with.dots.needle.50percent"
      case .importSettings: return "square.and.arrow.down"
      case .exportSettings: return "square.and.arrow.up"
      case .servers: return "server.rack"
      case .externalDataSources: return "network"
      case .sharePlay: return "shareplay"
      case .mcp: return "terminal"
    }
  }
}

struct SettingsView: View {
  @EnvironmentObject private var session: ScreenBorgVRSession
  @EnvironmentObject private var appModel: AppModel
  @EnvironmentObject private var appSettings: AppSettings
  @EnvironmentObject private var storedAppModel: StoredAppModel
  @EnvironmentObject private var updateChecker: AppStoreUpdateChecker
  @EnvironmentObject private var mcpController: BorgVRMCPServerController
#if !BORGVR_DISABLE_ASSISTANT
  @EnvironmentObject private var voiceAgent: VoiceAgentController
#endif

  @State private var serverAddress = ""
  @State private var serverPort = String(BorgVRSharedDefaults.datasetServerPort)
  @State private var serverPassword = ""
  @State private var shareNewServerViaSharePlay = false
  @State private var showDataDirectoryPicker = false
  @State private var showClearOriginCacheConfirmation = false
  @State private var pendingResetSection: SettingsResetSection?
  @State private var selectedSettingsPage: SettingsPage = .general

  var body: some View {
    HStack(spacing: 0) {
      settingsSidebar
      Divider()
      ScrollView {
        settingsTabContent {
          settingsPageContent(selectedSettingsPage)
        }
      }
    }
    .frame(minWidth: 840, minHeight: 480)
    .navigationTitle("Settings")
    .fileImporter(
      isPresented: $showDataDirectoryPicker,
      allowedContentTypes: [.folder],
      allowsMultipleSelection: false
    ) { result in
      if case let .success(urls) = result,
         let selectedURL = urls.first {
        storedAppModel.setDataDirectoryURL(selectedURL)
      }
    }
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Back") {
          appModel.navigationState = .start
        }
      }
      ToolbarItem(placement: .primaryAction) {
        SettingsFileControls(store: {
          appSettings.settingsStore(overrides: storedAppModel.settingsArchiveEntries,
            didImport: { storedAppModel.objectWillChange.send() })
        }, applySettings: { operation in try session.mutateSettings { try operation() } },
          exportSettings: { url, credentials, operation in
            try session.performAction(.saveSettings(path: url.path, includeCredentials: credentials), source: .userInterface) {
              try operation()
            }
          })
        .labelStyle(.iconOnly)
      }
    }
    .confirmationDialog(
      resetConfirmationTitle,
      isPresented: isResetConfirmationPresented,
      titleVisibility: .visible
    ) {
      Button("Reset", role: .destructive) {
        if let pendingResetSection {
          resetToDefaults(pendingResetSection)
        }
        pendingResetSection = nil
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(resetConfirmationMessage)
    }
    .confirmationDialog(
      "Clear Dataset Origin Cache?",
      isPresented: $showClearOriginCacheConfirmation,
      titleVisibility: .visible
    ) {
      Button("Clear", role: .destructive) {
        DatasetOriginCatalog.shared.clear()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("BorgVR will forget all previously discovered dataset sources.")
    }
  }

  private var settingsSidebar: some View {
    VStack(alignment: .leading, spacing: 4) {
      ForEach(SettingsPage.allCases) { page in
        Button {
          selectedSettingsPage = page
        } label: {
          Label(page.title, systemImage: page.systemImage)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background {
              if selectedSettingsPage == page {
                RoundedRectangle(cornerRadius: 6)
                  .fill(Color.accentColor.opacity(0.18))
              }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(selectedSettingsPage == page ? .primary : .secondary)
      }
      Spacer()
    }
    .padding(10)
    .frame(width: macAppSettingsSidebarWidth)
    .background(Color(nsColor: .controlBackgroundColor))
  }

  @ViewBuilder
  private func settingsPageContent(_ page: SettingsPage) -> some View {
    switch page {
#if !BORGVR_DISABLE_ASSISTANT
      case .voiceAgent:
        VoiceAgentSettingsView(agent: voiceAgent)
#endif
      case .general:
        generalSettings
      case .interface:
        interfaceSettings
      case .dataSource:
        dataSourceSettings
      case .rendering:
        renderingSettings
      case .performance:
        performanceSettings
      case .importSettings:
        importSettings
      case .exportSettings:
        exportSettings
      case .servers:
        serverSettings
      case .externalDataSources:
        externalDataSourceSettings
      case .sharePlay:
        sharePlaySettings
      case .mcp:
        mcpSettings
    }
  }

  private var mcpSettings: some View {
    settingsGroup(
      "Model Context Protocol",
      description: "Allow trusted AI agents and MCP clients to inspect and control the current BorgVR visualization. The MCP server is independent of the dataset and WebGPU servers."
    ) {
      MCPSettingsControls(
        enabled: session.settingsBinding($storedAppModel.enableMCPServer),
        port: session.settingsBinding($storedAppModel.mcpServerPort),
        allowRemoteConnections: session.settingsBinding($storedAppModel.mcpAllowRemoteConnections),
        accessToken: session.settingsBinding($storedAppModel.mcpAccessToken),
        certificateData: session.settingsBinding($storedAppModel.mcpServerCertificateData),
        statusText: mcpController.statusText
      )
      resetButton(for: .mcp)
    }
  }

  private var dataSourceSettings: some View {
    settingsGroup(
      "Data source",
      description: "Choose the local folder BorgVR uses for datasets and transfer functions. The app reads local datasets from this directory, imports new datasets into it, and the background server publishes the same content when enabled."
    ) {
      HStack {
        Text(storedAppModel.dataDirectory)
          .lineLimit(1)
          .truncationMode(.middle)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
        Button {
          showDataDirectoryPicker = true
        } label: {
          Image(systemName: "folder")
        }
        .help("Choose data directory")
      }
      resetButton(for: .dataSource)
    }
  }

  private var renderingSettings: some View {
    settingsGroup(
      "Rendering",
      description: "Configure visual appearance and sampling quality. These controls affect how the rendered image looks and how sampling adapts to the current frame rate."
    ) {
      doubleStepperRow("Field of view", value: Binding(get: { appSettings.screenFieldOfView },
        set: { try? session.perform(.setScreenProjection(fieldOfView: Float($0)), source: .userInterface) }),
                       range: 10...120, step: 1, format: "%.0f\u{00B0}")
      toggleRow("Parallel projection", isOn: Binding(get: { appSettings.parallelProjection },
        set: { try? session.perform(.setScreenProjection(parallel: $0), source: .userInterface) }))
      toggleRow("Show dataset bounding box", isOn: Binding(get: { appSettings.showDatasetBoundingBox },
        set: { try? session.perform(.setBoundingBox($0), source: .userInterface) }))
      pickerRow("Oversampling mode", selection: session.settingsBinding($appSettings.oversamplingMode)) {
        Text("Static").tag(OversamplingMode.staticMode.rawValue)
        Text("Dynamic").tag(OversamplingMode.dynamicMode.rawValue)
      }
      doubleStepperRow("Oversampling factor",
                       value: session.settingsBinding($appSettings.oversampling),
                       range: 0.1...8.0,
                       step: 0.1,
                       format: "%.1f")
      toggleRow("Randomized sample phase", isOn: session.settingsBinding($appSettings.sampleJitter))
      pickerRow("JIT atlas compression (RGB/RGBA)", selection: session.settingsBinding($appSettings.atlasCompression)) {
        Text("No compression").tag(0)
        Text(verbatim: "ASTC 4x4").tag(4)
        Text(verbatim: "ASTC 8x8").tag(8)
      }
      .help("Uses lossy compression when opening color volumes. Direct GPU Erase/Restore is disabled; edited bricks are rebuilt and uploaded.")
      toggleRow("Subbrick skipping", isOn: Binding(get: { appSettings.subbrickSkipping },
        set: { try? session.perform(.setRenderOptimizations(subbrickSkipping: $0), source: .userInterface) }))
      toggleRow("Opacity-adaptive sampling", isOn: Binding(get: { appSettings.opacityAdaptiveSampling },
        set: { try? session.perform(.setRenderOptimizations(opacityAdaptiveSampling: $0), source: .userInterface) }))
      doubleStepperRow("Alpha epsilon", value: Binding(get: { appSettings.alphaEpsilon },
        set: { try? session.perform(.setRenderOptimizations(alphaEpsilon: Float($0)), source: .userInterface) }),
                       range: 0...1, step: 0.001, format: "%.3f")
        .help("Bricks with TF alpha below this threshold may be skipped. The transfer function stays unchanged. Zero disables the threshold.")
      if appSettings.oversamplingMode == OversamplingMode.dynamicMode.rawValue {
        intStepperRow("Drop FPS",
                      value: session.settingsBinding($appSettings.dropFPS),
                      range: 1...240,
                      step: 1,
                      suffix: "fps")
        intStepperRow("Recovery FPS",
                      value: session.settingsBinding($appSettings.recoveryFPS),
                      range: 1...240,
                      step: 1,
                      suffix: "fps")
      }
      pickerRow("Background", selection: session.settingsBinding($appSettings.renderBackgroundMode)) {
        ForEach(RenderBackgroundMode.allCases) { mode in
          Text(mode.label).tag(mode.rawValue)
        }
      }
      if appSettings.renderBackgroundMode == RenderBackgroundMode.solid.rawValue {
        colorRow("Color", selection: Binding(
          get: { appSettings.renderBackgroundPrimaryColor },
          set: { appSettings.renderBackgroundPrimaryColor = $0 }
        ))
      }
      if appSettings.renderBackgroundMode == RenderBackgroundMode.gradient.rawValue {
        colorRow("Top color", selection: Binding(
          get: { appSettings.renderBackgroundPrimaryColor },
          set: { appSettings.renderBackgroundPrimaryColor = $0 }
        ))
        colorRow("Bottom color", selection: Binding(
          get: { appSettings.renderBackgroundSecondaryColor },
          set: { appSettings.renderBackgroundSecondaryColor = $0 }
        ))
      }
      resetButton(for: .rendering)
    }
  }

  private var generalSettings: some View {
    settingsGroup(
      "General",
      description: "Configure automatic loading, logging, and update checks."
    ) {
      toggleRow("Automatically load/save transfer functions", isOn: session.settingsBinding($appSettings.autoloadTF))
      toggleRow("Automatically load/save objects", isOn: session.settingsBinding($appSettings.autoloadObjects))
      toggleRow("Automatically load/save measurements", isOn: session.settingsBinding($appSettings.autoloadMeasurements))
      toggleRow(
        "Automatically load/save view and rendering state",
        isOn: session.settingsBinding($appSettings.autoloadRenderState)
      )
      toggleRow("Hide built-in datasets", isOn: session.settingsBinding($appSettings.hideBuiltInDatasets))
      pickerRow("Log level", selection: session.settingsBinding($appSettings.logLevel)) {
        ForEach(AppLogLevel.allCases) { level in
          Text(level.label).tag(level.rawValue)
        }
      }
      toggleRow(
        "Automatically check for updates",
        isOn: $updateChecker.checksEnabled
      )
      Text("BorgVR periodically checks the App Store for new versions and displays a notification when an update is available.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      ShowAllExplanationDialogsButton()
      resetButton(for: .general)
    }
  }

  private var interfaceSettings: some View {
    settingsGroup("User Interface", description: "Choose which controls are visible. At least one rendering mode and one interaction mode must remain enabled. RGB/RGBA rendering is unaffected.") {
      InterfaceVisibilitySettingsView(visibility: Binding(
        get: { appSettings.interfaceVisibility }, set: { appSettings.interfaceVisibility = $0 }))
      Divider().padding(.vertical, 8)
      Text("Diagnostics").font(.headline)
      toggleRow("Show Brick Visualization", isOn: session.settingsBinding($appSettings.showBrickVisualization))
      toggleRow("Show Log Button", isOn: session.settingsBinding($appSettings.showLogButton))
      toggleRow("Show Performance Button", isOn: session.settingsBinding($appSettings.showPerformanceButton))
      resetButton(for: .interface)
    }
  }

  private var exportSettings: some View {
    settingsGroup(
      "Isosurface Export",
      description: "Normalize the longest dataset axis to -1 ... 1 while preserving proportions. When disabled, exported coordinates use meters."
    ) {
      toggleRow("Normalize isosurface export", isOn: session.settingsBinding($appSettings.normalizeIsoSurfaceExport))
      resetButton(for: .exportSettings)
    }
  }

  private var importSettings: some View {
    settingsGroup(
      "Import",
      description: "Choose how newly imported volumes are converted into BorgVR datasets. Brick size, overlap, compression, and border handling influence dataset size, loading performance, and sampling quality."
    ) {
      intStepperRow("Brick size",
                    value: session.settingsBinding($storedAppModel.brickSize),
                    range: 8...512,
                    step: 8)
      intStepperRow("Overlap",
                    value: session.settingsBinding($storedAppModel.brickOverlap),
                    range: 1...16,
                    step: 1)
      toggleRow("Compression", isOn: session.settingsBinding($storedAppModel.enableCompression))
      pickerRow("Stored color compression (RGB/RGBA)", selection: session.settingsBinding($storedAppModel.importColorCompression)) {
        Text("No compression").tag(0)
        Text(verbatim: "ASTC 4x4").tag(4)
        Text(verbatim: "ASTC 8x8").tag(8)
      }
      toggleRow("Quantize imports to 8 bits per channel", isOn: session.settingsBinding($storedAppModel.quantizeImportsTo8Bit))
      Text("Maps each channel's value range to 0...255, permanently reducing intensity precision. Existing 8-bit data is unchanged.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      pickerRow("Fusion interpolation", selection: session.settingsBinding($storedAppModel.dicomResamplingFilter)) {
        Text("converter_dicom_filter_trilinear").tag(BorgVRVolumeResamplingFilter.trilinear)
        Text("converter_dicom_filter_nearest").tag(BorgVRVolumeResamplingFilter.nearestNeighbor)
      }
      pickerRow("Borders", selection: session.settingsBinding($storedAppModel.borderModeString)) {
        Text("Zeroes").tag("zeroes")
        Text("Border").tag("border")
        Text("Repeat").tag("repeat")
      }
      resetButton(for: .importSettings)
    }
  }

  private var performanceSettings: some View {
    settingsGroup(
      "Performance",
      description: "Control level-of-detail selection, brick requests, GPU memory, and hash table sizing. Most users can leave these advanced settings unchanged."
    ) {
      doubleStepperRow("Screen-space pixel error",
                       value: session.settingsBinding($appSettings.screenSpaceError),
                       range: 0.05...10,
                       step: 0.05,
                       format: "%.2f")
      intStepperRow("Initial bricks",
                    value: session.settingsBinding($appSettings.initialBricks),
                    range: 0...20000,
                    step: 100)
      intStepperRow("Max. probing attempts",
                    value: session.settingsBinding($appSettings.maxProbingAttempts),
                    range: 1...512,
                    step: 1)
      toggleRow("Request low-res LOD", isOn: session.settingsBinding($appSettings.requestLowResLOD))
      toggleRow("Stop on missing brick", isOn: session.settingsBinding($appSettings.stopOnMiss))
      intStepperRow("Atlas size",
                    value: session.settingsBinding($appSettings.atlasSizeMB),
                    range: 128...AppSettings.maximumAtlasSizeMB,
                    step: 128,
                    suffix: "MB")
      intStepperRow("Min. hash table size",
                    value: session.settingsBinding($appSettings.minHashTableSize),
                    range: 1...1024,
                    step: 1,
                    suffix: "MB")
      resetButton(for: .performance)
    }
  }

  private var serverSettings: some View {
    Group {
      settingsGroup(
        "Background server",
        description: "Enable the local dataset server used by other BorgVR clients and the WebGPU preview. Here you configure ports, password, HTTPS certificate, and transfer batch size for the shared local data source."
      ) {
        toggleRow("Enable dataset server", isOn: session.settingsBinding($storedAppModel.enableDatasetServer))
        if storedAppModel.enableDatasetServer {
          toggleRow("Start server automatically", isOn: session.settingsBinding($storedAppModel.autoStartServer))
          portField("Port", value: session.settingsBinding($storedAppModel.port))
          secureFieldRow("Server password (optional)", text: session.settingsBinding($storedAppModel.serverPassword))
          if let error = storedAppModel.credentialStorageError { Text(error).foregroundStyle(.red) }
          toggleRow("Start WebGPU web server", isOn: session.settingsBinding($storedAppModel.enableWebServer))
          toggleRow("Use HTTPS", isOn: session.settingsBinding($storedAppModel.webServerUsesTLS))
          if !storedAppModel.webServerUsesTLS {
            Text("Without HTTPS, only localhost connections are possible.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          if storedAppModel.webServerUsesTLS {
            WebServerCertificateControls(
              certificateData: session.settingsBinding($storedAppModel.webServerCertificateData)
            )
          }
          portField("WebGPU web server port", value: session.settingsBinding($storedAppModel.webServerPort))
          intStepperRow("Max. bricks per request",
                        value: session.settingsBinding($storedAppModel.maxBricksPerGetRequest),
                        range: 1...1000,
                        step: 1)
        }
        resetButton(for: .backgroundServer)
      }

      settingsGroup(
        "Ad-hoc server",
        description: "Configure the temporary server ports used for ad-hoc sharing sessions such as SharePlay. These settings are separate from the persistent background dataset server."
      ) {
        portField("Ad-hoc dataset server port", value: session.settingsBinding($storedAppModel.sharePlayServerPort))
        portField("Ad-hoc WebGPU web server port", value: session.settingsBinding($storedAppModel.sharePlayWebServerPort))
        resetButton(for: .adHocServer)
      }
    }
  }

  private var externalDataSourceSettings: some View {
    settingsGroup(
      "External data sources",
      description: "Manage remote BorgVR dataset servers that this app can query. Added servers appear in the dataset browser; enter the address, port, and password provided by the server operator."
    ) {
      ForEach(appSettings.servers) { server in
        serverRow(for: server)
      }

      HStack {
        TextField("Server address", text: $serverAddress)
          .textFieldStyle(.roundedBorder)
        TextField("Port", text: $serverPort)
          .textFieldStyle(.roundedBorder)
          .frame(width: 90)
        SecureField("Password", text: $serverPassword)
          .textFieldStyle(.roundedBorder)
          .frame(width: 160)
        Button {
          addRemoteServer()
        } label: {
          Image(systemName: "plus")
        }
        .help("Add server")
      }
      Toggle("Share source via SharePlay", isOn: $shareNewServerViaSharePlay)
      Text("When enabled, the server address, port, and password may be sent to SharePlay participants so they can load shared datasets directly.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Divider()
        .padding(.vertical, 4)
      Text("Loading")
        .font(.headline)
      doubleStepperRow(
        "Timeout (seconds)",
        value: session.settingsBinding($appSettings.timeout),
        range: 0.1...120,
        step: 0.5,
        format: "%.1f"
      )
      toggleRow("Progressive loading", isOn: session.settingsBinding($appSettings.progressiveLoading))
      Text("Datasets provided through SharePlay ad-hoc connections are always loaded progressively, regardless of this setting.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      toggleRow("Keep local copy", isOn: session.settingsBinding($appSettings.makeLocalCopy))
      DatasetMetadataCacheSetting(megabytes: session.settingsBinding($appSettings.metadataCacheMB))
      Button(role: .destructive) {
        showClearOriginCacheConfirmation = true
      } label: {
        Label("Clear Dataset Origin Cache", systemImage: "trash")
      }
      resetButton(for: .externalDataSources)
    }
  }

  private var sharePlaySettings: some View {
    settingsGroup(
      "SharePlay",
      description: "Choose how you appear to other people during SharePlay collaboration. Your display name is shared only with participants in the current session."
    ) {
      HStack {
        Text("SharePlay display name")
        Spacer()
        TextField("SharePlay display name", text: session.settingsBinding($storedAppModel.sharePlayDisplayName))
          .textFieldStyle(.roundedBorder)
          .frame(width: 260)
      }
    }
  }

  private var isResetConfirmationPresented: Binding<Bool> {
    Binding(
      get: { pendingResetSection != nil },
      set: { isPresented in
        if !isPresented {
          pendingResetSection = nil
        }
      }
    )
  }

  private var resetConfirmationTitle: String {
    guard let pendingResetSection else {
      return String(localized: "Reset settings?")
    }
    return String(
      format: String(localized: "Reset %@?"),
      pendingResetSection.localizedTitle
    )
  }

  private var resetConfirmationMessage: String {
    guard let pendingResetSection else {
      return String(localized: "The section will be reset to its default values.")
    }
    return String(
      format: String(localized: "The %@ section will be reset to its default values."),
      pendingResetSection.localizedTitle
    )
  }

  private func resetButton(for section: SettingsResetSection) -> some View {
    VStack(alignment: .leading, spacing: 16) {
      Divider()
      Button(role: .destructive) {
        pendingResetSection = section
      } label: {
        Label(
          String(format: String(localized: "Reset %@"), section.localizedTitle),
          systemImage: "arrow.counterclockwise"
        )
      }
    }
    .padding(.top, 16)
    .padding(.bottom, 4)
  }

  private func settingsTabContent<Content: View>(@ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 20) {
      content()
      Spacer(minLength: 0)
    }
    .frame(maxWidth: macAppSettingsMaximumContentWidth, alignment: .leading)
    .padding(.horizontal, 24)
    .padding(.top, 16)
    .padding(.bottom, 24)
    #if !BORGVR_DISABLE_ASSISTANT
    .frame(maxWidth: .infinity, alignment: selectedSettingsPage == .voiceAgent ? .topLeading : .top)
    #else
    .frame(maxWidth: .infinity, alignment: .top)
    #endif
  }

  private func settingsGroup<Content: View>(
    _ title: LocalizedStringKey,
    description: LocalizedStringKey,
    @ViewBuilder content: () -> Content
  ) -> some View {
    GroupBox(
      label: Text(title)
        .font(.title3)
        .fontWeight(.semibold)
    ) {
      VStack(alignment: .leading, spacing: 10) {
        Text(description)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.bottom, 8)
        content()
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(8)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func addRemoteServer() {
    let trimmedAddress = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedAddress.isEmpty,
          let port = Int(serverPort),
          (1...65535).contains(port),
          !appSettings.servers.contains(where: { $0.address == trimmedAddress && $0.port == port }) else {
      return
    }
    appSettings.servers.append(
      StoredServer(
        address: trimmedAddress,
        port: port,
        password: serverPassword,
        shareViaSharePlay: shareNewServerViaSharePlay
      )
    )
    serverAddress = ""
    serverPassword = ""
    shareNewServerViaSharePlay = false
  }

  private func serverRow(for server: StoredServer) -> some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 20) {
        Text(serverLabel(for: server))
          .foregroundStyle(server.isEnabled ? .primary : .secondary)
          .fixedSize()
        Spacer()
        serverControls(for: server)
          .fixedSize()
      }
      VStack(alignment: .leading, spacing: 10) {
        Text(serverLabel(for: server))
          .foregroundStyle(server.isEnabled ? .primary : .secondary)
          .fixedSize(horizontal: false, vertical: true)
        serverControls(for: server)
      }
    }
    .padding(.vertical, 4)
  }

  private func serverControls(for server: StoredServer) -> some View {
    HStack(spacing: 16) {
      Toggle("Server enabled", isOn: serverEnabledBinding(server))
        .toggleStyle(.switch)
      Toggle("Share source via SharePlay", isOn: serverSharingBinding(server))
        .toggleStyle(.switch)
      Button(role: .destructive) {
        removeRemoteServer(server)
      } label: {
        Image(systemName: "trash")
      }
      .help("Remove server")
    }
  }

  private func serverEnabledBinding(_ server: StoredServer) -> Binding<Bool> {
    Binding(
      get: { appSettings.servers.first(where: { $0.id == server.id })?.isEnabled ?? false },
      set: { enabled in
        guard let index = appSettings.servers.firstIndex(where: { $0.id == server.id }) else { return }
        appSettings.servers[index].isEnabled = enabled
      }
    )
  }

  private func serverSharingBinding(_ server: StoredServer) -> Binding<Bool> {
    Binding(
      get: { appSettings.servers.first(where: { $0.id == server.id })?.shareViaSharePlay ?? false },
      set: { allowed in
        guard let index = appSettings.servers.firstIndex(where: { $0.id == server.id }) else { return }
        appSettings.servers[index].shareViaSharePlay = allowed
        DatasetOriginCatalog.shared.setSharingAllowed(
          allowed,
          for: DatasetOrigin(address: server.address, port: server.port, password: server.password)
        )
      }
    )
  }

  private func serverLabel(for server: StoredServer) -> String {
    if server.password.isEmpty {
      return "\(server.address):\(server.port)"
    }
    return "\(server.address):\(server.port) \(String(localized: "(Password)"))"
  }

  private func portField(_ title: String, value: Binding<Int>) -> some View {
    controlRow(LocalizedStringKey(title)) {
      TextField("", value: clampedPortBinding(value), formatter: portNumberFormatter)
        .multilineTextAlignment(.trailing)
        .textFieldStyle(.roundedBorder)
        .frame(width: 110)
    }
  }

  private func secureFieldRow(_ title: LocalizedStringKey, text: Binding<String>) -> some View {
    controlRow(title) {
      SecureField("", text: text)
        .textFieldStyle(.roundedBorder)
        .frame(width: 240)
    }
  }

  private func toggleRow(_ title: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
    controlRow(title) {
      Toggle("", isOn: isOn)
        .labelsHidden()
        .fixedSize()
    }
  }

  private func pickerRow<SelectionValue: Hashable, Content: View>(
    _ title: LocalizedStringKey,
    selection: Binding<SelectionValue>,
    @ViewBuilder content: () -> Content
  ) -> some View {
    controlRow(title) {
      Picker("", selection: selection) {
        content()
      }
      .labelsHidden()
      .pickerStyle(.menu)
      .fixedSize()
      .frame(width: 240, alignment: .trailing)
    }
  }

  private func colorRow(_ title: LocalizedStringKey, selection: Binding<Color>) -> some View {
    controlRow(title) {
      ColorPicker("", selection: selection, supportsOpacity: true)
        .labelsHidden()
        .fixedSize()
    }
  }

  private func intStepperRow(
    _ title: LocalizedStringKey,
    value: Binding<Int>,
    range: ClosedRange<Int>,
    step: Int,
    suffix: String? = nil
  ) -> some View {
    controlRow(title) {
      Stepper(value: value, in: range, step: step) {
        Text(valueLabel(value.wrappedValue, suffix: suffix))
          .monospacedDigit()
          .frame(minWidth: 84, alignment: .trailing)
      }
      .fixedSize()
    }
  }

  private func doubleStepperRow(
    _ title: LocalizedStringKey,
    value: Binding<Double>,
    range: ClosedRange<Double>,
    step: Double,
    format: String,
    suffix: String? = nil
  ) -> some View {
    controlRow(title) {
      Stepper(value: value, in: range, step: step) {
        Text(valueLabel(String(format: format, value.wrappedValue), suffix: suffix))
          .monospacedDigit()
          .frame(minWidth: 84, alignment: .trailing)
      }
      .fixedSize()
    }
  }

  private func controlRow<Control: View>(
    _ title: LocalizedStringKey,
    @ViewBuilder control: () -> Control
  ) -> some View {
    VStack(spacing: 0) {
      Divider()
      HStack(alignment: .center, spacing: 16) {
        Text(title)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 24)
        control()
          .frame(minWidth: 240, alignment: .trailing)
      }
      .padding(.vertical, 8)
    }
  }

  private func valueLabel(_ value: Int, suffix: String?) -> String {
    valueLabel("\(value)", suffix: suffix)
  }

  private func valueLabel(_ value: String, suffix: String?) -> String {
    guard let suffix else { return value }
    return "\(value) \(suffix)"
  }

  private func clampedPortBinding(_ value: Binding<Int>) -> Binding<Int> {
    Binding(
      get: { value.wrappedValue },
      set: { newValue in
        value.wrappedValue = min(65535, max(1, newValue))
      }
    )
  }

  private func removeRemoteServer(_ server: StoredServer) {
    DatasetOriginCatalog.shared.setSharingAllowed(
      false,
      for: DatasetOrigin(address: server.address, port: server.port, password: server.password)
    )
    appSettings.servers.removeAll { $0.id == server.id }
  }

  private func resetToDefaults(_ section: SettingsResetSection) {
    session.mutateSettings {
    switch section {
      case .interface:
        appSettings.resetInterfaceDefaults()
      case .general:
        appSettings.resetGeneralDefaults()
        updateChecker.checksEnabled = true
      case .dataSource:
        storedAppModel.resetDataSourceDefaults()
      case .rendering:
        session.mutate(source: .userInterface, domain: .visualization) {
          appSettings.resetRenderingDefaults()
        }
      case .performance:
        appSettings.resetPerformanceDefaults()
      case .importSettings:
        appSettings.resetImportDefaults()
        storedAppModel.resetImportDefaults()
      case .exportSettings:
        appSettings.resetExportDefaults()
      case .backgroundServer:
        appSettings.maxBricksPerGetRequest = AppSettings.values["maxBricksPerGetRequest"] as? Int
          ?? BorgVRSharedDefaults.maximumBricksPerRequest
        storedAppModel.resetBackgroundServerDefaults()
      case .adHocServer:
        storedAppModel.resetAdHocServerDefaults()
      case .externalDataSources:
        appSettings.resetRemoteDefaults()
        serverAddress = ""
        serverPort = String(BorgVRSharedDefaults.datasetServerPort)
        serverPassword = ""
      case .mcp:
        storedAppModel.resetMCPDefaults()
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
