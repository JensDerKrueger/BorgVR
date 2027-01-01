import Metal
import Foundation
import Compression
import Network

/// Cancellation never needs the request lock held by a blocking network read.
final class RemoteRequestCancellation: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false
  private var handlers: [UUID: @Sendable () -> Void] = [:]
  var isCancelled: Bool { lock.withLock { cancelled } }
  func check() throws { if isCancelled { throw CancellationError() } }

  @discardableResult
  func register(_ handler: @escaping @Sendable () -> Void) -> UUID {
    let id = UUID()
    let invoke = lock.withLock { if cancelled { return true }; handlers[id] = handler; return false }
    if invoke { handler() }
    return id
  }
  func remove(_ id: UUID) { _ = lock.withLock { handlers.removeValue(forKey: id) } }
  func cancel() {
    let pending = lock.withLock {
      cancelled = true
      let pending = Array(handlers.values); handlers.removeAll()
      return pending
    }
    for handler in pending { handler() }
  }
}

/**
 A remote data source for BorgVR volume data.

 RemoteDataSource implements the DataSource protocol to retrieve brick data from a remote server over a TCP
 connection. It sends commands and receives binary responses, handling decompression when necessary.
 */
final class RemoteDataSource: DataSource {
  private static let maximumMetadataPayloadSize = 256 * 1024 * 1024
  private struct OriginFailure {
    var retryAfter: Date
    var delay: TimeInterval
  }

  private enum RequestError: Error {
    case requestLimitChanged
  }

  /// The underlying NWConnection used for communication with the remote server.
  private var connection: NWConnection
  /// The dataset ID for the remote dataset.
  private let datasetID: String
  private var currentOrigin: DatasetOrigin
  private var maxBricksPerGetRequest: Int
  private let connectionTimeout: TimeInterval
  private let originProvider: DatasetOriginProvider
  private var connectionIsUsable = true
  private var originFailures: [String: OriginFailure] = [:]
  private let requestLock = NSLock()
  private let cancellation = RemoteRequestCancellation()
  private var connectionRegistration: UUID?
  /// Indicates whether the remote dataset is open.
  private var isOpen: Bool
  /// The metadata for the remote dataset.
  private var metadata: BORGVRMetaData
  /// An optional logger for debug and error messages.
  private let logger: LoggerBase?

  private var paging: InteractiveBrickStream?
  /// The expected full size in bytes of a brick.
  private var fullBrickSize: Int

  /**
   Initializes a new RemoteDataSource with the given connection and dataset ID.

   - Parameters:
   - connection: The NWConnection to the remote server.
   - datasetID: The identifier for the dataset to open.
   - Throws: An error if sending the "OPEN" command fails or if metadata cannot be parsed.
   */
  init(
    connection: NWConnection,
    datasetID: String,
    primaryOrigin: DatasetOrigin,
    maxBricksPerGetRequest: Int,
    connectionTimeout: TimeInterval,
    originProvider: @escaping DatasetOriginProvider,
    authSecret: String? = nil,
    logger: LoggerBase?
  ) throws {
    self.connection = connection
    self.datasetID = datasetID
    self.currentOrigin = DatasetOrigin(
      address: primaryOrigin.address,
      port: primaryOrigin.port,
      password: BorgVRServerAuthentication.normalizedSecret(authSecret ?? primaryOrigin.password)
    )
    self.maxBricksPerGetRequest = max(1, maxBricksPerGetRequest)
    self.connectionTimeout = max(0.1, connectionTimeout)
    self.originProvider = originProvider
    self.isOpen = false
    self.logger = logger

    // Send the OPEN command to the server with the dataset ID.
    try RemoteDataSource.sendCommand("OPEN \(datasetID)", connection: connection)
    // Receive the binary response containing the metadata.
    let responseData = try BorgVRBinaryFrameReceiver.receive(
      connection: connection,
      timeout: connectionTimeout,
      maximumPayloadSize: Self.maximumMetadataPayloadSize
    )

    // Parse the metadata from the received data.
    self.metadata = try BORGVRMetaData(fromData: responseData)
    self.isOpen = true

    // Compute the full brick size based on metadata.
    self.fullBrickSize = try metadata.fullBrickByteCount()

    connectionRegistration = cancellation.register { [weak connection] in connection?.cancel() }
  }

  // Only configured at open time, before publishing the dataset to the renderer.
  func enableInteractivePaging() {
    paging = InteractiveBrickStream(brickSize: fullBrickSize, requestLimit: maxBricksPerGetRequest)
  }

  func newRequest() { paging?.newRequest() }

  func stop() {
    cancellation.cancel()
    paging?.newRequest()
  }

  deinit {
    connection.cancel()
  }

  /**
   Loads a set of raw bricka from the remote dataset and copies its data into the provided output buffer.

   - Parameters:
   - iindicesndex: The indices of the bricks to load.
   - outputBuffer: A pointer to the memory area to copy the data of all bricks
   - Returns: The BrickMetadata for the loaded bricks.
   - Throws: An error if the brick cannot be loaded.
   */
  func getRawBricks(indices: [Int], outputBuffer: UnsafeMutablePointer<UInt8>,
                    outputBufferSize: Int) throws -> [BrickMetadata] {
    requestLock.lock()
    defer { requestLock.unlock() }

    guard indices.allSatisfy(metadata.brickMetadata.indices.contains) else {
      throw BORGVRDataError.networkError(message: "Brick request contains an invalid index.")
    }

    var result: [BrickMetadata] = []
    result.reserveCapacity(indices.count)
    var outputOffset = 0
    var indexOffset = 0

    while indexOffset < indices.count {
      let requestLimit = max(1, maxBricksPerGetRequest)
      let end = min(indexOffset + requestLimit, indices.count)
      let requestIndices = Array(indices[indexOffset..<end])

      do {
        let responseData = try requestBrickData(requestIndices)
        let requestMetadata = requestIndices.map { metadata.brickMetadata[$0] }
        let expectedSize = requestMetadata.reduce(0) { $0 + $1.size }
        guard responseData.count == expectedSize,
              responseData.count <= outputBufferSize,
              outputOffset <= outputBufferSize - responseData.count else {
          throw BORGVRDataError.networkError(
            message: "Received brick data size does not match the metadata."
          )
        }
        responseData.copyBytes(to: outputBuffer.advanced(by: outputOffset), count: responseData.count)
        outputOffset += responseData.count
        result.append(contentsOf: requestMetadata)
        indexOffset = end
      } catch RequestError.requestLimitChanged {
        // A failover source may advertise a smaller request limit. Rebuild the
        // same request with that source's limit without advancing indexOffset.
        continue
      }
    }

    return result
  }
  /**
   Loads the first brick from the remote dataset into the provided output buffer.
   In contrast to getBrick, this call is always synchronous.

   - Parameter outputBuffer: A pointer to the memory area to copy the brick data.
   - Throws: An error if the brick cannot be loaded.
   */
  func getFirstBrick(outputBuffer: UnsafeMutablePointer<UInt8>) throws {
    let minResBrick = metadata.brickMetadata.count - 1
    try readBrick(index: minResBrick, outputBuffer: outputBuffer, stream: nil)
  }

  func getRawBrick(index: Int, outputBuffer: UnsafeMutablePointer<UInt8>) throws -> Int? {
    if let paging {
      let bytes = try paging.read(index, from: self)
      bytes.copyBytes(to: outputBuffer, count: bytes.count)
      return bytes.count
    }
    let bricks = try getRawBricks(indices: [index], outputBuffer: outputBuffer, outputBufferSize: fullBrickSize)
    return bricks.first?.size
  }

  /**
   Loads a brick from the remote dataset at the specified index and writes its data into the provided buffer.

   If compression is enabled and the received brick size is smaller than the full brick size,
   the brick data is decompressed into the output buffer.

   - Parameters:
   - index: The index of the brick to load.
   - outputBuffer: A pointer to the memory area to copy the brick data.
   - Throws: An error if the brick cannot be loaded or decompressed.
   */
  func getBrick(index: Int, outputBuffer: UnsafeMutablePointer<UInt8>) throws {
    try readBrick(index: index, outputBuffer: outputBuffer, stream: paging)
  }

  private func readBrick(index: Int, outputBuffer: UnsafeMutablePointer<UInt8>,
                         stream: InteractiveBrickStream?) throws {
    guard metadata.brickMetadata.indices.contains(index) else {
      throw BORGVRDataError.networkError(message: "Brick request contains an invalid index.")
    }
    let brickMeta = metadata.brickMetadata[index]
    try metadata.validateStoredBrickByteCount(brickMeta.size, fullBrickByteCount: fullBrickSize)
    let responseData = try stream?.read(index, from: self)
      ?? requestLock.withLock { try requestBrickData([index]) }
    guard responseData.count == brickMeta.size else {
      throw BORGVRDataError.networkError(
        message: "Received brick data size does not match the metadata."
      )
    }

    if metadata.compression && brickMeta.size < fullBrickSize {
      let decompressedSize = responseData.withUnsafeBytes { bytes in
        compression_decode_buffer(outputBuffer, fullBrickSize,
          bytes.bindMemory(to: UInt8.self).baseAddress!, brickMeta.size, nil, COMPRESSION_LZ4)
      }
      if decompressedSize == 0 {
        throw BORGVRDataError.decompressionFailed
      } else if decompressedSize != fullBrickSize {
        throw BORGVRDataError.decompressedSizeMismatch(expected: fullBrickSize, got: decompressedSize)
      }
    } else {
      responseData.copyBytes(to: outputBuffer, count: responseData.count)
    }
  }

  /**
   Sends a command string to the remote server over the provided connection.

   - Parameters:
   - command: The command string to send.
   - connection: The NWConnection to use.
   - Throws: A BORGVRDataError.networkError if sending fails.
   */
  static private func sendCommand(_ command: String, connection: NWConnection) throws {
    let semaphore = DispatchSemaphore(value: 0)
    var sendError: Error?

    let terminatedCommand = command + "\n"
    guard let commandData = terminatedCommand.data(using: .utf8) else {
      throw BORGVRRemoteDataManagerError.sendFailed(
        NSError(domain: "Encoding", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to encode command"])
      )
    }

    connection.send(content: commandData, completion: .contentProcessed({ error in
      sendError = error
      semaphore.signal()
    }))

    let result = semaphore.wait(timeout: .now() + 5)
    if result == .timedOut {
      throw BORGVRRemoteDataManagerError.timeout(seconds: 5)
    }
    if let error = sendError {
      throw BORGVRRemoteDataManagerError.sendFailed(error)
    }
  }

  private func requestBrickData(_ indices: [Int]) throws -> Data {
    let expectedPayloadSize = try Self.checkedSum(
      indices.map { metadata.brickMetadata[$0].size },
      context: "brick response"
    )
    var reconnectedOrigins = Set<String>()

    while true {
      try cancellation.check()
      if !connectionIsUsable {
        try connectToAvailableOrigin(excluding: &reconnectedOrigins)
      }
      guard indices.count <= maxBricksPerGetRequest else {
        throw RequestError.requestLimitChanged
      }

      let command = "GETBRICKS " + indices.map(String.init).joined(separator: " ")
      do {
        try RemoteDataSource.sendCommand(command, connection: connection)
        let response = try BorgVRBinaryFrameReceiver.receive(
          connection: connection,
          timeout: connectionTimeout,
          maximumPayloadSize: expectedPayloadSize
        )
        originFailures[currentOrigin.identityKey] = nil
        return response
      } catch {
        try cancellation.check()
        let failedOrigin = currentOrigin
        connection.cancel()
        connectionIsUsable = false
        logger?.warning(
          "Dataset source \(failedOrigin.endpointDescription) failed during a brick request: \(error.localizedDescription)"
        )

        if reconnectedOrigins.contains(failedOrigin.identityKey) {
          recordFailure(for: failedOrigin)
        }
        try connectToAvailableOrigin(
          preferring: failedOrigin,
          excluding: &reconnectedOrigins
        )
      }
    }
  }

  private func connectToAvailableOrigin(
    preferring preferredOrigin: DatasetOrigin? = nil,
    excluding attemptedOrigins: inout Set<String>
  ) throws {
    let candidates = Self.deduplicatedOrigins(
      [preferredOrigin ?? currentOrigin] + originProvider()
    )
    var lastError: Error?
    let now = Date()

    for origin in candidates where !attemptedOrigins.contains(origin.identityKey) {
      try cancellation.check()
      if let failure = originFailures[origin.identityKey], failure.retryAfter > now {
        continue
      }
      attemptedOrigins.insert(origin.identityKey)

      do {
        try connect(to: origin)
        originFailures[origin.identityKey] = nil
        return
      } catch {
        lastError = error
        recordFailure(for: origin)
        logger?.warning(
          "Could not recover through dataset source \(origin.endpointDescription): \(error.localizedDescription)"
        )
      }
    }

    if let lastError { throw lastError }
    throw BORGVRDataError.networkError(
      message: "No dataset source is currently ready for another connection attempt."
    )
  }

  private func connect(to origin: DatasetOrigin) throws {
    guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: origin.port)),
          origin.port == Int(port.rawValue) else {
      throw BORGVRDataError.networkError(message: "Dataset source uses an invalid port.")
    }

    let newConnection = NWConnection(
      host: NWEndpoint.Host(origin.address),
      port: port,
      using: .tcp
    )
    let registration = cancellation.register { [weak newConnection] in newConnection?.cancel() }
    var accepted = false
    defer { if !accepted { cancellation.remove(registration) } }

    do {
      try cancellation.check()
      try BORGVRRemoteDataManager.connect(
        connection: newConnection,
        timeout: connectionTimeout,
        logger: logger
      )
      try BorgVRServerAuthentication.authenticate(
        connection: newConnection,
        secret: origin.password,
        timeout: connectionTimeout,
        logger: logger
      )

      try BorgVRServerAuthentication.sendCommand(
        "INFO",
        connection: newConnection,
        timeout: connectionTimeout
      )
      let infoText = try BorgVRServerAuthentication.receiveTextResponse(
        connection: newConnection,
        timeout: connectionTimeout
      )
      let info = KeyValuePairHandler(text: infoText)
      guard let requestLimit = info.int(for: "MAX_BRICKS_PER_GET_REQUEST"), requestLimit > 0 else {
        throw BORGVRRemoteDataManagerError.invalidResponse(
          reason: "Could not parse brick request limit from recovery source."
        )
      }

      try RemoteDataSource.sendCommand("OPEN \(datasetID)", connection: newConnection)
      let metadataData = try BorgVRBinaryFrameReceiver.receive(
        connection: newConnection,
        timeout: connectionTimeout,
        maximumPayloadSize: Self.maximumMetadataPayloadSize
      )
      let candidateMetadata = try BORGVRMetaData(fromData: metadataData)
      guard candidateMetadata.hasSameStoredVolume(as: metadata) else {
        throw BORGVRRemoteDataManagerError.invalidResponse(
          reason: "Recovery source returned different metadata for dataset \(datasetID)."
        )
      }

      try cancellation.check()
      connection.cancel()
      if let connectionRegistration { cancellation.remove(connectionRegistration) }
      connectionRegistration = registration
      accepted = true
      connection = newConnection
      currentOrigin = origin
      maxBricksPerGetRequest = requestLimit
      connectionIsUsable = true
      logger?.info("Using dataset source \(origin.endpointDescription).")
    } catch {
      newConnection.cancel()
      throw error
    }
  }

  private func recordFailure(for origin: DatasetOrigin) {
    let previousDelay = originFailures[origin.identityKey]?.delay ?? 0.5
    let delay = min(max(1, previousDelay * 2), 30)
    originFailures[origin.identityKey] = OriginFailure(
      retryAfter: Date().addingTimeInterval(delay),
      delay: delay
    )
  }

  private static func deduplicatedOrigins(_ origins: [DatasetOrigin]) -> [DatasetOrigin] {
    var identities = Set<String>()
    return origins.filter { origin in
      guard !origin.address.isEmpty, (1...65535).contains(origin.port) else { return false }
      return identities.insert(origin.identityKey).inserted
    }
  }

  private static func checkedByteCount(_ factors: [Int], context: String) throws -> Int {
    var result = 1
    for factor in factors {
      guard factor > 0 else {
        throw BORGVRDataError.networkError(message: "Invalid \(context) byte count.")
      }
      let (product, overflow) = result.multipliedReportingOverflow(by: factor)
      guard !overflow else {
        throw BORGVRDataError.networkError(message: "The \(context) byte count overflows.")
      }
      result = product
    }
    return result
  }

  private static func checkedSum(_ values: [Int], context: String) throws -> Int {
    var result = 0
    for value in values {
      guard value > 0 else {
        throw BORGVRDataError.networkError(message: "Invalid \(context) byte count.")
      }
      let (sum, overflow) = result.addingReportingOverflow(value)
      guard !overflow else {
        throw BORGVRDataError.networkError(message: "The \(context) byte count overflows.")
      }
      result = sum
    }
    guard result > 0 else {
      throw BORGVRDataError.networkError(message: "Invalid \(context) byte count.")
    }
    return result
  }

  /**
   Retrieves the metadata for the remote dataset.

   - Returns: A BORGVRMetaData instance.
   */
  func getMetadata() -> BORGVRMetaData {
    return metadata
  }

  var downloadSourceDescription: String {
    requestLock.lock()
    defer { requestLock.unlock() }
    return "\(currentOrigin.address):\(currentOrigin.port)"
  }
}

/// Stages requested bricks in RAM when there is no disk cache. Only the overview
/// is synchronous. The atlas retries missing pages on subsequent frames.
private final class InteractiveBrickStream {
  private let worker = DispatchQueue(label: "BorgVR.InteractiveBrickStream", qos: .userInitiated)
  private let lock = NSLock()
  private let brickSize: Int
  private let batchSize: Int
  private let capacity: Int
  private var pending = ArraySlice<Int>()
  private var queued = Set<Int>()
  private var inFlight = Set<Int>()
  private var running = false
  private var ready = [Int: Data]()
  private var order = [Int]()

  init(brickSize: Int, requestLimit: Int) {
    self.brickSize = brickSize
    batchSize = min(requestLimit, 256, max(1, (4 << 20) / brickSize))
    capacity = min(8192, max(1, (32 << 20) / brickSize))
  }

  func newRequest() {
    // Drop obsolete camera requests, but keep completed and in-flight work.
    lock.withLock {
      pending.removeAll(keepingCapacity: true)
      queued.removeAll(keepingCapacity: true)
    }
  }

  func read(_ index: Int, from source: RemoteDataSource) throws -> Data {
    let metadata = source.getMetadata()
    guard metadata.brickMetadata.indices.contains(index) else {
      throw BORGVRDataError.networkError(message: "Brick request contains an invalid index.")
    }
    try metadata.validateStoredBrickByteCount(metadata.brickMetadata[index].size, fullBrickByteCount: brickSize)
    return try lock.withLock {
      if let data = ready[index] { return data }
      if !inFlight.contains(index), queued.insert(index).inserted {
        pending.append(index)
      }
      if !running {
        running = true
        worker.async(execute: DispatchWorkItem { [weak source] in
          if let source { self.fetch(from: source) }
        })
      }
      throw BORGVRDataError.brickNotYetAvailable(index: index)
    }
  }

  private func fetch(from source: RemoteDataSource) {
    let size = batchSize * brickSize
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
    defer { buffer.deallocate() }
    while true {
      let indices = lock.withLock {
        let batch = Array(pending.prefix(batchSize))
        pending.removeFirst(batch.count)
        queued.subtract(batch)
        inFlight = Set(batch)
        if batch.isEmpty { running = false }
        return batch
      }
      if indices.isEmpty { return }
      do {
        let bricks = try source.getRawBricks(indices: indices, outputBuffer: buffer, outputBufferSize: size)
        var offset = 0
        let payloads = bricks.map { brick in
          defer { offset += brick.size }
          return Data(bytes: buffer.advanced(by: offset), count: brick.size)
        }
        lock.withLock {
          let evict = max(0, order.count + indices.count - capacity)
          for index in order.prefix(evict) { ready[index] = nil }
          order.removeFirst(evict)
          for (index, data) in zip(indices, payloads) { ready[index] = data }
          order.append(contentsOf: indices)
          inFlight.removeAll(keepingCapacity: true)
        }
      } catch {
        // The transport performs failover. Retry on demand rather than spinning
        // through a full frame's requests while the server is unreachable.
        lock.withLock {
          inFlight.removeAll()
          running = false
        }
        return
      }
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
