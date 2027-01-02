import BorgVRAssistant
import SwiftUI

private let portNumberFormatter: NumberFormatter = {
  let formatter = NumberFormatter()
  formatter.numberStyle = .none
  formatter.usesGroupingSeparator = false
  formatter.minimum = 1
  formatter.maximum = 65535
  return formatter
}()

private enum SettingsResetSection: String, Identifiable {
  case general
  case interface
  case rendering
  case performance
  case importSettings
  case remoteDatasets
  case backgroundServer
  case webServer
  case adHocServer
  case mcp

  var id: String { rawValue }

  var title: String {
    switch self {
      case .general: return String(localized: "General")
      case .interface: return String(localized: "User Interface")
      case .rendering: return String(localized: "Rendering")
      case .performance: return String(localized: "Performance")
      case .importSettings: return String(localized: "Import")
      case .remoteDatasets: return String(localized: "Remote datasets")
      case .backgroundServer: return String(localized: "Background server")
      case .webServer: return String(localized: "WebGPU web server")
      case .adHocServer: return String(localized: "Ad-hoc server")
      case .mcp: return String(localized: "MCP")
    }
  }
}

private enum ServerConnectionTestResult {
  case success(datasetCount: Int, transferFunctionCount: Int)
  case failure(String)
}

private enum SettingsPage: String, CaseIterable, Identifiable {
  case general
  case interface
  case rendering
  case performance
  case importSettings
  case remoteDatasets
  case localServer
  case sharePlay
  case mcp
  case voiceAgent

  var id: String { rawValue }

  var title: LocalizedStringKey {
    switch self {
      case .voiceAgent: LocalizedStringKey(voiceAgentText("AI Assistant"))
      case .general: "General"
      case .interface: "User Interface"
      case .rendering: "Rendering"
      case .performance: "Performance"
      case .importSettings: "Import"
      case .remoteDatasets: "Remote datasets"
      case .localServer: "Local server"
      case .sharePlay: "SharePlay"
      case .mcp: "MCP"
    }
  }

  var systemImage: String {
    switch self {
      case .voiceAgent: "mic"
      case .general: "gearshape"
      case .interface: "slider.horizontal.3"
      case .rendering: "paintpalette"
      case .performance: "gauge.with.dots.needle.50percent"
      case .importSettings: "square.and.arrow.down"
      case .remoteDatasets: "network"
      case .localServer: "server.rack"
      case .sharePlay: "shareplay"
      case .mcp: "terminal"
    }
  }
}

struct SettingsView: View {
  @EnvironmentObject private var session: ScreenBorgVRSession
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  @EnvironmentObject private var appModel: AppModel
  @EnvironmentObject var appSettings: AppSettings
  @EnvironmentObject private var updateChecker: AppStoreUpdateChecker
  @EnvironmentObject private var mcpController: BorgVRMCPServerController
  @EnvironmentObject private var voiceAgent: VoiceAgentController

  @State private var tempPort = ""
  @State private var tempServerAddress = ""
  @State private var tempServerPassword = ""
  @State private var tempServerShareViaSharePlay = false
  @State private var tempTimeout = ""
  @State private var tempBrickSize = ""
  @State private var tempBrickOverlap = ""
  @State private var tempHashSize = ""
  @State private var tempPixelError = ""
  @State private var validationMessage: String?
  @State private var showingAddServerSheet = false
  @State private var addServerValidationMessage: String?
  @State private var isTestingServerConnection = false
  @State private var serverConnectionTestResult: ServerConnectionTestResult?
  @State private var pendingServerDeletion: StoredServer?
  @State private var showClearOriginCacheConfirmation = false
  @State private var pendingResetSection: SettingsResetSection?
  @State private var selectedSettingsPage: SettingsPage?

  var body: some View {
    GeometryReader { proxy in
      let layout = AdaptiveLayout(
        size: proxy.size,
        safeAreaInsets: proxy.safeAreaInsets,
        horizontalSizeClass: horizontalSizeClass,
        verticalSizeClass: verticalSizeClass
      )

      settingsNavigation(isWideLayout: layout.isRegularWidth)
    }
    .onAppear(perform: loadTemporaryValues)
    .onReceive(NotificationCenter.default.publisher(for: .borgVRSettingsImported)) { _ in loadTemporaryValues() }
    .onDisappear(perform: saveSettings)
    .sheet(isPresented: $showingAddServerSheet) {
      addServerSheet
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
    .alert(
      "Delete server?",
      isPresented: isServerDeleteConfirmationPresented,
    ) {
      Button("Delete", role: .destructive) {
        if let pendingServerDeletion {
          removeServer(pendingServerDeletion)
        }
        pendingServerDeletion = nil
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("This remote server will be removed from the list.")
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

  private func settingsNavigation(isWideLayout: Bool) -> some View {
    NavigationSplitView {
      settingsSidebar
        .toolbar {
          ToolbarItem(placement: .topBarTrailing) { settingsFileControls }
        }
    } detail: {
      settingsDetail(for: selectedSettingsPage ?? .general)
        .toolbar {
          if !isWideLayout {
            ToolbarItem(placement: .topBarTrailing) { settingsFileControls }
          }
        }
    }
    .navigationSplitViewStyle(.balanced)
    .onAppear {
      if isWideLayout, selectedSettingsPage == nil {
        selectedSettingsPage = .general
      }
    }
    .onChange(of: isWideLayout) { _, isWide in
      if isWide, selectedSettingsPage == nil {
        selectedSettingsPage = .general
      }
    }
  }

  private var settingsFileControls: some View {
    SettingsFileControls(store: { appSettings.settingsStore() },
      applySettings: { operation in try session.mutateSettings { try operation() } },
      exportSettings: { url, credentials, operation in
        try session.performAction(.saveSettings(path: url.path, includeCredentials: credentials), source: .userInterface) {
          try operation()
        }
      })
      .labelStyle(.iconOnly)
  }

  private var settingsSidebar: some View {
    List(selection: $selectedSettingsPage) {
      Section {
        ForEach(SettingsPage.allCases.filter { $0 != .voiceAgent || VoiceAgentController.isOffered }) { page in
          NavigationLink(value: page) {
            settingsCategoryLabel(page.title, systemImage: page.systemImage)
          }
        }
      }
      validationSection
    }
    .navigationTitle("Settings")
    .toolbar {
      ToolbarItem(placement: .topBarLeading) {
        Button {
          saveSettings()
          appModel.navigationState = .start
        } label: {
          Label("Back", systemImage: "chevron.backward")
        }
      }
    }
  }

  @ViewBuilder
  private func settingsDetail(for page: SettingsPage) -> some View {
    switch page {
      case .general:
        settingsPage(
          title: page.title,
          description: "Configure automatic loading, logging, and update checks."
        ) {
          generalSection
          Section("Updates") {
            Toggle(
              "Automatically check for updates",
              isOn: $updateChecker.checksEnabled
            )
            Text("BorgVR periodically checks the App Store for new versions and displays a notification when an update is available.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
          resetButton(for: .general)
        }
      case .rendering:
        settingsPage(
          title: page.title,
          description: "Configure visual appearance and sampling quality. These controls affect how the rendered image looks and how sampling adapts to the current frame rate."
        ) {
          renderingSection
        }
      case .interface:
        settingsPage(title: page.title,
          description: "Choose which controls are visible. At least one rendering mode and one interaction mode must remain enabled. RGB/RGBA rendering is unaffected.") {
          InterfaceVisibilitySettingsView(visibility: Binding(
            get: { appSettings.interfaceVisibility }, set: { appSettings.interfaceVisibility = $0 }))
          Section("Diagnostics") {
            Toggle("Show Brick Visualization", isOn: session.settingsBinding($appSettings.showBrickVisualization))
            Toggle("Show Log Button", isOn: session.settingsBinding($appSettings.showLogButton))
          }
          resetButton(for: .interface)
        }
      case .performance:
        settingsPage(
          title: page.title,
          description: "Configure level-of-detail selection, paging behavior, and GPU memory structures. Most users can leave these advanced performance settings unchanged."
        ) {
          performanceSection
        }
      case .importSettings:
        settingsPage(
          title: page.title,
          description: "This page controls the parameters used when importing and converting datasets. Datasets that have already been converted are not affected by these settings."
        ) {
          importSection
        }
      case .remoteDatasets:
        settingsPage(
          title: page.title,
          description: "If you have access to one or more central dataset servers, you can configure them here. The server details are provided by the server operator. More information about dataset servers in general, and about running a dedicated server yourself, is available on the support website."
        ) {
          remoteDatasetsSection
        }
      case .localServer:
        settingsPage(
          title: page.title,
          description: "You can share your local datasets with other users directly from this device, without running a dedicated server. You can start a general dataset server from this app and share the device address with other users. During SharePlay collaboration, BorgVR can also create a session-specific server that shares data only with the SharePlay participants."
        ) {
          backgroundServerSection
          if appSettings.enableDatasetServer {
            webServerSection
          }
          adHocServerSection
        }
      case .sharePlay:
        settingsPage(
          title: page.title,
          description: "Choose how you appear to other people during SharePlay collaboration. Your display name is shared only with participants in the current session."
        ) {
          Section("Identity") {
            TextField("SharePlay display name", text: session.settingsBinding($appSettings.sharePlayDisplayName))
              .textInputAutocapitalization(.words)
          }
        }
      case .mcp:
        settingsPage(
          title: page.title,
          description: "Allow trusted AI agents and MCP clients to inspect and control the current BorgVR visualization. The MCP server is independent of the dataset and WebGPU servers."
        ) {
          Section("Model Context Protocol") {
            MCPSettingsControls(
              enabled: session.settingsBinding($appSettings.enableMCPServer),
              port: session.settingsBinding($appSettings.mcpServerPort),
              allowRemoteConnections: session.settingsBinding($appSettings.mcpAllowRemoteConnections),
              accessToken: session.settingsBinding($appSettings.mcpAccessToken),
              certificateData: session.settingsBinding($appSettings.mcpServerCertificateData),
              statusText: mcpController.statusText
            )
          }
          resetButton(for: .mcp)
        }
      case .voiceAgent:
        VoiceAgentSettingsView(agent: voiceAgent)
    }
  }

  private func settingsPage<Content: View>(
    title: LocalizedStringKey,
    description: LocalizedStringKey,
    @ViewBuilder content: @escaping () -> Content
  ) -> some View {
    Form {
      settingsDescriptionSection(description)
      content()
      validationSection
    }
    .navigationTitle(title)
    .onDisappear(perform: saveSettings)
  }

  private func settingsCategoryLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
    Label(title, systemImage: systemImage)
  }

  private func settingsDescriptionSection(_ description: LocalizedStringKey) -> some View {
    Section {
      Text(description)
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
  }

  @ViewBuilder
  private var generalSection: some View {
    Section("Behavior") {
      Toggle("Automatically load/save transfer functions", isOn: session.settingsBinding($appSettings.autoloadTF))
      Toggle("Automatically load/save objects", isOn: session.settingsBinding($appSettings.autoloadObjects))
      Toggle("Automatically load/save measurements", isOn: session.settingsBinding($appSettings.autoloadMeasurements))
      Toggle(
        "Automatically load/save view and rendering state",
        isOn: session.settingsBinding($appSettings.autoloadRenderState)
      )
      Toggle("Hide built-in datasets", isOn: session.settingsBinding($appSettings.hideBuiltInDatasets))
    }

    ShowAllExplanationDialogsButton(includesSectionHeader: true)

    Section("Diagnostics") {
      Picker("Log-Level", selection: session.settingsBinding($appSettings.logLevel)) {
        ForEach(AppLogLevel.allCases) { level in
          Text(level.label).tag(level.rawValue)
        }
      }
    }
  }

  @ViewBuilder
  private var renderingSection: some View {
    Section("Projection") {
      Stepper(value: Binding(get: { appSettings.screenFieldOfView },
        set: { try? session.perform(.setScreenProjection(fieldOfView: Float($0)), source: .userInterface) }),
              in: 10...120, step: 1) {
        HStack {
          Text("Field of view")
          Spacer()
          Text(verbatim: String(format: "%.0f\u{00B0}", appSettings.screenFieldOfView))
            .monospacedDigit()
        }
      }
      Toggle("Parallel projection", isOn: Binding(get: { appSettings.parallelProjection },
        set: { try? session.perform(.setScreenProjection(parallel: $0), source: .userInterface) }))
    }

    Section("Appearance") {
      Toggle("Show dataset bounding box", isOn: Binding(get: { appSettings.showDatasetBoundingBox },
        set: { try? session.perform(.setBoundingBox($0), source: .userInterface) }))
      Picker("Background", selection: session.settingsBinding($appSettings.renderBackgroundMode)) {
        ForEach(RenderBackgroundMode.allCases) { mode in
          Text(mode.label).tag(mode.rawValue)
        }
      }
      if appSettings.renderBackgroundMode == RenderBackgroundMode.solid.rawValue {
        ColorPicker("Color", selection: Binding(
          get: { appSettings.renderBackgroundPrimaryColor },
          set: { appSettings.renderBackgroundPrimaryColor = $0 }
        ), supportsOpacity: true)
      }
      if appSettings.renderBackgroundMode == RenderBackgroundMode.gradient.rawValue {
        ColorPicker("Top color", selection: Binding(
          get: { appSettings.renderBackgroundPrimaryColor },
          set: { appSettings.renderBackgroundPrimaryColor = $0 }
        ), supportsOpacity: true)
        ColorPicker("Bottom color", selection: Binding(
          get: { appSettings.renderBackgroundSecondaryColor },
          set: { appSettings.renderBackgroundSecondaryColor = $0 }
        ), supportsOpacity: true)
      }
    }

    Section("Sampling") {
      Picker("Oversampling mode", selection: session.settingsBinding($appSettings.oversamplingMode)) {
        Text("Static").tag(OversamplingMode.staticMode.rawValue)
        Text("Dynamic").tag(OversamplingMode.dynamicMode.rawValue)
      }
      Stepper(value: session.settingsBinding($appSettings.oversampling), in: 0.1...8.0, step: 0.1) {
        Text(String(format: String(localized: "Oversampling factor: %.1f"), appSettings.oversampling))
      }
      if appSettings.oversamplingMode == OversamplingMode.dynamicMode.rawValue {
        Stepper(value: session.settingsBinding($appSettings.dropFPS), in: 1...240) {
          Text(String(format: String(localized: "Drop FPS: %d fps"), appSettings.dropFPS))
        }
        Stepper(value: session.settingsBinding($appSettings.recoveryFPS), in: 1...240) {
          Text(String(format: String(localized: "Recovery FPS: %d fps"), appSettings.recoveryFPS))
        }
      }
      Toggle("Randomized sample phase", isOn: session.settingsBinding($appSettings.sampleJitter))
      if appSettings.sampleJitter {
        Toggle("Blue Noise", isOn: session.settingsBinding($appSettings.blueNoiseJitter))
      }
      Toggle("LOD blending", isOn: session.settingsBinding($appSettings.lodBlending))
      Picker("JIT atlas compression (RGB/RGBA)", selection: session.settingsBinding($appSettings.atlasCompression)) {
        Text("No compression").tag(0)
        Text(verbatim: "ASTC 4x4").tag(4)
        Text(verbatim: "ASTC 8x8").tag(8)
      }
      .help("Uses lossy compression when opening color volumes. Direct GPU Erase/Restore is disabled; edited bricks are rebuilt and uploaded.")
      Toggle("Subbrick skipping", isOn: Binding(get: { appSettings.subbrickSkipping },
        set: { try? session.perform(.setRenderOptimizations(subbrickSkipping: $0), source: .userInterface) }))
      Toggle("Opacity-adaptive sampling", isOn: Binding(get: { appSettings.opacityAdaptiveSampling },
        set: { try? session.perform(.setRenderOptimizations(opacityAdaptiveSampling: $0), source: .userInterface) }))
      Stepper(value: Binding(get: { appSettings.alphaEpsilon },
        set: { try? session.perform(.setRenderOptimizations(alphaEpsilon: Float($0)), source: .userInterface) }), in: 0...1, step: 0.001) {
        HStack {
          Text("Alpha epsilon")
          Spacer()
          Text(appSettings.alphaEpsilon, format: .number.precision(.fractionLength(3)))
            .monospacedDigit()
        }
      }
      .help("Bricks with TF alpha below this threshold may be skipped. The transfer function stays unchanged. Zero disables the threshold.")
      resetButton(for: .rendering)
    }
  }

  private var importSection: some View {
    Section {
      textFieldRow("Brick size (voxels)", text: $tempBrickSize, keyboardType: .numberPad)
      textFieldRow("Overlap (voxels)", text: $tempBrickOverlap, keyboardType: .numberPad)
      Toggle("Compression", isOn: session.settingsBinding($appSettings.enableCompression))
      Picker("Stored color compression (RGB/RGBA)", selection: session.settingsBinding($appSettings.importColorCompression)) {
        Text("No compression").tag(0)
        Text(verbatim: "ASTC 4x4").tag(4)
        Text(verbatim: "ASTC 8x8").tag(8)
      }
      Toggle("Quantize imports to 8 bits per channel", isOn: session.settingsBinding($appSettings.quantizeImportsTo8Bit))
      Text("Maps each channel's value range to 0...255, permanently reducing intensity precision. Existing 8-bit data is unchanged.")
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Picker("Fusion interpolation", selection: session.settingsBinding($appSettings.dicomResamplingFilter)) {
        Text("Trilinear").tag(BorgVRVolumeResamplingFilter.trilinear)
        Text("Nearest Neighbor").tag(BorgVRVolumeResamplingFilter.nearestNeighbor)
      }
      Picker("Borders", selection: session.settingsBinding($appSettings.borderMode)) {
        Text("Zeroes").tag("zeroes")
        Text("Border").tag("border")
        Text("Repeat").tag("repeat")
      }
      resetButton(for: .importSettings)
    }
  }

  @ViewBuilder
  private var remoteDatasetsSection: some View {
    Section("Configured servers") {
      if appSettings.servers.isEmpty {
        Text("No remote servers configured.")
          .foregroundStyle(.secondary)
      } else {
        ForEach(appSettings.servers) { server in
          serverRow(for: server)
        }
      }

      Button {
        beginAddingServer()
      } label: {
        Label("Add server", systemImage: "plus")
      }
    }

    Section("Dataset origin cache") {
      Button(role: .destructive) {
        showClearOriginCacheConfirmation = true
      } label: {
        Label("Clear Dataset Origin Cache", systemImage: "trash")
      }
    }

    Section("Loading") {
      textFieldRow("Timeout (seconds)", text: $tempTimeout, keyboardType: .decimalPad)
      Toggle("Progressive loading", isOn: session.settingsBinding($appSettings.progressiveLoading))
      Text("Datasets provided through SharePlay ad-hoc connections are always loaded progressively, regardless of this setting.")
        .font(.footnote)
        .foregroundStyle(.secondary)
      Toggle("Keep local copy", isOn: session.settingsBinding($appSettings.makeLocalCopy))
      IncompleteDatasetCacheButton()
      DatasetMetadataCacheSetting(megabytes: session.settingsBinding($appSettings.metadataCacheMB))
    }

    Section {
      resetButton(for: .remoteDatasets)
    }
  }

  private var addServerSheet: some View {
    NavigationStack {
      Form {
        Section("Server") {
          textFieldRow(
            "Hostname",
            text: $tempServerAddress,
            keyboardType: .URL,
            textInputAutocapitalization: .never,
            autocorrectionDisabled: true
          )
          textFieldRow("Port", text: $tempPort, keyboardType: .numberPad)
          secureFieldRow("Password (optional)", text: $tempServerPassword)
          Toggle("Share source via SharePlay", isOn: $tempServerShareViaSharePlay)
          Text("When enabled, the server address, port, and password may be sent to SharePlay participants so they can load shared datasets directly.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }

        if let addServerValidationMessage {
          Section {
            Text(addServerValidationMessage)
              .foregroundStyle(.red)
          }
        }

        Section {
          Button {
            testServerConnection()
          } label: {
            if isTestingServerConnection {
              HStack {
                ProgressView()
                Text("Testing connection ...")
              }
            } else {
              Label("Test connection", systemImage: "network")
            }
          }
          .disabled(isTestingServerConnection)

          if let serverConnectionTestResult {
            serverConnectionTestResultView(serverConnectionTestResult)
          }
        }
      }
      .navigationTitle("Add server")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button {
            showingAddServerSheet = false
          } label: {
            Label("Cancel", systemImage: "xmark")
          }
        }

        ToolbarItem(placement: .confirmationAction) {
          Button {
            if addServer() {
              showingAddServerSheet = false
            }
          } label: {
            Label("Add", systemImage: "plus")
          }
        }
      }
    }
  }

  private var backgroundServerSection: some View {
    Section("Background server") {
      Toggle("Enable dataset server", isOn: session.settingsBinding($appSettings.enableDatasetServer))
      if appSettings.enableDatasetServer {
        Toggle("Start server automatically", isOn: session.settingsBinding($appSettings.autoStartServer))
        portField("Port", value: session.settingsBinding($appSettings.serverPort))
        secureFieldRow("Server password (optional)", text: session.settingsBinding($appSettings.serverPassword))
        if let error = appSettings.credentialStorageError { Text(error).foregroundStyle(.red) }
        Stepper(value: session.settingsBinding($appSettings.maxBricksPerGetRequest), in: 1...1000) {
          Text(String(format: String(localized: "Max. bricks per request: %d"), appSettings.maxBricksPerGetRequest))
        }
      }
      resetButton(for: .backgroundServer)
    }
  }

  private var webServerSection: some View {
    Section("WebGPU web server") {
      Toggle("Enable WebGPU web server", isOn: session.settingsBinding($appSettings.enableWebServer))
      Toggle("Use HTTPS", isOn: session.settingsBinding($appSettings.webServerUsesTLS))
      if !appSettings.webServerUsesTLS {
        Text("Without HTTPS, only localhost connections are possible.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if appSettings.webServerUsesTLS {
        WebServerCertificateControls(
          certificateData: session.settingsBinding($appSettings.webServerCertificateData)
        )
      }
      portField("WebGPU web server port", value: session.settingsBinding($appSettings.webServerPort))
      resetButton(for: .webServer)
    }
  }

  private var adHocServerSection: some View {
    Section("Ad-hoc server") {
      portField("Ad-hoc dataset server port", value: session.settingsBinding($appSettings.sharePlayServerPort))
      portField("Ad-hoc WebGPU web server port", value: session.settingsBinding($appSettings.sharePlayWebServerPort))
      resetButton(for: .adHocServer)
    }
  }

  private var performanceSection: some View {
    Section {
      textFieldRow("Screen-space pixel error (pixels)", text: $tempPixelError, keyboardType: .decimalPad)
      Stepper(value: session.settingsBinding($appSettings.initialBricks), in: 0...20000, step: 100) {
        Text(String(format: String(localized: "Initial bricks: %d"), appSettings.initialBricks))
      }
      Stepper(value: session.settingsBinding($appSettings.maxProbingAttempts), in: 1...512) {
        Text(String(format: String(localized: "Max. probing attempts: %d"), appSettings.maxProbingAttempts))
      }
      Toggle("Request low-res LOD", isOn: session.settingsBinding($appSettings.requestLowResLOD))
      Toggle("Stop on missing brick", isOn: session.settingsBinding($appSettings.stopOnMiss))
      Stepper(value: session.settingsBinding($appSettings.atlasSizeMB), in: 128...AppSettings.maximumAtlasSizeMB, step: 128) {
        Text(String(format: String(localized: "Atlas size: %d MB"), appSettings.atlasSizeMB))
      }
      textFieldRow("Min. hash table size (MB)", text: $tempHashSize, keyboardType: .numberPad)
      resetButton(for: .performance)
    }
  }

  @ViewBuilder
  private var validationSection: some View {
    if let validationMessage {
      Section {
        Text(validationMessage)
          .foregroundStyle(.red)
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

  private var isServerDeleteConfirmationPresented: Binding<Bool> {
    Binding(
      get: { pendingServerDeletion != nil },
      set: { isPresented in
        if !isPresented {
          pendingServerDeletion = nil
        }
      }
    )
  }

  private var resetConfirmationTitle: String {
    guard let pendingResetSection else {
      return "Reset settings?"
    }
    return "Reset \(pendingResetSection.title)?"
  }

  private var resetConfirmationMessage: String {
    guard let pendingResetSection else {
      return "The section will be reset to its default values."
    }
    return "The \(pendingResetSection.title) section will be reset to its default values."
  }

  private func resetButton(for section: SettingsResetSection) -> some View {
    Button(role: .destructive) {
      pendingResetSection = section
    } label: {
      Label("Reset \(section.title)", systemImage: "arrow.counterclockwise")
    }
  }

  private func serverRow(for server: StoredServer) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text(serverLabel(for: server))
          .foregroundStyle(server.isEnabled ? .primary : .secondary)
        Spacer()
        Button(role: .destructive) {
          pendingServerDeletion = server
        } label: {
          Image(systemName: "trash")
        }
        .buttonStyle(.borderless)
      }
      Toggle("Server enabled", isOn: serverEnabledBinding(server))
      Toggle("Share source via SharePlay", isOn: serverSharingBinding(server))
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

  @ViewBuilder
  private func serverConnectionTestResultView(_ result: ServerConnectionTestResult) -> some View {
    switch result {
      case let .success(datasetCount, transferFunctionCount):
        Label {
          Text(
            String(
              format: String(localized: "Connection successful: %d datasets, %d transfer functions available."),
              datasetCount,
              transferFunctionCount
            )
          )
        } icon: {
          Image(systemName: "checkmark.circle.fill")
        }
        .foregroundStyle(.green)
      case let .failure(message):
        Label(message, systemImage: "xmark.octagon.fill")
          .foregroundStyle(.red)
    }
  }

  private func serverLabel(for server: StoredServer) -> String {
    if server.password.isEmpty {
      return "\(server.address):\(server.port)"
    }
    return "\(server.address):\(server.port) \(String(localized: "(Password)"))"
  }

  private func textFieldRow(
    _ title: LocalizedStringKey,
    text: Binding<String>,
    keyboardType: UIKeyboardType,
    textInputAutocapitalization: TextInputAutocapitalization? = nil,
    autocorrectionDisabled: Bool = false
  ) -> some View {
    HStack {
      Text(title)
      Spacer()
      TextField("", text: text)
        .keyboardType(keyboardType)
        .textInputAutocapitalization(textInputAutocapitalization)
        .autocorrectionDisabled(autocorrectionDisabled)
        .multilineTextAlignment(.trailing)
        .frame(maxWidth: 180)
    }
  }

  private func secureFieldRow(_ title: LocalizedStringKey, text: Binding<String>) -> some View {
    HStack {
      Text(title)
      Spacer()
      SecureField("", text: text)
        .multilineTextAlignment(.trailing)
        .frame(maxWidth: 180)
    }
  }

  private func portField(_ title: LocalizedStringKey, value: Binding<Int>) -> some View {
    HStack {
      Text(title)
      Spacer()
      TextField("", value: clampedPortBinding(value), formatter: portNumberFormatter)
        .keyboardType(.numberPad)
        .multilineTextAlignment(.trailing)
        .frame(width: 110)
    }
  }

  private func clampedPortBinding(_ value: Binding<Int>) -> Binding<Int> {
    Binding(
      get: { value.wrappedValue },
      set: { newValue in
        value.wrappedValue = min(65535, max(1, newValue))
      }
    )
  }

  private func removeServer(_ server: StoredServer) {
    DatasetOriginCatalog.shared.setSharingAllowed(
      false,
      for: DatasetOrigin(address: server.address, port: server.port, password: server.password)
    )
    appSettings.servers.removeAll { $0.id == server.id }
  }

  private func beginAddingServer() {
    tempServerAddress = ""
    tempPort = String(BorgVRSharedDefaults.datasetServerPort)
    tempServerPassword = ""
    tempServerShareViaSharePlay = false
    addServerValidationMessage = nil
    serverConnectionTestResult = nil
    isTestingServerConnection = false
    showingAddServerSheet = true
  }

  private func loadTemporaryValues() {
    tempPort = String(BorgVRSharedDefaults.datasetServerPort)
    tempServerAddress = ""
    tempServerPassword = ""
    tempServerShareViaSharePlay = false
    tempTimeout = String(appSettings.timeout)
    tempBrickSize = String(appSettings.brickSize)
    tempBrickOverlap = String(appSettings.brickOverlap)
    tempHashSize = String(appSettings.minHashTableSize)
    tempPixelError = String(appSettings.screenSpaceError)
  }

  private func saveSettings() {
    validationMessage = nil
    if let timeout = Double(tempTimeout.replacingOccurrences(of: ",", with: ".")), timeout > 0 {
      appSettings.timeout = timeout
    }
    if let brickSize = Int(tempBrickSize), brickSize >= 1 + appSettings.brickOverlap * 2 {
      appSettings.brickSize = brickSize
    }
    if let overlap = Int(tempBrickOverlap), overlap >= 1, appSettings.brickSize - overlap * 2 >= 1 {
      appSettings.brickOverlap = overlap
    }
    if let hashSize = Int(tempHashSize), hashSize >= 1 {
      appSettings.minHashTableSize = hashSize
    }
    if let pixelError = Double(tempPixelError.replacingOccurrences(of: ",", with: ".")), pixelError > 0 {
      appSettings.screenSpaceError = pixelError
    }
  }

  private func addServer() -> Bool {
    let trimmedAddress = tempServerAddress.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedAddress.isEmpty,
          let port = UInt16(tempPort),
          port > 0 else {
      addServerValidationMessage = String(localized: "Server requires a hostname and a port between 1 and 65535.")
      return false
    }
    appSettings.servers.append(
      StoredServer(
        address: trimmedAddress,
        port: Int(port),
        password: tempServerPassword,
        shareViaSharePlay: tempServerShareViaSharePlay
      )
    )
    DatasetOriginCatalog.shared.setSharingAllowed(
      tempServerShareViaSharePlay,
      for: DatasetOrigin(address: trimmedAddress, port: Int(port), password: tempServerPassword)
    )
    tempServerAddress = ""
    tempServerPassword = ""
    tempServerShareViaSharePlay = false
    addServerValidationMessage = nil
    validationMessage = nil
    return true
  }

  private func testServerConnection() {
    let trimmedAddress = tempServerAddress.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedAddress.isEmpty,
          let port = UInt16(tempPort),
          port > 0 else {
      addServerValidationMessage = String(localized: "Server requires a hostname and a port between 1 and 65535.")
      serverConnectionTestResult = nil
      return
    }

    addServerValidationMessage = nil
    serverConnectionTestResult = nil
    isTestingServerConnection = true
    let password = tempServerPassword
    let timeout = appSettings.timeout

    Task {
      let result: ServerConnectionTestResult = await Task.detached(priority: .userInitiated) {
        do {
          let manager = BORGVRRemoteDataManager(
            host: trimmedAddress,
            port: port,
            authSecret: password,
            logger: nil
          )
          try manager.connect(timeout: timeout)
          let datasets = try manager.requestDatasetList()
          DatasetOriginCatalog.shared.recordServerSnapshot(
            origin: DatasetOrigin(address: trimmedAddress, port: Int(port), password: password),
            datasetIDs: datasets.map(\.id),
            allowsSharing: false
          )
          let transferFunctions = try manager.requestTransferFunctionList()
          return .success(
            datasetCount: datasets.count,
            transferFunctionCount: transferFunctions.count
          )
        } catch {
          return .failure(error.localizedDescription)
        }
      }.value

      serverConnectionTestResult = result
      isTestingServerConnection = false
    }
  }

  private func resetToDefaults(_ section: SettingsResetSection) {
    session.mutateSettings {
    switch section {
      case .interface:
        appSettings.resetInterfaceDefaults()
      case .general:
        appSettings.resetGeneralDefaults()
        updateChecker.checksEnabled = true
      case .rendering:
        session.mutate(source: .userInterface, domain: .visualization) {
          appSettings.resetRenderingDefaults()
        }
      case .performance:
        appSettings.resetPerformanceDefaults()
      case .importSettings:
        appSettings.resetImportDefaults()
      case .remoteDatasets:
        appSettings.resetRemoteDefaults()
        tempPort = String(BorgVRSharedDefaults.datasetServerPort)
        tempServerAddress = ""
        tempServerPassword = ""
      case .backgroundServer:
        appSettings.resetBackgroundServerDefaults()
      case .webServer:
        appSettings.resetWebServerDefaults()
      case .adHocServer:
        appSettings.resetAdHocServerDefaults()
      case .mcp:
        appSettings.resetMCPDefaults()
    }
    }
    validationMessage = nil
    loadTemporaryValues()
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
