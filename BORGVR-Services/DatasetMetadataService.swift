import Foundation

struct DatasetMetadataService {
  static let shared = DatasetMetadataService(cache: .shared)
  private let cache: DatasetMetadataCache

  init(cache: DatasetMetadataCache) { self.cache = cache }

  enum Source {
    case file(URL)
    case server(DatasetOrigin)
    case connected(BORGVRRemoteDataManager)
  }

  /// Call on a catalog worker. Deliver results by ID, including hits even if the server later fails.
  func read(_ ids: [String], from source: Source, mode: DatasetMetadataMode = .basic,
            timeout: () throws -> TimeInterval, receive: (BORGVRMetaData) throws -> Void) throws {
    if case .file(let url) = source {
      guard ids.count == 1 else { throw URLError(.badURL) }
      try receive(cache.local(url, id: ids[0], mode: mode))
      return
    }

    var seen: Set<String> = []
    var pending: [String] = []
    for id in ids where seen.insert(id).inserted {
      try Task.checkCancellation()
      if let hit = cache.lookup(id, mode: mode) { try receive(hit) }
      else { pending.append(id) }
    }
    guard !pending.isEmpty else { return }

    let manager: BORGVRRemoteDataManager
    switch source {
      case .connected(let connection): manager = connection
      case .server(let origin):
        guard let port = UInt16(exactly: origin.port), port > 0 else { throw URLError(.badURL) }
        manager = BORGVRRemoteDataManager(host: origin.address, port: port, authSecret: origin.password, logger: nil)
        try manager.connect(timeout: timeout())
      case .file: throw URLError(.badURL)
    }
    let batchSize = BorgVRServerProtocol.maximumMetadataIDs
    for start in stride(from: 0, to: pending.count, by: batchSize) {
      try Task.checkCancellation()
      let batch = Array(pending[start...].prefix(batchSize))
      let values = try manager.requestDatasetMetadata(ids: batch, mode: mode, timeout: timeout())
      for case let metadata? in values {
        cache.store(metadata, mode: mode)
        try receive(metadata)
      }
    }
  }

  func read(_ id: String, from source: Source, mode: DatasetMetadataMode = .basic,
            timeout: TimeInterval = 5) throws -> BORGVRMetaData {
    var value: BORGVRMetaData?
    try read([id], from: source, mode: mode, timeout: { timeout }) { value = $0 }
    guard let value else { throw URLError(.resourceUnavailable) }
    return value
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
