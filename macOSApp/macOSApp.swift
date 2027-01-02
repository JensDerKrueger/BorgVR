import BorgVRAssistant
import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  var saveOpenDatasetState: (() -> Void)?
  var saveAssistantConversation: (() -> Void)?

  func applicationWillTerminate(_ notification: Notification) {
    saveAssistantConversation?()
    saveOpenDatasetState?()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSWindow.allowsAutomaticWindowTabbing = false
    disableWindowTabs()
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(windowDidBecomeMain(_:)),
      name: NSWindow.didBecomeMainNotification,
      object: nil
    )
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    true
  }

  @objc private func windowDidBecomeMain(_ notification: Notification) {
    disableTabs(for: notification.object as? NSWindow)
  }

  private func disableWindowTabs() {
    NSApp.windows.forEach(disableTabs)
  }

  private func disableTabs(for window: NSWindow?) {
    guard let window else { return }
    window.tabbingMode = .disallowed
    window.tabGroup?.removeWindow(window)
  }
}

@MainActor
enum MacCommandRecordingSaver {
  private static var isSaving = false

  static func save(session: ScreenBorgVRSession, suggestedName: String, onError: @escaping (Error) -> Void) {
    guard !isSaving else { return }
    isSaving = true
    Task { @MainActor in
      defer { isSaving = false }
      do {
        try await session.finishCommandRecording()
        let script = try session.recordedGSCScript() + "\n"
        let panel = NSSavePanel()
        panel.title = String(localized: "Save Recording")
        panel.message = String(localized: "Save the recorded interactions as a GSC script.")
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType(filenameExtension: "gsc") ?? .plainText]
        let forbidden = CharacterSet(charactersIn: "/:").union(.controlCharacters)
        let sanitized = suggestedName.components(separatedBy: forbidden).joined(separator: "-")
          .trimmingCharacters(in: .whitespacesAndNewlines)
        let filename = sanitized.isEmpty ? "BorgVR Recording" : sanitized
        panel.nameFieldStringValue = filename.hasSuffix(".gsc") ? filename : filename + ".gsc"
        panel.begin { response in
          guard response == .OK, let url = panel.url else { return }
          do { try script.write(to: url, atomically: true, encoding: .utf8) }
          catch { onError(error) }
        }
      } catch { onError(error) }
    }
  }
}

@main
struct macOSApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

  @StateObject private var appModel: AppModel
  @StateObject private var renderingParameters: RenderingParameters
  @StateObject private var appSettings: AppSettings
  @StateObject private var storedAppModel: StoredAppModel
  @StateObject private var serverController: BackgroundServerController
  @StateObject private var sharePlay: SharePlayCoordinator
  @StateObject private var docking: DockingController
  @StateObject private var scriptRunner: BorgVRScriptRunner
  @StateObject private var updateChecker: AppStoreUpdateChecker
  @StateObject private var mcpController: BorgVRMCPServerController
  @StateObject private var voiceAgent = VoiceAgentController()
  @StateObject private var session: ScreenBorgVRSession
  @AppStorage("sharePlayDisplayNameOnboardingCompleted")
  private var sharePlayDisplayNameOnboardingCompleted = false
  @State private var showsSharePlayDisplayNameOnboarding = false
  @State private var sharePlayDisplayNameDraft = ""
  @State private var recordingSaveError: Error?
  @StateObject private var settingsFiles = SettingsFileController()
  @StateObject private var windowAutomation = MacWindowAutomation()

  init() {
    MainWindowPreferences.migrateLegacyFrames()
    let appModel = AppModel()
    let renderingParameters = RenderingParameters()
    let appSettings = AppSettings()
    let storedAppModel = StoredAppModel()
    let serverController = BackgroundServerController()
    let sharePlay = SharePlayCoordinator(
      platformAdapter: MacSharePlayPlatformAdapter(
        storedAppModel: storedAppModel,
        serverController: serverController
      )
    )
    let docking = DockingController()
    docking.registerRevealControl(for: .renderControls, icon: "eye", text: String(localized: "Show UI"))
    let scriptRunner = BorgVRScriptRunner()
    let updateChecker = AppStoreUpdateChecker()
    let mcpController = BorgVRMCPServerController()
    let session = ScreenBorgVRSession.screen(
      appModel: appModel,
      renderingParameters: renderingParameters,
      appSettings: appSettings,
      synchronizeTransform: { [weak sharePlay] in
        sharePlay?.synchronize(kind: .transformOnly)
      },
      synchronizeState: { [weak sharePlay] in
        sharePlay?.synchronize(kind: .stateOnly)
      },
      synchronizeFullState: { [weak sharePlay] in
        sharePlay?.synchronize(kind: .full)
      },
      synchronizeObjects: { [weak sharePlay] in
        sharePlay?.synchronizeMarkers()
      },
      synchronizeMeasurements: { [weak sharePlay] in
        sharePlay?.synchronizeMeasurements()
      },
      renderModeDidChange: { [weak docking] mode in
        docking?.hideIncompatibleEditor(for: mode)
      }
    )

    let windowAutomation = MacWindowAutomation()
    windowAutomation.commandExecutor = session
    session.configureRecordingContext { [weak windowAutomation] in
      windowAutomation?.recordingContextActions() ?? []
    }
    _windowAutomation = StateObject(wrappedValue: windowAutomation)
    _appModel = StateObject(wrappedValue: appModel)
    _renderingParameters = StateObject(wrappedValue: renderingParameters)
    _appSettings = StateObject(wrappedValue: appSettings)
    _storedAppModel = StateObject(wrappedValue: storedAppModel)
    _serverController = StateObject(wrappedValue: serverController)
    _sharePlay = StateObject(wrappedValue: sharePlay)
    _docking = StateObject(wrappedValue: docking)
    _scriptRunner = StateObject(wrappedValue: scriptRunner)
    _updateChecker = StateObject(wrappedValue: updateChecker)
    _mcpController = StateObject(wrappedValue: mcpController)
    _session = StateObject(wrappedValue: session)
  }

  var body: some Scene {
    WindowGroup("BorgVR", id: MainWindowPreferences.sceneID) {
      ContentView()
        .alert("Unable to Save Recording", isPresented: Binding(
          get: { recordingSaveError != nil }, set: { if !$0 { recordingSaveError = nil } }
        )) {
          Button("OK", role: .cancel) { recordingSaveError = nil }
        } message: { Text(recordingSaveError?.localizedDescription ?? "") }
        .background(MacAutomationWindowReader(automation: windowAutomation).frame(width: 0, height: 0))
#if DEBUG
        .background(AppStoreScreenshotWindowFrame().frame(width: 0, height: 0))
#endif
        .volumeEditSelectionDialog(model: appModel.volumeBrush)
        .appStoreUpdateAlert(using: updateChecker)
        .alert(
          "Choose your SharePlay name",
          isPresented: $showsSharePlayDisplayNameOnboarding
        ) {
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
        .alert(
          "SharePlay Host Left",
          isPresented: $sharePlay.showsHostDeparturePrompt
        ) {
          Button("Take Over Host Role") {
            sharePlay.takeOverHostRole()
          }
          Button("Leave Session", role: .destructive) {
            sharePlay.leaveGroupActivity()
          }
          Button("Ignore", role: .cancel) {
            sharePlay.ignoreHostDeparture()
          }
        } message: {
          Text("The SharePlay host left the session. You can take over the host role, leave the session, or continue without a host.")
        }
        .alert(item: $sharePlay.protocolCompatibilityIssue) { issue in
          Alert(
            title: Text("Incompatible SharePlay Version"),
            message: Text(issue.localizedMessage),
            dismissButton: .default(Text("OK")) {
              sharePlay.protocolCompatibilityIssue = nil
            }
          )
        }
        .environmentObject(appModel)
        .environmentObject(renderingParameters)
        .environmentObject(appSettings)
        .environmentObject(storedAppModel)
        .environmentObject(serverController)
        .environmentObject(sharePlay)
        .environmentObject(docking)
        .environmentObject(scriptRunner)
        .environmentObject(session)
        .environmentObject(updateChecker)
        .environmentObject(mcpController)
        .environmentObject(voiceAgent)
        #if BORGVR_RENDER_TEST
        .frame(minWidth: 480, minHeight: 320)
        #else
        .frame(minWidth: 980, minHeight: 680)
        #endif
        .onAppear {
          settingsFiles.applySettings = { operation in try session.mutateSettings { try operation() } }
          appDelegate.saveOpenDatasetState = { saveOpenDatasetState() }
          appDelegate.saveAssistantConversation = voiceAgent.applicationWillTerminate
          #if BORGVR_RENDER_TEST
          guard let folder = ProcessInfo.processInfo.environment["BVR_REFERENCE_DIR"],
                let script = ProcessInfo.processInfo.environment["BVR_REFERENCE_SCRIPT"] else { exit(2) }
          storedAppModel.dataDirectory = folder
          appSettings.oversamplingMode = "static"
          appSettings.oversampling = 2
          appSettings.sampleJitter = true
          appSettings.blueNoiseJitter = true
          appSettings.screenSpaceError = 0.25
          appSettings.parallelProjection = false
          Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            scriptRunner.runScript(at: URL(fileURLWithPath: script))
            while scriptRunner.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            print(scriptRunner.scriptLogText)
            exit(scriptRunner.lastScriptResult == .finished ? 0 : 1)
          }
          #else
          presentSharePlayDisplayNameOnboardingIfNeeded()
          #endif
          sharePlay.startObservingSessions(
            appModel: appModel,
            renderingParameters: renderingParameters,
            appSettings: appSettings
          )
          appModel.setLogLevel(appSettings.logLevel)
          let commandService = makeCommandService()
          scriptRunner.configure(
            appModel: appModel,
            renderingParameters: renderingParameters,
            session: session,
            appSettings: appSettings,
            storedAppModel: storedAppModel,
            sharePlay: sharePlay,
            docking: docking,
            commandService: commandService,
            automation: VoiceAgentController.isOffered ? GSCAssistantCommands(controller: voiceAgent) : nil
          )
          mcpController.configure(commandService: commandService, logger: appModel.logger)
          voiceAgent.configure(service: commandService, visibility: { appSettings.interfaceVisibility }, isReady: {
            !appModel.volumeBrush.isOpeningState && !appModel.volumeBrush.isRestoringPersonalState &&
              !appModel.volumeBrush.isWaitingForSharedState
          }, beginImport: {
            let id = try appModel.beginBackgroundImport()
            return VoiceAgentImportLease(directory: storedAppModel.resolvedDataDirectoryURL(),
              brickSize: appSettings.brickSize, overlap: appSettings.brickOverlap,
              compression: appSettings.enableCompression, borderMode: appSettings.borderMode,
              quantize: appSettings.quantizeImportsTo8Bit, colorCompression: appSettings.importColorCompression,
              filter: appSettings.dicomResamplingFilter, release: { appModel.finishBackgroundImport(id) })
          }) {
            switch appModel.datasetSessionState {
              case .opening(let dataset, let requestID), .rendering(let dataset, let requestID):
                return VoiceAgentContext(datasetID: dataset.uniqueId, openingID: requestID,
                                         editStateID: appModel.volumeBrush.editingContextID)
              default: return nil
            }
          }
          applyMCPConfiguration()
        }
        .onDisappear {
          voiceAgent.disconnect()
          saveOpenDatasetState()
        }
        .onChange(of: appModel.datasetSessionState) { _, _ in voiceAgent.invalidateContext() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
          voiceAgent.cancelSpeechInput()
        }
        .onChange(of: appSettings.logLevel) { _, newValue in
          appModel.setLogLevel(newValue)
        }
        .onChange(of: storedAppModel.sharePlayDisplayName) { _, _ in
          sharePlay.participantInfoChanged()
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
        .onChange(of: storedAppModel.autoStartServer) { _, enabled in
          if enabled, storedAppModel.enableDatasetServer, !serverController.isRunning {
            serverController.start(using: storedAppModel)
          }
        }
        .onChange(of: storedAppModel.enableMCPServer) { _, _ in applyMCPConfiguration() }
        .onChange(of: storedAppModel.mcpServerPort) { _, _ in applyMCPConfiguration() }
        .onChange(of: storedAppModel.mcpAllowRemoteConnections) { _, _ in applyMCPConfiguration() }
        .onChange(of: storedAppModel.mcpAccessToken) { _, _ in applyMCPConfiguration() }
        .onChange(of: storedAppModel.mcpServerCertificateData) { _, _ in applyMCPConfiguration() }
        .onOpenURL { url in
          if settingsFiles.open(url, store: appSettings.settingsStore(
            overrides: storedAppModel.settingsArchiveEntries,
            didImport: { storedAppModel.objectWillChange.send() })) {
            showsSharePlayDisplayNameOnboarding = false
            return
          }
          openExternalDataset(url)
        }
        .settingsImportDialogs(settingsFiles)
        .task {
          _ = storedAppModel.activateDataDirectoryAccess()
          if storedAppModel.enableDatasetServer && storedAppModel.autoStartServer {
            serverController.start(using: storedAppModel)
          }
        }
    }
    .handlesExternalEvents(matching: [BorgVRSharePlayActivity.activityIdentifier])
    .defaultSize(width: 1200, height: 820)
    .commands {
      BorgVRMenuCommands(
        recordingSaveDidFail: { recordingSaveError = $0 },
        saveExtendedScreenshot: saveExtendedScreenshot,
        appModel: appModel,
        renderingParameters: renderingParameters,
        appSettings: appSettings,
        serverController: serverController,
        sharePlay: sharePlay,
        docking: docking,
        scriptRunner: scriptRunner,
        session: session
      )
    }

    DockableUtilityWindow(panel: .renderControls, width: 720, height: 260) {
      DetachedPanelContent(panel: .renderControls)
        .environmentObject(voiceAgent)
        .environmentObject(appModel)
        .environmentObject(renderingParameters)
        .environmentObject(appSettings)
        .environmentObject(storedAppModel)
        .environmentObject(serverController)
        .environmentObject(sharePlay)
        .environmentObject(docking)
        .environmentObject(scriptRunner)
        .environmentObject(session)
    }

    DockableUtilityWindow(panel: .transferFunctionEditor, width: 820, height: 320) {
      DetachedPanelContent(panel: .transferFunctionEditor)
        .environmentObject(appModel)
        .environmentObject(renderingParameters)
        .environmentObject(appSettings)
        .environmentObject(storedAppModel)
        .environmentObject(serverController)
        .environmentObject(sharePlay)
        .environmentObject(docking)
        .environmentObject(scriptRunner)
        .environmentObject(session)
    }

    DockableUtilityWindow(panel: .isoEditor, width: 560, height: 180) {
      DetachedPanelContent(panel: .isoEditor)
        .environmentObject(appModel)
        .environmentObject(renderingParameters)
        .environmentObject(appSettings)
        .environmentObject(storedAppModel)
        .environmentObject(serverController)
        .environmentObject(sharePlay)
        .environmentObject(docking)
        .environmentObject(scriptRunner)
        .environmentObject(session)
    }

    BorgVRUtilityWindow(title: "performance_title", id: "PerformanceGraphView", width: 820, height: 400) {
      PerformanceGraphView()
        .environmentObject(appModel)
    }

    BorgVRUtilityWindow(title: LocalizedStringKey(voiceAgentText("AI Assistant")), id: VoiceAgentView.windowID,
                        width: 580, height: 580) {
      VoiceAgentView(agent: voiceAgent)
    }

    BorgVRUtilityWindow(title: LocalizedStringKey(VoiceKnowledgeWindow.title), id: VoiceKnowledgeWindow.windowID,
                        width: 1280, height: 770) {
      VoiceKnowledgeWindow(agent: voiceAgent).frame(minWidth: 550, minHeight: 480)
    }

    Window("Script Log", id: "ScriptLogView") {
      ScriptLogView()
        .environmentObject(scriptRunner)
    }
    .defaultSize(width: 760, height: 480)
    .restorationBehavior(.disabled)

    DockableUtilityWindow(panel: .markerEditor, width: 520, height: 560) {
      DetachedPanelContent(panel: .markerEditor)
        .environmentObject(appModel)
        .environmentObject(renderingParameters)
        .environmentObject(appSettings)
        .environmentObject(storedAppModel)
        .environmentObject(serverController)
        .environmentObject(sharePlay)
        .environmentObject(docking)
        .environmentObject(scriptRunner)
        .environmentObject(session)
    }

    DockableUtilityWindow(panel: .measurementEditor, width: 520, height: 600) {
      DetachedPanelContent(panel: .measurementEditor)
        .environmentObject(appModel)
        .environmentObject(renderingParameters)
        .environmentObject(appSettings)
        .environmentObject(storedAppModel)
        .environmentObject(serverController)
        .environmentObject(sharePlay)
        .environmentObject(docking)
        .environmentObject(scriptRunner)
        .environmentObject(session)
    }

    DockableUtilityWindow(panel: .volumeBrushEditor, width: 400, height: 430) {
      DetachedPanelContent(panel: .volumeBrushEditor)
        .environmentObject(appModel)
        .environmentObject(renderingParameters)
        .environmentObject(appSettings)
        .environmentObject(storedAppModel)
        .environmentObject(serverController)
        .environmentObject(sharePlay)
        .environmentObject(docking)
        .environmentObject(scriptRunner)
        .environmentObject(session)
    }

    DockableUtilityWindow(panel: .lightingEditor, width: 430, height: 500) {
      DetachedPanelContent(panel: .lightingEditor)
        .environmentObject(appModel)
        .environmentObject(renderingParameters)
        .environmentObject(appSettings)
        .environmentObject(storedAppModel)
        .environmentObject(serverController)
        .environmentObject(sharePlay)
        .environmentObject(docking)
        .environmentObject(scriptRunner)
        .environmentObject(session)
    }
  }

  @MainActor
  private func saveExtendedScreenshot() {
    let panel = NSSavePanel()
    panel.title = String(localized: "Extended Screenshot")
    panel.canCreateDirectories = true
    let fileExtension = BorgVRScreenshotPositions.fileExtension
    panel.allowedContentTypes = [UTType(filenameExtension: fileExtension) ?? .data]
    panel.nameFieldStringValue = "BorgVR.\(fileExtension)"
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      Task { @MainActor in
        do {
          _ = try await BorgVRCommandExecutionContext.$source.withValue(.userInterface) {
            try await makeCommandService().captureExtendedScreenshot(to: url, includeAlpha: true, overwrite: true)
          }
        } catch {
          NSApp.presentError(error)
        }
      }
    }
  }

  @MainActor
  private func makeCommandService() -> BorgVRScreenCommandService {
    BorgVRScreenCommandService(
      session: session,
      datasetListProvider: { request in
        try await loadMCPDatasetRecords(request).map(\.catalogEntry)
      },
      datasetOpener: { id, validate, didBegin in
        try await openMCPDataset(id: id, validateContext: validate, didBegin: didBegin)
      },
      settingsStoreProvider: {
        appSettings.settingsStore(overrides: storedAppModel.settingsArchiveEntries)
      },
      windowAutomation: windowAutomation,
      datasetCloser: {
        closeMCPDataset()
      }
    )
  }

  @MainActor
  private func loadMCPDatasetRecords(_ request: DatasetCatalogRequest) async throws -> [BorgVRMCPDatasetRecord] {
    let accessURL = storedAppModel.startAccessingDataDirectory()
    defer { storedAppModel.stopAccessingDataDirectory(accessURL) }
    return try await BorgVRMCPDatasetCatalog.load(
      localDirectory: storedAppModel.resolvedDataDirectoryURL(),
      servers: appSettings.servers,
      request: request,
      timeout: appSettings.timeout
    )
  }

  @MainActor
  private func openMCPDataset(id: String, validateContext: @escaping () throws -> Void,
                              didBegin: @escaping () throws -> Void) async throws {
    guard appModel.backgroundImportID == nil else { throw BorgVRVolumeEditingCommandError.busy }
    let records = try await loadMCPDatasetRecords(.overview)
    try validateContext()
    guard let record = records.first(where: { $0.catalogEntry.id == id }) else {
      throw BorgVRMCPCommandError.datasetNotFound(id)
    }
    let entry: AppModel.DatasetEntry
    switch record.preferredLocation {
      case .local(let url):
        entry = AppModel.DatasetEntry(
          identifier: url.path,
          description: record.catalogEntry.description,
          source: .local,
          uniqueId: record.catalogEntry.id
        )
      case .builtIn(let url):
        entry = AppModel.DatasetEntry(
          identifier: url.path,
          description: record.catalogEntry.description,
          source: .builtIn,
          uniqueId: record.catalogEntry.id
        )
      case .remote(let address, let port, let password):
        entry = AppModel.DatasetEntry(
          identifier: record.catalogEntry.id,
          description: record.catalogEntry.description,
          source: .remote(address: address, port: port, password: password),
          uniqueId: record.catalogEntry.id
        )
    }
    let accessURL = storedAppModel.startAccessingDataDirectory()
    defer { storedAppModel.stopAccessingDataDirectory(accessURL) }
    try await appModel.volumeBrush.prepareOpening(datasetID: entry.uniqueId,
      datasetURL: entry.editStorageURL(directoryURL: storedAppModel.resolvedDataDirectoryURL()),
      interactive: false, restoreLastSelection: false)
    try validateContext()
    guard appModel.backgroundImportID == nil else { throw BorgVRVolumeEditingCommandError.busy }
    appModel.openDataset(entry, asGroupSessionHost: sharePlay.isInSession ? nil : true,
                         automaticallyLoadState: false)
    try didBegin()
    docking.resetForDatasetClose()
    sharePlay.datasetOpened()
  }

  @MainActor
  private func saveOpenDatasetState() {
    guard case .rendering = appModel.datasetSessionState else { return }
    appModel.saveAutomaticallyManagedDatasetState(
      appSettings: appSettings,
      renderingParameters: renderingParameters
    )
  }

  @MainActor
  private func closeMCPDataset() {
    guard appModel.activeDataset != nil else { return }
    appModel.saveAutomaticallyManagedDatasetState(
      appSettings: appSettings,
      renderingParameters: renderingParameters
    )
    if sharePlay.isInSession, !appModel.groupSessionHost {
      sharePlay.leaveGroupActivity()
    } else {
      sharePlay.closeSharedDataset()
    }
    appModel.removeAllVolumeMarkers()
    appModel.replaceSceneMeshInstances([])
    appModel.removeAllVolumeMeasurements()
    docking.resetForDatasetClose()
    appModel.closeDataset(destination: .datasetSelection)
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

    sharePlayDisplayNameDraft = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    showsSharePlayDisplayNameOnboarding = true
  }

  private func openExternalDataset(_ url: URL) {
    Task { @MainActor in
      do {
        let dataDirectoryAccessURL = storedAppModel.startAccessingDataDirectory()
        defer {
          storedAppModel.stopAccessingDataDirectory(dataDirectoryAccessURL)
        }

        let dataset = try ExternalDatasetImporter.importDataset(
          from: url,
          into: storedAppModel.resolvedDataDirectoryURL(),
          logger: appModel.logger
        )
        try await appModel.volumeBrush.prepareOpening(datasetID: dataset.uniqueId,
          datasetURL: dataset.editStorageURL(directoryURL: storedAppModel.resolvedDataDirectoryURL()))
        appModel.openDataset(dataset, asGroupSessionHost: true)
        docking.resetForDatasetClose()
        sharePlay.datasetOpened()
      } catch {
        appModel.logger.error(
          String(
            format: String(localized: "external_dataset_open_failed_format"),
            url.lastPathComponent,
            error.localizedDescription
          )
        )
      }
    }
  }
}

private struct BorgVRMenuCommands: Commands {
  var recordingSaveDidFail: (Error) -> Void
  var saveExtendedScreenshot: () -> Void
  @ObservedObject var appModel: AppModel
  @ObservedObject var renderingParameters: RenderingParameters
  @ObservedObject var appSettings: AppSettings
  @ObservedObject var serverController: BackgroundServerController
  @ObservedObject var sharePlay: SharePlayCoordinator
  @ObservedObject var docking: DockingController
  @ObservedObject var scriptRunner: BorgVRScriptRunner
  @ObservedObject var session: ScreenBorgVRSession

  var body: some Commands {
    CommandGroup(replacing: .newItem) {
      Button {
        appModel.navigationState = .selectData
      } label: {
        menuLabel("modeselection_open_dataset", systemImage: "folder")
      }
      .macKeyboardShortcut(.openDataset)
      .disabled(hasActiveDataset)

      Button {
        appModel.navigationState = .importData
      } label: {
        menuLabel("modeselection_import", systemImage: "arrow.up.arrow.down.square")
      }
      .macKeyboardShortcut(.importExport)
      .disabled(hasActiveDataset || appModel.backgroundImportID != nil)
    }

    CommandGroup(replacing: .appSettings) {
      Button {
        appModel.navigationState = .settings
      } label: {
        menuLabel("Settings", systemImage: "gearshape")
      }
      .keyboardShortcut(",", modifiers: .command)
      .disabled(hasActiveDataset)
    }

    CommandMenu("Dataset") {
      Button {
        docking.request(.closeDataset)
      } label: {
        menuLabel("Close Dataset", systemImage: "xmark.circle")
      }
      .macKeyboardShortcut(.closeDataset)
      .disabled(!hasActiveDataset)

      Divider()

      Button {
        docking.request(.saveDatasetState)
      } label: {
        menuLabel("Save Dataset State", systemImage: "tray.and.arrow.down")
      }
      .macKeyboardShortcut(.saveDatasetState)
      .disabled(!hasActiveDataset)

      Button {
        docking.request(.restoreDatasetState)
      } label: {
        menuLabel("Restore Dataset State", systemImage: "tray.and.arrow.up")
      }
      .macKeyboardShortcut(.restoreDatasetState)
      .disabled(!hasActiveDataset)

      Divider()

      Button {
        docking.request(.render(.datasetInfo))
      } label: {
        menuLabel("dataset_info_button", systemImage: "info.circle")
      }
      .macKeyboardShortcut(.datasetInfo)
      .disabled(!hasActiveDataset)
    }

    CommandMenu("Interaction") {
      selectionCommand("Erase", systemImage: "eraser.fill", shortcut: .erase,
        isSelected: appModel.interactionMode == .volumeEditing && appModel.volumeBrush.mode == .erase)
      selectionCommand("Restore", systemImage: "arrow.uturn.backward", shortcut: .restore,
        isSelected: appModel.interactionMode == .volumeEditing && appModel.volumeBrush.mode == .restore)
      Button("Smaller Brush") { docking.request(.render(.smallerBrush)) }.macRenderShortcut(.smallerBrush)
      Button("Larger Brush") { docking.request(.render(.largerBrush)) }.macRenderShortcut(.largerBrush)
      Divider()
      selectionCommand(
        "Model",
        systemImage: "move.3d",
        shortcut: .model,
        isSelected: appModel.interactionMode == .model
      )
      selectionCommand(
        "Clipping",
        systemImage: "viewfinder",
        shortcut: .clipping,
        isSelected: appModel.interactionMode == .clipping
      )
      selectionCommand(
        "Transfer",
        systemImage: "slider.horizontal.3",
        shortcut: .transferInteraction,
        isSelected: appModel.interactionMode == .transferEditing
      )
      Divider()
      selectionCommand(
        "Draw",
        systemImage: "scribble",
        shortcut: .drawing,
        isSelected: appModel.interactionMode == .drawing
      )
      selectionCommand(
        "Place",
        systemImage: "cube",
        shortcut: .placement,
        isSelected: appModel.interactionMode == .objectPlacement
      )
      selectionCommand(
        "private_interaction_option_measurement",
        systemImage: "ruler",
        shortcut: .measurement,
        isSelected: appModel.interactionMode == .measurement
      )
      selectionCommand(
        "Edit Volume",
        systemImage: "eraser",
        shortcut: .volumeEditing,
        isSelected: appModel.interactionMode == .volumeEditing
      )
    }

    CommandMenu("Rendering") {
      selectionCommand(
        "Transfer Function",
        systemImage: "chart.xyaxis.line",
        shortcut: .transferFunctionRendering,
        isSelected: renderingParameters.renderMode == .transferFunction1D
      )
      selectionCommand(
        "Transfer function + lighting",
        systemImage: "lightbulb.max",
        shortcut: .lightingRendering,
        isSelected: renderingParameters.renderMode == .transferFunction1DLighting
      )
      selectionCommand(
        "Isovalue",
        systemImage: "square.3.layers.3d.top.filled",
        shortcut: .isoRendering,
        isSelected: renderingParameters.renderMode == .isoValue
      )
      selectionCommand(
        "2D transfer function",
        systemImage: "square.on.circle",
        shortcut: .transfer2DRendering,
        isSelected: renderingParameters.renderMode == .transferFunction2D
      )
      selectionCommand(
        "2D transfer function + lighting",
        systemImage: "lightbulb.max",
        shortcut: .lighting2DRendering,
        isSelected: renderingParameters.renderMode == .transferFunction2DLighting
      )

      Divider()

      Button {
        docking.request(.render(.extractIsosurface))
      } label: {
        menuLabel("Extract Isosurface", systemImage: "square.and.arrow.up")
      }
      .macRenderShortcut(.extractIsosurface)
      .disabled(!hasActiveDataset || renderingParameters.renderMode != .isoValue)

      renderCommand("Screenshot", systemImage: "camera", shortcut: .screenshot)
      Button(action: saveExtendedScreenshot) {
        menuLabel("Extended Screenshot", systemImage: "viewfinder")
      }
      .disabled(!hasActiveDataset)
      renderCommand("Reset", systemImage: "arrow.counterclockwise", shortcut: .reset)

      Toggle(isOn: Binding(get: { appSettings.showDatasetBoundingBox },
        set: { try? session.perform(.setBoundingBox($0), source: .userInterface) })) {
        menuLabel("Dataset bounding box", systemImage: "cube")
      }
      .disabled(!hasActiveDataset)

      Menu {
        Toggle(isOn: Binding(get: { appSettings.parallelProjection },
          set: { try? session.perform(.setScreenProjection(parallel: $0), source: .userInterface) })) {
          menuLabel("Parallel projection", systemImage: "rectangle")
        }
        Divider()
        Button {
          try? session.perform(.setScreenProjection(fieldOfView: Float(max(10, appSettings.screenFieldOfView - 5))),
                               source: .userInterface)
        } label: {
          menuLabel("Narrower field of view", systemImage: "minus.magnifyingglass")
        }
        .disabled(appSettings.screenFieldOfView <= 10)
        Button {
          try? session.perform(.setScreenProjection(fieldOfView: Float(min(120, appSettings.screenFieldOfView + 5))),
                               source: .userInterface)
        } label: {
          menuLabel("Wider field of view", systemImage: "plus.magnifyingglass")
        }
        .disabled(appSettings.screenFieldOfView >= 120)
        Divider()
        ForEach([30, 45, 60, 90], id: \.self) { angle in
          Button {
            try? session.perform(.setScreenProjection(fieldOfView: Float(angle)), source: .userInterface)
          } label: {
            if appSettings.screenFieldOfView == Double(angle) {
              Label {
                Text(verbatim: "\(angle)\u{00B0}")
              } icon: {
                Image(systemName: "checkmark")
              }
            } else {
              Text(verbatim: "\(angle)\u{00B0}")
            }
          }
        }
      } label: {
        menuLabel("Projection", systemImage: "viewfinder")
      }
      .disabled(!hasActiveDataset)

      Button {
        docking.request(.render(.bricks))
      } label: {
        menuLabel("Bricks", systemImage: "cube.transparent")
      }
      .macRenderShortcut(.bricks)
      .disabled(!hasActiveDataset || !appSettings.showBrickVisualization)

      Menu {
        Toggle("Resident Bricks (Red)", isOn: Binding(get: { renderingParameters.brickVisResident },
          set: { try? session.perform(.setBrickVisualization(resident: $0), source: .userInterface) }))
        Toggle("Empty Bricks (Green)", isOn: Binding(get: { renderingParameters.brickVisEmpty },
          set: { try? session.perform(.setBrickVisualization(empty: $0), source: .userInterface) }))
        Toggle("Missing Bricks (Blue)", isOn: Binding(get: { renderingParameters.brickVisMissing },
          set: { try? session.perform(.setBrickVisualization(missing: $0), source: .userInterface) }))
      } label: {
        menuLabel("Brick Types", systemImage: "square.3.layers.3d")
      }
      .disabled(!hasActiveDataset || !renderingParameters.brickVis)

      Divider()

      Toggle(isOn: Binding(get: { appSettings.subbrickSkipping },
        set: { try? session.perform(.setRenderOptimizations(subbrickSkipping: $0), source: .userInterface) })) {
        menuLabel("Subbrick skipping", systemImage: "cube.transparent")
      }
      .disabled(!hasActiveDataset)

      Toggle(isOn: Binding(get: { appSettings.opacityAdaptiveSampling },
        set: { try? session.perform(.setRenderOptimizations(opacityAdaptiveSampling: $0), source: .userInterface) })) {
        menuLabel("Opacity-adaptive sampling", systemImage: "circle.lefthalf.filled")
      }
      .disabled(!hasActiveDataset || renderingParameters.renderMode == .isoValue)
    }

    CommandMenu("Panels") {
      renderCommand("Editor", systemImage: "slider.horizontal.3", shortcut: .editor)
        .disabled(appModel.activeDatasetMetadata?.channelInterpretation != .independentChannels)
      renderCommand("Lighting", systemImage: "lightbulb.max", shortcut: .lighting)
        .disabled(appModel.activeDatasetMetadata?.channelInterpretation != .independentChannels)
      renderCommand("Objects", systemImage: "cube.transparent", shortcut: .objects)
      renderCommand(
        "measurement_window_title",
        systemImage: "ruler",
        shortcut: .measurements
      )
      renderCommand("Brush", systemImage: "eraser", shortcut: .brush)

      Divider()

      renderCommand(
        "performance_title",
        systemImage: "chart.xyaxis.line",
        shortcut: .performance
      )

      if appSettings.showLogButton {
        renderCommand("Log", systemImage: "text.alignleft", shortcut: .log)
      }

      Divider()

      renderCommand(
        docking.isVisible(.renderControls) ? "Hide UI" : "Show UI",
        systemImage: docking.isVisible(.renderControls) ? "eye.slash" : "eye",
        shortcut: .toggleControls
      )
      renderCommand(
        docking.isDetached(.renderControls) ? "Dock panel" : "Detach panel",
        systemImage: docking.isDetached(.renderControls)
          ? DockablePanelID.renderControls.detachedIcon
          : DockablePanelID.renderControls.dockedIcon,
        shortcut: .docking
      )
    }

    CommandMenu("SharePlay") {
      Button {
        sharePlay.startSharePlay()
      } label: {
        menuLabel("Start SharePlay", systemImage: "shareplay")
      }
      .macKeyboardShortcut(.startSharePlay)
      .disabled(!hasActiveDataset)

      Button {
        docking.request(.render(.synchronizeView))
      } label: {
        menuLabel("Synchronize View", systemImage: "link")
      }
      .macKeyboardShortcut(.synchronizeView)
      .disabled(!hasActiveDataset || !sharePlay.isInSession)

      Divider()

      Button {
        copyWebGPUShareLink()
      } label: {
        menuLabel("Copy WebGPU link", systemImage: "link.badge.plus")
      }
      .macKeyboardShortcut(.copyWebGPULink)
      .disabled(!canCopyWebGPUShareLink)
    }

    CommandMenu("Script") {
      Button {
        scriptRunner.showOpenPanelAndRun()
      } label: {
        menuLabel("Run Script...", systemImage: "play.circle")
      }
      .macKeyboardShortcut(.runScript)

      Button {
        scriptRunner.stopScript()
      } label: {
        menuLabel("Stop Script", systemImage: "stop.circle")
      }
      .disabled(!scriptRunner.isRunning)
      .macKeyboardShortcut(.stopScript)

      Divider()

      Button {
        docking.request(.startRecording)
      } label: {
        menuLabel("Start Recording", systemImage: "record.circle")
      }
      .macKeyboardShortcut(.startRecording)
      .disabled(!hasActiveDataset || session.isCommandRecording)

      Button {
        MacCommandRecordingSaver.save(session: session,
          suggestedName: appModel.activeDataset?.description ?? "BorgVR Recording", onError: recordingSaveDidFail)
      } label: {
        menuLabel("Stop and Save", systemImage: "stop.circle.fill")
      }
      .macKeyboardShortcut(.stopRecording)
      .disabled(!session.isCommandRecording)
    }

    CommandGroup(replacing: .help) {
      Button {
        NSApplication.shared.showHelp(nil)
      } label: {
        menuLabel("BorgVR Help", systemImage: "questionmark.circle")
      }
      .keyboardShortcut("?", modifiers: .command)
    }
  }

  private var hasActiveDataset: Bool {
    appModel.activeDataset != nil
  }

  @ViewBuilder
  private func renderCommand(
    _ title: String,
    systemImage: String,
    shortcut: MacRenderShortcut
  ) -> some View {
    if shortcut != .performance || appSettings.showPerformanceButton {
    Button {
      docking.request(.render(shortcut))
    } label: {
      menuLabel(LocalizedStringKey(title), systemImage: systemImage)
    }
    .macRenderShortcut(shortcut)
    .disabled(!hasActiveDataset)
    }
  }

  @ViewBuilder
  private func selectionCommand(
    _ title: String,
    systemImage: String,
    shortcut: MacRenderShortcut,
    isSelected: Bool
  ) -> some View {
    if selectionCommandIsVisible(shortcut) {
    Toggle(
      isOn: Binding(
        get: { isSelected },
        set: { shouldSelect in
          guard shouldSelect else { return }
          docking.request(.render(shortcut))
        }
      )
    ) {
      menuLabel(LocalizedStringKey(title), systemImage: systemImage)
    }
    .macRenderShortcut(shortcut)
    .disabled(!hasActiveDataset)
    }
  }

  private func selectionCommandIsVisible(_ shortcut: MacRenderShortcut) -> Bool {
    let visibility = appSettings.interfaceVisibility
    switch shortcut {
      case .transferFunctionRendering: return visibility.renderModeIDs.contains(0)
      case .lightingRendering: return visibility.renderModeIDs.contains(1)
      case .isoRendering: return visibility.renderModeIDs.contains(2)
      case .transfer2DRendering: return visibility.renderModeIDs.contains(3)
      case .lighting2DRendering: return visibility.renderModeIDs.contains(4)
      case .model: return visibility.allowsInteraction("model")
      case .clipping: return visibility.allowsInteraction("clipping")
      case .transferInteraction: return !renderingParameters.renderMode.is2D && visibility.allowsInteraction("transferEditing")
      case .drawing: return visibility.allowsInteraction("drawing")
      case .placement: return visibility.allowsInteraction("objectPlacement")
      case .measurement: return visibility.allowsInteraction("measurement")
      case .volumeEditing: return visibility.allowsInteraction("volumeEditing")
      default: return true
    }
  }

  private func menuLabel(
    _ title: LocalizedStringKey,
    systemImage: String
  ) -> some View {
    Label(title, systemImage: systemImage)
      .labelStyle(.titleAndIcon)
  }

  private var canCopyWebGPUShareLink: Bool {
    guard let baseURL = serverController.shareableWebServerURL,
          let dataset = appModel.activeDataset,
          serverController.datasets.contains(where: {
            $0.id.caseInsensitiveCompare(dataset.uniqueId) == .orderedSame
          }) else {
      return false
    }
    return baseURL.scheme == "https"
  }

  private func copyWebGPUShareLink() {
    guard let baseURL = serverController.shareableWebServerURL,
          let dataset = appModel.activeDataset else { return }
    guard let url = WebGPUShareLink.datasetURL(
      baseURL: baseURL,
      datasetID: dataset.uniqueId,
      transferFunctions: Array(renderingParameters.activeTransferFunctions),
      transferFunctions2D: renderingParameters.transferFunctions2D,
      renderMode: renderingParameters.renderMode,
      normalizedIsoValue: renderingParameters.normIsoValue
    ) else { return }
    WebGPUShareLink.copyToPasteboard(url.absoluteString)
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
