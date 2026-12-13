import Combine
import Foundation
import GroupActivities

enum BorgVRSharePlayActivationResult {
  case sessionExpected(Bool)
  case waitingForSystemJoin
  case cancelled
  case disabled
}

@MainActor
protocol BorgVRSharePlayPlatformAdapter: AnyObject {
  var participantPlatform: BorgVRSharePlayPlatform { get }
  var defaultDisplayName: String { get }
  var configuredDisplayName: String { get }
  var eligibilityPublisher: AnyPublisher<Bool, Never>? { get }

  func activate(
    _ activity: BorgVRSharePlayActivity
  ) async throws -> BorgVRSharePlayActivationResult

  func findLocalDataset(
    id: String,
    description: String
  ) -> AppModel.DatasetEntry?

  func ensureServing(dataset: AppModel.DatasetEntry) async -> [DatasetOrigin]
  func serves(meshAssetIDs: Set<UUID>, for datasetID: String) -> Bool
  func stopSharePlayServer()
}

extension BorgVRSharePlayPlatformAdapter {
  var eligibilityPublisher: AnyPublisher<Bool, Never>? { nil }
}

enum BorgVRSharePlayLocalDatasetLookup {
  static func dataset(
    in files: [URL],
    id: String,
    description: String,
    source: AppModel.DatasetSource = .local
  ) -> AppModel.DatasetEntry? {
    for url in files where url.pathExtension.lowercased() == "data" {
      guard let metadata = try? BORGVRMetaData(url: url),
            metadata.uniqueID == id else { continue }
      return AppModel.DatasetEntry(
        identifier: url.path,
        description: metadata.datasetDescription.isEmpty
          ? description
          : metadata.datasetDescription,
        source: source,
        uniqueId: metadata.uniqueID,
        metadataSummary: metadata.summaryText
      )
    }
    return nil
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
