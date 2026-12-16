import Foundation

/// Only catalog snapshots are cached. OPEN and connectivity checks always go to the source.
final class DatasetMetadataCache: @unchecked Sendable {
  static let shared = DatasetMetadataCache(directory: URL.cachesDirectory.appendingPathComponent("DatasetMetadata-v1")) {
    let mb = UserDefaults.standard.object(forKey: "metadataCacheMB") as? Int ?? 100
    return min(max(mb, 0), 10_000) * 1_000_000
  }

  private let directory: URL
  private let limit: @Sendable () -> Int
  private let lock = NSLock()
  private var indexed = false
  private var files: [URL: (bytes: Int, accessed: Date)] = [:]
  private var total = 0

  init(directory: URL, limit: @escaping @Sendable () -> Int) {
    self.directory = directory
    self.limit = limit
  }

  private func file(_ id: String, _ mode: DatasetMetadataMode) -> URL? {
    guard mode != .full, let uuid = UUID(uuidString: id) else { return nil }
    return directory.appendingPathComponent(uuid.uuidString + "." + mode.rawValue)
  }

  private func indexIfNeeded() {
    guard !indexed else { return }
    let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
    let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
    for url in urls ?? [] {
      guard let mode = DatasetMetadataMode(rawValue: url.pathExtension),
            let key = file(url.deletingPathExtension().lastPathComponent, mode),
            let attributes = try? url.resourceValues(forKeys: keys), let size = attributes.fileSize else { continue }
      files[key] = (size, attributes.contentModificationDate ?? .distantPast)
      total += size
    }
    indexed = true
  }

  private func remove(_ url: URL) {
    do { try FileManager.default.removeItem(at: url) }
    catch where FileManager.default.fileExists(atPath: url.path) { return }
    catch {}
    total -= files.removeValue(forKey: url)?.bytes ?? 0
  }

  private func trim(to bytes: Int) {
    indexIfNeeded()
    guard total > bytes else { return }
    for (url, _) in files.sorted(by: { $0.value.accessed < $1.value.accessed }) {
      if total <= bytes { break }
      remove(url)
    }
  }

  func trim() { lock.withLock { trim(to: limit()) } }

  func lookup(_ id: String, mode: DatasetMetadataMode) -> BORGVRMetaData? {
    guard let url = file(id, mode) else { return nil }
    return lock.withLock {
      let budget = limit()
      trim(to: budget)
      guard budget > 0, files[url] != nil else { return nil }
      guard let bytes = try? Data(contentsOf: url),
            let result = try? BORGVRMetaData.decodeMetadata(bytes, mode: mode),
            result.uniqueID == id else {
        remove(url)
        return nil
      }
      let now = Date()
      files[url]?.accessed = now
      try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
      return result
    }
  }

  func store(_ metadata: BORGVRMetaData, mode: DatasetMetadataMode) {
    guard let url = file(metadata.uniqueID, mode), limit() > 0 else { return }
    let bytes = metadata.metadataBytes(mode)
    lock.withLock {
      let budget = limit()
      trim(to: budget)
      guard bytes.count <= budget else { return }
      if files[url] != nil { remove(url) }
      trim(to: budget - bytes.count)
      guard total + bytes.count <= budget else { return }
      do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: url, options: .atomic)
        files[url] = (bytes.count, Date())
        total += bytes.count
      } catch { /* A missing cache must not prevent access to the dataset. */ }
    }
  }

  func local(_ url: URL, id: String, mode: DatasetMetadataMode) throws -> BORGVRMetaData {
    if let hit = lookup(id, mode: mode) { return hit }
    let metadata = try BORGVRMetaData.readMetadata(at: url, mode: mode)
    guard metadata.uniqueID == id else { throw URLError(.resourceUnavailable) }
    store(metadata, mode: mode)
    return metadata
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
