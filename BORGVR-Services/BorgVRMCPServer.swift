import BorgVRTF1DEditor
import BorgVRTF2D
import Combine
import CoreFoundation
import Foundation
import Network
import Security
import SwiftUI

private struct MCPCommandRecordingResult: Encodable {
  let recording: Bool
  let gsc: String
}

struct MCPServerStatusLabel: View {
  @EnvironmentObject private var controller: BorgVRMCPServerController

  var body: some View {
    if controller.isRunning {
      Label("MCP server running", systemImage: "checkmark.circle.fill")
        .foregroundStyle(.green)
        .help(controller.statusText)
        .accessibilityValue(Text(controller.statusText))
    }
  }
}

@MainActor
final class BorgVRMCPServerController: ObservableObject {
  @Published private(set) var isRunning = false
  @Published private(set) var statusText = String(localized: "MCP server is not started.")

  private var server: BorgVRMCPServer?
  private var commandService: (any BorgVRMCPCommandService)?
  private var configuration: BorgVRMCPConfiguration?
  private var logger: LoggerBase?
  private var serverGeneration = 0

  func configure(
    commandService: any BorgVRMCPCommandService,
    logger: LoggerBase?
  ) {
    self.commandService = commandService
    self.logger = logger
  }

  func apply(_ configuration: BorgVRMCPConfiguration) {
    guard configuration.enabled else {
      stop()
      return
    }
    guard commandService != nil else {
      statusText = String(localized: "MCP command service is not available.")
      return
    }
    guard !configuration.allowRemoteConnections ||
            !configuration.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      stop()
      statusText = String(
        localized: "An access token is required before remote MCP connections can be enabled."
      )
      return
    }
    if self.configuration == configuration,
       let server,
       server.lastError == nil {
      return
    }
    if let currentConfiguration = self.configuration,
       currentConfiguration.hasSameListenerConfiguration(as: configuration),
       let server,
       server.lastError == nil {
      server.updateAccessToken(configuration.accessToken)
      self.configuration = configuration
      statusText = statusDescription(for: configuration)
      return
    }
    start(configuration)
  }

  func stop() {
    serverGeneration += 1
    server?.stop()
    server = nil
    configuration = nil
    isRunning = false
    statusText = String(localized: "MCP server is not started.")
  }

  private func start(_ configuration: BorgVRMCPConfiguration) {
    server?.stop()
    guard let commandService else { return }
    serverGeneration += 1
    let generation = serverGeneration

    let newServer = BorgVRMCPServer(
      configuration: configuration,
      commandService: commandService,
      logger: logger,
      stateDidChange: { [weak self] running, error in
        Task { @MainActor [weak self] in
          guard let self,
                self.serverGeneration == generation,
                let activeConfiguration = self.configuration else { return }
          self.isRunning = running
          if let error {
            self.statusText = error
          } else if running {
            self.statusText = self.statusDescription(for: activeConfiguration)
          }
        }
      }
    )
    server = newServer
    self.configuration = configuration
    newServer.start()
    isRunning = newServer.isRunning
    if let error = newServer.lastError {
      statusText = error
    } else {
      statusText = statusDescription(for: configuration)
    }
  }

  private func statusDescription(for configuration: BorgVRMCPConfiguration) -> String {
    let scope = configuration.allowRemoteConnections
      ? String(localized: "network")
      : "localhost"
    return String(
      format: String(localized: "MCP server on %@, port %d"),
      scope,
      Int(configuration.normalizedPort)
    )
  }
}

final class BorgVRMCPServer: @unchecked Sendable {
  private static let protocolVersion = "2026-07-28"
  private static let legacyProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]
  private static let supportedProtocolVersions = [protocolVersion] + legacyProtocolVersions
  private static let maximumRequestBytes = 4 * 1024 * 1024
  private static let maximumConnections = 16

  private let configuration: BorgVRMCPConfiguration
  private weak var commandService: (any BorgVRMCPCommandService)?
  private var logger: LoggerBase?
  private let stateDidChange: @Sendable (Bool, String?) -> Void
  private let queue = DispatchQueue(label: "BorgVRMCPServer")
  private let connectionLock = NSLock()
  private let authenticationLock = NSLock()
  private var connections: [ObjectIdentifier: MCPConnectionContext] = [:]
  private var acceptingConnections = false
  private var listener: NWListener?
  private var tlsIdentity: sec_identity_t?
  private var accessToken: String
  private let toolRouter: BorgVRMCPToolRouter

  private(set) var isRunning = false
  private(set) var lastError: String?

  init(
    configuration: BorgVRMCPConfiguration,
    commandService: any BorgVRMCPCommandService,
    logger: LoggerBase?,
    stateDidChange: @escaping @Sendable (Bool, String?) -> Void
  ) {
    self.configuration = configuration
    self.commandService = commandService
    self.logger = logger
    self.stateDidChange = stateDidChange
    accessToken = configuration.accessToken
    toolRouter = BorgVRMCPToolRouter(commandService: commandService)
  }

  func updateAccessToken(_ accessToken: String) {
    authenticationLock.lock()
    self.accessToken = accessToken
    authenticationLock.unlock()
  }

  func start() {
    lastError = nil
    do {
      if configuration.allowRemoteConnections,
         configuration.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw BorgVRMCPServerError.remoteAccessRequiresToken
      }
      let parameters = try listenerParameters()
      let port = NWEndpoint.Port(rawValue: configuration.normalizedPort) ?? 8765
      let listener = try NWListener(using: parameters, on: port)
      listener.newConnectionHandler = { [weak self] connection in
        self?.accept(connection)
      }
      listener.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
          case .ready:
            self.isRunning = true
            self.stateDidChange(true, nil)
          case .failed(let error):
            self.lastError = "MCP server failed: \(error.localizedDescription)"
            self.logger?.error(self.lastError ?? "MCP server failed.")
            self.isRunning = false
            self.stateDidChange(false, self.lastError)
          case .cancelled:
            self.isRunning = false
            self.stateDidChange(false, nil)
          default:
            break
        }
      }
      self.listener = listener
      withConnectionLock { acceptingConnections = true }
      listener.start(queue: queue)
      logger?.info(
        "MCP \(configuration.scheme.uppercased()) server started on port \(configuration.normalizedPort)."
      )
    } catch {
      lastError = error.localizedDescription
      logger?.error(error.localizedDescription)
      isRunning = false
      stateDidChange(false, lastError)
    }
  }

  func stop() {
    listener?.cancel()
    listener = nil
    let active = withConnectionLock { () -> [MCPConnectionContext] in
      acceptingConnections = false
      defer { connections.removeAll() }
      return Array(connections.values)
    }
    active.forEach { $0.close() }
    tlsIdentity = nil
    if isRunning {
      logger?.info("MCP server stopped.")
    }
    isRunning = false
  }

  private func listenerParameters() throws -> NWParameters {
    guard configuration.usesTLS else {
      let parameters = NWParameters.tcp
      guard let address = IPv4Address("127.0.0.1") else {
        throw BorgVRMCPServerError.localhostBindingFailed
      }
      parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(address), port: .any)
      return parameters
    }

    let identity = try HTTPWebServerTLSIdentity.create(
      pkcs12Data: configuration.tlsCertificateData,
      password: configuration.tlsCertificatePassword,
      commonName: "BorgVR MCP Server"
    )
    guard let protocolIdentity = sec_identity_create(identity) else {
      throw BorgVRMCPServerError.tlsIdentityCreationFailed
    }
    tlsIdentity = protocolIdentity

    let tlsOptions = NWProtocolTLS.Options()
    sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, protocolIdentity)
    return NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
  }

  private func accept(_ connection: NWConnection) {
    let context = MCPConnectionContext(connection: connection, queue: queue) { [weak self] connection in
      self?.remove(connection)
    }
    let accepted = withConnectionLock { () -> Bool in
      guard acceptingConnections, connections.count < Self.maximumConnections else { return false }
      connections[ObjectIdentifier(connection)] = context
      return true
    }
    guard accepted else {
      context.close()
      return
    }

    connection.stateUpdateHandler = { [weak context] state in
      switch state {
        case .failed, .cancelled:
          context?.close()
        default:
          break
      }
    }
    connection.start(queue: queue)
    receive(on: context, accumulated: Data(), head: nil)
  }

  private func receive(on context: MCPConnectionContext, accumulated: Data, head: MCPHTTPRequest.Head?) {
    let connection = context.connection
    let chunkLimit = head == nil ? MCPHTTPRequest.maximumHeaderBytes : 64 * 1024
    connection.receive(minimumIncompleteLength: 1, maximumLength: chunkLimit) {
      [weak self] data, _, complete, error in
      guard let self else { context.close(); return }
      guard error == nil, context.receivedBytes(data?.count ?? 0) else {
        context.close()
        return
      }

      var requestData = accumulated
      if let data { requestData.append(data) }
      guard requestData.count <= Self.maximumRequestBytes else {
        self.sendHTTP(status: 413, body: Data(), connection: connection)
        return
      }

      var head = head
      do {
        if head == nil {
          head = try MCPHTTPRequest.parseHead(requestData, maximumRequestBytes: Self.maximumRequestBytes)
          if let head {
            guard context.receivedHeader() else { context.close(); return }
            guard self.validateRequestHeaders(method: head.method, path: head.path,
              headers: head.headers, connection: connection) else { return }
          }
        }
      } catch MCPHTTPRequest.ParseError.tooLarge {
        self.sendHTTP(status: 413, body: Data(), connection: connection)
        return
      } catch {
        self.sendHTTP(status: 400, body: Data(), connection: connection)
        return
      }
      if let request = head?.request(from: requestData) {
        guard context.finishedReceiving() else { context.close(); return }
        Task { [weak self] in
          await self?.handle(request, connection: connection)
        }
      } else if complete {
        self.sendHTTP(status: 400, body: Data(), connection: connection)
      } else {
        self.receive(on: context, accumulated: requestData, head: head)
      }
    }
  }

  private func validateRequestHeaders(method: String, path: String, headers: [String: String],
                                      connection: NWConnection) -> Bool {
    guard method == "POST", path == "/mcp" else {
      sendHTTP(status: method == "POST" ? 404 : 405, body: Data(), connection: connection)
      return false
    }
    guard originIsAllowed(headers["origin"]) else {
      sendHTTP(status: 403, body: Data(), connection: connection)
      return false
    }
    guard isAuthorized(headers["authorization"]) else {
      sendHTTP(
        status: 401,
        body: Data(),
        extraHeaders: ["WWW-Authenticate": "Bearer"],
        connection: connection
      )
      return false
    }
    return true
  }

  private func handle(_ request: MCPHTTPRequest, connection: NWConnection) async {
    // Recheck after receiving the body in case the token was changed meanwhile.
    guard validateRequestHeaders(method: request.method, path: request.path,
      headers: request.headers, connection: connection) else { return }
    guard let object = try? JSONSerialization.jsonObject(with: request.body),
          let json = object as? [String: Any],
          json["jsonrpc"] as? String == "2.0",
          let method = json["method"] as? String else {
      sendJSON(errorResponse(id: nil, code: -32_700, message: "Parse error"), connection: connection)
      return
    }

    let id = json["id"]
    let parameters = json["params"] as? [String: Any]
    let requestedVersion = request.headers["mcp-protocol-version"]
      ?? ((parameters?["_meta"] as? [String: Any])?["io.modelcontextprotocol/protocolVersion"] as? String)
    let isModernRequest = requestedVersion == Self.protocolVersion || method == "server/discover"

    if let requestedVersion, !Self.supportedProtocolVersions.contains(requestedVersion) {
      sendJSON(
        errorResponse(
          id: id,
          code: -32_022,
          message: "Unsupported protocol version.",
          data: ["requested": requestedVersion, "supported": Self.supportedProtocolVersions]
        ),
        status: 400,
        connection: connection
      )
      return
    }
    if isModernRequest,
       let validationError = validateModernHeaders(
         request.headers,
         method: method,
         parameters: parameters
       ) {
      sendJSON(
        errorResponse(id: id, code: -32_020, message: validationError),
        status: 400,
        connection: connection
      )
      return
    }

    if id == nil {
      sendHTTP(status: 202, body: Data(), connection: connection)
      return
    }

    do {
      let result = try await dispatch(
        method: method,
        parameters: parameters,
        modern: isModernRequest
      )
      sendJSON(
        [
          "jsonrpc": "2.0",
          "id": id ?? NSNull(),
          "result": isModernRequest ? modernResult(result) : result
        ],
        connection: connection
      )
    } catch BorgVRMCPServerError.methodNotFound {
      sendJSON(
        errorResponse(id: id, code: -32_601, message: "Method not found."),
        connection: connection
      )
    } catch {
      sendJSON(
        errorResponse(id: id, code: -32_602, message: error.localizedDescription),
        connection: connection
      )
    }
  }

  private func dispatch(
    method: String,
    parameters: [String: Any]?,
    modern: Bool
  ) async throws -> Any {
    switch method {
      case "server/discover":
        guard modern else { throw BorgVRMCPServerError.methodNotFound(method) }
        return [
          "supportedVersions": Self.supportedProtocolVersions,
          "capabilities": ["tools": ["listChanged": false]],
          "instructions": "Inspect and control the visualization currently open in BorgVR.",
          "ttlMs": 0,
          "cacheScope": "private"
        ]
      case "initialize":
        guard !modern else { throw BorgVRMCPServerError.methodNotFound(method) }
        let requested = ((parameters?["protocolVersion"] as? String).flatMap {
          Self.legacyProtocolVersions.contains($0) ? $0 : nil
        }) ?? Self.legacyProtocolVersions[0]
        return [
          "protocolVersion": requested,
          "capabilities": ["tools": ["listChanged": false]],
          "serverInfo": [
            "name": "BorgVR",
            "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
          ]
        ]
      case "ping":
        return [:]
      case "tools/list":
        var result: [String: Any] = ["tools": toolRouter.toolDefinitions]
        if modern {
          result["ttlMs"] = 0
          result["cacheScope"] = "private"
        }
        return result
      case "tools/call":
        guard let name = parameters?["name"] as? String else {
          throw BorgVRMCPCommandError.invalidArgument("Missing tool name.")
        }
        let arguments = parameters?["arguments"] as? [String: Any] ?? [:]
        do {
          return try await toolRouter.callTool(name: name, arguments: arguments)
        } catch {
          return [
            "content": [["type": "text", "text": error.localizedDescription]],
            "isError": true
          ]
        }
      default:
        throw BorgVRMCPServerError.methodNotFound(method)
    }
  }

}

/// Transport-independent command catalog and dispatch, shared by MCP and the voice agent.
final class BorgVRMCPToolRouter {
  private weak var commandService: (any BorgVRMCPCommandService)?
  @MainActor private lazy var datasetSearch = BorgVRDatasetSearch()

  init(commandService: any BorgVRMCPCommandService) { self.commandService = commandService }

  @MainActor
  func callTool(name: String, arguments: [String: Any], validateContext: (() throws -> Void)? = nil,
                datasetDidBegin: (() throws -> Void)? = nil) async throws -> [String: Any] {
    try validateContext?()
    guard let service = commandService else {
      throw BorgVRMCPCommandError.rendererUnavailable
    }

    switch name {
      case "list_datasets":
        return structuredToolResult(try await service.listDatasets())
      case "search_datasets":
        guard Set(arguments.keys).isSubset(of: ["query", "limit", "cursor"]) else {
          throw BorgVRMCPCommandError.invalidArgument("Use only query, limit and cursor for dataset search.")
        }
        let limit = try arguments["limit"].map { raw -> Int in
          let value = try BorgVRVolumeEditingArguments.number(raw)
          guard value.rounded() == value, (1...20).contains(value) else {
            throw BorgVRMCPCommandError.invalidArgument("limit must be an integer in 1...20.")
          }
          return Int(value)
        } ?? 20
        let result = try await datasetSearch.search(query: try optionalString("query", in: arguments) ?? "",
          limit: limit,
          cursor: try optionalString("cursor", in: arguments), load: { try await service.listDatasets() })
        try validateContext?()
        let text = String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self)
        return ["structuredContent": result, "content": [["type": "text", "text": text]]]
      case "open_dataset":
        try await service.openDataset(id: try string("id", in: arguments), validateContext: {
          try Task.checkCancellation()
          try validateContext?()
        }, didBegin: { try datasetDidBegin?() })
        return structuredToolResult(service.applicationState())
      case "close_dataset":
        try await service.closeDataset()
        return structuredToolResult(service.applicationState())
      case "get_application_state":
        let state = service.applicationState()
        return structuredToolResult(state)
      case "get_window_state":
        return structuredToolResult(try service.windowState())
      case "resize_window":
        return structuredToolResult(try await service.resizeWindow(
          width: windowDimension("width", in: arguments), height: windowDimension("height", in: arguments),
          units: arguments["units"] == nil ? "points" : string("units", in: arguments),
          area: arguments["area"] == nil ? "content" : string("area", in: arguments)))
      case "set_fullscreen":
        guard let enabled = try optionalBool("enabled", in: arguments) else {
          throw BorgVRMCPCommandError.invalidArgument("Provide boolean enabled.")
        }
        return structuredToolResult(try await service.setFullscreen(enabled))
      case "get_histogram_1d", "get_histogram_2d":
        let bins = try arguments["bins"].map { raw -> Int in
          let n = try BorgVRVolumeEditingArguments.number(raw)
          guard (1...256).contains(n), n.rounded() == n else {
            throw BorgVRMCPCommandError.invalidArgument("bins must be an integer in 1...256.")
          }
          return Int(n)
        } ?? BorgVRHistogram2D.resolution
        let histogram = try service.histogram(name == "get_histogram_1d" ? .one : .two,
                                              channel: channel(in: arguments), bins: bins)
        return structuredToolResult(histogram)
      case "get_transfer_function_2d":
        let channel = try channel(in: arguments)
        return structuredToolResult(try BorgVRMCPTransferFunction2D(channel: channel,
          primitives: service.transferFunction2D(channel: channel).primitives))
      case "set_transfer_function_2d":
        let channel = try channel(in: arguments)
        guard let primitives = arguments["primitives"] as? [[String: Any]] else {
          throw BorgVRMCPCommandError.invalidArgument("Provide an array of 2D TF primitives.")
        }
        let changed = try service.setTransferFunction2D(channel: channel, primitives: primitives)
        struct Receipt: Encodable {
          let channel: Int
          let primitiveCount: Int
          let changed: Bool
        }
        return structuredToolResult(Receipt(channel: channel, primitiveCount: primitives.count, changed: changed))
      case "get_transfer_function_mixer":
        return structuredToolResult(try service.transferFunctionMixer(channel: channel(in: arguments)))
      case "set_transfer_function_mixer":
        let channel = try channel(in: arguments)
        let json = try JSONSerialization.data(withJSONObject: arguments.filter { $0.key != "channel" })
        let changed = try service.setTransferFunctionMixer(channel: channel, json: json)
        struct MixerReceipt: Encodable {
          let channel, bandCount: Int
          let changed: Bool
        }
        let count = try service.transferFunctionMixer(channel: channel).count
        return structuredToolResult(MixerReceipt(channel: channel, bandCount: count, changed: changed))
      case "get_transfer_function":
        return structuredToolResult(try service.transferFunction(channel: channel(in: arguments),
                                                                  original: arguments["original"] as? Bool ?? false))
      case "set_transfer_function":
        let channel = try channel(in: arguments)
        guard let rows = arguments["samples"] as? [[NSNumber]], !rows.isEmpty,
              rows.count <= TransferFunction1D.maximumEntryCount,
              rows.allSatisfy({ $0.count == 4 && $0.allSatisfy {
                CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite &&
                  $0.doubleValue.rounded() == $0.doubleValue && (0...255).contains($0.doubleValue)
              } }) else {
          throw BorgVRMCPCommandError.invalidArgument("samples must contain 1...65536 RGBA rows of four integer bytes (0...255).")
        }
        let current = try service.transferFunction(channel: channel)
        let proposed = BorgVRMCPTransferFunction(channel: channel, samples: rows.map { $0.map(\.uint8Value) })
        let samples = try proposed.validatedSamples(count: current.samples.count)
        let changed = samples != (try current.validatedSamples())
        if changed { try service.setTransferFunction(.init(channel: channel, samples: samples)) }
        let actual = changed ? try service.transferFunction(channel: channel) : current
        struct Receipt: Encodable {
          let channel: Int
          let samples: [[UInt8]]
          let changed: Bool
        }
        return structuredToolResult(Receipt(channel: channel, samples: actual.samples, changed: changed))
      case "set_transfer_function_component":
        guard arguments["channel"] != nil else {
          throw BorgVRMCPCommandError.invalidArgument("Provide a zero-based channel.")
        }
        let channel = try channel(in: arguments)
        let component = try BorgVRVolumeEditingArguments.number(arguments["component"])
        guard (0...3).contains(component), component.rounded() == component,
              let rows = arguments["points"] as? [[NSNumber]], !rows.isEmpty,
              rows.count <= TransferFunction1D.maximumEntryCount,
              rows.allSatisfy({ $0.count == 2 && $0.allSatisfy { CFGetTypeID($0) != CFBooleanGetTypeID() } }) else {
          throw BorgVRMCPCommandError.invalidArgument("Provide a component in 0...3 and [position, value] point pairs.")
        }
        let result = try service.setTransferFunctionComponent(channel: channel, component: Int(component),
          points: rows.map { $0.map(\.doubleValue) })
        struct Receipt: Encodable {
          let channel: Int
          let component: Int
          let pointCount: Int
          let sampleCount: Int
          let changed: Bool
        }
        return structuredToolResult(Receipt(channel: channel, component: Int(component),
          pointCount: rows.count, sampleCount: result.sampleCount, changed: result.changed))
      case "load_transfer_function":
        let channel = try channel(in: arguments)
        let url = try fileURL("input_path", in: arguments)
        try service.loadTransferFunction(channel: channel, from: url)
        if url.pathExtension.lowercased() == "tf2d" {
          return structuredToolResult(try BorgVRMCPTransferFunction2D(channel: channel,
            primitives: service.transferFunction2D(channel: channel).primitives))
        }
        return structuredToolResult(try service.transferFunction(channel: channel))
      case "save_transfer_function":
        let url = try fileURL("output_path", in: arguments)
        try service.saveTransferFunction(channel: channel(in: arguments), to: url,
          overwrite: optionalBool("overwrite", in: arguments) ?? false)
        return structuredToolResult(["outputPath": url.path])
      case "get_background":
        return structuredToolResult(service.background())
      case "set_background":
        var value = service.background()
        value.mode = try string("mode", in: arguments)
        if arguments["primary"] != nil {
          guard let color = try optionalVector4("primary", in: arguments) else {
            throw BorgVRMCPCommandError.invalidArgument("primary must be an RGBA array.")
          }
          value.primary = color.mcpArray
        }
        if arguments["secondary"] != nil {
          guard let color = try optionalVector4("secondary", in: arguments) else {
            throw BorgVRMCPCommandError.invalidArgument("secondary must be an RGBA array.")
          }
          value.secondary = color.mcpArray
        }
        try service.setBackground(value)
        return structuredToolResult(service.background())
      case "save_visualization_state":
        let url = try fileURL("output_path", in: arguments)
        try service.saveVisualizationState(to: url, overwrite: optionalBool("overwrite", in: arguments) ?? false)
        return structuredToolResult(["outputPath": url.path])
      case "load_visualization_state":
        try service.loadVisualizationState(from: fileURL("input_path", in: arguments))
        return structuredToolResult(service.applicationState())
      case "save_settings":
        let url = try fileURL("output_path", in: arguments)
        try service.saveSettings(to: url,
          includeCredentials: optionalBool("include_credentials", in: arguments) ?? false,
          overwrite: optionalBool("overwrite", in: arguments) ?? false)
        return structuredToolResult(["outputPath": url.path])
      case "start_command_recording":
        guard let executor = service.commandExecutor else {
          throw BorgVRMCPCommandError.unsupported("Command recording is unavailable.")
        }
        guard !executor.isCommandRecording else {
          throw BorgVRMCPCommandError.invalidArgument("A command recording is already active.")
        }
        executor.startCommandRecording()
        guard executor.isCommandRecording else { throw BorgVRVolumeEditingCommandError.busy }
        try await executor.waitForRecordingPreparation()
        return structuredToolResult(["recording": true])
      case "stop_command_recording":
        guard let executor = service.commandExecutor else {
          throw BorgVRMCPCommandError.unsupported("Command recording is unavailable.")
        }
        try await executor.finishCommandRecording()
        let script = try executor.recordedGSCScript()
        if arguments["output_path"] != nil {
          let url = try fileURL("output_path", in: arguments)
          try BorgVRAutomationFile.write(Data((script + "\n").utf8), to: url,
            overwrite: optionalBool("overwrite", in: arguments) ?? false)
        }
        return structuredToolResult(MCPCommandRecordingResult(recording: false, gsc: script))
      case "replay_command_recording":
        guard try optionalBool("confirm", in: arguments) == true else {
          throw BorgVRMCPCommandError.invalidArgument("Replaying a recording requires confirm:true. Only replay trusted recordings; they can change datasets and write files.")
        }
        let data = try BorgVRAutomationFile.read(fileURL("input_path", in: arguments),
          maximumBytes: BorgVRRecordedGSC.maximumFileBytes)
        try await service.replayCommandRecording(data)
        return structuredToolResult(service.applicationState())
      case "load_settings":
        try service.loadSettings(from: fileURL("input_path", in: arguments))
        return structuredToolResult(["status": "Settings restored; MCP connection settings preserved."])
      case "reset_settings":
        guard try optionalBool("confirm", in: arguments) == true else {
          throw BorgVRMCPCommandError.invalidArgument("Resetting settings requires confirm: true. Save a backup first.")
        }
        try service.resetSettings()
        return structuredToolResult(["status": "Defaults restored; MCP connection settings preserved."])
      case "get_volume_edit_state":
        return structuredToolResult(service.volumeEditing.volumeEditingState())
      case "select_edit_state":
        let value = try string("id", in: arguments)
        let id = value == "original" ? nil : UUID(uuidString: value)
        guard value == "original" || id != nil else { throw BorgVRMCPCommandError.invalidArgument("id must be a UUID or original.") }
        try await service.volumeEditing.selectState(id)
        return structuredToolResult(service.volumeEditing.volumeEditingState())
      case "create_edit_state":
        let name = try optionalString("name", in: arguments) ?? ""
        let duplicate = try BorgVRVolumeEditingArguments.boolean(arguments["duplicate"]) ?? false
        try await service.volumeEditing.duplicateState(name: name, empty: !duplicate, validateContext: validateContext)
        return structuredToolResult(service.volumeEditing.volumeEditingState())
      case "rename_edit_state":
        try service.volumeEditing.renameState(uuid("id", in: arguments), name: string("name", in: arguments))
        return structuredToolResult(service.volumeEditing.volumeEditingState())
      case "delete_edit_state":
        guard try BorgVRVolumeEditingArguments.boolean(arguments["confirm"]) == true else {
          throw BorgVRMCPCommandError.invalidArgument("Deleting an edit state requires confirm: true.")
        }
        try service.volumeEditing.deleteState(uuid("id", in: arguments))
        return structuredToolResult(service.volumeEditing.volumeEditingState())
      case "configure_volume_brush":
        let mode = try optionalString("mode", in: arguments).map(BorgVRVolumeEditingArguments.mode)
        let radius = try arguments["radius_fraction"].map { try BorgVRVolumeEditingArguments.number($0) }
        let projection = try BorgVRVolumeEditingArguments.boolean(arguments["project_onto_volume"])
        let activate = try BorgVRVolumeEditingArguments.boolean(arguments["activate"]) ?? false
        if let channels = arguments["channels"] {
          try service.volumeEditing.setVolumeBrushChannels(BorgVRVolumeEditingArguments.channels(channels))
        }
        try service.volumeEditing.configureVolumeBrush(mode: mode, radiusFraction: radius, projectsOntoVolume: projection)
        if activate { service.activateVolumeEditing() }
        return structuredToolResult(service.volumeEditing.volumeEditingState())
      case "edit_volume":
        let mode = try BorgVRVolumeEditingArguments.mode(string("mode", in: arguments))
        let samples = try BorgVRVolumeEditingArguments.samples(arguments["samples"])
        try await service.volumeEditing.editVolume(mode: mode, samples: samples, validateContext: validateContext)
        return structuredToolResult(service.volumeEditing.volumeEditingState())
      case "discard_volume_edits":
        guard try BorgVRVolumeEditingArguments.boolean(arguments["confirm"]) == true else {
          throw BorgVRMCPCommandError.invalidArgument("Discarding all edits requires confirm: true.")
        }
        try await service.volumeEditing.discardVolumeEdits()
        return structuredToolResult(service.volumeEditing.volumeEditingState())
      case "wait_volume_edits":
        let timeout = try arguments["timeout_seconds"].map { try BorgVRVolumeEditingArguments.number($0) } ?? 30
        try await service.volumeEditing.waitForVolumeEdits(timeout: timeout)
        return structuredToolResult(service.volumeEditing.volumeEditingState())
      case "prepare_volume_edits":
        try await service.volumeEditing.prepareVolumeEdits()
        return structuredToolResult(service.volumeEditing.volumeEditingState())
      case "export_edited_dataset":
        let path = try string("output_path", in: arguments)
        guard NSString(string: path).isAbsolutePath else {
          throw BorgVRMCPCommandError.invalidArgument("output_path must be an absolute .data file path on this device.")
        }
        let job = try service.volumeEditing.startVolumeExport(to: URL(fileURLWithPath: path),
          name: optionalString("name", in: arguments), description: optionalString("description", in: arguments))
        return structuredToolResult(job)
      case "cancel_volume_export":
        try service.volumeEditing.cancelVolumeExport(id: uuid("id", in: arguments))
        return structuredToolResult(service.volumeEditing.volumeEditingState())
      case "set_render_mode":
        let mode = try string("mode", in: arguments)
        try service.setRenderMode(mode)
        return structuredToolResult(service.applicationState())
      case "set_brick_visualization":
        try service.setBrickVisualization(
          enabled: optionalBool("enabled", in: arguments),
          resident: optionalBool("resident", in: arguments),
          empty: optionalBool("empty", in: arguments),
          missing: optionalBool("missing", in: arguments)
        )
        return structuredToolResult(service.applicationState())
      case "set_render_optimizations":
        try service.setRenderOptimizations(
          subbrickSkipping: optionalBool("subbrick_skipping", in: arguments),
          opacityAdaptiveSampling: optionalBool("opacity_adaptive_sampling", in: arguments),
          alphaEpsilon: optionalFloat("alpha_epsilon", in: arguments)
        )
        return structuredToolResult(service.applicationState())
      case "set_bounding_box":
        guard let visible = try BorgVRVolumeEditingArguments.boolean(arguments["visible"]) else {
          throw BorgVRMCPCommandError.invalidArgument("Provide a visible boolean.")
        }
        try service.setBoundingBox(visible: visible)
        return structuredToolResult(service.applicationState())
      case "set_screen_projection":
        let fieldOfView = try arguments["field_of_view_degrees"].map {
          try BorgVRVolumeEditingArguments.number($0)
        }
        let parallel = try BorgVRVolumeEditingArguments.boolean(arguments["parallel"])
        guard fieldOfView != nil || parallel != nil,
              fieldOfView.map({ (10...120).contains($0) }) ?? true else {
          throw BorgVRMCPCommandError.invalidArgument(
            "Provide field_of_view_degrees from 10 through 120 and/or a parallel boolean."
          )
        }
        try service.setScreenProjection(fieldOfView: fieldOfView.map { Float($0) }, parallel: parallel)
        return structuredToolResult(service.applicationState())
      case "zoom_to_fit":
        guard try service.zoomToFit() else {
          let reason = "Cannot fit the dataset without a valid dataset and view projection."
          return ["content": [["type": "text", "text": reason]], "structuredContent": ["not_applied": true, "reason": reason]]
        }
        return structuredToolResult(service.applicationState())
      case "set_transform":
        let rotation = try optionalVector4("rotation", in: arguments)
        let translation = try optionalVector3("translation", in: arguments)
        let scale = try optionalVector3("scale", in: arguments)
        try service.setTransform(rotation: rotation, translation: translation, scale: scale)
        return structuredToolResult(service.applicationState())
      case "rotate_view":
        let axis = try vector3("axis", in: arguments)
        let degrees = try float("degrees", in: arguments)
        try service.rotate(axis: axis, degrees: degrees)
        return structuredToolResult(service.applicationState())
      case "set_iso_value":
        try service.setNormalizedIsoValue(try float("value", in: arguments))
        return structuredToolResult(service.applicationState())
      case "set_clipping":
        let minimum = try vector3("minimum", in: arguments)
        let maximum = try vector3("maximum", in: arguments)
        try service.setClipping(minimum: minimum, maximum: maximum)
        return structuredToolResult(service.applicationState())
      case "set_lighting":
        try service.setLighting(
          direction: try optionalVector3("direction", in: arguments),
          ambient: try optionalVector3("ambient", in: arguments),
          diffuse: try optionalVector3("diffuse", in: arguments),
          specular: try optionalVector3("specular", in: arguments)
        )
        return structuredToolResult(service.applicationState())
      case "set_annotation_visibility":
        try service.setAnnotationVisibility(
          objects: try optionalBool("objects", in: arguments),
          measurements: try optionalBool("measurements", in: arguments)
        )
        return structuredToolResult(service.applicationState())
      case "list_mesh_assets":
        return structuredToolResult(service.listMeshAssets())
      case "list_objects":
        return structuredToolResult(service.listObjects())
      case "upsert_sphere_marker":
        let id = try optionalUUID("id", in: arguments) ?? UUID()
        let showsDirection = try optionalBool("shows_direction", in: arguments) ?? false
        let directionOrigin = try optionalVector3("direction_origin", in: arguments)
        guard !showsDirection || directionOrigin != nil else {
          throw BorgVRMCPCommandError.invalidArgument(
            "Argument 'direction_origin' is required when 'shows_direction' is true."
          )
        }
        let state = BorgVRMarkerCommandState(
          id: id,
          name: try optionalString("name", in: arguments) ?? "Marker",
          kind: .sphere,
          color: try optionalVector4("color", in: arguments) ?? SIMD4<Float>(1, 1, 1, 1),
          points: [BorgVRMarkerPointCommandState(
            position: try vector3("position", in: arguments),
            radius: try optionalFloat("radius", in: arguments) ?? VolumeMarkerRadius.sphereDefault
          )],
          directionOrigin: directionOrigin,
          showsDirection: showsDirection
        )
        let object = BorgVRObjectCommandState.marker(state)
        try service.upsertObject(object)
        return structuredToolResult(object)
      case "upsert_stroke_marker":
        let points = try markerPoints("points", in: arguments)
        let state = BorgVRMarkerCommandState(
          id: try optionalUUID("id", in: arguments) ?? UUID(),
          name: try optionalString("name", in: arguments) ?? "Stroke",
          kind: .stroke,
          color: try optionalVector4("color", in: arguments) ?? SIMD4<Float>(1, 1, 1, 1),
          points: points,
          directionOrigin: nil,
          showsDirection: false
        )
        let object = BorgVRObjectCommandState.marker(state)
        try service.upsertObject(object)
        return structuredToolResult(object)
      case "upsert_mesh_instance":
        let state = BorgVRMeshInstanceCommandState(
          id: try optionalUUID("id", in: arguments) ?? UUID(),
          assetID: try uuid("asset_id", in: arguments),
          name: try optionalString("name", in: arguments) ?? "Object",
          translationMeters: try optionalVector3("translation_meters", in: arguments) ?? .zero,
          rotation: try optionalVector4("rotation", in: arguments) ?? SIMD4<Float>(0, 0, 0, 1),
          scale: try optionalVector3("scale", in: arguments) ?? .one,
          isVisible: try optionalBool("visible", in: arguments) ?? true
        )
        let object = BorgVRObjectCommandState.mesh(state)
        try service.upsertObject(object)
        return structuredToolResult(object)
      case "remove_object":
        try service.removeObject(id: try uuid("id", in: arguments))
        return structuredToolResult(service.listObjects())
      case "clear_objects":
        try service.clearObjects()
        return structuredToolResult(service.listObjects())
      case "list_measurements":
        return structuredToolResult(service.listMeasurements())
      case "upsert_measurement":
        let rawKind = try string("kind", in: arguments)
        guard let kind = VolumeMeasurementKind(rawValue: rawKind) else {
          throw BorgVRMCPCommandError.invalidArgument("Unknown measurement kind.")
        }
        let state = BorgVRMeasurementCommandState(
          id: try optionalUUID("id", in: arguments) ?? UUID(),
          name: try optionalString("name", in: arguments) ?? "Measurement",
          kind: kind,
          points: try measurementPoints("points", in: arguments)
        )
        try service.upsertMeasurement(state)
        return structuredToolResult(state)
      case "remove_measurement":
        try service.removeMeasurement(id: try uuid("id", in: arguments))
        return structuredToolResult(service.listMeasurements())
      case "clear_measurements":
        try service.clearMeasurements()
        return structuredToolResult(service.listMeasurements())
      case "clear_annotations":
        guard try optionalBool("confirm", in: arguments) == true else {
          throw BorgVRMCPCommandError.invalidArgument("Explicit confirm: true is required to clear annotations.")
        }
        let scope = try optionalString("scope", in: arguments) ?? "all"
        guard ["all", "markers", "measurements"].contains(scope) else {
          throw BorgVRMCPCommandError.invalidArgument("Use scope all, markers or measurements.")
        }
        if scope != "measurements" {
          let markers = service.listObjects().compactMap { object -> UUID? in
            if case .marker(let marker) = object { return marker.id }
            return nil
          }
          for id in markers { try service.removeObject(id: id) }
        }
        if scope != "markers" { try service.clearMeasurements() }
        return structuredToolResult(service.applicationState())
      case "reset_state":
        let rawScope = arguments["scope"] as? String ?? BorgVRMCPResetScope.all.rawValue
        guard let scope = BorgVRMCPResetScope(rawValue: rawScope) else {
          throw BorgVRMCPCommandError.invalidArgument("Unknown reset scope.")
        }
        try service.reset(scope)
        return structuredToolResult(service.applicationState())
      case "wait_until_rendered":
        let state = service.applicationState()
        let frame = (arguments["after_frame"] as? NSNumber)?.uint64Value ?? state.completedFrame
        let timeout = min(max((arguments["timeout_seconds"] as? NSNumber)?.doubleValue ?? 10, 0.1), 120)
        try await service.waitUntilRendered(after: frame, timeout: timeout)
        return structuredToolResult(service.applicationState())
      case "export_isosurface":
        let path = try string("output_path", in: arguments)
        guard NSString(string: path).isAbsolutePath else {
          throw BorgVRMCPCommandError.invalidArgument(
            "Argument 'output_path' must be an absolute path on the BorgVR host."
          )
        }
        let normalizedIsoValue = try optionalFloat("normalized_iso_value", in: arguments)
        return structuredToolResult(
          try await service.exportIsoSurface(
            to: URL(fileURLWithPath: path),
            normalizedIsoValue: normalizedIsoValue
          )
        )
      case "capture_screenshot":
        let includeAlpha = try optionalBool("include_alpha", in: arguments) ?? true
        let maxWidth = try optionalInteger("max_width", in: arguments)
        let outputURL = try arguments["output_path"].map { _ in try fileURL("output_path", in: arguments) }
        let image = try await service.captureScreenshot(to: outputURL, includeAlpha: includeAlpha,
          overwrite: optionalBool("overwrite", in: arguments) ?? false, maxWidth: maxWidth)
        var metadata: [String: Any] = [
          "width": image.width,
          "height": image.height,
          "renderedFrame": image.renderedFrame,
          "includesAlpha": includeAlpha,
          "outputPath": outputURL?.path ?? ""
        ]
        if let id = image.screenshotID { metadata["screenshotId"] = id.uuidString }
        return [
          "content": [
            [
              "type": "image",
              "data": image.pngData.base64EncodedString(),
              "mimeType": "image/png"
            ]
          ],
          "structuredContent": metadata
        ]
      case "capture_extended_screenshot":
        let includeAlpha = try optionalBool("include_alpha", in: arguments) ?? true
        let outputURL = try arguments["output_path"].map { _ in try fileURL("output_path", in: arguments) }
        let capture = try await service.captureExtendedScreenshot(to: outputURL, includeAlpha: includeAlpha,
          overwrite: optionalBool("overwrite", in: arguments) ?? false)
        let metadata: [String: Any] = [
          "width": capture.image.width, "height": capture.image.height,
          "renderedFrame": capture.image.renderedFrame, "screenshotId": capture.id.uuidString,
          "includesAlpha": includeAlpha, "outputPath": outputURL?.path ?? "", "format": "BVRPOS1"
        ]
        let content: [[String: Any]]
        if let archive = capture.archive {
          content = [["type": "resource", "resource": [
            "uri": "borgvr://screenshots/\(capture.id.uuidString).borgvrcapture",
            "mimeType": "application/octet-stream", "blob": archive.base64EncodedString()
          ]]]
        } else {
          content = [["type": "text", "text": "Extended screenshot saved."]]
        }
        return ["content": content, "structuredContent": metadata]
      case "focus_at", "rotate_around_point":
        let id = try uuid("screenshot_id", in: arguments)
        let x = try BorgVRVolumeEditingArguments.number(arguments["x"])
        let y = try BorgVRVolumeEditingArguments.number(arguments["y"])
        guard (0...1).contains(x), (0...1).contains(y) else {
          throw BorgVRMCPCommandError.invalidArgument("Expected normalized x and y from 0 to 1.")
        }
        func rejected(_ reason: String) -> [String: Any] {
          ["content": [["type": "text", "text": reason]], "structuredContent": ["not_applied": true, "reason": reason]]
        }
        guard let positions = service.screenshotPositions(id: id) else {
          return rejected("Screenshot expired. Capture a fresh screenshot before picking a point.")
        }
        let focusing = name == "focus_at"
        guard let point = positions.position(x: x, y: y, forFocus: focusing) else {
          if focusing { return rejected("No usable depth at or near that pixel. Choose a point closer to the visible target.") }
          return rejected("No visible volume at that pixel. Choose a point on the visible target.")
        }
        if !focusing {
          let degrees = try BorgVRVolumeEditingArguments.number(arguments["degrees"])
          guard degrees.isFinite else {
            throw BorgVRMCPCommandError.invalidArgument("Expected a finite angle in degrees.")
          }
          guard try service.rotate(around: point, degrees: Float(degrees.truncatingRemainder(dividingBy: 360))) else {
            return rejected("View direction unavailable. Capture a fresh screenshot before rotating.")
          }
        } else {
          let zoom = try BorgVRVolumeEditingArguments.number(arguments["zoom"] ?? 2)
          guard (1...8).contains(zoom) else {
            throw BorgVRMCPCommandError.invalidArgument("Expected a relative zoom from 1 to 8.")
          }
          guard try service.focus(on: point, zoom: Float(zoom)) else {
            return rejected("Focus unavailable. Check the current render before retrying.")
          }
        }
        return structuredToolResult(service.applicationState())
      case "pick_screenshot_positions":
        let id = try uuid("screenshot_id", in: arguments)
        guard let samples = arguments["points"] as? [[String: Any]], (1...64).contains(samples.count) else {
          throw BorgVRMCPCommandError.invalidArgument("Expected 1 to 64 screenshot points.")
        }
        let points = try samples.map { sample -> (Double, Double) in
          let x = try BorgVRVolumeEditingArguments.number(sample["x"])
          let y = try BorgVRVolumeEditingArguments.number(sample["y"])
          guard Set(sample.keys) == ["x", "y"], (0...1).contains(x), (0...1).contains(y) else {
            throw BorgVRMCPCommandError.invalidArgument("Screenshot points require x and y in 0...1.")
          }
          return (x, y)
        }
        guard let positions = service.screenshotPositions(id: id) else {
          return structuredToolResult(ScreenshotPositionResult(available: false, positions: []))
        }
        return structuredToolResult(ScreenshotPositionResult(available: true, positions: points.map { x, y in
          positions.position(x: x, y: y)?.mcpArray
        }))
      default:
        throw BorgVRMCPServerError.unknownTool(name)
    }
  }

  var toolDefinitions: [[String: Any]] {
    let vector3: [String: Any] = [
      "type": "array", "items": ["type": "number"], "minItems": 3, "maxItems": 3
    ]
    let vector4: [String: Any] = [
      "type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4
    ]
    let markerPoint: [String: Any] = [
      "type": "object",
      "properties": [
        "position": vector3,
        "radius": ["type": "number"]
      ],
      "required": ["position", "radius"],
      "additionalProperties": false
    ]
    let measurementPoint: [String: Any] = [
      "type": "object",
      "properties": [
        "id": ["type": "string"],
        "position": vector3
      ],
      "required": ["position"],
      "additionalProperties": false
    ]
    return [
      tool(
        "list_datasets",
        "List available datasets with their complete volume metadata and known sources."
      ),
      tool("search_datasets", "Search available catalog metadata, not image contents. All whitespace-separated terms must match; case and accents are ignored. Use translated terms/synonyms in separate searches as needed. Empty query lists candidates. Results include bounded evidence and opaque five-minute pagination cursors; do not invent IDs. Source completeness is not verified.",
        properties: ["query": ["type": "string", "maxLength": 256],
                     "limit": ["type": "integer", "minimum": 1, "maximum": 20],
                     "cursor": ["type": "string", "maxLength": 128]]),
      tool(
        "open_dataset",
        "Open a dataset from the catalog by its stable ID.",
        properties: ["id": ["type": "string"]],
        required: ["id"]
      ),
      tool("close_dataset", "Close the current dataset and return to dataset selection."),
      tool("get_application_state", "Return the active dataset and visualization state."),
      tool("get_volume_edit_state", "Return local brush settings, edit status, pending brick count, and the latest export job with progress and status."),
      tool("select_edit_state", "Select a saved edit state UUID, or original. Available states and activeStateID are in get_volume_edit_state.savedStates. Not allowed during SharePlay.",
        properties: ["id": ["type": "string"]], required: ["id"]),
      tool("create_edit_state", "Create and select an empty edit state, or duplicate the current state when duplicate is true. Optional name; not allowed during SharePlay.",
        properties: ["name": ["type": "string"], "duplicate": ["type": "boolean"]]),
      tool("rename_edit_state", "Rename a personal saved edit state by UUID. Not allowed during SharePlay.",
        properties: ["id": ["type": "string"], "name": ["type": "string"]], required: ["id", "name"]),
      tool("delete_edit_state", "Delete one INACTIVE personal edit state and its cache; original and other states remain intact. Not allowed during SharePlay; requires confirm: true.",
        properties: ["id": ["type": "string"], "confirm": ["type": "boolean", "enum": [true]]], required: ["id", "confirm"]),
      tool("configure_volume_brush", "Configure the interactive brush. activate selects the Edit hand/mouse/touch mode, not Muse/PSVR modes; default false.", properties: [
        "mode": ["type": "string", "enum": ["erase", "restore"]],
        "channels": ["oneOf": [["type": "string", "enum": ["all"]],
          ["type": "array", "minItems": 1, "maxItems": BORGVRMetaData.maximumComponentCount,
            "uniqueItems": true, "items": ["type": "integer", "minimum": 1]]],
          "description": "All or one-based channel numbers. Applies to interactive and edit_volume operations; defaults to all on dataset opening."],
        "radius_fraction": ["type": "number", "minimum": BorgVRVolumeBrushLimits.radiusFraction.lowerBound,
          "maximum": BorgVRVolumeBrushLimits.radiusFraction.upperBound],
        "project_onto_volume": ["type": "boolean"], "activate": ["type": "boolean"]
      ]),
      tool("edit_volume", "Apply spherical erase/restore samples to the active edit state using the channels from configure_volume_brush; synchronized when in SharePlay. Coordinates and radius are meters from the volume minimum corner, independent of view, interactive radius, and projection. Returns when committed; brick jobs may still run. No interpolation between samples.", properties: [
        "mode": ["type": "string", "enum": ["erase", "restore"]],
        "samples": ["type": "array", "minItems": 1, "maxItems": BorgVRVolumeBrushLimits.maximumSampleCount,
          "items": ["type": "object", "properties": ["center_meters": vector3,
            "radius_meters": ["type": "number", "exclusiveMinimum": 0]],
            "required": ["center_meters", "radius_meters"], "additionalProperties": false]]
      ], required: ["mode", "samples"]),
      tool("discard_volume_edits", "Clear all edits in the active state, preserving original and other states. During SharePlay this restores the shared state for everyone. Requires explicit confirmation.",
        properties: ["confirm": ["type": "boolean", "enum": [true]]], required: ["confirm"]),
      tool("wait_volume_edits", "Wait for local background brick updates; default timeout 30 seconds. May time out for unavailable remote bricks.",
        properties: ["timeout_seconds": ["type": "number", "exclusiveMinimum": 0, "maximum": 86400]]),
      tool("prepare_volume_edits", "Finish pending edit bricks with foreground priority, exact bottom-up rebuilding and Metal acceleration when available. Waits for persistence; cancellable without losing edits.", properties: [:]),
      tool("export_edited_dataset", "Start an asynchronous local .data export of the original plus current edits. Preserves source compression; original unchanged; existing destination refused. Poll get_volume_edit_state, cancel with cancel_volume_export. Paths refer to the app device and must be sandbox-accessible.", properties: [
        "output_path": ["type": "string"], "name": ["type": "string"], "description": ["type": "string"]
      ], required: ["output_path"]),
      tool("cancel_volume_export", "Cancel the export with this job UUID, never a different job. Partial output is removed; recorded edits remain.",
        properties: ["id": ["type": "string"]], required: ["id"]),
      tool("set_render_mode", "Select transfer-function, lit transfer-function, or isovalue rendering.", properties: [
        "mode": ["type": "string", "enum": ["transfer_function", "transfer_function_lighting", "transfer_function_2d", "transfer_function_2d_lighting", "isovalue"]]
      ], required: ["mode"]),
      tool("set_brick_visualization", "Enable brick diagnosis or set its local type filters without changing traversal or requesting bricks. Resident regions are red, empty/skipped regions green, missing/fallback regions blue. Any nonempty subset is accepted; omitted fields stay unchanged. Also applies to subblocks. Recorded as GSC when recording is active.", properties: [
        "enabled": ["type": "boolean"], "resident": ["type": "boolean"],
        "empty": ["type": "boolean"], "missing": ["type": "boolean"]
      ]),
      tool("set_render_optimizations", "Set local rendering optimizations. Accepts any nonempty subset; omitted fields stay unchanged. Alpha epsilon affects TF empty-space classification, not the TF itself or ISO. These settings persist and are recorded as GSC when recording is active.", properties: [
        "subbrick_skipping": ["type": "boolean"],
        "opacity_adaptive_sampling": ["type": "boolean"],
        "alpha_epsilon": ["type": "number", "minimum": 0, "maximum": 1]
      ]),
      tool("set_bounding_box", "Show or hide the complete dataset bounding box. Local, persistent, and recorded as GSC; independent of clipping and annotation visibility.", properties: [
        "visible": ["type": "boolean"]
      ], required: ["visible"]),
      tool("set_screen_projection", "Set the local macOS/iOS camera projection. Supply field_of_view_degrees and/or parallel; omitted fields stay unchanged. The field of view also controls equivalent framing in parallel projection. Persists per device, is not synchronized through SharePlay, and is recorded as GSC when recording is active. Unsupported on visionOS.", properties: [
        "field_of_view_degrees": ["type": "number", "minimum": 10, "maximum": 120],
        "parallel": ["type": "boolean"]
      ]),
      tool("zoom_to_fit", "Center the whole dataset and fit its bounding box to the current view. Keeps rotation, clipping and rendering unchanged. No screenshot needed."),
      tool("set_transform", "Set any subset of the current model/view transform.", properties: [
        "rotation": vector4, "translation": vector3, "scale": vector3
      ]),
      tool("rotate_view", "Rotate the current model/view by an axis-angle delta.", properties: [
        "axis": vector3, "degrees": ["type": "number"]
      ], required: ["axis", "degrees"]),
      tool("set_iso_value", "Set the normalized isovalue in the range zero to one.", properties: [
        "value": ["type": "number", "minimum": 0, "maximum": 1]
      ], required: ["value"]),
      tool("set_clipping", "Set normalized minimum and maximum clipping bounds.", properties: [
        "minimum": vector3, "maximum": vector3
      ], required: ["minimum", "maximum"]),
      tool("set_lighting", "Set any subset of light direction and RGB light colors.", properties: [
        "direction": vector3, "ambient": vector3, "diffuse": vector3, "specular": vector3
      ]),
      tool(
        "set_annotation_visibility",
        "Show or hide object annotations (markers, strokes, and placed meshes) or the complete measurement visualization (points, lines, surfaces, and labels) without deleting them.",
        properties: [
          "objects": ["type": "boolean"],
          "measurements": ["type": "boolean"]
        ]
      ),
      tool(
        "list_mesh_assets",
        "List mesh assets that can be instantiated as opaque objects."
      ),
      tool(
        "list_objects",
        "List sphere markers, stroke markers, and placed mesh instances."
      ),
      tool(
        "upsert_sphere_marker",
        "Create or replace a sphere marker. Positions and radii use normalized volume coordinates.",
        properties: [
          "id": ["type": "string"],
          "name": ["type": "string"],
          "position": vector3,
          "radius": ["type": "number"],
          "color": vector4,
          "direction_origin": vector3,
          "shows_direction": ["type": "boolean"]
        ],
        required: ["position"]
      ),
      tool(
        "upsert_stroke_marker",
        "Create or replace a stroke marker from normalized volume points.",
        properties: [
          "id": ["type": "string"],
          "name": ["type": "string"],
          "color": vector4,
          "points": [
            "type": "array", "items": markerPoint, "minItems": 1,
            "maxItems": VolumeMarker.maximumInteractiveStrokePointCount
          ]
        ],
        required: ["points"]
      ),
      tool(
        "upsert_mesh_instance",
        "Create or replace an instance of a listed mesh asset. Translation is in meters.",
        properties: [
          "id": ["type": "string"],
          "asset_id": ["type": "string"],
          "name": ["type": "string"],
          "translation_meters": vector3,
          "rotation": vector4,
          "scale": vector3,
          "visible": ["type": "boolean"]
        ],
        required: ["asset_id"]
      ),
      tool(
        "remove_object",
        "Remove one sphere marker, stroke marker, or mesh instance by UUID.",
        properties: ["id": ["type": "string"]],
        required: ["id"]
      ),
      tool("clear_objects", "Remove all sphere markers, strokes, and mesh instances."),
      tool("list_measurements", "List all length, area, and volume measurements."),
      tool(
        "upsert_measurement",
        "Create or replace a measurement from normalized volume points.",
        properties: [
          "id": ["type": "string"],
          "name": ["type": "string"],
          "kind": ["type": "string", "enum": ["length", "area", "volume"]],
          "points": [
            "type": "array", "items": measurementPoint,
            "maxItems": BorgVRMeasurementFormat.maximumPointCount
          ]
        ],
        required: ["kind", "points"]
      ),
      tool(
        "remove_measurement",
        "Remove one measurement by UUID.",
        properties: ["id": ["type": "string"]],
        required: ["id"]
      ),
      tool("clear_measurements", "Remove all measurements."),
      tool("clear_annotations", "Remove all markers and/or measurements in the current dataset, preserving placed meshes. Requires explicit confirmation. The native AI client additionally requires a fresh local human approval; a model-supplied confirm flag is not human approval.", properties: [
        "scope": ["type": "string", "enum": ["all", "markers", "measurements"]],
        "confirm": ["type": "boolean", "enum": [true]]
      ], required: ["confirm"]),
      tool("reset_state", "Reset a visualization state group.", properties: [
        "scope": ["type": "string", "enum": BorgVRMCPResetScope.allCases.map(\.rawValue)]
      ]),
      tool("wait_until_rendered", "Wait for a frame newer than the supplied frame number.", properties: [
        "after_frame": ["type": "integer", "minimum": 0],
        "timeout_seconds": ["type": "number", "minimum": 0.1, "maximum": 120]
      ]),
      tool(
        "export_isosurface",
        "Extract the current dataset as an OBJ isosurface using the supplied or current normalized isovalue. The output path is an absolute path on the BorgVR host.",
        properties: [
          "output_path": ["type": "string"],
          "normalized_iso_value": ["type": "number", "minimum": 0, "maximum": 1]
        ],
        required: ["output_path"]
      ),
      tool("get_window_state", "macOS only: inspect the BorgVR main window (not a detached panel), including content/frame sizes, backing pixels, display scale and fullscreen/transition state."),
      tool("resize_window", "macOS only: resize the main window and return actual dimensions. Units default to logical points; pixels uses the current display scale. Area defaults to content; frame includes window decoration. Exits fullscreen first and waits for AppKit's completion. Window minimum/maximum sizes apply; backing dimensions are capped at 16384 pixels per axis.", properties: [
        "width": ["type": "integer", "minimum": 1, "maximum": 16384],
        "height": ["type": "integer", "minimum": 1, "maximum": 16384],
        "units": ["type": "string", "enum": ["points", "pixels"], "default": "points"],
        "area": ["type": "string", "enum": ["content", "frame"], "default": "content"]
      ], required: ["width", "height"]),
      tool("set_fullscreen", "macOS only: explicitly enter (enabled:true) or leave (enabled:false) native fullscreen for the main window. Idempotent; waits for AppKit's completion, not a fixed delay. A concurrent transition or open sheet is reported as an error.",
        properties: ["enabled": ["type": "boolean"]], required: ["enabled"]),
      tool("get_histogram_1d", "Read global voxel counts by increasing normalized scalar value, summed over gradients for the current edit state. Not screen pixels. available=false and empty counts if absent or updating.", properties: histogramProperties),
      tool("get_histogram_2d", "Read global voxel counts by normalized scalar value X and gradient magnitude Y for the current edit state. Flat counts[y * valueBins + x], low gradient first. available=false and empty counts if absent or updating.", properties: histogramProperties),
      tool("get_transfer_function_2d", "Read one channel's editable 2D TF primitives, independent of the current render mode.", properties: ["channel": channelSchema]),
      tool("set_transfer_function_2d", TransferFunction2D.primitiveListDescription
        + " Does not switch render mode: use transfer_function_2d or transfer_function_2d_lighting to display it.",
        properties: ["channel": channelSchema, "primitives": TransferFunction2D.primitiveListSchema],
        required: ["primitives"]),
      tool("get_transfer_function_mixer", "Read editable 1D intensity bands and include_original for a scalar channel. Empty bands mean no active mixer; use get_transfer_function for the underlying RGBA curve.", properties: ["channel": channelSchema]),
      tool("set_transfer_function_mixer", "Replace all 1D mixer bands together to color or isolate intensity ranges. Use pulse (hard), smooth (soft edges) or gaussian. Center, full width at half maximum, opacity and RGB are normalized. Colors blend by opacity; the largest opacity wins. include_original adds the pre-mix curve (default false). Read first to preserve other bands. Empty bands restore that curve. Does not switch render mode.", properties: mixerSchema, required: ["bands"]),
      tool("get_transfer_function", "Read a zero-based channel's 1D TF as an ordered array of straight RGBA bytes (0...255). RGB/RGBA volumes have no TFs. Set original=true for the pre-mix curve.", properties: ["channel": channelSchema, "original": ["type": "boolean", "default": false]]),
      tool("set_transfer_function", "Set a zero-based channel's TF. Each sample is four integer bytes [R,G,B,A] in 0...255. Rows are uniformly spaced across the intensity range and are linearly resampled to the current TF resolution. The position is implicit in the row index; do not add an intensity column or supply control points. Other channels remain unchanged; updates render immediately and synchronize through SharePlay.", properties: [
        "channel": channelSchema, "samples": ["type": "array", "minItems": 1, "maxItems": 65536,
          "items": ["type": "array", "minItems": 4, "maxItems": 4,
            "items": ["type": "integer", "minimum": 0, "maximum": 255]]]
      ], required: ["samples"]),
      tool("set_transfer_function_component", "Replace just one component of a zero-based channel's TF. Components 0/1/2/3 are red/green/blue/alpha. Pass normalized [position,value] pairs in [0,1] with strictly increasing positions. BorgVR interpolates linearly, holding the first and last values outside the points. All other components and channels are preserved. For example, blue from 0 at 25% to 1 at 75% uses component 2 and points [[0.25,0],[0.75,1]].", properties: [
        "channel": ["type": "integer", "minimum": 0, "maximum": 3],
        "component": ["type": "integer", "minimum": 0, "maximum": 3],
        "points": ["type": "array", "minItems": 1, "maxItems": TransferFunction1D.maximumEntryCount,
          "items": ["type": "array", "minItems": 2, "maxItems": 2,
            "items": ["type": "number", "minimum": 0, "maximum": 1]]]
      ], required: ["channel", "component", "points"]),
      tool("load_transfer_function", "Load one channel from a native .tf1d or .tf2d file; paths are absolute on the app device and must be sandbox-accessible.",
        properties: ["channel": channelSchema, "input_path": ["type": "string"]], required: ["input_path"]),
      tool("save_transfer_function", "Save one channel to a native .tf1d or .tf2d file according to the extension. Existing files are refused unless overwrite is true.",
        properties: ["channel": channelSchema, "output_path": ["type": "string"], "overwrite": ["type": "boolean"]], required: ["output_path"]),
      tool("get_background", "Read mode and primary/secondary RGBA colors (0...1). visionOS uses passthrough."),
      tool("set_background", "Set system, solid or vertical gradient background on macOS/iOS. Primary is the solid/top RGBA color, secondary the bottom RGBA color (0...1); omitted colors are unchanged. visionOS supports only passthrough.", properties: [
        "mode": ["type": "string", "enum": ["system", "solid", "gradient", "passthrough"]],
        "primary": ["type": "array", "minItems": 4, "maxItems": 4, "items": ["type": "number", "minimum": 0, "maximum": 1]],
        "secondary": ["type": "array", "minItems": 4, "maxItems": 4, "items": ["type": "number", "minimum": 0, "maximum": 1]]
      ], required: ["mode"]),
      tool("save_visualization_state", "Save one JSON picture configuration: all channel TFs, transformation, render mode/isovalue, clipping, lighting, background and screen projection. visionOS stores head-relative positioning, like the UI. No objects or measurements. Absolute sandbox-accessible output path; existing files require overwrite: true.",
        properties: ["output_path": ["type": "string"], "overwrite": ["type": "boolean"]], required: ["output_path"]),
      tool("load_visualization_state", "Restore a saved JSON picture configuration for the currently open dataset. Validates before applying; does not open another dataset.",
        properties: ["input_path": ["type": "string"]], required: ["input_path"]),
      tool("save_settings", "Export all registered settings to the UI-compatible .borgvrsettings JSON format. Set include_credentials:true explicitly for passwords, access tokens and certificates (needed for a complete backup). Files with credentials are owner-readable only. Absolute sandbox-accessible path; existing files require overwrite:true.",
        properties: ["output_path": ["type": "string"], "include_credentials": ["type": "boolean"], "overwrite": ["type": "boolean"]], required: ["output_path"]),
      tool("start_command_recording", "Start recording committed UI/MCP actions as GSC, including the initial dataset, visualization, safe settings and edit mask. Available on all native platforms. Credentials and local service/account policy are excluded."),
      tool("stop_command_recording", "Wait for accepted actions, stop recording and return the complete GSC script. Optionally save to an absolute sandbox-accessible output_path. Existing files require overwrite:true. Failed or unsupported actions prevent export instead of silently disappearing.",
        properties: ["output_path": ["type": "string"], "overwrite": ["type": "boolean"]]),
      tool("replay_command_recording", "Replay a trusted BorgVR 3.9 command recording on the current native platform. Requires confirm:true: actions can open/close datasets and write files. Validates the full recording before execution; maximum 64 MiB and 100000 commands. Platform-specific actions still require that platform, accessible datasets/assets and writable destinations. Use macOS for general hand-written GSC scripts.",
        properties: ["input_path": ["type": "string"], "confirm": ["type": "boolean", "enum": [true]]],
        required: ["input_path", "confirm"]),
      tool("load_settings", "Import a UI-compatible .borgvrsettings file. Missing keys remain unchanged, unknown keys are ignored. The running MCP connection's enable/port/auth/TLS settings are preserved so the client stays connected.",
        properties: ["input_path": ["type": "string"]], required: ["input_path"]),
      tool("reset_settings", "Reset all registered settings to defaults EXCEPT the running MCP connection's settings. Save settings with include_credentials:true before resetting if you want to restore everything afterward. Does not reset the current visualization; use reset_state for that. Requires confirm:true.",
        properties: ["confirm": ["type": "boolean", "enum": [true]]], required: ["confirm"]),
      tool("capture_screenshot", "Wait for volume paging to settle, then capture a PNG, with screenshotId when pixel positions are available. Optional max_width limits the PNG width in pixels without cropping or upscaling; omit it for full resolution. include_alpha defaults to true (background omitted). False composites the configured screen background; visionOS uses black instead of passthrough. Optionally save to absolute sandbox-accessible output_path; existing files require overwrite:true.", properties: [
        "include_alpha": ["type": "boolean"],
        "max_width": ["type": "integer", "minimum": 1, "maximum": MetalScreenshotEncoder.maximumPreviewWidth],
        "output_path": ["type": "string"], "overwrite": ["type": "boolean"]
      ]),
      tool("capture_extended_screenshot", "Wait for volume paging to settle, then capture the PNG and matching XYZ position map as one .borgvrcapture file. Supply an absolute output_path for large captures; inline responses are limited to 12 MiB before base64. include_alpha defaults to true. Existing files require overwrite:true.", properties: [
        "include_alpha": ["type": "boolean"], "output_path": ["type": "string"], "overwrite": ["type": "boolean"]
      ]),
      tool("rotate_around_point", "Roll the model around the viewing direction through a visible pixel. Positive degrees clockwise. Keeps the pivot fixed and zoom unchanged. Use normalized x,y from top left.", properties: [
        "screenshot_id": ["type": "string", "maxLength": 36],
        "x": ["type": "number", "minimum": 0, "maximum": 1],
        "y": ["type": "number", "minimum": 0, "maximum": 1],
        "degrees": ["type": "number"]
      ], required: ["screenshot_id", "x", "y", "degrees"]),
      tool("focus_at", "Center the selected pixel using nearby depth if needed. Use screenshot_id, normalized x,y from top left and relative zoom (default 2; 1 centers only). Keeps rotation.", properties: [
        "screenshot_id": ["type": "string", "maxLength": 36],
        "x": ["type": "number", "minimum": 0, "maximum": 1],
        "y": ["type": "number", "minimum": 0, "maximum": 1],
        "zoom": ["type": "number", "minimum": 1, "maximum": 8, "default": 2]
      ], required: ["screenshot_id", "x", "y"]),
      tool("pick_screenshot_positions", "Read visible volume positions from the latest screenshot using its screenshotId. x and y are normalized image coordinates from the top left. Returns normalized dataset XYZ or null for each point in order; available:false means capture a new image. This does not edit or create a marker.", properties: [
        "screenshot_id": ["type": "string", "maxLength": 36],
        "points": ["type": "array", "minItems": 1, "maxItems": 64, "items": [
          "type": "object", "additionalProperties": false, "required": ["x", "y"],
          "properties": ["x": ["type": "number", "minimum": 0, "maximum": 1],
                         "y": ["type": "number", "minimum": 0, "maximum": 1]]
        ]]
      ], required: ["screenshot_id", "points"])
    ]
  }

  private struct ScreenshotPositionResult: Encodable {
    let available: Bool
    let positions: [[Float]?]
  }

  private func tool(
    _ name: String,
    _ description: String,
    properties: [String: Any] = [:],
    required: [String] = []
  ) -> [String: Any] {
    var schema: [String: Any] = [
      "type": "object",
      "properties": properties,
      "additionalProperties": false
    ]
    if !required.isEmpty { schema["required"] = required }
    return ["name": name, "description": description, "inputSchema": schema]
  }

  private func structuredToolResult<T: Encodable>(_ value: T) -> [String: Any] {
    let encoder = JSONEncoder()
    encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "+Infinity", negativeInfinity: "-Infinity", nan: "NaN")
    let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
    let object = (try? JSONSerialization.jsonObject(with: data)) ?? [:]
    let textData = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? data
    return [
      "content": [["type": "text", "text": String(data: textData, encoding: .utf8) ?? "{}"]],
      "structuredContent": object
    ]
  }

  private func string(_ key: String, in arguments: [String: Any]) throws -> String {
    guard let value = arguments[key] as? String else {
      throw BorgVRMCPCommandError.invalidArgument("Missing string argument '\(key)'.")
    }
    return value
  }

  private var mixerSchema: [String: Any] {
    let unit: [String: Any] = ["type": "number", "minimum": 0, "maximum": 1]
    let band: [String: Any] = [
      "shape": ["type": "string", "enum": ["pulse", "smooth", "gaussian"]],
      "center": unit, "width": ["type": "number", "exclusiveMinimum": 0, "maximum": 1],
      "opacity": unit, "color": ["type": "array", "minItems": 3, "maxItems": 3, "items": unit],
      "enabled": ["type": "boolean", "default": true]
    ]
    return ["channel": channelSchema, "include_original": ["type": "boolean", "default": false],
            "bands": ["type": "array", "minItems": 0, "maxItems": TF1DMix.Settings.limit,
                      "items": ["type": "object", "additionalProperties": false, "properties": band,
                                "required": ["shape", "center", "width", "opacity", "color"]]]]
  }

  private var channelSchema: [String: Any] { ["type": "integer", "minimum": 0, "maximum": 3, "default": 0] }

  private var histogramProperties: [String: Any] {
    ["channel": channelSchema, "bins": ["type": "integer", "minimum": 1, "maximum": 256, "default": 256,
      "description": "Power of two per axis. Adjacent bins are summed, preserving voxel totals."]]
  }

  private func windowDimension(_ key: String, in arguments: [String: Any]) throws -> Int {
    let value = try BorgVRVolumeEditingArguments.number(arguments[key])
    guard value.rounded() == value, (1...16384).contains(value) else {
      throw BorgVRMCPCommandError.invalidArgument("\(key) must be an integer in 1...16384.")
    }
    return Int(value)
  }

  private func channel(in arguments: [String: Any]) throws -> Int {
    guard let raw = arguments["channel"] else { return 0 }
    guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
          value.doubleValue.isFinite, value.doubleValue.rounded() == value.doubleValue,
          (0...3).contains(value.doubleValue) else {
      throw BorgVRMCPCommandError.invalidArgument("channel must be a zero-based integer in 0...3.")
    }
    return value.intValue
  }

  private func fileURL(_ key: String, in arguments: [String: Any]) throws -> URL {
    let path = try string(key, in: arguments)
    guard NSString(string: path).isAbsolutePath, !path.contains("\0") else {
      throw BorgVRMCPCommandError.invalidArgument("\(key) must be an absolute path on the BorgVR host.")
    }
    return URL(fileURLWithPath: path)
  }

  private func optionalString(_ key: String, in arguments: [String: Any]) throws -> String? {
    guard let rawValue = arguments[key] else { return nil }
    guard let value = rawValue as? String else {
      throw BorgVRMCPCommandError.invalidArgument("Argument '\(key)' must be a string.")
    }
    return value
  }

  private func uuid(_ key: String, in arguments: [String: Any]) throws -> UUID {
    guard let value = UUID(uuidString: try string(key, in: arguments)) else {
      throw BorgVRMCPCommandError.invalidArgument("Argument '\(key)' must be a UUID.")
    }
    return value
  }

  private func optionalUUID(_ key: String, in arguments: [String: Any]) throws -> UUID? {
    guard let value = try optionalString(key, in: arguments) else { return nil }
    guard let id = UUID(uuidString: value) else {
      throw BorgVRMCPCommandError.invalidArgument("Argument '\(key)' must be a UUID.")
    }
    return id
  }

  private func float(_ key: String, in arguments: [String: Any]) throws -> Float {
    guard let value = arguments[key] as? NSNumber else {
      throw BorgVRMCPCommandError.invalidArgument("Missing numeric argument '\(key)'.")
    }
    let result = value.floatValue
    guard result.isFinite else {
      throw BorgVRMCPCommandError.invalidArgument("Argument '\(key)' must be finite.")
    }
    return result
  }

  private func optionalFloat(_ key: String, in arguments: [String: Any]) throws -> Float? {
    guard arguments[key] != nil else { return nil }
    return try float(key, in: arguments)
  }

  private func optionalInteger(_ key: String, in arguments: [String: Any]) throws -> Int? {
    guard let rawValue = arguments[key] else { return nil }
    guard let value = rawValue as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
          let integer = Int(exactly: value.doubleValue) else {
      throw BorgVRMCPCommandError.invalidArgument("Argument '\(key)' must be an integer.")
    }
    return integer
  }

  private func optionalBool(_ key: String, in arguments: [String: Any]) throws -> Bool? {
    guard let rawValue = arguments[key] else { return nil }
    guard let value = rawValue as? Bool else {
      throw BorgVRMCPCommandError.invalidArgument("Argument '\(key)' must be a boolean.")
    }
    return value
  }

  private func vector3(_ key: String, in arguments: [String: Any]) throws -> SIMD3<Float> {
    guard let value = try optionalVector3(key, in: arguments) else {
      throw BorgVRMCPCommandError.invalidArgument("Missing three-component argument '\(key)'.")
    }
    return value
  }

  private func optionalVector3(_ key: String, in arguments: [String: Any]) throws -> SIMD3<Float>? {
    guard let array = arguments[key] as? [NSNumber] else { return nil }
    guard array.count == 3 else {
      throw BorgVRMCPCommandError.invalidArgument("Argument '\(key)' must contain three numbers.")
    }
    let value = SIMD3<Float>(array[0].floatValue, array[1].floatValue, array[2].floatValue)
    guard value.x.isFinite, value.y.isFinite, value.z.isFinite else {
      throw BorgVRMCPCommandError.invalidArgument("Argument '\(key)' must be finite.")
    }
    return value
  }

  private func optionalVector4(_ key: String, in arguments: [String: Any]) throws -> SIMD4<Float>? {
    guard let array = arguments[key] as? [NSNumber] else { return nil }
    guard array.count == 4 else {
      throw BorgVRMCPCommandError.invalidArgument("Argument '\(key)' must contain four numbers.")
    }
    let value = SIMD4<Float>(array[0].floatValue, array[1].floatValue, array[2].floatValue, array[3].floatValue)
    guard value.x.isFinite, value.y.isFinite, value.z.isFinite, value.w.isFinite else {
      throw BorgVRMCPCommandError.invalidArgument("Argument '\(key)' must be finite.")
    }
    return value
  }

  private func markerPoints(
    _ key: String,
    in arguments: [String: Any]
  ) throws -> [BorgVRMarkerPointCommandState] {
    guard let rows = arguments[key] as? [[String: Any]], !rows.isEmpty else {
      throw BorgVRMCPCommandError.invalidArgument(
        "Argument '\(key)' must contain at least one marker point."
      )
    }
    return try rows.map { row in
      BorgVRMarkerPointCommandState(
        position: try vector3("position", in: row),
        radius: try float("radius", in: row)
      )
    }
  }

  private func measurementPoints(
    _ key: String,
    in arguments: [String: Any]
  ) throws -> [BorgVRMeasurementPointCommandState] {
    guard let rows = arguments[key] as? [[String: Any]] else {
      throw BorgVRMCPCommandError.invalidArgument("Argument '\(key)' must be an array.")
    }
    guard rows.count <= BorgVRMeasurementFormat.maximumPointCount else {
      throw BorgVRMCPCommandError.invalidArgument("Argument '\(key)' contains too many points.")
    }
    return try rows.map { row in
      BorgVRMeasurementPointCommandState(
        id: try optionalUUID("id", in: row) ?? UUID(),
        position: try vector3("position", in: row)
      )
    }
  }

}

extension BorgVRMCPServer {
  private func originIsAllowed(_ origin: String?) -> Bool {
    guard let origin, !origin.isEmpty else { return true }
    guard let url = URL(string: origin), let host = url.host?.lowercased() else { return false }
    if configuration.allowRemoteConnections { return true }
    return host == "localhost" || host == "127.0.0.1" || host == "::1"
  }

  private func isAuthorized(_ authorization: String?) -> Bool {
    guard configuration.allowRemoteConnections else {
      return true
    }
    authenticationLock.lock()
    let token = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
    authenticationLock.unlock()
    guard !token.isEmpty else { return false }
    return authorization == "Bearer \(token)"
  }

  private func validateModernHeaders(
    _ headers: [String: String],
    method: String,
    parameters: [String: Any]?
  ) -> String? {
    guard headers["mcp-protocol-version"] == Self.protocolVersion else {
      return "Missing or inconsistent MCP-Protocol-Version header."
    }
    guard headers["mcp-method"] == method else {
      return "Missing or inconsistent Mcp-Method header."
    }
    let bodyName = parameters?["name"] as? String
    if let bodyName {
      guard headers["mcp-name"] == bodyName else {
        return "Missing or inconsistent Mcp-Name header."
      }
    } else if headers["mcp-name"] != nil {
      return "Unexpected Mcp-Name header."
    }
    if let meta = parameters?["_meta"] as? [String: Any],
       let metaVersion = meta["io.modelcontextprotocol/protocolVersion"] as? String,
       metaVersion != Self.protocolVersion {
      return "Protocol version metadata does not match the HTTP header."
    }
    return nil
  }

  private func modernResult(_ value: Any) -> Any {
    guard var result = value as? [String: Any] else { return value }
    result["resultType"] = result["resultType"] ?? "complete"
    var metadata = result["_meta"] as? [String: Any] ?? [:]
    metadata["io.modelcontextprotocol/serverInfo"] = [
      "name": "BorgVR",
      "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
    ]
    result["_meta"] = metadata
    return result
  }

  private func errorResponse(
    id: Any?,
    code: Int,
    message: String,
    data: Any? = nil
  ) -> [String: Any] {
    var error: [String: Any] = ["code": code, "message": message]
    if let data { error["data"] = data }
    return [
      "jsonrpc": "2.0",
      "id": id ?? NSNull(),
      "error": error
    ]
  }

  private func sendJSON(
    _ object: [String: Any],
    status: Int = 200,
    connection: NWConnection
  ) {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else {
      sendHTTP(status: 500, body: Data(), connection: connection)
      return
    }
    sendHTTP(
      status: status,
      body: data,
      extraHeaders: [
        "Content-Type": "application/json",
        "MCP-Protocol-Version": Self.protocolVersion
      ],
      connection: connection
    )
  }

  private func sendHTTP(
    status: Int,
    body: Data,
    extraHeaders: [String: String] = [:],
    connection: NWConnection
  ) {
    guard let context = withConnectionLock({ connections[ObjectIdentifier(connection)] }) else { return }
    guard context.beginSending() else { context.close(); return }
    let reason: String = switch status {
      case 200: "OK"
      case 202: "Accepted"
      case 400: "Bad Request"
      case 401: "Unauthorized"
      case 403: "Forbidden"
      case 404: "Not Found"
      case 405: "Method Not Allowed"
      case 413: "Content Too Large"
      default: "Internal Server Error"
    }
    var headers = [
      "Content-Length": "\(body.count)",
      "Connection": "close",
      "Cache-Control": "no-store"
    ]
    extraHeaders.forEach { headers[$0.key] = $0.value }
    var text = "HTTP/1.1 \(status) \(reason)\r\n"
    for key in headers.keys.sorted() {
      text += "\(key): \(headers[key] ?? "")\r\n"
    }
    text += "\r\n"
    var response = Data(text.utf8)
    response.append(body)
    connection.send(content: response, completion: .contentProcessed { [weak context] _ in
      context?.close()
    })
  }

  private func remove(_ connection: NWConnection) {
    withConnectionLock {
      _ = connections.removeValue(forKey: ObjectIdentifier(connection))
    }
  }

  @discardableResult
  private func withConnectionLock<T>(_ body: () -> T) -> T {
    connectionLock.lock()
    defer { connectionLock.unlock() }
    return body()
  }
}

struct MCPConnectionDeadlines {
  enum Phase { case headers, body, processing, sending, closed }
  private(set) var phase: Phase = .headers
  private let headerDeadline: TimeInterval
  private let requestDeadline: TimeInterval
  private var idleDeadline: TimeInterval
  private var sendDeadline: TimeInterval?

  init(now: TimeInterval) {
    headerDeadline = now + 10
    requestDeadline = now + 60
    idleDeadline = now + 10
  }

  var nextDeadline: TimeInterval? {
    switch phase {
      case .headers: min(headerDeadline, min(requestDeadline, idleDeadline))
      case .body: min(requestDeadline, idleDeadline)
      case .sending: sendDeadline
      case .processing, .closed: nil
    }
  }

  func expired(at now: TimeInterval) -> Bool { nextDeadline.map { now >= $0 } ?? false }

  mutating func receivedBytes(_ count: Int, at now: TimeInterval) -> Bool {
    guard phase == .headers || phase == .body, !expired(at: now) else { return false }
    if count > 0 { idleDeadline = now + 10 }
    return true
  }

  mutating func receivedHeader(at now: TimeInterval) -> Bool {
    guard phase == .headers, !expired(at: now) else { return false }
    phase = .body
    return true
  }

  mutating func finishedReceiving(at now: TimeInterval) -> Bool {
    guard phase == .body, !expired(at: now) else { return false }
    phase = .processing
    return true
  }

  mutating func beginSending(at now: TimeInterval) -> Bool {
    guard phase != .closed, phase != .sending, !expired(at: now) else { return false }
    phase = .sending
    sendDeadline = now + 30
    return true
  }

  mutating func close() { phase = .closed }
}

private final class MCPConnectionContext: @unchecked Sendable {
  let connection: NWConnection
  private let lock = NSLock()
  private let timer: DispatchSourceTimer
  private let onClose: @Sendable (NWConnection) -> Void
  private var deadlines: MCPConnectionDeadlines

  private static var now: TimeInterval { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }

  init(connection: NWConnection, queue: DispatchQueue, onClose: @escaping @Sendable (NWConnection) -> Void) {
    self.connection = connection
    self.onClose = onClose
    deadlines = MCPConnectionDeadlines(now: Self.now)
    timer = DispatchSource.makeTimerSource(queue: queue)
    timer.setEventHandler { [weak self] in self?.expire() }
    armTimer()
    timer.resume()
  }

  deinit { timer.cancel() }

  func receivedBytes(_ count: Int) -> Bool { update { $0.receivedBytes(count, at: $1) } }
  func receivedHeader() -> Bool { update { $0.receivedHeader(at: $1) } }
  func finishedReceiving() -> Bool { update { $0.finishedReceiving(at: $1) } }
  func beginSending() -> Bool { update { $0.beginSending(at: $1) } }

  func close() {
    let shouldClose = lock.withLock {
      guard deadlines.phase != .closed else { return false }
      deadlines.close()
      timer.cancel()
      return true
    }
    if shouldClose { finishClosing() }
  }

  private func update(_ action: (inout MCPConnectionDeadlines, TimeInterval) -> Bool) -> Bool {
    lock.withLock {
      guard action(&deadlines, Self.now) else { return false }
      armTimer()
      return true
    }
  }

  // Called under the lock, except while constructing this unpublished context.
  private func armTimer() {
    if let deadline = deadlines.nextDeadline {
      timer.schedule(deadline: .now() + max(0, deadline - Self.now))
    } else {
      timer.schedule(deadline: .distantFuture)
    }
  }

  private func expire() {
    let shouldClose = lock.withLock {
      guard deadlines.phase != .closed else { return false }
      // A previous phase's timer may already be queued. Check the current deadline.
      guard deadlines.expired(at: Self.now) else { armTimer(); return false }
      deadlines.close()
      timer.cancel()
      return true
    }
    if shouldClose { finishClosing() }
  }

  private func finishClosing() {
    connection.cancel()
    onClose(connection)
  }
}

struct MCPHTTPRequest {
  enum ParseError: Error { case malformed, tooLarge }
  static let maximumHeaderBytes = 16 * 1024

  struct Head {
    let method: String
    let path: String
    let headers: [String: String]
    let byteCount: Int
    let contentLength: Int

    func request(from data: Data) -> MCPHTTPRequest? {
      guard data.count >= byteCount + contentLength else { return nil }
      let bodyStart = data.index(data.startIndex, offsetBy: byteCount)
      let bodyEnd = data.index(bodyStart, offsetBy: contentLength)
      return MCPHTTPRequest(method: method, path: path, headers: headers,
        body: data.subdata(in: bodyStart..<bodyEnd))
    }
  }

  let method: String
  let path: String
  let headers: [String: String]
  let body: Data

  static func parse(_ data: Data, maximumRequestBytes: Int) throws -> MCPHTTPRequest? {
    try parseHead(data, maximumRequestBytes: maximumRequestBytes)?.request(from: data)
  }

  static func parseHead(_ data: Data, maximumRequestBytes: Int) throws -> Head? {
    guard data.count <= maximumRequestBytes else { throw ParseError.tooLarge }
    let delimiter = Data("\r\n\r\n".utf8)
    guard let range = data.range(of: delimiter) else {
      guard data.count <= min(Self.maximumHeaderBytes, maximumRequestBytes) else { throw ParseError.tooLarge }
      return nil
    }
    let headerBytes = data.distance(from: data.startIndex, to: range.upperBound)
    guard headerBytes <= Self.maximumHeaderBytes else { throw ParseError.tooLarge }
    guard let headerText = String(data: data[..<range.lowerBound], encoding: .utf8) else {
      throw ParseError.malformed
    }
    let lines = headerText.components(separatedBy: "\r\n")
    guard let requestLine = lines.first else { throw ParseError.malformed }
    let requestParts = requestLine.split(separator: " ")
    guard requestParts.count == 3, ["HTTP/1.0", "HTTP/1.1"].contains(String(requestParts[2])) else {
      throw ParseError.malformed
    }

    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { throw ParseError.malformed }
      let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      let singleValueHeaders = ["content-length", "authorization", "origin", "host"]
      guard !key.isEmpty, !singleValueHeaders.contains(key) || headers[key] == nil else { throw ParseError.malformed }
      headers[key] = value
    }
    // MCP accepts a nonempty, fixed-length JSON body, never ambiguous/chunked framing.
    guard headers["transfer-encoding"] == nil, let length = headers["content-length"],
          !length.isEmpty, length.utf8.allSatisfy({ (48...57).contains($0) }) else {
      throw ParseError.malformed
    }
    guard let contentLength = Int(length) else { throw ParseError.tooLarge }
    guard contentLength > 0 else { throw ParseError.malformed }
    // Subtract before adding so even a representable Int.max cannot overflow.
    guard contentLength <= maximumRequestBytes - headerBytes else { throw ParseError.tooLarge }
    return Head(method: String(requestParts[0]), path: String(requestParts[1]),
      headers: headers, byteCount: headerBytes, contentLength: contentLength)
  }
}

private enum BorgVRMCPServerError: LocalizedError {
  case localhostBindingFailed
  case remoteAccessRequiresToken
  case tlsIdentityCreationFailed
  case methodNotFound(String)
  case unknownTool(String)

  var errorDescription: String? {
    switch self {
      case .localhostBindingFailed:
        return "The MCP server could not bind to localhost."
      case .remoteAccessRequiresToken:
        return "Remote MCP connections require an access token."
      case .tlsIdentityCreationFailed:
        return "Could not create the MCP HTTPS identity."
      case .methodNotFound:
        return "MCP method not found."
      case .unknownTool:
        return "Unknown BorgVR MCP tool."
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
