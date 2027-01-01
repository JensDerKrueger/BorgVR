import Network
import Foundation

/// Shared, cancellable source probing for screen and spatial SharePlay clients.
enum BorgVRRemoteOriginResolver {
  @MainActor
  static func firstReachable(_ origins: [DatasetOrigin], datasetID: String, timeout: TimeInterval,
                             logger: LoggerBase?,
                             checking: (DatasetOrigin) -> Void,
                             receivedCatalog: (DatasetOrigin, [String]) -> Void) async -> DatasetOrigin? {
    let cancellation = RemoteRequestCancellation()
    return await withTaskCancellationHandler {
      for origin in origins {
        guard !Task.isCancelled, !cancellation.isCancelled else { return nil }
        checking(origin)
        logger?.info("Checking \(origin.address):\(origin.port) for SharePlay dataset \(datasetID).")
        let result = await Task.detached(priority: .userInitiated) { () -> (ids: [String]?, error: String?) in
          let manager = BORGVRRemoteDataManager(host: origin.address, port: UInt16(clamping: origin.port),
            authSecret: origin.password, logger: nil)
          let registration = cancellation.register { [weak manager] in manager?.cancel() }
          defer { cancellation.remove(registration); manager.cancel() }
          do {
            try cancellation.check()
            try manager.connect(timeout: timeout)
            try cancellation.check()
            return (try manager.requestDatasetList().map(\.id), nil)
          } catch { return (nil, error.localizedDescription) }
        }.value
        guard !Task.isCancelled, !cancellation.isCancelled else { return nil }
        if let ids = result.ids {
          receivedCatalog(origin, ids)
          if ids.contains(datasetID) {
            logger?.info("Found SharePlay dataset \(datasetID) at \(origin.address):\(origin.port).")
            return origin
          }
          logger?.info("Source \(origin.address):\(origin.port) is reachable but does not provide dataset \(datasetID).")
        } else {
          logger?.warning("Could not query \(origin.address):\(origin.port): \(result.error ?? "Unknown network error")")
        }
      }
      return nil
    } onCancel: { cancellation.cancel() }
  }
}

/**
 A set of errors that may occur when using the remote data manager.
 */
enum BORGVRRemoteDataManagerError: Error, LocalizedError {
  /// Connection failed with a reason.
  case connectionFailed(reason: String)
  /// Connection timed out after a specified duration.
  case timeout(seconds: TimeInterval)
  /// Sending a command failed with an error.
  case sendFailed(Error)
  /// Receiving data failed with a reason.
  case receiveFailed(reason: String)
  /// The response is invalid.
  case invalidResponse(reason: String)
  /// Some unknown error occurred.
  case unknown(Error)

  /// A localized description of the error.
  var errorDescription: String? {
    switch self {
      case .connectionFailed(let reason):
        return "Connection failed: \(reason)"
      case .timeout(let seconds):
        return "Connection timed out after \(Int(seconds)) seconds."
      case .sendFailed(let error):
        return "Failed to send command: \(error.localizedDescription)"
      case .receiveFailed(let reason):
        return "Failed to receive response: \(reason)"
      case .invalidResponse(let reason):
        return "Received invalid or unexpected response from server: \(reason)"
      case .unknown(let error):
        return "An unknown error occurred: \(error.localizedDescription)"
    }
  }
}

/**
 A manager for remote BorgVR dataset operations via a TCP connection.

 This class handles the network connection using NWConnection, and allows the user
 to request catalogs or transfer its connected session to an opened dataset.
 */
class BORGVRRemoteDataManager {
  struct RemoteTransferFunctionInfo: Equatable {
    let id: String
    let byteCount: Int
    let description: String
  }

  struct RemoteMarkerFileInfo: Equatable {
    let id: String
    let byteCount: Int
    let datasetID: String
    let description: String
  }

  struct RemoteMeshInfo: Equatable {
    let id: UUID
    let byteCount: Int
    let name: String
  }

  /// The underlying NWConnection for this manager.
  private let connection: NWConnection
  private let connectionCancellation = RemoteRequestCancellation()
  /// Once transferred, the dataset owns the connection and the manager must no longer use it.
  private var connectionOwnershipTransferred = false
  /// The local list of datasets.
  private var datasets: [(id: String, description: String)] = []
  /// The remote list of transfer functions.
  private var transferFunctions: [RemoteTransferFunctionInfo] = []
  private var markerFiles: [RemoteMarkerFileInfo] = []
  private var meshes: [RemoteMeshInfo] = []
  /// An optional logger for logging messages.
  private let logger: LoggerBase?
  /// The host of the remote server.
  private let host: String
  /// The port number used to connect to the remote server.
  private let port: UInt16
  private let authSecret: String

  private static let protocolVersionName = BorgVRServerProtocol.currentVersionName
  private(set) var serverProtocolVersion = 0
  var supportsMarkerFiles: Bool {
    serverProtocolVersion >= BorgVRServerProtocol.markerFilesMinimumVersion
  }
  var supportsMeshes: Bool {
    serverProtocolVersion >= BorgVRServerProtocol.meshesMinimumVersion
  }
  private(set) var maxBricksPerGetRequest : Int = 1
  /**
   Initializes a new instance of the remote data manager.

   - Parameters:
   - host: The host name or IP address of the remote server.
   - port: The port number to connect on.
   - logger: An optional logger for debug/info logging.
   */
  init(
    host: String,
    port: UInt16,
    authSecret: String? = nil,
    logger: LoggerBase?
  ) {
    self.logger = logger
    self.host = host
    self.port = port
    self.authSecret = BorgVRServerAuthentication.normalizedSecret(authSecret)
    self.connection = NWConnection(host: NWEndpoint.Host(host),
                                   port: NWEndpoint.Port(rawValue: port)!,
                                   using: .tcp)
    connectionCancellation.register { [weak connection] in connection?.cancel() }
    logger?.dev("BORGVRRemoteDataManager initialized")
  }

  deinit {
    if !connectionOwnershipTransferred {
      cancel()
    }
    logger?.dev("BORGVRRemoteDataManager deinitialized")
  }

  func cancel() { connectionCancellation.cancel() }

  /**
   Establishes a connection to the remote server with a timeout.

   - Parameter timeout: The timeout period in seconds.
   - Throws: A BORGVRRemoteDataManagerError if the connection cannot be
   established within the timeout period.
   */
  func connect(timeout: Double) throws {
    guard !connectionOwnershipTransferred else {
      throw BORGVRRemoteDataManagerError.connectionFailed(
        reason: "The manager connection is already owned by an open dataset."
      )
    }
    try BORGVRRemoteDataManager.connect(connection: connection,
                                        timeout: timeout, logger: logger)
    try BorgVRServerAuthentication.authenticate(
      connection: connection,
      secret: authSecret,
      timeout: timeout,
      logger: logger
    )
    try getInfo(timeout: timeout)
  }

  /**
   A helper method that performs the connection process on a given NWConnection.

   - Parameters:
   - connection: The NWConnection to establish.
   - timeout: The timeout period in seconds.
   - logger: An optional logger to log connection status.
   - Throws: A BORGVRRemoteDataManagerError in case of timeout or failure.
   */
  static func connect(connection: NWConnection, timeout: Double,
                      logger: LoggerBase? = nil) throws {
    let semaphore = DispatchSemaphore(value: 0)
    let stateLock = NSLock()
    var success = false
    var failureReason: String?
    var waitingForLocalNetworkAccess = false

    func updateLocalNetworkAccessState(from path: NWPath?) {
      guard path?.unsatisfiedReason == .localNetworkDenied else { return }
      stateLock.lock()
      waitingForLocalNetworkAccess = true
      stateLock.unlock()
    }

    connection.stateUpdateHandler = { state in
      switch state {
        case .ready:
          logger?.dev("Connected to server.")
          stateLock.lock()
          success = true
          stateLock.unlock()
          semaphore.signal()
        case .cancelled:
          stateLock.withLock { failureReason = "Connection cancelled." }
          semaphore.signal()
        case .failed(let error):
          logger?.error("Connection failed: \(error)")
          stateLock.lock()
          failureReason = error.localizedDescription
          stateLock.unlock()
          semaphore.signal()
        case .waiting(let error):
          logger?.warning("Connection waiting: \(error)")
          updateLocalNetworkAccessState(from: connection.currentPath)
        case .preparing:
          logger?.dev("Preparing connection...")
        default:
          break
      }
    }
    connection.pathUpdateHandler = { path in
      updateLocalNetworkAccessState(from: path)
    }
    connection.start(queue: .global())

    var totalTimeout = timeout
    var timeoutResult = semaphore.wait(timeout: .now() + timeout)
    if timeoutResult == .timedOut {
      updateLocalNetworkAccessState(from: connection.currentPath)
      stateLock.lock()
      let awaitingPermission = waitingForLocalNetworkAccess
      stateLock.unlock()

      if awaitingPermission {
        // The first local-network request can remain in `.waiting` while the
        // system permission dialog is visible. Keep this connection alive so
        // allowing access can transition it directly to `.ready`.
        let permissionGracePeriod = max(60.0, timeout)
        totalTimeout += permissionGracePeriod
        logger?.info("Waiting for local network access permission.")
        timeoutResult = semaphore.wait(timeout: .now() + permissionGracePeriod)
      }
    }

    if timeoutResult == .timedOut {
      connection.cancel()
      throw BORGVRRemoteDataManagerError.timeout(seconds: totalTimeout)
    }

    stateLock.lock()
    let didConnect = success
    let connectionFailureReason = failureReason
    stateLock.unlock()

    if !didConnect {
      throw BORGVRRemoteDataManagerError.connectionFailed(
        reason: connectionFailureReason ?? "Failed to connect to server."
      )
    }
  }
  
  private func getInfo(timeout: TimeInterval) throws {
    try sendCommand("INFO", timeout: timeout)
    let response = try receiveTextResponse(timeout: timeout, maximumBytes: 16 * 1024)

    let data = KeyValuePairHandler(text:response)

    guard let versionString = data["VERSION"] else {
      throw BORGVRRemoteDataManagerError.invalidResponse(reason:"Version not found in info response.")
    }
    
    let parsedServerVersion = BORGVRRemoteDataManager.serverProtocolVersion(versionString)
    guard parsedServerVersion >=
            BORGVRRemoteDataManager.serverProtocolVersion(BORGVRRemoteDataManager.protocolVersionName) else {
      throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Unsupported server protocol version. Server: \(versionString) (Local: \(BORGVRRemoteDataManager.protocolVersionName)).")
    }
    serverProtocolVersion = parsedServerVersion

    if let maxBricksPerGetRequest = data.int(for: "MAX_BRICKS_PER_GET_REQUEST"), maxBricksPerGetRequest > 0 {
      self.maxBricksPerGetRequest = maxBricksPerGetRequest
    } else {
      throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Could not parse brick request limit from server response.")
    }
  }
    /**
   Requests the dataset list from the remote server.

   - Returns: An array of tuples containing dataset id and description.
   - Throws: An error if sending or receiving the command fails.
   */
  func requestDatasetList(maximumEntries: Int = BorgVRTextResponse.maximumCatalogEntries,
                          timeout: TimeInterval = 5) throws -> [(id: String, description: String)] {
    try sendCommand("LIST", timeout: timeout)
    let response = try receiveTextResponse(timeout: timeout)

    let lines = try BorgVRTextResponse.catalogLines(response, maximumEntries: maximumEntries)
    self.datasets = try lines.compactMap { line in
      let parts = line.split(separator: " ", maxSplits: 1)
      guard parts.count > 1 else {
        throw BORGVRRemoteDataManagerError.invalidResponse(reason: "List response too short.")
      }

      // make sure the id is properly formated
      let idString = String(parts[0])
      if UUID(uuidString: idString) != nil {
        return (id: idString, description: String(parts[1]))
      } else {
        throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Invalid ID in List response.")
      }

    }
    return self.datasets
  }

  func requestTransferFunctionList() throws -> [RemoteTransferFunctionInfo] {
    try sendCommand("LISTTF")
    let response = try receiveTextResponse()
    let lines = try BorgVRTextResponse.catalogLines(response)

    self.transferFunctions = try lines.compactMap { line in
      let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
      guard parts.count >= 2 else {
        throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Transfer function list response too short.")
      }

      let id = String(parts[0])
      guard Self.isMD5Identifier(id) else {
        throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Invalid transfer function ID in LISTTF response.")
      }

      guard let byteCount = Int(parts[1]), byteCount > 0,
            byteCount <= BorgVRTransferFunctionFormat.maximumFileByteCount else {
        throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Invalid transfer function byte count in LISTTF response.")
      }

      let description = parts.count > 2 ? String(parts[2]) : ""
      return RemoteTransferFunctionInfo(id: id, byteCount: byteCount, description: description)
    }
    return self.transferFunctions
  }

  func requestTransferFunction(id: String) throws -> Data {
    guard Self.isMD5Identifier(id) else {
      throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Invalid transfer function ID.")
    }
    let expectedByteCount = transferFunctions.first { $0.id == id }?.byteCount
    try sendCommand("GETTF \(id)")
    let data = try receiveBinaryData(
      maximumPayloadSize: expectedByteCount ?? BorgVRTransferFunctionFormat.maximumFileByteCount
    )
    if let expectedByteCount, data.count != expectedByteCount {
      throw BORGVRRemoteDataManagerError.invalidResponse(
        reason: "Transfer function byte count mismatch."
      )
    }
    return data
  }

  func requestMarkerFileList() throws -> [RemoteMarkerFileInfo] {
    guard supportsMarkerFiles else { return [] }
    try sendCommand("LISTMARKERS")
    let response = try receiveTextResponse()
    markerFiles = try BorgVRTextResponse.catalogLines(response).map { line in
      let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
      guard parts.count >= 3 else {
        throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Marker list response too short.")
      }
      let id = String(parts[0])
      guard Self.isMD5Identifier(id) else {
        throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Invalid marker ID in LISTMARKERS response.")
      }
      guard let byteCount = Int(parts[1]), byteCount > 0,
            byteCount <= BorgVRMarkerFormat.maximumFileByteCount else {
        throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Invalid marker file byte count in LISTMARKERS response.")
      }
      let datasetID = String(parts[2])
      guard UUID(uuidString: datasetID) != nil else {
        throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Invalid dataset ID in LISTMARKERS response.")
      }
      return RemoteMarkerFileInfo(
        id: id,
        byteCount: byteCount,
        datasetID: datasetID,
        description: parts.count > 3 ? String(parts[3]) : ""
      )
    }
    return markerFiles
  }

  func requestMarkerFile(id: String) throws -> Data {
    guard supportsMarkerFiles, Self.isMD5Identifier(id) else {
      throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Invalid or unsupported marker file request.")
    }
    let expectedByteCount = markerFiles.first { $0.id == id }?.byteCount
    try sendCommand("GETMARKER \(id)")
    let data = try receiveBinaryData(
      maximumPayloadSize: expectedByteCount ?? BorgVRMarkerFormat.maximumFileByteCount
    )
    if let expectedByteCount, data.count != expectedByteCount {
      throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Marker file byte count mismatch.")
    }
    return data
  }

  func requestMeshList() throws -> [RemoteMeshInfo] {
    guard supportsMeshes else { return [] }
    try sendCommand("LISTMESHES")
    let response = try receiveTextResponse()
    meshes = try BorgVRTextResponse.catalogLines(response).map { line in
      let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
      guard parts.count >= 2, let id = UUID(uuidString: String(parts[0])) else {
        throw BORGVRRemoteDataManagerError.invalidResponse(
          reason: "Invalid mesh UUID in LISTMESHES response."
        )
      }
      guard let byteCount = Int(parts[1]), byteCount > 0,
            byteCount <= BorgVRMeshFormat.maximumFileByteCount else {
        throw BORGVRRemoteDataManagerError.invalidResponse(
          reason: "Invalid mesh byte count in LISTMESHES response."
        )
      }
      return RemoteMeshInfo(
        id: id,
        byteCount: byteCount,
        name: parts.count > 2 ? String(parts[2]) : id.uuidString
      )
    }
    return meshes
  }

  func requestMesh(id: UUID) throws -> Data {
    guard supportsMeshes else {
      throw BORGVRRemoteDataManagerError.invalidResponse(
        reason: "Mesh files are not supported by this server."
      )
    }
    let expectedByteCount = meshes.first { $0.id == id }?.byteCount
    try sendCommand("GETMESH \(id.uuidString)")
    let data = try receiveBinaryData(
      maximumPayloadSize: expectedByteCount ?? BorgVRMeshFormat.maximumFileByteCount
    )
    if let expectedByteCount, data.count != expectedByteCount {
      throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Mesh byte count mismatch.")
    }
    return data
  }

  func requestDatasetMetadata(ids: [String], mode: DatasetMetadataMode, timeout: TimeInterval,
                              maximumBytes: Int = 32 * 1024 * 1024) throws -> [BORGVRMetaData?] {
    guard !connectionOwnershipTransferred, (1...BorgVRServerProtocol.maximumMetadataIDs).contains(ids.count),
          ids.allSatisfy({ UUID(uuidString: $0) != nil }) else {
      throw BORGVRRemoteDataManagerError.invalidResponse(reason: "Invalid GETMETAS request.")
    }
    try sendCommand("GETMETAS \(mode.rawValue) " + ids.joined(separator: " "), timeout: timeout)
    do {
      return try ids.map { id in
        let data = try BorgVRBinaryFrameReceiver.receive(connection: connection, timeout: timeout,
          maximumPayloadSize: maximumBytes, allowEmpty: true)
        if data.isEmpty { return nil }
        let metadata = try BORGVRMetaData.decodeMetadata(data, mode: mode)
        guard metadata.uniqueID.caseInsensitiveCompare(id) == .orderedSame else {
          throw BORGVRRemoteDataManagerError.invalidResponse(reason: "GETMETAS returned the wrong dataset.")
        }
        return metadata
      }
    } catch {
      cancel() // An incomplete batch cannot be reused for another command.
      throw error
    }
  }

  /**
   Opens a dataset on the manager's authenticated connection.

   Ownership of the connection is transferred to the returned dataset. The manager
   must not be used for further catalog or dataset requests afterwards.

   - Parameters:
   - datasetID: The dataset identifier.
   - timeout: The timeout for establishing the connection.
   - localCacheFilename: An optional local cache file name.
   - allowUncachedStreaming: For interactive viewing only. Downloads require a working cache.
   - Returns: A BORGVRRemoteData instance representing the open dataset.
   - Throws: An error if the connection fails.
   */
  func openDataset(datasetID: String, timeout: Double,
                   localCacheFilename: String? = nil,
                   allowUncachedStreaming: Bool = false,
                   originProvider: @escaping DatasetOriginProvider = { [] }) throws -> BORGVRRemoteData  {
    guard !connectionOwnershipTransferred else {
      throw BORGVRRemoteDataManagerError.connectionFailed(
        reason: "The manager connection is already owned by an open dataset."
      )
    }

    let remoteData = try BORGVRRemoteData(
      connection: connection,
      datasetID: datasetID,
      maxBricksPerGetRequest: maxBricksPerGetRequest,
      targetFilename: localCacheFilename,
      allowUncachedStreaming: allowUncachedStreaming,
      primaryOrigin: DatasetOrigin(
        address: host,
        port: Int(port),
        password: authSecret
      ),
      connectionTimeout: timeout,
      originProvider: originProvider,
      authSecret: authSecret,
      logger: logger
    )
    connectionOwnershipTransferred = remoteData.sourceType != .local
    return remoteData
  }

  /**
   Sends a command string over the connection.

   - Parameter command: The command to send.
   - Throws: A BORGVRRemoteDataManagerError if sending fails or times out.
   */
  private func sendCommand(_ command: String, timeout: TimeInterval = 5) throws {
    guard !connectionOwnershipTransferred else {
      throw BORGVRRemoteDataManagerError.connectionFailed(
        reason: "The manager connection is already owned by an open dataset."
      )
    }
    try BorgVRServerAuthentication.sendCommand(command, connection: connection, timeout: timeout)
  }

  /**
   Receives a textual response from the server.

   This method attempts to read data until a double newline ("\n\n") is encountered.

   - Parameter timeout: The timeout in seconds for the response.
   - Returns: A string containing the response.
   - Throws: A BORGVRRemoteDataManagerError if reception times out or fails.
   */
  private func receiveTextResponse(timeout: TimeInterval = 5.0,
                                   maximumBytes: Int = BorgVRTextResponse.maximumBytes) throws -> String {
    try BorgVRServerAuthentication.receiveTextResponse(connection: connection, timeout: timeout, maximumBytes: maximumBytes)
  }

  private func receiveBinaryData(
    timeout: TimeInterval = 15.0,
    maximumPayloadSize: Int
  ) throws -> Data {
    try BorgVRBinaryFrameReceiver.receive(
      connection: connection,
      timeout: timeout,
      maximumPayloadSize: maximumPayloadSize
    )
  }

  private static func isMD5Identifier(_ id: String) -> Bool {
    id.count == 32 && id.allSatisfy { character in
      character.isHexDigit
    }
  }

  private static func serverProtocolVersion(_ version: String) -> Int {
    Int(version) ?? 0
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
