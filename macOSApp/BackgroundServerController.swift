import Foundation

@MainActor
final class BackgroundServerController: ObservableObject {
  @Published private(set) var isRunning = false
  @Published private(set) var statusText = String(localized: "Server is not started.")
  @Published private(set) var datasets: [DatasetInfo] = []
  @Published private(set) var shareableWebServerURL: URL?

  private let serverHost: BorgVRServerHost
  private let sharePlayServer: BorgVRSharePlayAdHocServer
  private let logger = GUILogger()
  private var runningPort = StoredAppModel.defaultPort
  private var startupTask: Task<Void, Never>?

  init() {
    self.serverHost = BorgVRServerHost(logger: logger)
    self.sharePlayServer = BorgVRSharePlayAdHocServer(logger: logger)
  }

  func start(using settings: StoredAppModel) {
    guard settings.enableDatasetServer else {
      stop()
      return
    }

    _ = settings.activateDataDirectoryAccess()
    startupTask?.cancel()
    startupTask = Task { await startServer(using: settings, additionalDatasets: []) }
  }

  func ensureServing(
    dataset: AppModel.DatasetEntry,
    using settings: StoredAppModel
  ) async -> [DatasetOrigin] {
    let fileURL: URL
    switch dataset.source {
      case .local, .builtIn:
        fileURL = URL(fileURLWithPath: dataset.identifier)
      case .remote:
        fileURL = settings.resolvedDataDirectoryURL()
          .appendingPathComponent("\(dataset.uniqueId).data")
    }
    let hostname = Host.current().localizedName.map { [$0] } ?? []
    return await sharePlayServer.ensureServing(
      dataset: dataset,
      fileURL: fileURL,
      settings: BorgVRSharePlayAdHocServerSettings(
        preferredServerPort: settings.sharePlayServerPort,
        maximumBricksPerRequest: settings.maxBricksPerGetRequest,
        enablesWebServer: settings.enableWebServer,
        preferredWebServerPort: settings.sharePlayWebServerPort,
        usesWebServerTLS: settings.webServerUsesTLS,
        webServerCertificateData: settings.webServerCertificateData,
        webServerCertificatePassword: settings.webServerCertificatePassword,
        excludedPorts: [runningPort]
      ),
      additionalHostnames: hostname
    )
  }

  private func startServer(using settings: StoredAppModel, additionalDatasets: [DatasetInfo]) async {
    guard !Task.isCancelled else { return }
    let state = await serverHost.start(
      configuration: BorgVRServerConfiguration(
        dataDirectory: settings.dataDirectory,
        port: settings.port,
        maxBricksPerGetRequest: settings.maxBricksPerGetRequest,
        authSecret: settings.serverPassword,
        enableWebServer: settings.enableWebServer,
        webPort: settings.webServerPort,
        useWebServerTLS: settings.webServerUsesTLS,
        webServerCertificateData: settings.webServerCertificateData,
        webServerCertificatePassword: settings.webServerCertificatePassword
      ),
      additionalDatasets: additionalDatasets,
      additionalMeshFiles: SceneMeshAssetCatalog.serverFiles(logger: logger)
    )

    guard !Task.isCancelled else { return }
    datasets = state.datasets
    isRunning = state.isRunning
    runningPort = state.port
    shareableWebServerURL = state.isWebServerRunning && state.webServerUsesTLS
      ? WebGPUShareLink.serverBaseURL(port: state.webPort)
      : nil
    let webStatus: String
    if state.isWebServerRunning {
      webStatus = ", WebGPU \(state.webServerUsesTLS ? "HTTPS" : "HTTP") \(state.webPort)"
    } else if settings.enableWebServer {
      let reason = state.webServerError.map { ": \($0)" } ?? ""
      let failedStatus = String(
        format: String(localized: "WebGPU %@ %@ failed%@"),
        state.webServerUsesTLS ? "HTTPS" : "HTTP",
        "\(state.webPort)",
        reason
      )
      webStatus = ", \(failedStatus)"
    } else {
      webStatus = ""
    }
    if isRunning {
      statusText = String(
        format: String(localized: "Port %@%@, %@ datasets"),
        "\(state.port)",
        webStatus,
        "\(datasets.count)"
      )
    } else {
      let reason = state.serverError.map { ": \($0)" } ?? ""
      statusText = "Server could not be started\(reason)"
    }
  }

  func stop() {
    startupTask?.cancel(); startupTask = nil
    serverHost.stop()
    shareableWebServerURL = nil
    isRunning = false
    statusText = String(localized: "Server is not started.")
  }

  func stopSharePlayServer() {
    sharePlayServer.stop()
  }

  func serves(meshAssetIDs: Set<UUID>, for datasetID: String) -> Bool {
    sharePlayServer.serves(meshAssetIDs: meshAssetIDs, for: datasetID)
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
