#if !BORGVR_DISABLE_ASSISTANT
import BorgVRAssistant
#endif
import SwiftUI

@main
struct BorgVRMobileApp: App {
  @Environment(\.scenePhase) private var scenePhase
  @State private var appModel: AppModel
  @State private var renderingParameters: RenderingParameters
  @StateObject private var appSettings: AppSettings
  @StateObject private var sharePlay: SharePlayCoordinator
  @StateObject private var serverController: BackgroundServerController
  @StateObject private var updateChecker: AppStoreUpdateChecker
  @StateObject private var mcpController: BorgVRMCPServerController
#if !BORGVR_DISABLE_ASSISTANT
  @StateObject private var voiceAgent = VoiceAgentController()
#endif
  @StateObject private var session: ScreenBorgVRSession
  @AppStorage("sharePlayDisplayNameOnboardingCompleted")
  private var sharePlayDisplayNameOnboardingCompleted = false
  @State private var showsSharePlayDisplayNameOnboarding = false
  @State private var sharePlayDisplayNameDraft = ""
  @StateObject private var settingsFiles = SettingsFileController()

  init() {
    let appModel = AppModel()
    let renderingParameters = RenderingParameters()
    let appSettings = AppSettings()
    let sharePlay = SharePlayCoordinator(
      platformAdapter: iOSSharePlayPlatformAdapter(appSettings: appSettings, logger: appModel.logger)
    )
    let serverController = BackgroundServerController()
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
      }
    )

    _appModel = State(initialValue: appModel)
    _renderingParameters = State(initialValue: renderingParameters)
    _appSettings = StateObject(wrappedValue: appSettings)
    _sharePlay = StateObject(wrappedValue: sharePlay)
    _serverController = StateObject(wrappedValue: serverController)
    _updateChecker = StateObject(wrappedValue: updateChecker)
    _mcpController = StateObject(wrappedValue: mcpController)
    _session = StateObject(wrappedValue: session)
  }

  var body: some Scene {
    WindowGroup {
      ContentView()
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
#if !BORGVR_DISABLE_ASSISTANT
          voiceAgent.applicationWillTerminate()
#endif
          saveOpenDatasetState()
        }
        .volumeEditSelectionDialog(model: appModel.volumeBrush)
        .appStoreUpdateAlert(using: updateChecker)
        .sheet(isPresented: $showsSharePlayDisplayNameOnboarding) {
          SharePlayDisplayNameOnboardingView(name: $sharePlayDisplayNameDraft) {
            appSettings.sharePlayDisplayName = sharePlayDisplayNameDraft
              .trimmingCharacters(in: .whitespacesAndNewlines)
            sharePlayDisplayNameOnboardingCompleted = true
            showsSharePlayDisplayNameOnboarding = false
          }
          .interactiveDismissDisabled()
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
        .environmentObject(sharePlay)
        .environmentObject(serverController)
        .environmentObject(updateChecker)
        .environmentObject(mcpController)
        .environmentObject(session)
#if !BORGVR_DISABLE_ASSISTANT
        .environmentObject(voiceAgent)
        .sheet(isPresented: $voiceAgent.isPresented) {
          VoiceAgentView(agent: voiceAgent)
        }
#endif
        .onAppear {
          settingsFiles.applySettings = { operation in try session.mutateSettings { try operation() } }
          presentSharePlayDisplayNameOnboardingIfNeeded()
          sharePlay.startObservingSessions(
            appModel: appModel,
            renderingParameters: renderingParameters,
            appSettings: appSettings
          )
          appModel.setLogLevel(appSettings.logLevel)
          configureMCP()
        }
        .onChange(of: appSettings.logLevel) { _, newValue in
          appModel.setLogLevel(newValue)
        }
        .onChange(of: appSettings.sharePlayDisplayName) { _, _ in
          sharePlay.participantInfoChanged()
        }
        .onChange(of: appSettings.autoStartServer) { _, enabled in
          if enabled, appSettings.enableDatasetServer, !serverController.isRunning {
            serverController.start(using: appSettings)
          }
        }
        .onChange(of: appSettings.enableDatasetServer) { _, enabled in
          if enabled {
            if appSettings.autoStartServer, !serverController.isRunning {
              serverController.start(using: appSettings)
            }
          } else {
            serverController.stop()
          }
        }
        .onChange(of: appSettings.serverPort) { _, _ in
          serverController.restartIfRunning(using: appSettings)
        }
        .onChange(of: appSettings.serverPassword) { _, _ in
          serverController.restartIfRunning(using: appSettings)
        }
        .onChange(of: appSettings.maxBricksPerGetRequest) { _, _ in
          serverController.restartIfRunning(using: appSettings)
        }
        .onChange(of: appSettings.enableWebServer) { _, _ in
          serverController.restartIfRunning(using: appSettings)
        }
        .onChange(of: appSettings.webServerPort) { _, _ in
          serverController.restartIfRunning(using: appSettings)
        }
        .onChange(of: appSettings.webServerUsesTLS) { _, _ in
          serverController.restartIfRunning(using: appSettings)
        }
        .onChange(of: appSettings.webServerCertificateData) { _, _ in
          serverController.restartIfRunning(using: appSettings)
        }
        .onChange(of: appSettings.enableMCPServer) { _, _ in applyMCPConfiguration() }
#if !BORGVR_DISABLE_ASSISTANT
        .onChange(of: appModel.datasetSessionState) { _, _ in voiceAgent.invalidateContext() }
#endif
        .onChange(of: appSettings.mcpServerPort) { _, _ in applyMCPConfiguration() }
        .onChange(of: appSettings.mcpAllowRemoteConnections) { _, _ in applyMCPConfiguration() }
        .onChange(of: appSettings.mcpAccessToken) { _, _ in applyMCPConfiguration() }
        .onChange(of: appSettings.mcpServerCertificateData) { _, _ in applyMCPConfiguration() }
        .task {
          if appSettings.enableDatasetServer && appSettings.autoStartServer {
            serverController.start(using: appSettings)
          }
        }
        .onOpenURL { url in
          if settingsFiles.open(url, store: appSettings.settingsStore()) {
            showsSharePlayDisplayNameOnboarding = false
            return
          }
          openExternalDataset(url)
        }
        .settingsImportDialogs(settingsFiles)
    }
    .handlesExternalEvents(matching: [BorgVRSharePlayActivity.activityIdentifier])
    .onChange(of: scenePhase, initial: true) { _, phase in
      BorgVRVolumeEditGPUAvailability.setApplicationActive(phase == .active)
      if phase == .background {
#if !BORGVR_DISABLE_ASSISTANT
        voiceAgent.disconnect()
#endif
        saveOpenDatasetState()
      }
    }
  }

  @MainActor
  private func configureMCP() {
    let service = BorgVRScreenCommandService(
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
    mcpController.configure(commandService: service, logger: appModel.logger)
#if !BORGVR_DISABLE_ASSISTANT
    voiceAgent.configure(service: service, visibility: { appSettings.interfaceVisibility }, isReady: {
      !appModel.volumeBrush.isOpeningState && !appModel.volumeBrush.isRestoringPersonalState &&
        !appModel.volumeBrush.isWaitingForSharedState
    }, beginImport: {
      let id = try appModel.beginBackgroundImport()
      return VoiceAgentImportLease(directory: URL.documentsDirectory,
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
#endif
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
    try await appModel.volumeBrush.prepareOpening(datasetID: entry.uniqueId,
      datasetURL: entry.editStorageURL(directoryURL: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first),
      interactive: false, restoreLastSelection: false)
    try validateContext()
    guard appModel.backgroundImportID == nil else { throw BorgVRVolumeEditingCommandError.busy }
    appModel.openDataset(entry, asGroupSessionHost: sharePlay.isInSession ? nil : true,
                         automaticallyLoadState: false)
    try didBegin()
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
    appModel.closeDataset(destination: .datasetSelection)
  }

  @MainActor
  private func applyMCPConfiguration() {
    mcpController.apply(BorgVRMCPConfiguration(
      enabled: appSettings.enableMCPServer,
      port: appSettings.mcpServerPort,
      allowRemoteConnections: appSettings.mcpAllowRemoteConnections,
      accessToken: appSettings.mcpAccessToken,
      tlsCertificateData: appSettings.mcpServerCertificateData,
      tlsCertificatePassword: appSettings.mcpServerCertificatePassword
    ))
  }

  @MainActor
  private func presentSharePlayDisplayNameOnboardingIfNeeded() {
    guard !sharePlayDisplayNameOnboardingCompleted,
          !showsSharePlayDisplayNameOnboarding else { return }
    let configuredName = appSettings.sharePlayDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
    if !configuredName.isEmpty {
      sharePlayDisplayNameOnboardingCompleted = true
      return
    }

    sharePlayDisplayNameDraft = UIDevice.current.name
    showsSharePlayDisplayNameOnboarding = true
  }

  private func openExternalDataset(_ url: URL) {
    Task { @MainActor in
      do {
        guard let documentsDirectory = FileManager.default.urls(
          for: .documentDirectory,
          in: .userDomainMask
        ).first else {
          throw ExternalDatasetImportError.destinationUnavailable
        }

        let dataset = try ExternalDatasetImporter.importDataset(
          from: url,
          into: documentsDirectory,
          logger: appModel.logger
        )
        try await appModel.volumeBrush.prepareOpening(datasetID: dataset.uniqueId,
          datasetURL: dataset.editStorageURL(directoryURL: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first))
        appModel.openDataset(dataset, asGroupSessionHost: true)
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

private struct SharePlayDisplayNameOnboardingView: View {
  @Binding var name: String
  let onContinue: () -> Void

  private var trimmedName: String {
    name.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Display name", text: $name)
            .textContentType(.name)
            .submitLabel(.continue)
            .onSubmit(continueIfPossible)
        } footer: {
          Text("What name should other people see for you in shared SharePlay sessions? You can change it later in Settings.")
        }
      }
      .navigationTitle("Choose your SharePlay name")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Continue", action: onContinue)
            .disabled(trimmedName.isEmpty)
        }
      }
    }
    .presentationDetents([.medium])
  }

  private func continueIfPossible() {
    guard !trimmedName.isEmpty else { return }
    onContinue()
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
