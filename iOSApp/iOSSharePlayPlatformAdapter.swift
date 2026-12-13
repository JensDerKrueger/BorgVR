import Foundation
import GroupActivities

@MainActor
final class iOSSharePlayPlatformAdapter: BorgVRSharePlayPlatformAdapter {
  let participantPlatform = BorgVRSharePlayPlatform.iOS
  let defaultDisplayName = String(localized: "iPhone or iPad")

  var configuredDisplayName: String {
    appSettings.sharePlayDisplayName
  }

  private let appSettings: AppSettings
  private let adHocServer: BorgVRSharePlayAdHocServer

  init(appSettings: AppSettings, logger: GUILogger) {
    self.appSettings = appSettings
    adHocServer = BorgVRSharePlayAdHocServer(logger: logger)
  }

  func activate(
    _ activity: BorgVRSharePlayActivity
  ) async throws -> BorgVRSharePlayActivationResult {
    switch await activity.prepareForActivation() {
      case .activationPreferred:
        return .sessionExpected(try await activity.activate())
      case .activationDisabled:
        return .disabled
      case .cancelled:
        return .cancelled
      @unknown default:
        return .cancelled
    }
  }

  func findLocalDataset(
    id: String,
    description: String
  ) -> AppModel.DatasetEntry? {
    guard let documentsURL = FileManager.default.urls(
      for: .documentDirectory,
      in: .userDomainMask
    ).first,
    let files = try? FileManager.default.contentsOfDirectory(
      at: documentsURL,
      includingPropertiesForKeys: nil
    ) else { return nil }
    return BorgVRSharePlayLocalDatasetLookup.dataset(
      in: files,
      id: id,
      description: description
    )
  }

  func ensureServing(dataset: AppModel.DatasetEntry) async -> [DatasetOrigin] {
    await adHocServer.ensureServing(
      dataset: dataset,
      fileURL: fileURL(for: dataset),
      settings: BorgVRSharePlayAdHocServerSettings(
        preferredServerPort: appSettings.sharePlayServerPort,
        maximumBricksPerRequest: appSettings.maxBricksPerGetRequest,
        enablesWebServer: appSettings.enableWebServer,
        preferredWebServerPort: appSettings.sharePlayWebServerPort,
        usesWebServerTLS: appSettings.webServerUsesTLS,
        webServerCertificateData: appSettings.webServerCertificateData,
        webServerCertificatePassword: appSettings.webServerCertificatePassword,
        excludedPorts: []
      )
    )
  }

  func serves(meshAssetIDs: Set<UUID>, for datasetID: String) -> Bool {
    adHocServer.serves(meshAssetIDs: meshAssetIDs, for: datasetID)
  }

  func stopSharePlayServer() {
    adHocServer.stop()
  }

  private func fileURL(for dataset: AppModel.DatasetEntry) -> URL? {
    switch dataset.source {
      case .local, .builtIn:
        return URL(fileURLWithPath: dataset.identifier)
      case .remote:
        return FileManager.default.urls(
          for: .documentDirectory,
          in: .userDomainMask
        ).first?.appendingPathComponent("\(dataset.uniqueId).data")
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
