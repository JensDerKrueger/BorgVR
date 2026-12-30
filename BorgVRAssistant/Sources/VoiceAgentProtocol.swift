import Foundation
import CryptoKit
import CoreFoundation

enum VoiceAgentSpeechRate {
  static let range = 0.5...2.0
  static let defaultMultiplier = 1.0

  static func normalized(_ value: Double) -> Double {
    value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : defaultMultiplier
  }
}

enum VoiceAgentResponseLength: String, CaseIterable {
  case concise, standard, detailed

  var guidance: String {
    switch self {
      case .concise:
        "Use a brief sentence for a progress update. Prefer one or two short sentences in replies. Keep necessary caveats and questions."
      case .standard:
        "Use a natural length suited to the request. Keep progress updates to one sentence."
      case .detailed:
        "Keep each progress update to one sentence, adding a reason if helpful. In the final reply, explain the relevant evidence, result and any remaining uncertainty."
    }
  }

  var stepCharacterLimit: Int { self == .concise ? 140 : 280 }
}

public enum VoiceAgentError: LocalizedError, Equatable {
  case configuration, protocolViolation, contextChanged, timedOut, imageTooLarge
  case permissions, speechUnavailable, connection, commandFailed
  case modelDeclined
  case modelRequestTimedOut, changesAppliedModelRequestTimedOut
  case contextLimit, changesAppliedContextLimit, changesAppliedVerificationFailed, completionUncertain

  // Report at the failing check, even if a workflow catches the error for cleanup or retry.
  @TaskLocal static var contextDiagnostic: (@MainActor @Sendable (String, UInt64?) -> Void)?

  @MainActor public static func contextMismatch(_ check: String, _ detail: String, since revision: UInt64? = nil) -> Self {
    contextDiagnostic?("check=\(check) \(detail)", revision)
    return .contextChanged
  }

  public var errorDescription: String? {
    let key: String
    switch self {
      case .configuration: key = "Check the HTTPS server address, access token and certificate."
      case .protocolViolation: key = "The assistant received an invalid decision or knowledge file."
      case .contextChanged: key = "The dataset or edit state changed. Start a new conversation."
      case .timedOut: key = "The agent did not respond in time. Start a new conversation."
      case .imageTooLarge: key = "The render image could not be prepared for the agent."
      case .permissions: key = "Microphone and speech recognition permission are required."
      case .speechUnavailable: key = "Speech recognition is unavailable. Try text input or change the on-device recognition setting."
      case .connection: key = "The agent connection failed. Check the server, token, certificate and network access."
      case .commandFailed: key = "The command could not be completed. Inspect the visualization before continuing."
      case .modelDeclined: key = "The model declined this request. No further action was taken."
      case .modelRequestTimedOut: key = "The model server did not respond in time. No changes were confirmed."
      case .changesAppliedModelRequestTimedOut: key = "The model server did not respond in time. Earlier changes were kept, but the final check could not be completed."
      case .contextLimit: key = "The request exceeds the AI model's context. Start a new conversation or shorten the request."
      case .changesAppliedContextLimit: key = "Changes were applied, but the AI model's context was exhausted before the final check. Inspect the visualization and start a new conversation."
      case .changesAppliedVerificationFailed: key = "Changes were applied, but the final check could not be completed. Inspect the visualization before continuing."
      case .completionUncertain: key = "It is unclear whether the last change was fully applied. Inspect the visualization before starting a new conversation; the command will not be repeated automatically."
    }
    return NSLocalizedString(key, tableName: "VoiceAgent", comment: "")
  }
}

enum AssistantRunFailure: String, LocalizedError {
  case knowledgeMissing = "knowledge_missing"
  case knowledgeInvalid = "knowledge_invalid"
  case contextInvalid = "context_invalid"
  case modelRequestRejected = "model_request_rejected"
  case contextLimit = "context_limit"
  case modelResponseInvalid = "model_response_invalid"
  case modelOutputLimit = "model_output_limit"
  case modelDecisionMissing = "model_decision_missing"
  case modelDecisionInvalid = "model_decision_invalid"
  case modelReplyEmpty = "model_reply_empty"
  case modelStalled = "model_stalled"

  var decisionRepairHint: String? {
    switch self {
      case .modelOutputLimit:
        return "Your last decision exceeded the output limit. Return one short decision with only the necessary arguments."
      case .modelDecisionMissing, .modelDecisionInvalid:
        return "Your last response did not contain a usable structured decision. Return one decision matching the current schema."
      case .modelReplyEmpty:
        return "Your last finish or ask decision did not contain text. Supply the actual answer or question, or choose a justified tool."
      default:
        return nil
    }
  }

  var errorDescription: String? {
    let key: String
    switch self {
      case .knowledgeMissing: key = "BorgVR could not find the assistant knowledge package."
      case .knowledgeInvalid: key = "BorgVR could not read or validate the assistant knowledge package."
      case .contextInvalid: key = "BorgVR could not prepare the current state for the assistant."
      case .modelRequestRejected: key = "The model server rejected the request."
      case .contextLimit: return VoiceAgentError.contextLimit.localizedDescription
      case .modelResponseInvalid: key = "The model server returned an unexpected response."
      case .modelOutputLimit: key = "The model reached its output limit before BorgVR could use its decision."
      case .modelDecisionMissing: key = "The model did not return a BorgVR decision."
      case .modelDecisionInvalid: key = "The model returned a decision that BorgVR could not read."
      case .modelReplyEmpty: key = "The model ended the request or asked a question without supplying text."
      case .modelStalled: key = "The assistant could not make progress on this request. No changes were confirmed."
    }
    return NSLocalizedString(key, tableName: "VoiceAgent", comment: "")
  }
}

struct VoiceAgentEndpoint: Equatable {
  let origin: URL
  let host: String

  init(_ value: String) throws {
    guard value.utf8.count <= 2048,
          var parts = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
          parts.scheme?.lowercased() == "https",
          let host = parts.host, !host.isEmpty, host != "0.0.0.0", host != "::",
          parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
          ["", "/", "/v1", "/v1/"].contains(parts.path),
          parts.port == nil || (1...65535).contains(parts.port!),
          !host.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) })
    else { throw VoiceAgentError.configuration }
    self.host = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
    parts.scheme = "https"
    parts.path = ""
    guard let origin = parts.url else { throw VoiceAgentError.configuration }
    self.origin = origin
  }

  static func validateToken(_ token: String) throws {
    guard (32...512).contains(token.utf8.count), token.utf8.allSatisfy({
      (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0)
    }) else { throw VoiceAgentError.configuration }
  }
}

/// Host-provided choices, independent of the current render mode and of MCP permissions.
public struct VoiceAgentFeatures: Equatable, Sendable {
  public enum Mode: String, CaseIterable, Sendable {
    case unlit = "transfer_function", lit = "transfer_function_lighting", iso = "isovalue"
    case unlit2D = "transfer_function_2d", lit2D = "transfer_function_2d_lighting"
  }

  // Keep 2D modes decodable for observations, but never offer them to the agent.
  private static let supportedModes: Set<Mode> = [.unlit, .lit, .iso]
  public var modes = supportedModes {
    didSet { modes.formIntersection(Self.supportedModes) }
  }
  public var activeModeIs2D = false
  public var transform = true
  public var clipping = true
  public var transferEditor = true
  public var lighting = true
  public var drawing = true
  public var placement = true
  public var measurements = true
  public var volumeEditing = true
  public var resets = true

  public init() {}

  var objects: Bool { drawing || placement }
  var transfer1D: Bool { transferEditor && !modes.isDisjoint(with: [.unlit, .lit]) }
  var transfer2D: Bool { transferEditor && !modes.isDisjoint(with: [.unlit2D, .lit2D]) }
  var lightControls: Bool { lighting && !modes.isDisjoint(with: [.lit, .lit2D, .iso]) }

  func offers(_ name: String) -> Bool {
    switch name {
    case "get_histogram_1d", "get_transfer_function", "set_transfer_function", "set_transfer_function_component",
         "get_transfer_function_mixer", "set_transfer_function_mixer": transfer1D
    case "get_histogram_2d", "get_transfer_function_2d", "set_transfer_function_2d": transfer2D
    case "set_iso_value": transferEditor && modes.contains(.iso)
    case "set_render_mode": modes.count > 1
    case "set_lighting": lightControls
    case "set_transform", "rotate_view", "zoom_to_fit", "focus_at", "rotate_around_point": transform
    case "set_clipping", "clip_relative": clipping
    case "upsert_sphere_marker": placement
    case "upsert_stroke_marker": drawing
    case "list_objects", "remove_object": objects
    case "list_measurements", "upsert_measurement", "remove_measurement": measurements
    case "set_annotation_visibility", "clear_annotations": objects || measurements
    case "get_volume_edit_state", "select_edit_state", "create_edit_state", "rename_edit_state", "delete_edit_state",
         "configure_volume_brush", "edit_volume", "wait_volume_edits", "export_edited_dataset", "cancel_volume_export":
      volumeEditing
    case "reset_state": resets
    default: true
    }
  }
}

public enum VoiceAgentPolicy {
  static let commandHistoryTool = "get_command_history"
  static func transportFailure(_ error: URLError, changesApplied: Bool) -> VoiceAgentError {
    guard error.code == .timedOut else { return .connection }
    return changesApplied ? .changesAppliedModelRequestTimedOut : .modelRequestTimedOut
  }

  static func failure(code: String?, changesApplied: Bool, completionUncertain: Bool) -> VoiceAgentError {
    if completionUncertain { return .completionUncertain }
    if code == "context_limit" { return changesApplied ? .changesAppliedContextLimit : .contextLimit }
    return changesApplied ? .changesAppliedVerificationFailed : .commandFailed
  }

  static let maximumFrameBytes = 4 * 1024 * 1024
  static let maximumResultBytes = 256 * 1024
  // Four three-digit bytes per row must fit in a structured assistant observation.
  static let maximumTransferPreviewSamples = 192
  public static let conversionTools: Set<String> = ["import_volume", "fuse_volumes"]
  public static let fileTools: Set<String> = conversionTools.union(["save_visualization_state", "load_visualization_state", "export_edited_dataset"])
  private static let transitions = ["open_dataset": "open", "close_dataset": "close",
                                    "select_edit_state": "select_edit", "create_edit_state": "create_edit"]
  static let datasetTransitions = Set(transitions.keys)

  public static func outputName(_ value: Any?, extension suffix: String) -> String? {
    guard let raw = value as? String else { return nil }
    var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if name.lowercased().hasSuffix("." + suffix) { name = String(name.dropLast(suffix.count + 1)) }
    guard !name.isEmpty, name.utf8.count <= 160, !name.hasPrefix("."),
          !name.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet(charactersIn: "/\\:").contains($0)
          }) else { return nil }
    return name + "." + suffix
  }
  static let positionTools: Set<String> = ["focus_at", "rotate_around_point", "pick_screenshot_positions", "clip_relative"]
  static let imageTools = positionTools.union(["capture_screenshot"])

  // MCP keeps its native schema. A model only addresses the current image.
  static func modelDefinition(_ original: [String: Any]) -> [String: Any] {
    guard let name = original["name"] as? String, imageTools.contains(name) else { return original }
    var tool = original
    if positionTools.contains(name), var schema = original["inputSchema"] as? [String: Any],
       var properties = schema["properties"] as? [String: Any] {
      properties.removeValue(forKey: "screenshot_id")
      schema["properties"] = properties
      schema["required"] = (schema["required"] as? [String])?.filter { $0 != "screenshot_id" }
      tool["inputSchema"] = schema
    }
    switch name {
      case "focus_at":
        tool["description"] = "Center a pixel of the current render using nearby depth if needed. Normalized x,y from top left. Relative zoom defaults to 2; 1 centers only. Keeps rotation."
      case "pick_screenshot_positions":
        tool["description"] = "Read visible volume positions in the current render. Normalized x,y from top left. Returns dataset XYZ or null per point in order. If unavailable, capture a new image."
      case "capture_screenshot":
        tool["description"] = "Wait for paging and capture the render on a transparent background, refreshing pixel positions. max_width limits PNG width."
      default: break
    }
    return tool
  }

  static let allowed: Set<String> = [
    "search_datasets", "open_dataset", "close_dataset", "get_command_history",
    "get_application_state", "get_transfer_function", "get_background", "set_render_mode",
    "set_transform", "rotate_view", "zoom_to_fit", "focus_at", "rotate_around_point", "set_iso_value", "clip_relative", "set_clipping", "set_lighting",
    "set_background", "set_transfer_function", "set_bounding_box", "set_screen_projection", "reset_state",
    "get_volume_edit_state", "select_edit_state", "create_edit_state", "rename_edit_state", "delete_edit_state",
    "configure_volume_brush", "edit_volume", "wait_volume_edits",
    "save_visualization_state", "load_visualization_state", "export_edited_dataset", "cancel_volume_export",
    "import_volume", "fuse_volumes", "get_import_status", "cancel_import",
    "list_objects", "upsert_sphere_marker", "upsert_stroke_marker",
    "list_measurements", "upsert_measurement", "set_annotation_visibility",
    "remove_object", "remove_measurement", "clear_annotations",
    "wait_until_rendered", "capture_screenshot", "pick_screenshot_positions"
  ]
  static let additionalTools: Set<String> = [
    "set_transfer_function_component", "get_transfer_function_mixer", "set_transfer_function_mixer",
    "get_histogram_1d", "get_histogram_2d", "get_transfer_function_2d", "set_transfer_function_2d",
  ]
  static let reads: Set<String> = ["get_transfer_function_mixer", "search_datasets", "get_application_state", "get_transfer_function", "get_background",
                                    "get_histogram_1d", "get_histogram_2d", "get_transfer_function_2d",
                                    "wait_until_rendered", "capture_screenshot", "pick_screenshot_positions", "list_objects", "list_measurements",
                                    "get_volume_edit_state", "wait_volume_edits", "get_command_history", "get_import_status"]

  // Package-defined automatic steps may read or adjust the view, never edit stored data.
  static let automatic = reads.union(["zoom_to_fit", "rotate_view", "set_transform"])

  public static let maximumVolumeEditSamples = 256
  static let applicationTools: Set<String> = conversionTools.union([
    "get_application_state", "search_datasets", "open_dataset", "get_command_history", "get_import_status", "cancel_import",
  ])

  public static var importCatalog: [[String: Any]] {
    func tool(_ name: String, _ text: String, _ properties: [String: Any], _ required: [String] = []) -> [String: Any] {
      ["name": name, "description": text, "inputSchema": ["type": "object", "additionalProperties": false,
        "properties": properties, "required": required]]
    }
    let filename: [String: Any] = ["type": "string", "minLength": 1, "maxLength": 120]
    let description: [String: Any] = ["type": "string", "maxLength": 300]
    let fusionKinds: [String: Any] = ["type": "string", "enum": ["file", "zarr", "dicom"]]
    return [
      tool("import_volume", "Import a user-selected local volume file, Zarr folder, DICOM series folder, or image sequence as new BorgVR .data, using current app import settings. Start with no dataset open. Ask for missing physical sizes for image sequences (meters, XYZ). No file paths. Returns a job; use get_import_status.", [
        "filename": filename, "description": description,
        "source_kind": ["type": "string", "enum": ["file", "zarr", "dicom", "images"]],
        "size_meters": ["type": "array", "minItems": 3, "maxItems": 3,
                         "items": ["type": "number", "exclusiveMinimum": 0]],
      ], ["filename", "source_kind"]),
      tool("fuse_volumes", "Register the second user-selected local volume to the first and save the fused .data in the dataset catalog. Use scalar inputs with matching sample precision. Start with no dataset open. No file paths. Returns a job; use get_import_status.", [
        "filename": filename, "description": description, "reference_kind": fusionKinds, "moving_kind": fusionKinds,
      ], ["filename", "reference_kind", "moving_kind"]),
      tool("get_import_status", "Read the latest local import/fusion job's progress and status (no source paths). Optionally wait up to 10 seconds. For a long-running job, report that it is running and let the local progress indicator show updates rather than repeatedly polling. After completion, search the dataset catalog to open the result.", [
        "wait_seconds": ["type": "number", "minimum": 0, "maximum": 10],
      ]),
      tool("cancel_import", "Cancel the active import or fusion using its exact job ID. Does not remove completed datasets.", [
        "id": ["type": "string", "maxLength": 36],
      ], ["id"]),
    ]
  }

  static func catalog(_ definitions: [[String: Any]], vision: Bool, transferFunctions: Bool,
                      images: Bool, datasetReady: Bool = true, features: VoiceAgentFeatures = .init()) -> [[String: Any]] {
    var features = features
    if !transferFunctions { features.modes = [] }
    return sources(definitions).compactMap { original in
      guard let name = original["name"] as? String, allowed.contains(name) || additionalTools.contains(name) else { return nil }
      if !datasetReady && !applicationTools.contains(name) { return nil }
      if datasetReady && conversionTools.contains(name) { return nil }
      if vision && ["set_background", "set_screen_projection", "get_background"].contains(name) { return nil }
      guard features.offers(name) else { return nil }
      if !images && imageTools.contains(name) { return nil }
      return executionDefinition(original, name: name, vision: vision, features: features)
    }
  }

  static func sources(_ definitions: [[String: Any]]) -> [[String: Any]] {
    let history: [String: Any] = ["name": commandHistoryTool,
      "description": "Read confirmed historical BorgVR tool executions in this conversation and current app/dataset/edit context. Use source 'chat' for the user's earlier messages and final assistant text. Filter command receipts by tool or kind, then pass nextCursor as cursor for older matches. Larger fields can be read by id, field and nextOffset (byte offset). History is not current state, permission, or a replay command.",
      "inputSchema": ["type": "object", "additionalProperties": false, "properties": [
        "source": ["type": "string", "enum": ["commands", "chat"]],
        "tool": ["type": "string", "maxLength": 64],
        "kind": ["type": "string", "enum": ["all", "read", "mutation"]],
        "limit": ["type": "integer", "minimum": 1, "maximum": 8],
        "cursor": ["type": "string", "maxLength": 36],
        "id": ["type": "string", "maxLength": 36],
        "field": ["type": "string", "enum": ["arguments", "result", "text"]],
        "offset": ["type": "integer", "minimum": 0, "maximum": maximumResultBytes],
      ]] as [String: Any]]
    var tools = definitions.filter { $0["name"] as? String != commandHistoryTool }
    if let index = tools.firstIndex(where: { $0["name"] as? String == "set_clipping" }),
       !tools.contains(where: { $0["name"] as? String == "clip_relative" }) {
      let properties: [String: Any] = [
        "screenshot_id": ["type": "string"],
        "side": ["type": "string", "enum": ["viewer", "opposite"],
                 "description": "Side to remove: viewer faces the camera, opposite faces away."],
        "fraction": ["type": "number", "exclusiveMinimum": 0, "exclusiveMaximum": 1,
                     "description": "Fraction of the current extent to remove, not the fraction to keep."]
      ]
      tools.insert(["name": "clip_relative",
                    "description": "Clip away a fraction of the current extent from one side relative to the view, leaving all other bounds unchanged. Use for view-relative cuts or to see inside.",
                    "inputSchema": ["type": "object", "additionalProperties": false, "properties": properties,
                                    "required": ["side", "fraction", "screenshot_id"]] as [String: Any]], at: index)
    }
    return tools + [history]
  }

  // Both catalogs use the same host contract, including file pickers and channel limits.
  static func executionDefinition(_ original: [String: Any], name: String, vision: Bool,
                                  features: VoiceAgentFeatures) -> [String: Any]? {
      var value = original
      let description = original["description"] as? String ?? ""
      switch name {
        case "open_dataset":
          value["description"] = description + " If multiple copies are confirmed equivalent apart from storage layout, use any matching ID unless specified. Equal titles alone do not prove equivalence."
        case "set_transfer_function_component":
          value["description"] = description + " For relative or local edits read the current curve first. Do not write unrequested components."
        case "set_bounding_box":
          value["description"] = description + " Restore temporary guides and framing after alignment."
        default: break
      }
      if name == "set_transform", !vision {
        value["description"] = "Set absolute screen transform fields. Translation must be [x,y,0], scale must be [s,s,s] with s positive. Omitted fields stay unchanged."
      }
      if let schema = VoiceAgentAnnotationPolicy.schema(for: name, features: features) {
        value["inputSchema"] = schema
        if name == "set_annotation_visibility" {
          value["description"] = "Set visibility for the specified annotation groups."
        } else if name == "clear_annotations" && !(features.objects && features.measurements) {
          value["description"] = "Clear the specified annotation group only on explicit request. Local approval is required."
        } else if name == "remove_object" {
          value["description"] = "Remove one listed sphere, directional or stroke marker by UUID, never a mesh. Read application state and list_objects first. The app confirms deleting the last marker. Only delete on explicit user request."
        } else if name == "remove_measurement" || name == "clear_annotations" {
          value["description"] = (original["description"] as? String ?? "") + " Read state and the relevant annotation lists first. Bulk deletion and deletion of the last item require local human approval; a model-supplied confirm flag cannot grant permission. Never bypass a declined deletion with individual calls."
        } else {
          value["description"] = (original["description"] as? String ?? "") + VoiceAgentAnnotationPolicy.guidance
        }
      }
      if let field = pagedReads[name], var schema = value["inputSchema"] as? [String: Any],
         var properties = schema["properties"] as? [String: Any] {
        properties["offset"] = ["type": "integer", "minimum": 0, "maximum": 65535]
        if name == "get_histogram_2d", var bins = properties["bins"] as? [String: Any] {
          bins["default"] = histogramOverviewBins
          properties["bins"] = bins
        }
        schema["properties"] = properties
        value["inputSchema"] = schema
        value["description"] = (original["description"] as? String ?? "") +
          " If nextOffset is present, pass it as offset with the same arguments to continue reading \(field)."
        if name == "get_histogram_1d" || name == "get_histogram_2d" {
          value["description"] = (value["description"] as? String ?? "") +
            " Counts are not visible pixels or structure labels. Missing data is not zero."
        }
      }
      if ["get_transfer_function", "set_transfer_function"].contains(name) {
        value["description"] = (original["description"] as? String ?? "") +
          " Returned samples are a uniformly spaced preview across [0,1], at most \(maximumTransferPreviewSamples) entries. " +
          "originalSampleCount is the full table size; samplesArePreview marks approximate previews. " +
          "This does not reduce the actual TF resolution."
      }
      if name == "capture_screenshot" {
        var properties: [String: Any] = [:]
        if let schema = original["inputSchema"] as? [String: Any],
           let advertised = schema["properties"] as? [String: Any],
           let maxWidth = advertised["max_width"] {
          properties["max_width"] = maxWidth
        }
        value["inputSchema"] = ["type": "object", "properties": properties, "additionalProperties": false]
      }
      if name == "set_render_mode" {
        let modes = VoiceAgentFeatures.Mode.allCases.filter(features.modes.contains).map(\.rawValue)
        value["description"] = "Select a render mode: " + modes.joined(separator: ", ") + "."
        value["inputSchema"] = ["type": "object", "properties": ["mode": ["type": "string", "enum": modes]],
                                "required": ["mode"], "additionalProperties": false] as [String: Any]
      }
      if name == "reset_state" {
        var scopes: [String] = []
        if features.transform { scopes.append("transform") }
        if features.clipping { scopes.append("clipping") }
        // The host resets the active editor, which may have been selected manually.
        if features.activeModeIs2D ? features.transfer2D : features.transfer1D { scopes.append("transfer_function") }
        if features.lightControls { scopes.append("lighting") }
        // A full reset also clears inactive TFs, resets the isovalue and switches to unlit 1D.
        if features.transform && features.clipping && features.transfer1D && features.transfer2D &&
            features.lightControls && features.modes.isSuperset(of: [.iso, .unlit]) { scopes.append("all") }
        guard !scopes.isEmpty else { return nil }
        value["description"] = "Reset the specified visualization group to its defaults. Use the smallest applicable scope."
        value["inputSchema"] = ["type": "object", "properties": ["scope": ["type": "string", "enum": scopes]],
                                "required": ["scope"], "additionalProperties": false] as [String: Any]
      }
      if name == "get_volume_edit_state" {
        value["description"] = "Read saved edit states (ID and display name), active state ID (absent for original), brush channels, brick readiness and export progress. No file paths. This never edits the volume."
      }
      if name == "configure_volume_brush" {
        value["description"] = "Choose the editable channels for subsequent erase/restore operations. Read componentCount in get_volume_edit_state first. Channel numbers start at 1. Pass every channel number to edit all channels."
        value["inputSchema"] = ["type": "object", "additionalProperties": false, "required": ["channels"],
          "properties": ["channels": ["type": "array", "minItems": 1, "maxItems": 4, "uniqueItems": true,
            "items": ["type": "integer", "minimum": 1, "maximum": 4]]]] as [String: Any]
      }
      if name == "load_visualization_state" {
        value["description"] = "Load a saved BorgVR visualization JSON for the open dataset. The user chooses the file locally. No arguments or file paths. Changes the presentation, not voxels or annotations."
        value["inputSchema"] = ["type": "object", "additionalProperties": false, "properties": [:]] as [String: Any]
      } else if fileTools.contains(name) && !conversionTools.contains(name) {
        value["description"] = name == "save_visualization_state"
          ? "Save the current view configuration (not voxel edits or annotations) as JSON. The user chooses the folder locally. Supply a filename only. Existing files are never overwritten."
          : "Export the current volume and active edits as a new .data dataset. The user chooses the folder locally. Supply a filename only. Poll get_volume_edit_state for completion before closing. This does not alter the source."
        value["inputSchema"] = ["type": "object", "additionalProperties": false, "required": ["filename"],
          "properties": ["filename": ["type": "string", "minLength": 1, "maxLength": 120]]] as [String: Any]
      }
      let editStateName: [String: Any] = ["type": "string", "minLength": 1, "maxLength": 120]
      let editStateID: [String: Any] = ["type": "string", "minLength": 36, "maxLength": 36]
      switch name {
        case "create_edit_state":
          value["description"] = "Create and select an empty personal edit state. Set duplicate:true to copy the current state instead. Name is optional. Read get_volume_edit_state first and reread state after the switch."
          value["inputSchema"] = ["type": "object", "additionalProperties": false,
            "properties": ["name": editStateName, "duplicate": ["type": "boolean"]]] as [String: Any]
        case "rename_edit_state":
          value["description"] = "Rename a personal saved edit state. Read get_volume_edit_state first and use an exact UUID from savedStates. Does not select the state or alter its voxels."
          value["inputSchema"] = ["type": "object", "additionalProperties": false, "required": ["id", "name"],
            "properties": ["id": editStateID, "name": editStateName]] as [String: Any]
        case "delete_edit_state":
          value["description"] = "Delete one inactive personal edit state on explicit user request. Read get_volume_edit_state first and use an exact UUID from savedStates. The app requires local confirmation; no model argument can approve this. Do not retry a declined deletion."
          value["inputSchema"] = ["type": "object", "additionalProperties": false, "required": ["id"],
            "properties": ["id": editStateID]] as [String: Any]
        default: break
      }
      if name == "cancel_volume_export" {
        value["description"] = "Cancel only an export this assistant started. Use its exact job ID from the export receipt or status. Does not change voxel edits."
      }
      if name == "edit_volume", var schema = value["inputSchema"] as? [String: Any],
         var properties = schema["properties"] as? [String: Any],
         var samples = properties["samples"] as? [String: Any] {
        samples["maxItems"] = maximumVolumeEditSamples
        properties["samples"] = samples
        schema["properties"] = properties
        value["inputSchema"] = schema
        value["description"] = "Only for explicit voxel edits, never to zoom or reveal a structure. Apply one locally approved batch of spherical erase or restore stamps to the personal edit state and channels. The original dataset is unchanged. Centers and radii are dataset-local meters from the minimum corner, independent of the view. Do not guess a 3D position from a 2D screenshot. Read get_application_state and get_volume_edit_state first. Check bricksReady or use wait_volume_edits."
      }
      if name == "wait_volume_edits" {
        value["description"] = "Wait briefly for local edit-brick rebuild and persistence. A timeout returns pending status, not failure or cancellation of the edit. This does not verify that every updated brick has been uploaded to the GPU atlas."
        value["inputSchema"] = ["type": "object", "properties": ["timeout_seconds": ["type": "number", "minimum": 0.1, "maximum": 10]],
                                "additionalProperties": false] as [String: Any]
      }
      if name == "wait_until_rendered", var schema = value["inputSchema"] as? [String: Any],
         var properties = schema["properties"] as? [String: Any] {
        properties["timeout_seconds"] = ["type": "number", "minimum": 0.1, "maximum": 30]
        schema["properties"] = properties
        value["inputSchema"] = schema
      }
      return value
  }

  struct ArgumentIssue: Error {
    let path: String
    let reason: String

    var detail: String { "\(path): \(reason)" }
  }

  static func validate(_ value: Any, schema: [String: Any]) throws {
    try validate(value, schema: schema, path: "arguments", depth: 0)
  }

  private static func validate(_ value: Any, schema: [String: Any], path: String, depth: Int) throws {
    func issue(_ reason: String) -> ArgumentIssue { .init(path: path, reason: reason) }
    guard depth <= 16 else { throw issue("nesting exceeds the supported limit.") }
    switch schema["type"] as? String {
      case "object":
        guard let object = value as? [String: Any] else { throw issue("expected an object.") }
        guard let properties = schema["properties"] as? [String: Any] else { throw issue("no supported object schema.") }
        if let missing = (schema["required"] as? [String] ?? []).sorted().first(where: { object[$0] == nil }) {
          throw issue("missing required property '\(missing)'.")
        }
        for key in object.keys.sorted() {
          guard let child = properties[key] as? [String: Any], let item = object[key] else {
            throw issue("unknown property \(String(reflecting: String(key.prefix(80)))).")
          }
          try validate(item, schema: child, path: "\(path).\(key)", depth: depth + 1)
        }
      case "array":
        guard let array = value as? [Any] else { throw issue("expected an array.") }
        let min = schema["minItems"] as? Int ?? 0, max = schema["maxItems"] as? Int ?? 65536
        if array.count < min || array.count > max {
          let expected = min == max ? "exactly \(min)" : "\(min)...\(max)"
          throw issue("expected \(expected) entries, got \(array.count).")
        }
        guard let items = schema["items"] as? [String: Any] else { throw issue("no supported array item schema.") }
        for (index, item) in array.enumerated() {
          try validate(item, schema: items, path: "\(path)[\(index)]", depth: depth + 1)
        }
      case "number", "integer":
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { throw issue("expected a finite number, not a boolean or string.") }
        let n = number.doubleValue
        if schema["type"] as? String == "integer", n.rounded() != n { throw issue("expected an integer, got \(number).") }
        if let min = schema["minimum"] as? NSNumber, n < min.doubleValue { throw issue("expected at least \(min), got \(number).") }
        if let max = schema["maximum"] as? NSNumber, n > max.doubleValue { throw issue("expected at most \(max), got \(number).") }
        if let min = schema["exclusiveMinimum"] as? NSNumber, n <= min.doubleValue { throw issue("expected greater than \(min), got \(number).") }
        if let max = schema["exclusiveMaximum"] as? NSNumber, n >= max.doubleValue { throw issue("expected less than \(max), got \(number).") }
      case "boolean":
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID()
        else { throw issue("expected true or false.") }
      case "string":
        guard let string = value as? String else { throw issue("expected a string.") }
        let max = schema["maxLength"] as? Int ?? 8192
        guard string.count <= max else { throw issue("expected at most \(max) characters.") }
      default: throw issue("no supported argument schema.")
    }
    if let choices = schema["enum"] as? [String], let string = value as? String,
       !choices.contains(string) { throw issue("expected one of: \(choices.prefix(12).joined(separator: ", ")).") }
  }

  static func decode(_ string: String) throws -> [String: Any] {
    guard string.utf8.count <= maximumFrameBytes,
          let object = try JSONSerialization.jsonObject(with: Data(string.utf8)) as? [String: Any]
    else { throw VoiceAgentError.protocolViolation }
    return object
  }

  public static let histogramOverviewBins = 16
  public static let pagedReads = ["get_histogram_1d": "counts", "get_histogram_2d": "counts",
                                  "get_transfer_function_2d": "primitives",
                                  AssistantHelp.workflowHelp: "rules", AssistantHelp.toolHelp: "rules"]
  static func pageField(for tool: String) -> String? {
    switch tool {
    case "search_datasets": "matches"
    case "list_objects": "objects"
    case "list_measurements": "measurements"
    default: pagedReads[tool]
    }
  }
  // Use the same budget when constructing a page and when embedding it in the next decision.
  public static func observationBytes(for tool: String) -> Int {
    switch tool {
    case "search_datasets": 24 * 1024
    case "list_objects", "list_measurements": 8 * 1024
    case AssistantHelp.workflowHelp, AssistantHelp.toolHelp: AssistantKnowledge.maximumGuidanceBytes
    case commandHistoryTool: 16 * 1024
    case "get_transfer_function_mixer": 16 * 1024
    case "get_transfer_function_2d": 16 * 1024 // A primitive can include 256 RGBA8 rows and polygon vertices.
    case "get_histogram_1d", "get_histogram_2d": 8 * 1024
    default: 3800
    }
  }

  /// Never let the model see an arbitrary prefix of JSON as if it were the entire histogram or TF.
  public static func observationPage(_ input: [String: Any], tool: String, offset: Int) throws -> [String: Any] {
    guard let field = pagedReads[tool], let items = input[field] as? [Any], (0...items.count).contains(offset) else {
      throw VoiceAgentError.protocolViolation
    }
    var page = input
    page["offset"] = offset
    page["totalCount"] = items.count
    var length = min(items.count - offset, 256)
    repeat {
      let end = offset + length
      page[field] = Array(items[offset..<end])
      if end < items.count { page["nextOffset"] = end }
      if (try? encoded(page, limit: observationBytes(for: tool))) != nil { return page }
      length /= 2
    } while length > 0
    throw VoiceAgentError.protocolViolation
  }

  // Only an actual state readback is comparable. Counts alone cannot prove that
  // an annotation, curve, edit, or external file was left unchanged.
  static func unchangedSnapshot(_ payload: [String: Any], tool: String, arguments: [String: Any],
                                before: [String: Any]) -> Bool {
    guard payload["changed"] == nil, payload["rendererReady"] != nil, payload["transform"] != nil,
          payload["renderMode"] != nil, !datasetTransitions.contains(tool), !fileTools.contains(tool) else { return false }
    if tool == "reset_state", ["all", "transfer_function"].contains(arguments["scope"] as? String ?? "all") {
      return false
    }
    var previous = before
    previous.removeValue(forKey: "app_phase")
    previous.removeValue(forKey: "dataset_opening")
    previous.removeValue(forKey: "completedFrame")
    var current = compactResult(payload, tool: tool)
    current.removeValue(forKey: "completedFrame")
    return NSDictionary(dictionary: previous).isEqual(to: current)
  }

  public static func compactResult(_ original: [String: Any], tool: String) -> [String: Any] {
    var value = original
    value.removeValue(forKey: "volumeEditing")
    if ["get_transfer_function", "set_transfer_function"].contains(tool),
       let rows = value["samples"] as? [[Any]] {
      value["originalSampleCount"] = rows.count
      let count = min(rows.count, maximumTransferPreviewSamples)
      value["samplesArePreview"] = rows.count > count
      if rows.count > count {
        value["samples"] = (0..<count).map { rows[Int((Double($0) * Double(rows.count - 1) / Double(count - 1)).rounded())] }
      }
    }
    return value
  }

  // Keep the original receipts and snapshots for validation. Only their prompt
  // representations omit transient renderer bookkeeping, including nested results.
  private static let internalFields: Set<String> = [
    "dataset_opening", "screenshotId", "screenshot_id", "completedFrame", "renderedFrame"
  ]

  static func promptFields(_ fields: [String: Any]) -> [String: Any] {
    func project(_ value: Any) -> Any {
      if let object = value as? [String: Any] { return promptFields(object) }
      if let array = value as? [Any] { return array.map(project) }
      return value
    }
    return fields.filter { !internalFields.contains($0.key) }.mapValues(project)
  }

  static func promptJSON(_ fields: [String: Any], limit: Int = maximumFrameBytes) throws -> String {
    try encoded(promptFields(fields), limit: limit)
  }

  static func encoded(_ value: [String: Any], limit: Int = maximumFrameBytes) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    guard data.count <= limit, let string = String(data: data, encoding: .utf8)
    else { throw VoiceAgentError.protocolViolation }
    return string
  }
}

typealias VoiceAgentPreviewOpacity = GSCRamp

struct AssistantConversationState: Codable, Equatable {
  static let maximumNotes = 8
  static let maximumNoteBytes = 640
  let notes: [String]
  // Only for resolving references at intake. It is not evidence that the object is visible.
  struct Subject: Codable, Equatable {
    let name: String
    let opening: UUID
  }
  let subject: Subject?
  // Kept separately from notes: pending evidence is for the updater, never the executor.
  struct Deferred: Codable, Equatable {
    let datasetID: String?
    let opening: UUID?
    var measurements: [Measurement]?
    var visual: Visual?

    struct Measurement: Codable, Equatable {
      let operation: String
      let channel: Int
      let values: [String: [Double]]
    }

    var hasFindings: Bool { measurements?.isEmpty == false || visual != nil }

    mutating func retainMeasurements(_ update: [String: Any]) {
      guard let operation = update["operation"] as? String,
            let values = update["result"] as? [String: [Double]], !values.isEmpty,
            let channel = (update["arguments"] as? [String: Any])?["channel"] as? Int else { return }
      var items = measurements ?? []
      items.removeAll { $0.operation == operation && $0.channel == channel }
      items.append(.init(operation: operation, channel: channel, values: values))
      measurements = Array(items.suffix(8))
    }

    var historicalMeasurements: [[String: Any]] {
      (measurements ?? []).map {
        ["source": "assistant", "type": "observation", "historical": true, "operation": $0.operation,
         "arguments": ["channel": $0.channel], "result": $0.values]
      }
    }

    struct Visual: Codable, Equatable {
      let attempt: Int
      let status: String
      let finding: String
    }

    func matches(datasetID: String?, opening: UUID?) -> Bool {
      if let id = self.datasetID { return id == datasetID }
      return self.opening == opening
    }
  }
  let deferred: Deferred?

  init?(_ proposed: [String], deferred: Deferred? = nil, subject: Subject? = nil) {
    var seen: Set<String> = []
    var notes: [String] = []
    for entry in proposed {
      let text = entry.trimmingCharacters(in: .whitespacesAndNewlines)
      guard (1...Self.maximumNoteBytes).contains(text.utf8.count), seen.insert(text).inserted else { continue }
      notes.append(text)
      if notes.count == Self.maximumNotes { break }
    }
    guard !notes.isEmpty || deferred != nil || subject != nil else { return nil }
    self.notes = notes
    self.deferred = deferred
    self.subject = subject
  }

  private static let standaloneToolReceipt = try? NSRegularExpression(
    pattern: #"\A(?:tool result: |tool call |tool |command |operation )?`?([a-z][a-z0-9_.]*)`?:? (?:was )?(?:applied|completed|executed|succeeded)(?: successfully)?(?: \(source: assistant\)| by (?:the )?assistant)?(?:; visual result not yet verified)?\.?\z"#,
    options: .caseInsensitive)

  func withoutToolReceipts(operations: Set<String>) -> Self? {
    // Only strip standalone receipts from prose; a note that includes a finding may still be useful.
    guard let receipt = Self.standaloneToolReceipt else { return self }
    return Self(notes.filter { note in
      guard let match = receipt.firstMatch(in: note, range: NSRange(note.startIndex..., in: note)),
            let operation = Range(match.range(at: 1), in: note) else { return true }
      return !operations.contains(note[operation].lowercased())
    }, deferred: deferred, subject: subject)
  }
}

/// Confirmed tool receipts belong to the local conversation, never the model context window.
struct VoiceAgentCommandHistory<Scope: Equatable & Codable>: Codable {
  private struct Receipt: Codable {
    let id: UUID
    var scope: Scope
    let tool: String
    let read: Bool
    let arguments: Data
    let result: Data

    var bytes: Int { arguments.count + result.count }
  }
  private struct ChatMessage: Codable {
    let id: UUID
    var scope: Scope
    let role: String
    let text: Data
  }

  private var receipts: [Receipt] = []
  private var chat: [ChatMessage] = []
  var assistantState: AssistantConversationState?
  var replyLanguage: String?
  private static var inlineBudget: Int { 12 * 1024 }
  private static var pageBytes: Int { 4096 }

  var transcript: [(user: Bool, text: String)] {
    chat.map { ($0.role == "user", String(decoding: $0.text, as: UTF8.self)) }
  }
  var scopes: [Scope] { receipts.map(\.scope) + chat.map(\.scope) }
  var isEmpty: Bool { receipts.isEmpty && chat.isEmpty && assistantState == nil }

  mutating func rebindScopes(_ replacement: (Scope) -> Scope) {
    for i in receipts.indices { receipts[i].scope = replacement(receipts[i].scope) }
    for i in chat.indices { chat[i].scope = replacement(chat[i].scope) }
  }

  mutating func clear() {
    receipts.removeAll()
    chat.removeAll()
    assistantState = nil
    replyLanguage = nil
  }

  mutating func appendMessage(scope: Scope, user: Bool, text: String) {
    let data = Data(text.utf8)
    guard data.count <= 64 * 1024 else { return }
    let role = user ? "user" : "assistant"
    if let previous = chat.last, previous.scope == scope, previous.role == role, previous.text == data { return }
    chat.append(.init(id: UUID(), scope: scope, role: role, text: data))
    while chat.count > 100 || chat.reduce(0, { $0 + $1.text.count }) > 512 * 1024 {
      chat.removeFirst()
    }
  }

  mutating func append(scope: Scope, tool: String, arguments: [String: Any], result: [String: Any]) {
    guard tool != VoiceAgentPolicy.commandHistoryTool, result["not_applied"] as? Bool != true,
          result["ok"] as? Bool != false, result["changed"] as? Bool != false, result["error"] == nil,
          let inputs = try? JSONSerialization.data(withJSONObject: arguments.filter { $0.key != "screenshot_id" }, options: [.sortedKeys]),
          let output = try? JSONSerialization.data(withJSONObject: VoiceAgentPolicy.promptFields(result), options: [.sortedKeys]),
          inputs.count <= VoiceAgentPolicy.maximumResultBytes, output.count <= VoiceAgentPolicy.maximumResultBytes
    else { return }
    let read = VoiceAgentPolicy.reads.contains(tool)
    receipts.append(Receipt(id: UUID(), scope: scope, tool: tool, read: read, arguments: inputs, result: output))
    // Polling and screenshot metadata must not displace mutation receipts.
    let countLimit = read ? 16 : 48
    let byteLimit = read ? 512 * 1024 : 1024 * 1024
    while true {
      let partition = receipts.indices.filter { receipts[$0].read == read }
      guard partition.count > countLimit || partition.reduce(0, { $0 + receipts[$1].bytes }) > byteLimit else { break }
      receipts.remove(at: partition[0])
    }
  }

  func lookup(scope: Scope, query: [String: Any]) -> [String: Any] {
    if query["source"] as? String == "chat" { return lookupChat(scope: scope, query: query) }
    let visible = receipts.reversed().filter { $0.scope == scope }
    if let field = query["field"] as? String {
      guard Set(query.keys).isSubset(of: ["source", "id", "field", "offset"]),
            let id = (query["id"] as? String).flatMap(UUID.init(uuidString:)),
            let receipt = visible.first(where: { $0.id == id }), ["arguments", "result"].contains(field)
      else { return ["ok": false, "code": "history_receipt_unavailable"] }
      let data = field == "arguments" ? receipt.arguments : receipt.result
      return page(data, offset: query["offset"] as? Int ?? 0,
                  metadata: ["id": id.uuidString, "tool": receipt.tool, "field": field, "format": "json"])
    }
    guard query["offset"] == nil else { return ["ok": false, "code": "history_offset_invalid"] }
    let tool = query["tool"] as? String
    let id = (query["id"] as? String).flatMap(UUID.init(uuidString:))
    if query["id"] != nil, id == nil { return ["ok": false, "code": "history_receipt_unavailable"] }
    let kind = query["kind"] as? String ?? "all"
    var matches = visible.filter {
      (tool == nil || $0.tool == tool) && (id == nil || $0.id == id) &&
      (kind == "all" || kind == ($0.read ? "read" : "mutation"))
    }
    if let cursor = query["cursor"] as? String {
      guard let cursorID = UUID(uuidString: cursor), let position = matches.firstIndex(where: { $0.id == cursorID })
      else { return ["ok": false, "code": "history_cursor_unavailable"] }
      matches = Array(matches.dropFirst(position + 1))
    }
    let limit = min(8, max(1, query["limit"] as? Int ?? 4))
    var budget = Self.inlineBudget
    let rows: [[String: Any]] = matches.prefix(limit).map { receipt in
      var row: [String: Any] = ["id": receipt.id.uuidString, "tool": receipt.tool,
        "kind": receipt.read ? "read" : "mutation", "argumentsBytes": receipt.arguments.count,
        "resultBytes": receipt.result.count]
      for (field, data) in [("arguments", receipt.arguments), ("result", receipt.result)] where data.count <= budget {
        row[field] = try? JSONSerialization.jsonObject(with: data)
        budget -= data.count
      }
      return row
    }
    var result: [String: Any] = ["history": rows, "historicalOnly": true]
    if matches.count > limit { result["nextCursor"] = matches[limit - 1].id.uuidString }
    return result
  }

  private func lookupChat(scope: Scope, query: [String: Any]) -> [String: Any] {
    var matches = chat.reversed().filter { $0.scope == scope }
    if query["field"] != nil {
      guard Set(query.keys).isSubset(of: ["source", "id", "field", "offset"]),
            query["field"] as? String == "text",
            let id = (query["id"] as? String).flatMap(UUID.init(uuidString:)),
            let message = matches.first(where: { $0.id == id })
      else { return ["ok": false, "code": "history_message_unavailable"] }
      return page(message.text, offset: query["offset"] as? Int ?? 0,
                  metadata: ["id": id.uuidString, "role": message.role, "field": "text", "format": "text"])
    }
    guard Set(query.keys).isSubset(of: ["source", "cursor", "limit"]) else {
      return ["ok": false, "code": "history_query_invalid"]
    }
    if let cursor = query["cursor"] as? String {
      guard let id = UUID(uuidString: cursor), let position = matches.firstIndex(where: { $0.id == id })
      else { return ["ok": false, "code": "history_cursor_unavailable"] }
      matches = Array(matches.dropFirst(position + 1))
    }
    let limit = min(8, max(1, query["limit"] as? Int ?? 4))
    var budget = Self.inlineBudget
    let rows: [[String: Any]] = matches.prefix(limit).map { message in
      var row: [String: Any] = ["id": message.id.uuidString, "role": message.role, "textBytes": message.text.count]
      if message.text.count <= budget {
        row["text"] = String(decoding: message.text, as: UTF8.self)
        budget -= message.text.count
      }
      return row
    }
    var result: [String: Any] = ["chat": rows, "historicalOnly": true]
    if matches.count > limit { result["nextCursor"] = matches[limit - 1].id.uuidString }
    return result
  }

  private func page(_ data: Data, offset: Int, metadata: [String: Any]) -> [String: Any] {
    // Use byte offsets but never split a UTF-8 scalar.
    guard (0..<data.count).contains(offset), data[offset] & 0xc0 != 0x80 else {
      return ["ok": false, "code": "history_offset_invalid"]
    }
    var end = min(data.count, offset + Self.pageBytes)
    while end < data.count, data[end] & 0xc0 == 0x80 { end -= 1 }
    var page = metadata
    page["offset"] = offset
    page["totalBytes"] = data.count
    page["fragment"] = String(decoding: data[offset..<end], as: UTF8.self)
    if end < data.count { page["nextOffset"] = end }
    return page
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
