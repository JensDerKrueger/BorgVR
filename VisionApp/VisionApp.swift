import BorgVRAssistant
import SwiftUI
import CompositorServices
import GroupActivities
import os

struct ContentStageConfiguration: CompositorLayerConfiguration {

  var disableFoveation : Bool
  let renderQuality: Float
  let qualityProbe: OSAllocatedUnfairLock<VisionRenderQualityProbe>?

  func makeConfiguration(capabilities: LayerRenderer.Capabilities, configuration: inout LayerRenderer.Configuration) {
    configuration.depthFormat = .depth32Float
    configuration.colorFormat = .bgra8Unorm_srgb

    let foveationEnabled = capabilities.supportsFoveation && !disableFoveation
    configuration.isFoveationEnabled = foveationEnabled
    // The drawable allocation ceiling cannot be raised after opening the space.
    if foveationEnabled {
      qualityProbe?.withLock { $0.deviceDefault = capabilities.defaultRenderQuality.rawValue }
      configuration.maxRenderQuality = .init(qualityProbe == nil ? renderQuality : 1)
    }

    let options: LayerRenderer.Capabilities.SupportedLayoutsOptions = foveationEnabled ? [.foveationEnabled] : []
    let supportedLayouts = capabilities.supportedLayouts(options: options)

    configuration.layout = supportedLayouts.contains(.layered) ? .layered : .dedicated
  }
}

@main
struct VisionApp: App {

  @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

  @State private var runtimeAppModel: RuntimeAppModel
  @State private var sharedAppModel: SharedAppModel
  @StateObject private var storedAppModel: StoredAppModel
  @StateObject private var serverController: BackgroundServerController
  @StateObject private var updateChecker: AppStoreUpdateChecker
  @StateObject private var mcpController: BorgVRMCPServerController
  @StateObject private var session: VisionBorgVRSession
  @AppStorage("sharePlayDisplayNameOnboardingCompleted")
  private var sharePlayDisplayNameOnboardingCompleted = false
  @State private var showsSharePlayDisplayNameOnboarding = false
  @State private var sharePlayDisplayNameDraft = ""
  @StateObject private var settingsFiles = SettingsFileController()
  @State private var immersiveSpaceTransitionTask: Task<Void, Never>?

  @StateObject private var voiceAgent = VoiceAgentController()

  @Environment(\.openImmersiveSpace) private var openImmersiveSpace
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

  private var importWindowHeight: CGFloat {
    (runtimeAppModel.windowSize.height * 1.47).rounded(.up)
  }

  init() {
    let runtimeAppModel = RuntimeAppModel()
    let sharedAppModel = SharedAppModel()
    let storedAppModel = StoredAppModel()
    let serverController = BackgroundServerController()
    let updateChecker = AppStoreUpdateChecker()
    let mcpController = BorgVRMCPServerController()
    let session = VisionBorgVRSession.vision(
      sharedAppModel: sharedAppModel,
      runtimeAppModel: runtimeAppModel,
      storedAppModel: storedAppModel
    )

    _runtimeAppModel = State(initialValue: runtimeAppModel)
    _sharedAppModel = State(initialValue: sharedAppModel)
    _storedAppModel = StateObject(wrappedValue: storedAppModel)
    _serverController = StateObject(wrappedValue: serverController)
    _updateChecker = StateObject(wrappedValue: updateChecker)
    _mcpController = StateObject(wrappedValue: mcpController)
    _session = StateObject(wrappedValue: session)
  }

  var body: some Scene {
    WindowGroup(id: "main") {
      applicationContent(isDatasetWindow: false)
        .appStoreUpdateAlert(using: updateChecker)
        .onAppear {
          settingsFiles.applySettings = { operation in try session.mutateSettings { try operation() } }
          appDelegate.saveOpenDatasetState = { saveOpenDatasetState() }
          appDelegate.saveAssistantConversation = voiceAgent.applicationWillTerminate
        }
        .modifier(DatasetControlsPresentation())
        .trackView(name: "MainView")
        .environment(runtimeAppModel)
        .environmentObject(serverController)
        .environmentObject(updateChecker)
        .environmentObject(mcpController)
        .onOpenURL { url in
          if settingsFiles.open(url, store: storedAppModel.settingsStore()) {
            showsSharePlayDisplayNameOnboarding = false
            return
          }
          Task {
            await handleOpenRequest(url:url)
          }
        }
        .settingsImportDialogs(settingsFiles)
        .task {
          GroupActivityHelper.registerGroupActivity()
        }
        .onAppear {
          presentSharePlayDisplayNameOnboardingIfNeeded()
        }
        .task {
          await NotificationHelper.requestAuthorization(storedAppModel:storedAppModel)
        }
        .task {
          await sharedAppModel.configureGroupActivities(
            runtimeAppModel: runtimeAppModel,
            storedAppModel: storedAppModel
          )
        }
        .task {
          configureMCP()
        }
        .task {
          if storedAppModel.enableDatasetServer && storedAppModel.autoStartServer {
            serverController.start(using: storedAppModel)
          }
        }
        .onChange(of: storedAppModel.enableDatasetServer) { _, enabled in
          if enabled {
            if storedAppModel.autoStartServer, !serverController.isRunning {
              serverController.start(using: storedAppModel)
            }
          } else {
            serverController.stop()
          }
        }
        .onChange(of: storedAppModel.sharePlayDisplayName) { _, _ in
          sharedAppModel.sharePlayDisplayNameChanged()
        }
        .onChange(of: storedAppModel.autoStartServer) { _, enabled in
          if enabled, storedAppModel.enableDatasetServer, !serverController.isRunning {
            serverController.start(using: storedAppModel)
          }
        }
        .onChange(of: storedAppModel.serverPort) { _, _ in
          serverController.restartIfRunning(using: storedAppModel)
        }
        .onChange(of: storedAppModel.serverPassword) { _, _ in
          serverController.restartIfRunning(using: storedAppModel)
        }
        .onChange(of: storedAppModel.maxBricksPerGetRequest) { _, _ in
          serverController.restartIfRunning(using: storedAppModel)
        }
        .onChange(of: storedAppModel.enableWebServer) { _, _ in
          serverController.restartIfRunning(using: storedAppModel)
        }
        .onChange(of: storedAppModel.webServerPort) { _, _ in
          serverController.restartIfRunning(using: storedAppModel)
        }
        .onChange(of: storedAppModel.webServerUsesTLS) { _, _ in
          serverController.restartIfRunning(using: storedAppModel)
        }
        .onChange(of: storedAppModel.webServerCertificateData) { _, _ in
          serverController.restartIfRunning(using: storedAppModel)
        }
        .onChange(of: storedAppModel.enableMCPServer) { _, _ in applyMCPConfiguration() }
        .onChange(of: storedAppModel.mcpServerPort) { _, _ in applyMCPConfiguration() }
        .onChange(of: storedAppModel.mcpAllowRemoteConnections) { _, _ in applyMCPConfiguration() }
        .onChange(of: storedAppModel.mcpAccessToken) { _, _ in applyMCPConfiguration() }
        .onChange(of: storedAppModel.mcpServerCertificateData) { _, _ in applyMCPConfiguration() }
    }
    .environment(runtimeAppModel)
    .environment(sharedAppModel)
    .environmentObject(storedAppModel)
    .environmentObject(serverController)
    .environmentObject(voiceAgent)
    .environmentObject(mcpController)
    .environmentObject(session)
    .windowResizability(.contentSize)
    .defaultSize(width:runtimeAppModel.windowSize.width,height:runtimeAppModel.windowSize.height)
    .onChange(of: scenePhase, initial: true) { _, phase in
      BorgVRVolumeEditGPUAvailability.setApplicationActive(phase == .active)
      if phase == .background {
        voiceAgent.disconnect()
        saveOpenDatasetState()
      }
    }
    .onChange(of: runtimeAppModel.canOpenDataset) { _, available in
      if available { sharedAppModel.resumePendingDatasetLoad() }
    }
    .onChange(of: runtimeAppModel.datasetSessionState) { _, newValue in
      voiceAgent.invalidateContext()
      if case .opening = newValue {
        sharedAppModel.objectsHidden = false
        sharedAppModel.measurementsHidden = false
      }
      queueDatasetSessionTransition(for: newValue)
    }

    // A pushed window has a real disappearance callback, even when it is the
    // last visible window. Its parent remains available for returning to the browser.
    WindowGroup(id: "DatasetControls") {
      applicationContent(isDatasetWindow: true)
        .ornament(attachmentAnchor: .scene(.bottom), contentAlignment: .top) {
          VoiceInputFeedback(agent: voiceAgent).frame(maxWidth: 440).padding(.top, 12)
        }
        .trackView(name: "DatasetControls", onLastDisappear: closeDatasetWindow)
        .modifier(DatasetControlsDismissal())
    }
    .environment(runtimeAppModel)
    .environment(sharedAppModel)
    .environmentObject(storedAppModel)
    .environmentObject(serverController)
    .environmentObject(voiceAgent)
    .environmentObject(mcpController)
    .environmentObject(session)
    .windowResizability(.contentSize)
    .defaultSize(width: runtimeAppModel.windowSize.width, height: runtimeAppModel.windowSize.height)
    .defaultLaunchBehavior(.suppressed)

    Window(voiceAgentText("AI Assistant"), id: VoiceAgentView.windowID) {
      VoiceAgentView(agent: voiceAgent)
    }
    .windowResizability(.contentSize)
    .defaultSize(width: 600, height: 580)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)

    Window(VoiceKnowledgeWindow.title, id: VoiceKnowledgeWindow.windowID) {
      VoiceKnowledgeWindow(agent: voiceAgent).frame(minWidth: 640, minHeight: 510)
    }
    .windowResizability(.contentMinSize)
    .defaultSize(width: 1280, height: 780)
    .defaultLaunchBehavior(.suppressed)
    .restorationBehavior(.disabled)

    Window("Import", id: "ImportDataset") {
      ConverterView()
        .volumeEditSelectionDialog(model: runtimeAppModel.volumeBrush)
        .frame(minWidth: 1000, maxWidth: .infinity, minHeight: importWindowHeight, maxHeight: .infinity)
        .trackView(name: "ImportDataset")
    }
    .environment(runtimeAppModel)
    .environmentObject(storedAppModel)
    .windowResizability(.contentMinSize)
    .defaultSize(width: 1280, height: importWindowHeight)
    .defaultLaunchBehavior(.suppressed)

    Window(String(localized: "Live Details", table: "ImportMessages"), id: "ImportDetails") {
      ImportDetailsView()
        .environment(runtimeAppModel)
    }
    .windowResizability(.contentMinSize)
    .defaultSize(width: 900, height: 650)
    .defaultLaunchBehavior(.suppressed)

    // Transfer Function Editor Window
    WindowGroup(id: "TransferFunctionEditorView") {
      let is2D = sharedAppModel.renderMode.is2D
      TransferFunctionEditorView()
        .trackView(name: "TransferFunctionEditorView")
        .environmentObject(session)
        .environment(runtimeAppModel)
        .environment(sharedAppModel)
        .environmentObject(storedAppModel)
        .frame(
          minWidth: is2D ? 900 : 1000, maxWidth: is2D ? 1100 : 1440,
          minHeight: is2D ? 640 : 560, maxHeight: is2D ? 810 : 840
        )
    }
    .windowResizability(.contentSize)
    .defaultSize(width: sharedAppModel.renderMode.is2D ? 940 : 1100,
                 height: sharedAppModel.renderMode.is2D ? 710 : 600)

    // Iso-Value Editor Window
    WindowGroup(id: "IsovalueEditorView") {
      IsovalueEditorView()
        .trackView(name: "IsovalueEditorView")
        .environment(runtimeAppModel)
        .environment(sharedAppModel)
        .frame(
          minWidth: 300,
          minHeight: 200
        )
    }
    .windowResizability(.contentSize)

    WindowGroup(id: "MarkerView") {
      MarkerView()
        .trackView(name: "MarkerView")
        .environmentObject(session)
        .environment(runtimeAppModel)
        .environment(sharedAppModel)
        .environmentObject(storedAppModel)
    }
    .windowResizability(.contentSize)
    .defaultSize(width: 1080, height: 520)

    WindowGroup(id: "MeasurementView") {
      MeasurementView()
        .trackView(name: "MeasurementView")
        .environmentObject(session)
        .environment(runtimeAppModel)
        .environment(sharedAppModel)
        .environmentObject(storedAppModel)
    }
    .windowResizability(.contentSize)
    .defaultSize(width: 680, height: 620)

    WindowGroup(id: "LightingEditorView") {
      LightingEditorView(
        renderMode: sharedAppModel.renderMode,
        lightDirection: Binding(
          get: { sharedAppModel.lightDirection },
          set: { sharedAppModel.lightDirection = $0 }
        ),
        ambientLightColor: Binding(
          get: { sharedAppModel.ambientLightColor },
          set: { sharedAppModel.ambientLightColor = $0 }
        ),
        diffuseLightColor: Binding(
          get: { sharedAppModel.diffuseLightColor },
          set: { sharedAppModel.diffuseLightColor = $0 }
        ),
        specularLightColor: Binding(
          get: { sharedAppModel.specularLightColor },
          set: { sharedAppModel.specularLightColor = $0 }
        ),
        usesPanelBackground: false,
        usesHorizontalLayout: true,
        onChange: { sharedAppModel.synchronize(kind: .stateOnly) },
        onCommit: sharedAppModel.flushSynchronization
      )
      .frame(minWidth: 420, minHeight: 300)
      .padding()
      .trackView(name: "LightingEditorView")
      .environment(runtimeAppModel)
      .environment(sharedAppModel)
    }
    .windowResizability(.contentMinSize)
    .defaultSize(width: 460, height: 360)

    WindowGroup(id: "VolumeBrushEditorView") {
      VStack(spacing: 12) {
        Text("Brush")
          .font(.headline)
          .frame(maxWidth: .infinity)
        VolumeBrushControls(model: runtimeAppModel.volumeBrush)
      }
      .padding()
      .frame(minWidth: 420, minHeight: 400)
      .trackView(name: "VolumeBrushEditorView")
      .environment(runtimeAppModel)
    }
    .windowResizability(.contentMinSize)
    .defaultSize(width: 460, height: 500)

    // Performance Window
    WindowGroup(id: "PerformanceGraphView") {
      PerformanceGraphView()
        .trackView(name: "PerformanceGraphView")
        .environment(runtimeAppModel)
        .frame(
          minWidth: 300,
          minHeight: 200
        )
    }
    .windowResizability(.contentSize)

    Window("profile_memory_usage_title", id: "MemoryUsageView") {
      MemoryUsageView()
        .trackView(name: "MemoryUsageView")
        .environmentObject(session)
        .environment(runtimeAppModel)
        .environment(sharedAppModel)
    }
    .windowResizability(.contentMinSize)
    .defaultSize(width: 820, height: 360)

    // Advanced Settings Window
    WindowGroup(id: "ProfileView") {
      ProfileView()
        .environmentObject(session)
        .trackView(name: "ProfileView")
        .environment(runtimeAppModel)
        .environment(sharedAppModel)
        .environmentObject(storedAppModel)
        .environmentObject(serverController)
        .environmentObject(mcpController)
    }
    .windowResizability(.contentSize)
    .defaultSize(width:800,height:1200)

    // Logger Window
    WindowGroup(id: "LoggerView") {
      LoggerView(logger:runtimeAppModel.logger)
        .trackView(name: "LoggerView")
        .environment(runtimeAppModel)
        .frame(
          minWidth: 300,
          minHeight: 200
        )
    }
    .windowResizability(.contentSize)

    ImmersiveSpace(id: runtimeAppModel.immersiveSpaceID) {
      CompositorLayer(configuration: ContentStageConfiguration(
        disableFoveation: storedAppModel.disableFoveation,
        renderQuality: storedAppModel.compositorRenderQuality,
        qualityProbe: storedAppModel.showProfiling ? runtimeAppModel.renderQualityProbe : nil
      )) {
        @MainActor layerRenderer in
        let agent = voiceAgent
        let handleSpeech: VisionSpeechGesture.Handler = { [weak agent] event in
          switch event {
          case .begin: _ = agent?.beginPushToTalk()
          case .send: agent?.endPushToTalk(cancelled: false)
          case .cancel: agent?.endPushToTalk(cancelled: true)
          }
        }
        Task { @MainActor in
          await VisionVolumeRendererBootstrap.run(layerRenderer: layerRenderer, session: session,
            speechGesture: agent.isAvailable ? handleSpeech : nil)
        }
      }
      .upperLimbVisibility(storedAppModel.handDisplay.usesSystemHands(
        trackingActive: runtimeAppModel.handTrackingActive) ? .visible : .hidden)
    }
    .immersionStyle(selection: .constant(runtimeAppModel.mixedImmersionStyle ? .mixed : .full), in: runtimeAppModel.mixedImmersionStyle ? .mixed : .full)
    .persistentSystemOverlays(.hidden)
    .handlesExternalEvents(matching: [groupActivityIdentifier])
  }

  private func applicationContent(isDatasetWindow: Bool) -> some View {
    // Only the foreground window owns session dialogs; the pushed window and
    // its backgrounded parent share the same model, not two presentations.
    let presentsDialogs = isDatasetWindow || !runtimeAppModel.isViewOpen("DatasetControls")
    return ContentView(isDatasetWindow: isDatasetWindow)
      .datasetCacheFailureAlert(!isDatasetWindow && presentsDialogs && runtimeAppModel.activeDataset == nil
        ? runtimeAppModel.datasetCacheFailure : nil) {
          runtimeAppModel.datasetCacheFailure = nil
        }
      .volumeEditSelectionDialog(model: runtimeAppModel.volumeBrush,
        isPresentationEnabled: presentsDialogs && !runtimeAppModel.isViewOpen("ImportDataset"))
      .alert("Choose your SharePlay name", isPresented: Binding(
        get: { presentsDialogs && showsSharePlayDisplayNameOnboarding },
        set: { if presentsDialogs { showsSharePlayDisplayNameOnboarding = $0 } }
      )) {
        TextField("Display name", text: $sharePlayDisplayNameDraft)
        Button("Continue") {
          storedAppModel.sharePlayDisplayName = sharePlayDisplayNameDraft
            .trimmingCharacters(in: .whitespacesAndNewlines)
          sharePlayDisplayNameOnboardingCompleted = true
        }
        .disabled(sharePlayDisplayNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      } message: {
        Text("What name should other people see for you in shared SharePlay sessions? You can change it later in Settings.")
      }
      .alert("SharePlay Host Left", isPresented: Binding(
        get: { presentsDialogs && runtimeAppModel.showsHostDeparturePrompt },
        set: { if presentsDialogs { runtimeAppModel.showsHostDeparturePrompt = $0 } }
      )) {
        Button("Take Over Host Role") { sharedAppModel.takeOverSharePlayHostRole() }
        Button("Leave Session", role: .destructive) { sharedAppModel.leaveGroupActivity() }
        Button("Ignore", role: .cancel) { sharedAppModel.ignoreSharePlayHostDeparture() }
      } message: {
        Text("The SharePlay host left the session. You can take over the host role, leave the session, or continue without a host.")
      }
      .alert(item: Binding(
        get: { presentsDialogs ? runtimeAppModel.protocolCompatibilityIssue : nil },
        set: { if presentsDialogs { runtimeAppModel.protocolCompatibilityIssue = $0 } }
      )) { issue in
        Alert(title: Text("Incompatible SharePlay Version"), message: Text(issue.localizedMessage),
          dismissButton: .default(Text("OK")) { runtimeAppModel.protocolCompatibilityIssue = nil })
      }
      .frame(minWidth: runtimeAppModel.windowSize.width, minHeight: runtimeAppModel.windowSize.height)
  }

  @MainActor
  private func configureMCP() {
    let service = VisionBorgVRCommandService(
      session: session,
      datasetListProvider: { request in
        try await loadMCPDatasetRecords(request).map(\.catalogEntry)
      },
      datasetOpener: { id, validate, didBegin in
        try await openMCPDataset(id: id, validateContext: validate, didBegin: didBegin)
      },
      datasetCloser: {
        closeMCPDataset()
      }
    )
    mcpController.configure(commandService: service, logger: runtimeAppModel.logger)
    voiceAgent.configure(service: service, visibility: { storedAppModel.interfaceVisibility }, isReady: {
      !runtimeAppModel.volumeBrush.isOpeningState && !runtimeAppModel.volumeBrush.isRestoringPersonalState &&
        !runtimeAppModel.volumeBrush.isWaitingForSharedState
    }, beginImport: {
      let id = try runtimeAppModel.beginImportWork()
      return VoiceAgentImportLease(directory: URL.documentsDirectory,
        brickSize: storedAppModel.brickSize, overlap: storedAppModel.brickOverlap,
        compression: storedAppModel.enableCompression, borderMode: storedAppModel.borderMode,
        quantize: storedAppModel.quantizeImportsTo8Bit, colorCompression: storedAppModel.importColorCompression,
        filter: storedAppModel.dicomResamplingFilter, release: { runtimeAppModel.finishImportWork(id) })
    }) {
      switch runtimeAppModel.datasetSessionState {
        case .opening(let dataset, let requestID), .rendering(let dataset, let requestID):
          return VoiceAgentContext(datasetID: dataset.uniqueId, openingID: requestID,
                                   editStateID: runtimeAppModel.volumeBrush.editingContextID)
        default: return nil
      }
    }
    applyMCPConfiguration()
  }

  @MainActor
  private func loadMCPDatasetRecords(_ request: DatasetCatalogRequest) async throws -> [BorgVRMCPDatasetRecord] {
    let documentsDirectory = FileManager.default.urls(
      for: .documentDirectory,
      in: .userDomainMask
    ).first
    return try await BorgVRMCPDatasetCatalog.load(
      localDirectory: documentsDirectory,
      servers: storedAppModel.servers,
      request: request,
      timeout: storedAppModel.timeout
    )
  }

  @MainActor
  private func openMCPDataset(id: String, validateContext: @escaping () throws -> Void,
                              didBegin: @escaping () throws -> Void) async throws {
    let preparation = try runtimeAppModel.beginDatasetOpeningPreparation()
    defer { runtimeAppModel.finishDatasetOpeningPreparation(preparation) }
    let records = try await loadMCPDatasetRecords(.overview)
    try validateContext()
    guard let record = records.first(where: { $0.catalogEntry.id == id }) else {
      throw BorgVRMCPCommandError.datasetNotFound(id)
    }
    let entry: RuntimeAppModel.DatasetEntry
    switch record.preferredLocation {
      case .local(let url):
        entry = RuntimeAppModel.DatasetEntry(
          identifier: url.path,
          description: record.catalogEntry.description,
          source: .local,
          uniqueId: record.catalogEntry.id
        )
      case .builtIn(let url):
        entry = RuntimeAppModel.DatasetEntry(
          identifier: url.path,
          description: record.catalogEntry.description,
          source: .builtIn,
          uniqueId: record.catalogEntry.id
        )
      case .remote(let address, let port, let password):
        entry = RuntimeAppModel.DatasetEntry(
          identifier: record.catalogEntry.id,
          description: record.catalogEntry.description,
          source: .remote(address: address, port: port, password: password),
          uniqueId: record.catalogEntry.id
        )
    }
    let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    let editURL: URL?
    switch entry.source {
      case .builtIn: editURL = nil
      case .local: editURL = URL(fileURLWithPath: entry.identifier)
      case .remote: editURL = documents?.appendingPathComponent("\(entry.uniqueId).data")
    }
    try await runtimeAppModel.volumeBrush.prepareOpening(datasetID: entry.uniqueId,
      datasetURL: editURL, interactive: false, restoreLastSelection: false)
    try validateContext()
    runtimeAppModel.startImmersiveSpace(
      dataset: entry,
      asGroupSessionHost: !sharedAppModel.isInGroupSession || runtimeAppModel.groupSessionHost,
      automaticallyLoadState: false
    )
    try didBegin()
  }

  @MainActor
  private func closeDatasetWindow() {
    switch runtimeAppModel.datasetSessionState {
      case .opening, .rendering: break
      default: return
    }
    runtimeAppModel.logger.info("Closing dataset because the render controls window was closed.")
    if sharedAppModel.isInGroupSession, !runtimeAppModel.groupSessionHost {
      sharedAppModel.leaveGroupActivity()
    }
    runtimeAppModel.requestDatasetClose(destination: .datasetSelection)
    // Do not depend on a window-scoped observer surviving the window's dismissal.
    queueDatasetSessionTransition(for: runtimeAppModel.datasetSessionState)
  }

  @MainActor
  private func closeMCPDataset() {
    guard runtimeAppModel.activeDataset != nil else { return }
    if sharedAppModel.isInGroupSession, !runtimeAppModel.groupSessionHost {
      sharedAppModel.leaveGroupActivity()
    }
    runtimeAppModel.requestDatasetClose(destination: .datasetSelection)
  }

  @MainActor
  private func applyMCPConfiguration() {
    mcpController.apply(BorgVRMCPConfiguration(
      enabled: storedAppModel.enableMCPServer,
      port: storedAppModel.mcpServerPort,
      allowRemoteConnections: storedAppModel.mcpAllowRemoteConnections,
      accessToken: storedAppModel.mcpAccessToken,
      tlsCertificateData: storedAppModel.mcpServerCertificateData,
      tlsCertificatePassword: storedAppModel.mcpServerCertificatePassword
    ))
  }

  @MainActor
  private func presentSharePlayDisplayNameOnboardingIfNeeded() {
    guard !sharePlayDisplayNameOnboardingCompleted,
          !showsSharePlayDisplayNameOnboarding else { return }
    let configuredName = storedAppModel.sharePlayDisplayName
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if !configuredName.isEmpty {
      sharePlayDisplayNameOnboardingCompleted = true
      return
    }

    sharePlayDisplayNameDraft = UIDevice.current.name
    showsSharePlayDisplayNameOnboarding = true
  }

  @MainActor
  private func queueDatasetSessionTransition(
    for state: RuntimeAppModel.DatasetSessionState
  ) {
    let precedingTask = immersiveSpaceTransitionTask
    immersiveSpaceTransitionTask = Task { @MainActor in
      await precedingTask?.value
      guard !Task.isCancelled,
            runtimeAppModel.datasetSessionState == state else { return }
      switch state {
        case .opening(_, let requestID):
          applySpatialStylusStartFunction()
          await openSpace(requestID: requestID)
        case .closing(let dataset, let requestID, let destination):
          await closeSpace(
            dataset: dataset,
            requestID: requestID,
            destination: destination
          )
        default:
          break
      }
    }
  }

  @MainActor
  private func applySpatialStylusStartFunction() {
    switch storedAppModel.stylusStartFunction {
      case .erase: storedAppModel.stylusTool = .erase
      case .restore: storedAppModel.stylusTool = .restore
      case .marker:
        storedAppModel.stylusTool = .marker
      case .objectPlacement:
        storedAppModel.stylusTool = .objectPlacement
      case .lengthMeasurement:
        storedAppModel.stylusTool = .lengthMeasurement
        sharedAppModel.measurementKind = .length
      case .areaMeasurement:
        storedAppModel.stylusTool = .areaMeasurement
        sharedAppModel.measurementKind = .area
      case .volumeMeasurement:
        storedAppModel.stylusTool = .volumeMeasurement
        sharedAppModel.measurementKind = .volume
      case .lastMode:
        if let kind = storedAppModel.stylusTool.measurementKind {
          sharedAppModel.measurementKind = kind
        }
    }
  }

  @MainActor
  private func openSpace(requestID: UUID) async {
    if runtimeAppModel.immersiveSpaceState == .open || runtimeAppModel.renderTask != nil {
      runtimeAppModel.immersiveSpaceState = .inTransition
      let renderTask = runtimeAppModel.cancelRenderLoop()
      await dismissImmersiveSpace()
      await renderTask?.value
    }

    runtimeAppModel.immersiveSpaceState = .inTransition
    var acceptedOpen = false
    switch await openImmersiveSpace(id: runtimeAppModel.immersiveSpaceID) {
      case .opened:
        acceptedOpen = runtimeAppModel.markImmersiveSpaceOpened(requestID: requestID)
      case .userCancelled, .error:
        fallthrough
      @unknown default:
        runtimeAppModel.immersiveSpaceState = .closed
        runtimeAppModel.requestDatasetClose(
          destination: runtimeAppModel.groupSessionHost
            ? .datasetSelection
            : .sharePlayWaiting(.datasetSource)
        )
    }

    if acceptedOpen, runtimeAppModel.groupSessionHost {
      sharedAppModel.openSharedView()
    }
  }

  @MainActor
  private func closeSpace(
    dataset: RuntimeAppModel.DatasetEntry?,
    requestID: UUID,
    destination: RuntimeAppModel.DatasetCloseDestination
  ) async {
    if runtimeAppModel.groupSessionHost && sharedAppModel.isInGroupSession {
      await sharedAppModel.shutdownGroupsession()
    }

    let immersiveSpaceWasAlreadyClosed = runtimeAppModel.immersiveSpaceState == .closed
    if !immersiveSpaceWasAlreadyClosed {
      runtimeAppModel.immersiveSpaceState = .inTransition
    }
    let renderTask = runtimeAppModel.cancelRenderLoop()
    if !immersiveSpaceWasAlreadyClosed {
      // Invalidate the compositor before joining a render task that may be
      // servicing layer events inside waitUntilRunning().
      await dismissImmersiveSpace()
    }
    await renderTask?.value
    runtimeAppModel.immersiveSpaceState = .closed

    if let dataset {
      saveDatasetState(for: dataset)
    }
    runtimeAppModel.completeDatasetClose(
      requestID: requestID,
      destination: destination
    )
  }

  @MainActor
  private func saveOpenDatasetState() {
    guard case .rendering(let dataset, _) = runtimeAppModel.datasetSessionState else { return }
    saveDatasetState(for: dataset)
  }

  @MainActor
  private func saveDatasetState(for dataset: RuntimeAppModel.DatasetEntry) {
    if storedAppModel.autoloadTF,
       runtimeAppModel.activeDatasetInfo?.channelInterpretation == .independentChannels,
       let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
      let url = directory.appendingPathComponent(dataset.uniqueId).appendingPathExtension("tf1d")
      do {
        try sharedAppModel.saveDatasetTransferFunctions(to: url)
      } catch {
        runtimeAppModel.logger.warning("Automatically saving transfer functions failed: \(error.localizedDescription)")
      }
    }
    sharedAppModel.saveAutomaticallyManagedDatasetState(
      datasetID: dataset.uniqueId,
      storedAppModel: storedAppModel,
      brush: runtimeAppModel.volumeBrush,
      logger: runtimeAppModel.logger
    )
  }

  @MainActor
  private func handleOpenRequest(url:URL) async {
    do {
      let preparation = try runtimeAppModel.beginDatasetOpeningPreparation()
      defer { runtimeAppModel.finishDatasetOpeningPreparation(preparation) }
      guard url.startAccessingSecurityScopedResource() else {
        throw FileError.noPermission("No Permission to access file \(url)")
      }
      defer { url.stopAccessingSecurityScopedResource() }

      let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
      guard let externalMeta = try? BORGVRMetaData(url: url) else {
        throw FileError.noPermission("Invalid file \(url)")
      }

      let localURL: URL
      let source: RuntimeAppModel.DatasetSource
      if let existing = findLocalDataset(id: externalMeta.uniqueID) {
        localURL = existing.url
        source = existing.source
      } else {
        guard runtimeAppModel.rendererIsIdle else {
          throw VisionDatasetActivityGate.BusyError.renderer
        }
        guard let copyURL = copyFile(from: url, toDir: documentsDirectory, logger: nil) else {
          throw FileError
            .noPermission(
              "Unable to copy file \(url) to document directory"
            )
        }
        localURL = copyURL
        source = .local
      }

      let editURL: URL?
      switch source {
        case .builtIn: editURL = nil
        default: editURL = localURL
      }
      try await runtimeAppModel.volumeBrush.prepareOpening(datasetID: externalMeta.uniqueID, datasetURL: editURL)
      runtimeAppModel.startImmersiveSpace(identifier: localURL.path(),
                                   description: externalMeta.description,
                                   source: source,
                                   uniqueId: externalMeta.uniqueID,
                                   asGroupSessionHost: true)
    } catch {
      runtimeAppModel.logger.error(error.localizedDescription)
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
