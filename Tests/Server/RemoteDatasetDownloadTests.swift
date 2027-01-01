import Foundation
import Network
import Compression

private struct TestFailure: Error { let message: String }

private func expect(_ condition: Bool, _ message: String) throws {
  if !condition { throw TestFailure(message: message) }
}

private func testIncompleteCacheCleanup(in root: URL) throws {
  let directory = root.appendingPathComponent("cleanup", isDirectory: true)
  let manager = FileManager.default
  try manager.createDirectory(at: directory, withIntermediateDirectories: false)
  func dataset() -> URL { directory.appendingPathComponent("\(UUID()).data") }
  let complete = dataset()
  let partial = dataset()
  let active = dataset()
  let orphan = dataset().appendingPathExtension("cachemap")
  let folder = dataset().appendingPathExtension("incomplete")
  let link = dataset().appendingPathExtension("cachemap")
  let unrelated = directory.appendingPathComponent("other.data.incomplete")
  let inside = folder.appendingPathComponent("\(UUID()).data.incomplete")
  try manager.createDirectory(at: folder, withIntermediateDirectories: false)
  for url in [complete, unrelated, inside, orphan, partial.appendingPathExtension("incomplete"),
              partial.appendingPathExtension("cachemap"), active.appendingPathExtension("incomplete"),
              active.appendingPathExtension("cachemap")] {
    try Data().write(to: url)
  }
  try manager.createSymbolicLink(at: link, withDestinationURL: complete)
  try withExtendedLifetime(RemoteDatasetCacheFiles(target: active)) {
    let count = try RemoteDatasetCacheFiles.clearIncomplete(in: directory)
    try expect(count == 3 && !manager.fileExists(atPath: orphan.path), "Incomplete cache cleanup missed files")
    for ext in ["incomplete", "cachemap"] {
      try expect(manager.fileExists(atPath: active.appendingPathExtension(ext).path), "Removed active cache")
      try expect(!manager.fileExists(atPath: partial.appendingPathExtension(ext).path), "Left partial cache")
    }
  }
  try expect(try RemoteDatasetCacheFiles.clearIncomplete(in: directory) == 2, "Released cache still protected")
  try expect(try RemoteDatasetCacheFiles.clearIncomplete(in: directory) == 0, "Cleanup was not idempotent")
  for url in [complete, unrelated, inside, link] {
    try expect(manager.fileExists(atPath: url.path), "Deleted non-cache entry: \(url)")
  }
}

private func testCacheMappingRetry(in root: URL) throws {
  let target = root.appendingPathComponent("\(UUID()).data")
  let partial = target.appendingPathExtension("incomplete")
  let bitmap = target.appendingPathExtension("cachemap")
  let files = RemoteDatasetCacheFiles(target: target)
  let map = try CacheMap(count: 2)
  let manager = FileManager.default
  try Data([42]).write(to: target)
  func prepareFailure() throws {
    _ = map.set(index: 0)
    try map.save(to: bitmap)
    // Darwin rejects a zero-length mmap. Exercise the real failed mapping,
    // independent of the earlier size check in CachingRemoteDataSource.
    try Data().write(to: partial)
  }
  func checkDiscarded() throws {
    try expect(!manager.fileExists(atPath: partial.path) && !manager.fileExists(atPath: bitmap.path),
      "Mapping failure left a partial cache or a stale bitmap")
    try expect(map.snapshot.setCount == 0, "In-memory availability survived cache removal")
    try expect(try Data(contentsOf: target) == Data([42]), "Recovery changed the complete dataset")
  }

  try prepareFailure()
  var attempts = 0
  let recovered = try files.withMappingRetry(cacheMap: map, logger: nil) {
    attempts += 1
    if attempts == 1 { return try MemoryMappedFile(filename: partial.path, readOnly: false) }
    try checkDiscarded()
    return try MemoryMappedFile(filename: partial.path, size: 16)
  }
  try expect(attempts == 2 && recovered.fileSize == 16, "Did not retry with a fresh cache")
  try recovered.close()

  try prepareFailure()
  attempts = 0
  do {
    _ = try files.withMappingRetry(cacheMap: map, logger: nil) {
      attempts += 1
      if attempts == 2 {
        try checkDiscarded()
        try prepareFailure()
      }
      return try MemoryMappedFile(filename: partial.path, readOnly: false)
    }
    throw TestFailure(message: "Repeated mapping failure did not reach the caller")
  } catch let failure as RemoteCacheMappingFailure {
    try expect(attempts == 2 && failure.cleanupError == nil && failure.localizedDescription.contains("errno"),
      "Repeated mapping failure lost diagnostics or retried incorrectly")
  }
  try checkDiscarded()

  try prepareFailure()
  try withExtendedLifetime(RemoteDatasetCacheFiles(target: target)) {
    do {
      _ = try files.withMappingRetry(cacheMap: map, logger: nil) {
        try MemoryMappedFile(filename: partial.path, readOnly: false)
      }
      throw TestFailure(message: "Shared mapping unexpectedly succeeded")
    } catch let failure as RemoteCacheMappingFailure {
      try expect((failure.cleanupError as? POSIXError)?.code == .EBUSY &&
        manager.fileExists(atPath: partial.path) && manager.fileExists(atPath: bitmap.path),
        "Recovery deleted another active download")
    }
  }
  print("Cache mapping retry, repeated failure cleanup and active cache protection passed")
}

private final class StallingServer: @unchecked Sendable {
  let requests: AsyncStream<Void>
  private let continuation: AsyncStream<Void>.Continuation
  private let listener: NWListener
  private let queue = DispatchQueue(label: "BorgVR.StallingTestServer")
  private var connections: [NWConnection] = []
  private var readyContinuation: CheckedContinuation<Void, Error>?

  init() throws {
    (requests, continuation) = AsyncStream<Void>.makeStream()
    listener = try NWListener(using: .tcp, on: .any)
  }

  func start() async throws -> DatasetOrigin {
    try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
      readyContinuation = ready
      listener.stateUpdateHandler = { [self] state in
        guard let ready = readyContinuation else { return }
        switch state {
        case .ready:
          readyContinuation = nil
          ready.resume()
        case .failed(let error):
          readyContinuation = nil
          ready.resume(throwing: error)
        default: break
        }
      }
      listener.newConnectionHandler = { [self] connection in
        connections.append(connection)
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) {
          [self] data, _, _, _ in
          if data?.isEmpty == false { continuation.yield(()) }
        }
      }
      listener.start(queue: queue)
    }
    return .init(address: "127.0.0.1", port: Int(listener.port!.rawValue), password: "")
  }

  func stop() {
    listener.cancel()
    queue.sync {
      connections.forEach { $0.cancel() }
      connections.removeAll()
    }
    continuation.finish()
  }
}

@main
private enum RemoteDatasetDownloadTests {
  @MainActor
  static func main() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "borgvr-download-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try testIncompleteCacheCleanup(in: directory)
    try testCacheMappingRetry(in: directory)
    try await testInteractivePaging(directory: directory)
    try await testASTCRemoteDownloads(directory: directory)
    let metadata = BORGVRMetaData(
      width: 1, height: 1, depth: 1, componentCount: 1,
      bytePerComponent: 1, voxelSpacingX: 1, voxelSpacingY: 1, voxelSpacingZ: 1,
      brickSize: 1, overlap: 0, minValue: 42, maxValue: 42, compression: false,
      datasetDescription: "Download test", metaDescription: "")
    metadata.append(offset: 8, size: 1, minValue: 42, maxValue: 42)
    var bytes = Data(from: UInt64(9))
    bytes.append(42)
    bytes.append(metadata.toData())
    let source = directory.appendingPathComponent("source.data")
    try bytes.write(to: source)
    let authToken = BorgVRServerAuthentication.randomToken()
    let server = TCPServer(
      port: UInt16.random(in: 49152...65535), maxBricksPerGetRequest: 64,
      datasets: [.init(id: metadata.uniqueID, filename: source.path, datasetDescription: "Test")],
      authSecret: authToken)
    server.start()
    defer { server.stop() }
    let ready = await server.waitUntilReady()
    try expect(ready, "Download test server did not start")
    let origin = DatasetOrigin(address: "127.0.0.1", port: Int(server.port.rawValue), password: authToken)
    let resolvedOrigin = await BorgVRRemoteOriginResolver.firstReachable(
      [origin], datasetID: metadata.uniqueID, timeout: 5, logger: nil,
      checking: { _ in }, receivedCatalog: { _, _ in })
    try expect(resolvedOrigin == origin, "Authenticated ad-hoc source could not be resolved")
    let invalidOrigin = DatasetOrigin(address: origin.address, port: origin.port, password: "wrong")
    let rejectedOrigin = await BorgVRRemoteOriginResolver.firstReachable(
      [invalidOrigin], datasetID: metadata.uniqueID, timeout: 5, logger: nil,
      checking: { _ in }, receivedCatalog: { _, _ in })
    try expect(rejectedOrigin == nil, "Ad-hoc server accepted an invalid password")
    let streamed = try await Task.detached {
      let manager = BORGVRRemoteDataManager(host: origin.address, port: UInt16(origin.port),
        authSecret: origin.password, logger: nil)
      try manager.connect(timeout: 5)
      let list = try manager.requestDatasetList()
      try expect(list.first?.id == metadata.uniqueID, "Missing catalog entry")
      let cacheDirectory = directory.appendingPathComponent("Metadata")
      let service = DatasetMetadataService(cache: .init(directory: cacheDirectory) { 1_000_000 })
      var received: [String] = []
      try service.read([metadata.uniqueID, metadata.uniqueID] + (0..<9).map { _ in UUID().uuidString },
                       from: .connected(manager), timeout: { 5 }) { received.append($0.uniqueID) }
      try expect(received == [metadata.uniqueID], "Catalog batching lost or duplicated metadata")
      let offline = DatasetOrigin(address: origin.address, port: 0, password: "")
      let cached = try service.read(metadata.uniqueID, from: .server(offline))
      try expect(cached.listHeader == metadata.listHeader, "A second catalog consumer did not reuse BASIC")
      let local = try service.read(metadata.uniqueID, from: .file(source), mode: .hist)
      try expect(local.listHeader == metadata.listHeader, "Local metadata lookup failed")
      let uncached = DatasetMetadataService(cache: .init(directory: directory.appendingPathComponent("disabled")) { 0 })
      let localOnly = try uncached.read(metadata.uniqueID, from: .file(source))
      try expect(localOnly.listHeader == cached.listHeader, "Local and remote BASIC disagree with cache disabled")
      let infos = try manager.requestDatasetMetadata(
        ids: [metadata.uniqueID, UUID().uuidString], mode: .basic, timeout: 5)
      try expect(infos.count == 2 && infos[0]?.uniqueID == metadata.uniqueID &&
                 infos[0]?.brickMetadata.isEmpty == true && infos[1] == nil,
                 "GETMETAS BASIC lost order or included brick metadata")
      return try manager.openDataset(datasetID: metadata.uniqueID, timeout: 5)
    }.value
    try expect(streamed.localRatio < 1, "A non-caching source was reported as fully local")
    streamed.stop()
    try await Task.detached {
      let unavailable = directory.appendingPathComponent("missing/cache.data")
      func open(allowStreaming: Bool) throws -> BORGVRRemoteData {
        let manager = BORGVRRemoteDataManager(host: origin.address, port: UInt16(origin.port),
          authSecret: origin.password, logger: nil)
        try manager.connect(timeout: 5)
        return try manager.openDataset(datasetID: metadata.uniqueID, timeout: 5,
          localCacheFilename: unavailable.path, allowUncachedStreaming: allowStreaming)
      }
      let direct = try open(allowStreaming: true)
      defer { direct.stop() }
      try expect(direct.sourceType == .remote, "Failed optional cache should stream directly")
      let brick = direct.allocateBrickBuffer()
      defer { brick.deallocate() }
      try direct.getFirstBrick(outputBuffer: brick)
      try expect(brick[0] == 42, "Cache failure lost the open server connection")
      do {
        let unexpected = try open(allowStreaming: false)
        unexpected.stop()
        throw TestFailure(message: "Required cache silently fell back to streaming")
      } catch is MemoryMappedFile.Error {}
    }.value
    let target = directory.appendingPathComponent("download.data")
    try Data().write(to: target.appendingPathExtension("incomplete"))
    let staleMap = try CacheMap(count: 1)
    _ = staleMap.set(index: 0)
    try staleMap.save(to: target.appendingPathExtension("cachemap"))
    let downloaded = try await RemoteDatasetDownloader.download(
      datasetID: metadata.uniqueID,
      origin: origin, to: target, timeout: 5, cancellation: .init(), originProvider: { [origin] },
      progress: { _ in })
    try expect(
      downloaded == target && !FileManager.default.fileExists(atPath: target.path + ".incomplete"),
      "Downloader returned before cache finalization")
    let completed = try BORGVRFileData(filename: downloaded.path)
    let buffer = completed.allocateBrickBuffer()
    defer { buffer.deallocate() }
    try completed.getBrick(index: 0, outputBuffer: buffer)
    try expect(
      buffer[0] == 42 && completed.getMetadata().uniqueID == metadata.uniqueID,
      "Finalized download contains invalid data")
    let cached = try await Task.detached {
      let manager = BORGVRRemoteDataManager(host: origin.address, port: UInt16(origin.port),
        authSecret: origin.password, logger: nil)
      try manager.connect(timeout: 5)
      return try manager.openDataset(datasetID: metadata.uniqueID, timeout: 5, localCacheFilename: target.path)
    }.value
    try expect(cached.localRatio == 1, "An existing complete cache was reported as streaming")
    cached.stop()

    let stalled = try StallingServer()
    let stalledOrigin = try await stalled.start()
    defer { stalled.stop() }
    let cancellation = RemoteRequestCancellation()
    let download = Task {
      try await RemoteDatasetDownloader.download(
        datasetID: metadata.uniqueID, origin: stalledOrigin,
        to: directory.appendingPathComponent("cancelled.data"), timeout: 30,
        cancellation: cancellation, originProvider: { [stalledOrigin] }, progress: { _ in })
    }
    var requests = stalled.requests.makeAsyncIterator()
    _ = await requests.next()
    let cancelledAt = ContinuousClock.now
    cancellation.cancel()
    do {
      _ = try await download.value
      throw TestFailure(message: "Cancelled download succeeded")
    } catch is CancellationError {}
    try expect(
      cancelledAt.duration(to: .now) < .seconds(2), "Cancellation waited for the network timeout")

    var attempts = 0
    let resolve = Task { @MainActor in
      await BorgVRRemoteOriginResolver.firstReachable(
        [stalledOrigin, origin], datasetID: metadata.uniqueID,
        timeout: 30, logger: nil, checking: { _ in attempts += 1 }, receivedCatalog: { _, _ in })
    }
    _ = await requests.next()
    let resolverCancelledAt = ContinuousClock.now
    resolve.cancel()
    let resolved = await resolve.value
    try expect(resolved == nil && attempts == 1, "Cancelled resolver queried another origin")
    try expect(
      resolverCancelledAt.duration(to: .now) < .seconds(2),
      "Resolver cancellation waited for timeout")
    print("Remote download finalization and active-network cancellation tests passed")
  }
}

@MainActor
private func testInteractivePaging(directory: URL) async throws {
  let metadata = BORGVRMetaData(width: 16, height: 16, depth: 16, componentCount: 1,
    bytePerComponent: 1, voxelSpacingX: 1, voxelSpacingY: 1, voxelSpacingZ: 1,
    brickSize: 1, overlap: 0, minValue: 0, maxValue: 255, compression: false,
    datasetDescription: "Interactive paging", metaDescription: "")
  let count = 4096 + 512 + 64 + 8 + 1
  var bytes = Data(from: UInt64(8 + count))
  for index in 0..<count {
    metadata.append(offset: bytes.count, size: 1, minValue: 0, maxValue: 255)
    bytes.append(UInt8(truncatingIfNeeded: index))
  }
  bytes.append(metadata.toData())
  let source = directory.appendingPathComponent("paging.data")
  try bytes.write(to: source)
  let server = TCPServer(port: UInt16.random(in: 49152...65535), maxBricksPerGetRequest: 64,
    datasets: [.init(id: metadata.uniqueID, filename: source.path, datasetDescription: "Paging")])
  server.start()
  defer { server.stop() }
  try expect(await server.waitUntilReady(), "Paging test server did not start")
  let port = server.port.rawValue
  try await Task.detached {
    let manager = BORGVRRemoteDataManager(host: "127.0.0.1", port: port, logger: nil)
    try manager.connect(timeout: 5)
    let data = try manager.openDataset(datasetID: metadata.uniqueID, timeout: 5,
      localCacheFilename: directory.appendingPathComponent("missing/paging.data").path,
      allowUncachedStreaming: true)
    defer { data.stop() }
    let buffer = data.allocateBrickBuffer()
    defer { buffer.deallocate() }
    try data.getFirstBrick(outputBuffer: buffer)
    try expect(buffer[0] == UInt8(truncatingIfNeeded: count - 1), "Wrong overview brick")
    let start = ContinuousClock.now
    data.newRequest()
    var pending = Set<Int>()
    for index in (count-4001..<count-1).reversed() {
      do { try data.getBrick(index: index, outputBuffer: buffer) }
      catch BORGVRDataError.brickNotYetAvailable { pending.insert(index) }
    }
    print("4000 initial brick requests: \(start.duration(to: .now)), \(pending.count) pending")
    try expect(!pending.isEmpty, "Interactive opening waited for all details")
    while !pending.isEmpty && start.duration(to: .now) < .seconds(5) {
      try await Task.sleep(for: .milliseconds(10))
      data.newRequest()
      for index in pending {
        do {
          try data.getBrick(index: index, outputBuffer: buffer)
          try expect(buffer[0] == UInt8(truncatingIfNeeded: index), "Incorrect streamed brick")
          pending.remove(index)
        } catch BORGVRDataError.brickNotYetAvailable {}
      }
    }
    try expect(pending.isEmpty, "Interactive brick requests never completed")
    let cachingManager = BORGVRRemoteDataManager(host: "127.0.0.1", port: port, logger: nil)
    try cachingManager.connect(timeout: 5)
    let cached = try cachingManager.openDataset(datasetID: metadata.uniqueID, timeout: 5,
      localCacheFilename: directory.appendingPathComponent("paging-cache.data").path,
      allowUncachedStreaming: true)
    defer { cached.stop() }
    buffer[0] = 0
    try cached.getFirstBrick(outputBuffer: buffer)
    try expect(cached.sourceType == .cachingRemote && buffer[0] == UInt8(truncatingIfNeeded: count - 1),
      "Disk caching did not provide the correct overview")
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while cached.localRatio < 1 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    try expect(cached.localRatio == 1, "Overview priority stalled disk prefetch")
  }.value
}

@MainActor
private func testASTCRemoteDownloads(directory: URL) async throws {
  var entries: [DatasetInfo] = []
  var expected: [(metadata: BORGVRMetaData, encoded: [UInt8])] = []
  for block in [4, 8] { for lz4 in [false, true] {
    let m = BORGVRMetaData(width: 1, height: 1, depth: 1, componentCount: 4, bytePerComponent: 1,
      voxelSpacingX: 1, voxelSpacingY: 1, voxelSpacingZ: 1, brickSize: 32, overlap: 0,
      minValue: 192, maxValue: 192, compression: lz4, datasetDescription: "ASTC remote", metaDescription: "")
    try m.setChannelInterpretation(BORGVRChannelInterpretation.rgba.withASTC(blockSize: block))
    let pixel: [UInt8] = [32, 96, 224, 192]
    let voxels = (0..<(32 * 32 * 32)).flatMap { _ in pixel }
    let encoded = voxels.withUnsafeBufferPointer { BorgVRASTCCodec.encode($0.baseAddress!, brickSize: 32, components: 4, blockSize: block) }
    var stored = encoded
    if lz4 {
      var compressed = [UInt8](repeating: 0, count: encoded.count)
      let count = encoded.withUnsafeBufferPointer { input in
        compressed.withUnsafeMutableBufferPointer { output in
          compression_encode_buffer(output.baseAddress!, output.count, input.baseAddress!, input.count, nil, COMPRESSION_LZ4)
        }
      }
      try expect(count > 0 && count < encoded.count, "ASTC fixture must exercise outer LZ4 compression")
      stored = Array(compressed.prefix(count))
    }
    m.append(offset: 8, size: stored.count, componentRanges: m.componentRanges)
    var file = Data(from: UInt64(8 + stored.count)); file.append(contentsOf: stored); file.append(m.toData())
    let url = directory.appendingPathComponent("astc-\(block)-\(lz4).data")
    try file.write(to: url)
    entries.append(.init(id: m.uniqueID, filename: url.path, datasetDescription: "ASTC"))
    expected.append((m, encoded))
  } }
  let server = TCPServer(port: UInt16.random(in: 49152...65535), maxBricksPerGetRequest: 64, datasets: entries)
  server.start(); defer { server.stop() }
  let ready = await server.waitUntilReady()
  try expect(ready, "ASTC remote server failed to start")
  let origin = DatasetOrigin(address: "127.0.0.1", port: Int(server.port.rawValue), password: "")
  for test in expected {
    let remote = try await Task.detached {
      let manager = BORGVRRemoteDataManager(host: origin.address, port: UInt16(origin.port), logger: nil)
      try manager.connect(timeout: 5)
      return try manager.openDataset(datasetID: test.metadata.uniqueID, timeout: 5, allowUncachedStreaming: true)
    }.value
    let buffer = remote.allocateBrickBuffer(); defer { buffer.deallocate() }
    let direct = try remote.getASTCBrick(index: 0, outputBuffer: buffer, synchronous: true)
    try expect(direct && Array(UnsafeBufferPointer(start: buffer, count: test.encoded.count)) == test.encoded,
      "Remote ASTC must remove only LZ4 before direct upload")
    try remote.getFirstBrick(outputBuffer: buffer)
    try expect(buffer[0] == 32 && buffer[3] == 192, "Remote voxel reads must decode ASTC")
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while true {
      do {
        let streamed = try remote.getASTCBrick(index: 0, outputBuffer: buffer, synchronous: false)
        try expect(streamed && Array(UnsafeBufferPointer(start: buffer, count: test.encoded.count)) == test.encoded,
          "Async paging altered ASTC payload")
        break
      } catch BORGVRDataError.brickNotYetAvailable where ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
    }
    remote.stop()
    let target = directory.appendingPathComponent("cached-\(test.metadata.uniqueID).data")
    _ = try await RemoteDatasetDownloader.download(datasetID: test.metadata.uniqueID, origin: origin, to: target,
      timeout: 5, cancellation: .init(), originProvider: { [origin] }, progress: { _ in })
    let local = try BORGVRFileData(filename: target.path)
    try local.getFirstBrick(outputBuffer: buffer)
    try expect(buffer[0] == 32 && buffer[3] == 192 && local.getMetadata().channelInterpretation == test.metadata.channelInterpretation,
      "Completed cache must preserve ASTC layout and decoded colors")
    let cached = try await Task.detached {
      let manager = BORGVRRemoteDataManager(host: origin.address, port: UInt16(origin.port), logger: nil)
      try manager.connect(timeout: 5)
      return try manager.openDataset(datasetID: test.metadata.uniqueID, timeout: 5, localCacheFilename: target.path)
    }.value
    try cached.getFirstBrick(outputBuffer: buffer)
    try expect(buffer[0] == 32 && buffer[3] == 192, "Already-cached ASTC was decoded twice or not decoded")
    let cachedPayload = try cached.getASTCBrick(index: 0, outputBuffer: buffer, synchronous: true)
    try expect(cachedPayload && Array(UnsafeBufferPointer(start: buffer, count: test.encoded.count)) == test.encoded,
      "Already-cached ASTC cannot upload its stored payload directly")
    cached.stop()
  }
  print("Remote ASTC 4x4/8x8, outer LZ4, direct payloads, decoded voxel reads and finalized caches passed")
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
