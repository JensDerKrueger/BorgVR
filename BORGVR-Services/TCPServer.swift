import Network
import Foundation

/// Shares listener readiness with async callers without blocking a UI thread.
final class BorgVRListenerState: @unchecked Sendable {
  private let lock = NSLock()
  private var generation = UUID()
  private var running = false
  private var failure: String?
  private var outcome: Bool? = false
  private var waiters: [CheckedContinuation<Bool, Never>] = []

  var isRunning: Bool { lock.withLock { running } }
  var error: String? { lock.withLock { failure } }

  func begin() -> UUID {
    let (id, previous) = lock.withLock {
      generation = UUID(); running = false; failure = nil; outcome = nil
      let previous = waiters; waiters.removeAll()
      return (generation, previous)
    }
    for waiter in previous { waiter.resume(returning: false) }
    return id
  }

  @discardableResult
  func finish(_ id: UUID, running: Bool, error: String? = nil) -> Bool {
    let pending = lock.withLock { () -> [CheckedContinuation<Bool, Never>]? in
      guard generation == id else { return nil }
      self.running = running; failure = error; outcome = running
      let pending = waiters; waiters.removeAll()
      return pending
    }
    guard let pending else { return false }
    for waiter in pending { waiter.resume(returning: running) }
    return true
  }

  func stop() {
    let pending = lock.withLock {
      generation = UUID(); running = false; failure = nil; outcome = false
      let pending = waiters; waiters.removeAll()
      return pending
    }
    for waiter in pending { waiter.resume(returning: false) }
  }

  func waitUntilReady() async -> Bool {
    await withCheckedContinuation { continuation in
      let ready = lock.withLock { () -> Bool? in
        if let outcome { return outcome }
        waiters.append(continuation)
        return nil
      }
      if let ready { continuation.resume(returning: ready) }
    }
  }
}

class TCPServer {
  static let protocolVersionName = BorgVRServerProtocol.currentVersionName
  private static let maxCommandLineBytes = 8 * 1024
  private static let maxCommandBufferBytes = maxCommandLineBytes * 4
  private static let maxActiveConnections = 128

  let port: NWEndpoint.Port
  let queue = DispatchQueue(label: "TCPServerQueue")
  var listener: NWListener?
  var activeConnections: [NWConnection] = []
  private let listenerState = BorgVRListenerState()
  var isRunning: Bool { listenerState.isRunning }
  var lastError: String? { listenerState.error }
  var logger: LoggerBase?

  // Maximum number of bricks allowed in a single GETBRICKS request
  let maxBricksPerGetRequest: Int

  /// Dataset list received from the GUI
  private var datasets: [DatasetInfo]
  private var transferFunctions: [TransferFunctionInfo]
  private var markerFiles: [MarkerFileInfo]
  private var measurementFiles: [MeasurementFileInfo]
  private var meshFiles: [MeshFileInfo]
  private let authSecret: String
  private var authChallenges: [ObjectIdentifier: AuthChallenge] = [:]
  private var authenticatedConnections: Set<ObjectIdentifier> = []

  private struct AuthChallenge {
    let salt: Data
    let serverNonce: Data
  }

  // Dataset and its reusable brick buffer for a single connection
  final class ConnectionDataset {
    let dataset: BORGVRFileData
    let buffer: UnsafeMutablePointer<UInt8>

    init(dataset: BORGVRFileData) {
      self.dataset = dataset
      self.buffer = dataset.allocateBrickBuffer()
    }

    deinit {
      buffer.deallocate()
    }
  }

  private var connectionDatasets: [ObjectIdentifier: ConnectionDataset] = [:]
  private let stateLock = NSLock()

  init(
    port: UInt16,
    maxBricksPerGetRequest: Int,
    logger: LoggerBase? = nil,
    datasets: [DatasetInfo] = [],
    transferFunctions: [TransferFunctionInfo] = [],
    markerFiles: [MarkerFileInfo] = [],
    measurementFiles: [MeasurementFileInfo] = [],
    meshFiles: [MeshFileInfo] = [],
    authSecret: String? = nil
  ) {
    self.logger = logger
    self.datasets = datasets
    self.transferFunctions = transferFunctions
    self.markerFiles = markerFiles
    self.measurementFiles = measurementFiles
    self.meshFiles = meshFiles
    self.authSecret = BorgVRServerAuthentication.normalizedSecret(authSecret)

    if maxBricksPerGetRequest > 0 {
      self.maxBricksPerGetRequest = maxBricksPerGetRequest
    } else {
      logger?.error(String(
        format: L(
          "tcpserver_error_invalid_maxBricks",
          value: "Invalid maxBricksPerGetRequest %@, using 1.",
          comment: "Invalid maxBricksPerGetRequest of %@, defaulting to 1."
        ),
        String(maxBricksPerGetRequest)
      ))
      self.maxBricksPerGetRequest = 1
    }

    if let p = NWEndpoint.Port(rawValue: port) {
      self.port = p
    } else {
      logger?.error(
        String(
        format: L(
          "tcpserver_error_invalid_port",
          value: "Invalid port %@, defaulting to 12345.",
          comment: "Invalid port %@, defaulting to 12345."
        ),
        String(port)
      ))
      if let p = NWEndpoint.Port(rawValue: UInt16(BorgVRSharedDefaults.datasetServerPort)) {
        self.port = p
      } else {
        logger?.error(L("tcpserver_error_invalid_port_default",
                        value: "Unable to set the default port.",
                        comment: "Unable to set a default port."))
        self.port = 0
      }
    }
  }

  func start() {
    let generation = listenerState.begin()
    do {
      listener = try NWListener(using: .tcp, on: port)
    } catch {
      let message = L("tcpserver_error_create_listener",
                      value: "Could not create listener:",
                      comment: "failed to create TCP listener") + " \(error)"
      listenerState.finish(generation, running: false, error: message)
      logger?.error(message)
      return
    }

    listener?.newConnectionHandler = { [weak self] connection in
      self?.handleNewConnection(connection)
    }
    listener?.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
        case .ready:
          guard self.listenerState.finish(generation, running: true) else { return }
          self.logger?.info("Server with protocol version \(Self.protocolVersionName) started on port \(self.port).")
        case .failed(let error):
          guard self.listenerState.finish(generation, running: false, error: error.localizedDescription) else { return }
          self.logger?.error("Dataset listener failed: \(error.localizedDescription)")
        case .cancelled:
          self.listenerState.finish(generation, running: false)
        default: break
      }
    }
    listener?.start(queue: queue)
  }

  func waitUntilReady() async -> Bool { await listenerState.waitUntilReady() }

  func datasetsSnapshot() -> [DatasetInfo] {
    stateLock.lock()
    let snapshot = datasets
    stateLock.unlock()
    return snapshot
  }

  func findDatasetById(_ id: String) -> DatasetInfo? {
    stateLock.lock()
    let dataset = datasets.first(where: { $0.id == id })
    stateLock.unlock()
    return dataset
  }

  func transferFunctionsSnapshot() -> [TransferFunctionInfo] {
    stateLock.lock()
    let snapshot = transferFunctions
    stateLock.unlock()
    return snapshot
  }

  func markerFilesSnapshot() -> [MarkerFileInfo] {
    stateLock.lock()
    let snapshot = markerFiles
    stateLock.unlock()
    return snapshot
  }

  func findMarkerFileById(_ id: String) -> MarkerFileInfo? {
    stateLock.lock()
    let markerFile = markerFiles.first(where: { $0.id == id })
    stateLock.unlock()
    return markerFile
  }

  func measurementFilesSnapshot() -> [MeasurementFileInfo] {
    stateLock.lock()
    let snapshot = measurementFiles
    stateLock.unlock()
    return snapshot
  }

  func findMeasurementFileById(_ id: String) -> MeasurementFileInfo? {
    stateLock.lock()
    let measurementFile = measurementFiles.first(where: { $0.id == id })
    stateLock.unlock()
    return measurementFile
  }

  func meshFilesSnapshot() -> [MeshFileInfo] {
    stateLock.lock()
    let snapshot = meshFiles
    stateLock.unlock()
    return snapshot
  }

  func findMeshFileById(_ id: UUID) -> MeshFileInfo? {
    stateLock.lock()
    let mesh = meshFiles.first(where: { $0.id == id })
    stateLock.unlock()
    return mesh
  }

  func updateCatalog(
    datasets: [DatasetInfo],
    transferFunctions: [TransferFunctionInfo],
    markerFiles: [MarkerFileInfo],
    measurementFiles: [MeasurementFileInfo],
    meshFiles: [MeshFileInfo]
  ) {
    stateLock.lock()
    self.datasets = datasets
    self.transferFunctions = transferFunctions
    self.markerFiles = markerFiles
    self.measurementFiles = measurementFiles
    self.meshFiles = meshFiles
    stateLock.unlock()
    logger?.info(
      "Updated server catalog: \(datasets.count) datasets, \(transferFunctions.count) transfer functions, " +
      "\(markerFiles.count) marker files, \(measurementFiles.count) measurement files, " +
      "and \(meshFiles.count) meshes."
    )
  }

  func transferFunctionData(id: String) -> Data? {
    stateLock.lock()
    let transferFunction = transferFunctions.first(where: { $0.id == id })
    stateLock.unlock()
    guard let transferFunction else { return nil }
    return try? Data(contentsOf: URL(fileURLWithPath: transferFunction.filename))
  }

  func stop() {
    listenerState.stop()
    listener?.cancel()
    let connections = activeConnectionsSnapshot()
    connections.forEach { connection in
      closeConnection(for: connection)
    }
    removeAllActiveConnections()
    logger?.info(
      L(
        "tcpserver_info_server_stopped",
        value: "Server stopped.",
        comment: "server stopped"
      )
    )
  }

  private func handleNewConnection(_ connection: NWConnection) {
    guard activeConnectionCount() < Self.maxActiveConnections else {
      logger?.warning(clientLogMessage(
        "Dataset server connection limit reached; rejecting client.",
        connection: connection
      ))
      connection.cancel()
      return
    }

    appendActiveConnection(connection)

    connection.stateUpdateHandler = { [weak self, weak connection] state in
      guard let self, let connection else { return }
      switch state {
        case .waiting(let error), .failed(let error):
          self.logger?.warning(self.clientLogMessage(
            "Connection ended with error: \(error.localizedDescription)",
            connection: connection
          ))
          self.closeConnection(for: connection)
        case .cancelled:
          self.closeConnection(for: connection)
        default:
          break
      }
    }
    connection.start(queue: queue)
    receiveLine(on: connection, buffer: "")
  }

  private func clientAddress(_ connection: NWConnection) -> String {
    switch connection.endpoint {
      case .hostPort(let host, let port):
        let hostText = host.debugDescription
        let formattedHost = hostText.contains(":") ? "[\(hostText)]" : hostText
        return "\(formattedHost):\(port.rawValue)"
      default:
        return connection.endpoint.debugDescription
    }
  }

  private func clientLogMessage(_ message: String, connection: NWConnection) -> String {
    let address = LogMessageSanitizer.sanitize(clientAddress(connection))
    let safeMessage = LogMessageSanitizer.sanitize(message)
    return "[client \(address)] \(safeMessage)"
  }

  // MARK: - Parameter validation helpers

  private func expectParameterCount(
    _ parameters: ArraySlice<Substring>,
    equals expected: Int
  ) -> Bool {
    return parameters.count == expected
  }

  private func expectParameterCount(
    _ parameters: ArraySlice<Substring>,
    in range: ClosedRange<Int>
  ) -> Bool {
    return parameters.count >= range.lowerBound &&
    parameters.count <= range.upperBound
  }

  private func receiveLine(on connection: NWConnection, buffer: String) {
    connection.receive(
      minimumIncompleteLength: 1,
      maximumLength: 1024
    ) { [weak self] data, _, isComplete, error in
      guard let self = self else { return }

      if let error = error {
        self.logger?.warning(
          self.clientLogMessage(String(
            format: L(
              "tcpserver_warning_client_error_disconnect",
              value: "Client disconnected with error: %@.",
              comment: "client disconnected with error"
            ),
            error.localizedDescription
          ), connection: connection)
        )
        self.closeConnection(for: connection)
        return
      }

      guard let data = data, !data.isEmpty else {
        if isComplete {
          self.logger?.info(
            self.clientLogMessage(L(
              "tcpserver_info_client_disconnected_normal",
              value: "Client disconnected normally.",
              comment: "client disconnected normally"
            ), connection: connection)
          )
          self.closeConnection(for: connection)
        }
        return
      }

      var newBuffer = buffer + String(decoding: data, as: UTF8.self)
      if newBuffer.utf8.count > Self.maxCommandBufferBytes {
        self.logger?.warning(self.clientLogMessage(
          "Input buffer too large; disconnecting client.",
          connection: connection
        ))
        self.closeConnection(for: connection)
        return
      }

      while let newlineRange = newBuffer.range(of: "\n") {
        let request = newBuffer[..<newlineRange.lowerBound]
          .trimmingCharacters(in: .whitespacesAndNewlines)
        newBuffer = String(newBuffer[newlineRange.upperBound...])

        if request.utf8.count > Self.maxCommandLineBytes {
          self.logger?.warning(self.clientLogMessage(
            "Input line too large; disconnecting client.",
            connection: connection
          ))
          self.closeConnection(for: connection)
          return
        }

        if !self.processCommand(request, connection: connection) {
          self.logger?.warning(self.clientLogMessage(
            "Rejected malformed or unsupported protocol command.",
            connection: connection
          ))
          self.closeConnection(for: connection)
          return
        }
      }

      if isComplete {
        self.logger?.info(
          self.clientLogMessage(L(
            "tcpserver_info_closing_connection_after_processing",
            value: "Closing connection after processing.",
            comment: "closing connection after processing"
          ), connection: connection)
        )
        self.closeConnection(for: connection)
      } else {
        self.receiveLine(on: connection, buffer: newBuffer)
      }
    }
  }

  private func processCommand(
    _ command: String,
    connection: NWConnection
  ) -> Bool {
    let components = command.split(whereSeparator: \.isWhitespace)
    guard let cmd = components.first else {
      return false
    }

    let parameters = components.dropFirst()
    if connectionDataset(for: connection) != nil && cmd.uppercased() != "GETBRICKS" { return false }

    switch cmd.uppercased() {
      case "HELLO":
        return sendHello(parameters: parameters, connection: connection)

      case "AUTH":
        return authenticate(parameters: parameters, connection: connection)

      case "LIST":
        guard isCommandAllowed(for: connection) else { return false }
        return sendList(parameters: parameters, connection: connection)

      case "LISTTF":
        guard isCommandAllowed(for: connection) else { return false }
        return sendTransferFunctionList(parameters: parameters, connection: connection)

      case "LISTMARKERS":
        guard isCommandAllowed(for: connection) else { return false }
        return sendMarkerFileList(parameters: parameters, connection: connection)

      case "LISTMESHES":
        guard isCommandAllowed(for: connection) else { return false }
        return sendMeshFileList(parameters: parameters, connection: connection)

      case "GETMETAS":
        guard isCommandAllowed(for: connection) else { return false }
        return getMetas(parameters: parameters, connection: connection)

      case "OPEN":
        guard isCommandAllowed(for: connection) else { return false }
        return openDataset(parameters: parameters, connection: connection)

      case "GETTF":
        guard isCommandAllowed(for: connection) else { return false }
        return getTransferFunction(parameters: parameters, connection: connection)

      case "GETMARKER":
        guard isCommandAllowed(for: connection) else { return false }
        return getMarkerFile(parameters: parameters, connection: connection)

      case "GETMESH":
        guard isCommandAllowed(for: connection) else { return false }
        return getMeshFile(parameters: parameters, connection: connection)

      case "GETBRICKS":
        guard isCommandAllowed(for: connection) else { return false }
        return getBricks(parameters: parameters, connection: connection)

      case "INFO":
        guard isCommandAllowed(for: connection) else { return false }
        return sendInfo(parameters: parameters, connection: connection)

      default:
        return false
    }
  }

  private var requiresAuthentication: Bool {
    !authSecret.isEmpty
  }

  private func isCommandAllowed(for connection: NWConnection) -> Bool {
    guard requiresAuthentication else { return true }
    let connectionID = ObjectIdentifier(connection)
    stateLock.lock()
    let authenticated = authenticatedConnections.contains(connectionID)
    stateLock.unlock()
    if !authenticated {
      logger?.warning(clientLogMessage(
        "Rejecting unauthenticated server command.",
        connection: connection
      ))
    }
    return authenticated
  }

  private func sendHello(
    parameters: ArraySlice<Substring>,
    connection: NWConnection
  ) -> Bool {
    guard expectParameterCount(parameters, equals: 0) else { return false }

    let kv = KeyValuePairHandler()
    kv.set("VERSION", TCPServer.protocolVersionName)

    if requiresAuthentication {
      let challenge = AuthChallenge(
        salt: BorgVRServerAuthentication.randomSalt(),
        serverNonce: BorgVRServerAuthentication.randomNonce()
      )
      let connectionID = ObjectIdentifier(connection)
      stateLock.lock()
      authChallenges[connectionID] = challenge
      stateLock.unlock()

      kv.set("AUTH", "REQUIRED")
      kv.set("SALT", challenge.salt.base64EncodedString())
      kv.set("SERVER_NONCE", challenge.serverNonce.base64EncodedString())
    } else {
      kv.set("AUTH", "NONE")
    }

    let response = kv.synthesize() + "\n"
    connection.send(content: response.data(using: .utf8), completion: .contentProcessed({ _ in }))
    return true
  }

  private func authenticate(
    parameters: ArraySlice<Substring>,
    connection: NWConnection
  ) -> Bool {
    guard requiresAuthentication else {
      return sendAuthResult("OK", connection: connection)
    }
    guard expectParameterCount(parameters, equals: 2) else {
      return sendAuthResult("FAILED", connection: connection)
    }

    let connectionID = ObjectIdentifier(connection)
    stateLock.lock()
    let challenge = authChallenges[connectionID]
    stateLock.unlock()

    guard
      let challenge,
      let clientNonce = Data(base64Encoded: String(parameters[parameters.startIndex]))
    else {
      return sendAuthResult("FAILED", connection: connection)
    }

    let providedResponse = String(parameters[parameters.index(after: parameters.startIndex)])
    let expectedResponse = BorgVRServerAuthentication.response(
      secret: authSecret,
      salt: challenge.salt,
      serverNonce: challenge.serverNonce,
      clientNonce: clientNonce
    )

    guard constantTimeEquals(providedResponse, expectedResponse) else {
      logger?.warning(clientLogMessage("Client authentication failed.", connection: connection))
      return sendAuthResult("FAILED", connection: connection)
    }

    stateLock.lock()
    authenticatedConnections.insert(connectionID)
    authChallenges.removeValue(forKey: connectionID)
    stateLock.unlock()
    return sendAuthResult("OK", connection: connection)
  }

  private func sendAuthResult(_ result: String, connection: NWConnection) -> Bool {
    let kv = KeyValuePairHandler()
    kv.set("AUTH", result)
    let response = kv.synthesize() + "\n"
    connection.send(content: response.data(using: .utf8), completion: .contentProcessed({ _ in }))
    return true
  }

  private func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
    let lhsBytes = [UInt8](lhs.utf8)
    let rhsBytes = [UInt8](rhs.utf8)
    var difference = lhsBytes.count ^ rhsBytes.count
    let count = min(lhsBytes.count, rhsBytes.count)
    for index in 0..<count {
      difference |= Int(lhsBytes[index] ^ rhsBytes[index])
    }
    return difference == 0
  }

  private func getMetas(parameters: ArraySlice<Substring>, connection: NWConnection) -> Bool {
    let ids = parameters.dropFirst()
    guard let name = parameters.first, let mode = DatasetMetadataMode(rawValue: name.uppercased()),
          (1...BorgVRServerProtocol.maximumMetadataIDs).contains(ids.count),
          ids.allSatisfy({ UUID(uuidString: String($0)) != nil }) else { return false }

    for id in ids {
      var payload = Data()
      if let dataset = datasets.first(where: { $0.id == id }),
         let metadata = try? BORGVRMetaData.readMetadata(at: URL(fileURLWithPath: dataset.filename), mode: mode),
         metadata.uniqueID == id {
        payload = metadata.metadataBytes(mode)
      }
      sendBinaryResponse(data: payload, connection: connection)
    }
    return true
  }

  private func openDataset(
    parameters: ArraySlice<Substring>,
    connection: NWConnection
  ) -> Bool {
    guard expectParameterCount(parameters, equals: 1) else { return false }

    guard
      let requestedID = parameters.first,
      let dataset = datasets.first(where: { $0.id == requestedID })
    else {
      logger?.warning(
        clientLogMessage(L(
          "tcpserver_warning_open_unknown_dataset",
          value: "OPEN received an invalid dataset id.",
          comment: "invalid dataset id in OPEN"
        ), connection: connection)
      )
      return false
    }

    let connectionID = ObjectIdentifier(connection)
    do {
      let data = try BORGVRFileData(filename: dataset.filename)
      setConnectionDataset(ConnectionDataset(dataset: data), for: connection)

      let filename = URL(fileURLWithPath: dataset.filename).lastPathComponent
      logger?.info(clientLogMessage(
        "Opened dataset \(filename) (id \(dataset.id), connection \(connectionID.hashValue)).",
        connection: connection
      ))

      sendBinaryResponse(
        data: data.getMetadata().toData(),
        connection: connection
      )
      return true
    } catch {
      logger?.error(
        clientLogMessage(String(
          format: L(
            "tcpserver_error_open_dataset_failed",
            value: "Failed to open dataset %@.",
            comment: "failed to open dataset"
          ),
          dataset.id
        ) + " \(error.localizedDescription)", connection: connection)
      )
      return false
    }
  }

  private func convertToInts(
    _ indexStrings: ArraySlice<Substring>
  ) -> [Int]? {
    let ints = indexStrings.compactMap { Int($0) }
    return ints.count == indexStrings.count ? ints : nil
  }

  private func getBricks(
    parameters indexStrings: ArraySlice<Substring>,
    connection: NWConnection
  ) -> Bool {
    guard expectParameterCount(
      indexStrings,
      in: 1...Int(maxBricksPerGetRequest)
    ) else { return false }

    guard
      let indices = convertToInts(indexStrings),
      indices.count <= maxBricksPerGetRequest
    else {
      return false
    }

    guard let datasetEntry = connectionDataset(for: connection) else {
      return false
    }

    let metadata = datasetEntry.dataset.getMetadata()
    let bricks = metadata.brickMetadata
    let brickCount = bricks.count

    guard indices.allSatisfy({ $0 >= 0 && $0 < brickCount }) else {
      let rangeText = "0..\((brickCount - 1))"
      logger?.warning(
        clientLogMessage(String(
          format: L(
            "tcpserver_warning_getbricks_index_out_of_range",
            value: "GETBRICKS: index out of range (%@) in %@.",
            comment: "GETBRICKS index out of range"
          ),
          rangeText,
          "\(indices)"
        ), connection: connection)
      )
      return false
    }

    var totalSize = 0
    for index in indices {
      let brickMeta = bricks[index]
      totalSize += brickMeta.size
    }

    do {
      var brickData = Data(capacity: totalSize)
      for index in indices {
        let brickMeta = bricks[index]
        try datasetEntry.dataset.getRawBrick(
          brickMeta: brickMeta,
          outputBuffer: datasetEntry.buffer
        )
        brickData.append(
          Data(bytes: datasetEntry.buffer, count: brickMeta.size)
        )
      }
      sendBinaryResponse(data: brickData, connection: connection)
      return true
    } catch {
      logger?.error(
        clientLogMessage(L(
          "tcpserver_error_getbricks_failed",
          value: "Failed to get bricks:",
          comment: "failed to get bricks"
        ) + " \(error)", connection: connection)
      )
      return false
    }
  }

  private func sendBinaryResponse(data: Data, connection: NWConnection) {
    var message = Data()
    guard let dataSize = Int32(exactly: data.count) else { closeConnection(for: connection); return }
    message.append(Data(from: dataSize))
    message.append(data)

    connection.send(content: message, completion: .contentProcessed({ error in
      if let error = error {
        self.logger?.error(
          self.clientLogMessage(L(
            "tcpserver_error_send_binary_failed",
            value: "Failed to send binary response:",
            comment: "failed to send binary response"
          ) + " \(error)", connection: connection)
        )
      }
    }))
  }

  private func sendList(
    parameters: ArraySlice<Substring>,
    connection: NWConnection
  ) -> Bool {
    guard expectParameterCount(parameters, equals: 0) else { return false }
    let datasetList = datasets
      .map { "\($0.id) \($0.datasetDescription)" }
      .joined(separator: "\n") + "\n\n"
    connection.send(
      content: datasetList.data(using: .utf8),
      completion: .contentProcessed({ _ in })
    )
    return true
  }

  private func sendTransferFunctionList(
    parameters: ArraySlice<Substring>,
    connection: NWConnection
  ) -> Bool {
    guard expectParameterCount(parameters, equals: 0) else { return false }
    let transferFunctionList = transferFunctions
      .map { "\($0.id) \($0.byteCount) \(protocolLineText($0.transferFunctionDescription))" }
      .joined(separator: "\n") + "\n\n"
    connection.send(
      content: transferFunctionList.data(using: .utf8),
      completion: .contentProcessed({ _ in })
    )
    return true
  }

  private func sendMarkerFileList(
    parameters: ArraySlice<Substring>,
    connection: NWConnection
  ) -> Bool {
    guard expectParameterCount(parameters, equals: 0) else { return false }
    let markerList = markerFilesSnapshot()
      .map { "\($0.id) \($0.byteCount) \($0.datasetID) \(protocolLineText($0.markerDescription))" }
      .joined(separator: "\n") + "\n\n"
    connection.send(
      content: markerList.data(using: .utf8),
      completion: .contentProcessed({ _ in })
    )
    return true
  }

  private func sendMeshFileList(
    parameters: ArraySlice<Substring>,
    connection: NWConnection
  ) -> Bool {
    guard expectParameterCount(parameters, equals: 0) else { return false }
    let meshList = meshFilesSnapshot()
      .map { "\($0.id.uuidString) \($0.byteCount) \(protocolLineText($0.name))" }
      .joined(separator: "\n") + "\n\n"
    connection.send(
      content: meshList.data(using: .utf8),
      completion: .contentProcessed({ _ in })
    )
    return true
  }

  private func protocolLineText(_ text: String) -> String {
    text
      .replacingOccurrences(of: "\r", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\t", with: " ")
  }

  private func getTransferFunction(
    parameters: ArraySlice<Substring>,
    connection: NWConnection
  ) -> Bool {
    guard expectParameterCount(parameters, equals: 1),
          let id = parameters.first,
          let transferFunction = transferFunctions.first(where: { $0.id == id })
    else {
      return false
    }

    do {
      let data = try Data(contentsOf: URL(fileURLWithPath: transferFunction.filename))
      sendBinaryResponse(data: data, connection: connection)
      return true
    } catch {
      logger?.error(clientLogMessage(
        "Failed to read transfer function \(transferFunction.filename): \(error)",
        connection: connection
      ))
      return false
    }
  }

  private func getMarkerFile(
    parameters: ArraySlice<Substring>,
    connection: NWConnection
  ) -> Bool {
    guard expectParameterCount(parameters, equals: 1),
          let id = parameters.first,
          let markerFile = findMarkerFileById(String(id)) else {
      return false
    }
    do {
      let data = try Data(contentsOf: URL(fileURLWithPath: markerFile.filename), options: .mappedIfSafe)
      guard data.count == markerFile.byteCount else { return false }
      sendBinaryResponse(data: data, connection: connection)
      return true
    } catch {
      logger?.error(clientLogMessage(
        "Failed to read marker file \(markerFile.filename): \(error)",
        connection: connection
      ))
      return false
    }
  }

  private func getMeshFile(
    parameters: ArraySlice<Substring>,
    connection: NWConnection
  ) -> Bool {
    guard expectParameterCount(parameters, equals: 1),
          let idText = parameters.first,
          let id = UUID(uuidString: String(idText)),
          let mesh = findMeshFileById(id) else {
      return false
    }
    do {
      let data = try Data(contentsOf: URL(fileURLWithPath: mesh.filename), options: .mappedIfSafe)
      guard data.count == mesh.byteCount else { return false }
      sendBinaryResponse(data: data, connection: connection)
      return true
    } catch {
      logger?.error(clientLogMessage(
        "Failed to read mesh file \(mesh.filename): \(error)",
        connection: connection
      ))
      return false
    }
  }

  private func sendInfo(
    parameters: ArraySlice<Substring>,
    connection: NWConnection
  ) -> Bool {
    guard expectParameterCount(parameters, equals: 0) else { return false }

    let kv = KeyValuePairHandler()
    kv.set("VERSION", TCPServer.protocolVersionName)
    kv.set("MAX_BRICKS_PER_GET_REQUEST", maxBricksPerGetRequest)
    let serverInfo = kv.synthesize() + "\n"

    connection.send(
      content: serverInfo.data(using: .utf8),
      completion: .contentProcessed({ _ in })
    )
    return true
  }

  private func closeConnection(for connection: NWConnection) {
    let connectionID = ObjectIdentifier(connection)
    stateLock.lock()
    connectionDatasets.removeValue(forKey: connectionID)
    authChallenges.removeValue(forKey: connectionID)
    authenticatedConnections.remove(connectionID)
    activeConnections.removeAll(where: { $0 === connection })
    stateLock.unlock()
    connection.cancel()
  }

  private func appendActiveConnection(_ connection: NWConnection) {
    stateLock.lock()
    activeConnections.append(connection)
    stateLock.unlock()
  }

  private func removeAllActiveConnections() {
    stateLock.lock()
    activeConnections.removeAll()
    stateLock.unlock()
  }

  private func activeConnectionsSnapshot() -> [NWConnection] {
    stateLock.lock()
    let connections = activeConnections
    stateLock.unlock()
    return connections
  }

  private func activeConnectionCount() -> Int {
    stateLock.lock()
    let count = activeConnections.count
    stateLock.unlock()
    return count
  }

  private func setConnectionDataset(_ dataset: ConnectionDataset, for connection: NWConnection) {
    let connectionID = ObjectIdentifier(connection)
    stateLock.lock()
    connectionDatasets[connectionID] = dataset
    stateLock.unlock()
  }

  private func connectionDataset(for connection: NWConnection) -> ConnectionDataset? {
    let connectionID = ObjectIdentifier(connection)
    stateLock.lock()
    let dataset = connectionDatasets[connectionID]
    stateLock.unlock()
    return dataset
  }
}

// MARK: - Localized string helper

private func L(_ key: String, value: String, comment: String = "") -> String {
  NSLocalizedString(key, tableName: nil, bundle: .main, value: value, comment: comment)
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
