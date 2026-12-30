import BorgVRRenderTiming
import Foundation
import OSLog

extension AssistantKnowledge {
  struct ScriptFunction {
    let name: String
    let description: String
    let modes: [String]?
    let schema: [String: Any]
    let defaults: [String: Any]

    @MainActor static func parse(_ program: CommandInterpreter, asset: String) throws -> Self? {
      guard let first = program.directives.first else { return nil }
      func error(_ line: Int, _ reason: String) -> Script.ScriptError {
        .init(location: "\(asset):\(line)", reason: reason)
      }
      let reserved = VoiceAgentPolicy.allowed.union(VoiceAgentPolicy.additionalTools)
        .union([AssistantModelAdapter.ask, AssistantHelp.workflowHelp, AssistantHelp.toolHelp,
                AssistantHelp.vision, AssistantHelp.pose])
      guard first.tokens.count == 2, first.tokens[0] == "@function",
            first.tokens[1].range(of: #"^[a-z][a-z0-9_]{0,63}$"#, options: .regularExpression) != nil,
            !reserved.contains(first.tokens[1]) else {
        throw error(first.line, "Expected @function with a unique, non-reserved function name.")
      }
      var description: String?
      var modes: [String]?
      var properties: [String: [String: Any]] = [:]
      var defaults: [String: Any] = [:]
      for (line, tokens) in program.directives.dropFirst() {
        switch tokens[0] {
        case "@description":
          guard description == nil, tokens.count == 2, tokens[1].utf8.count <= 640,
                !tokens[1].trimmingCharacters(in: .whitespaces).isEmpty else {
            throw error(line, "Expected one quoted function description (max 640 bytes).")
          }
          description = tokens[1]
        case "@modes":
          let values = Array(tokens.dropFirst())
          guard modes == nil, !values.isEmpty, Set(values).count == values.count,
                values.allSatisfy({ VoiceAgentFeatures.Mode(rawValue: $0) != nil }) else {
            throw error(line, "Expected one list of distinct render modes.")
          }
          modes = values
        case "@param":
          guard (4...7).contains(tokens.count), properties.count < 16,
                tokens[1].range(of: #"^[a-z][a-zA-Z0-9_]{0,63}$"#, options: .regularExpression) != nil,
                !tokens[1].hasPrefix("can_"), tokens[1] != "model", properties[tokens[1]] == nil,
                ["integer", "number", "boolean", "string"].contains(tokens[2]), tokens[3].utf8.count <= 320 else {
            throw error(line, "Expected @param name type \"description\" [min=N] [max=N] [default=value].")
          }
          let key = tokens[1], type = tokens[2]
          var property: [String: Any] = ["type": type, "description": tokens[3]]
          for option in tokens.dropFirst(4) {
            let pair = option.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { throw error(line, "Invalid option: \(option)") }
            switch pair[0] {
            case "min", "max":
              let bound = pair[0] == "min" ? "minimum" : "maximum"
              guard property[bound] == nil, type == "number" || type == "integer",
                    let value = Double(pair[1]), value.isFinite,
                    type != "integer" || Int(exactly: value) != nil else { throw error(line, "Invalid \(option)") }
              property[bound] = value
            case "default":
              guard defaults[key] == nil else { throw error(line, "Duplicate default.") }
              switch type {
              case "string": defaults[key] = pair[1]
              case "boolean": defaults[key] = Bool(pair[1])
              case "integer": defaults[key] = Int(pair[1])
              default: defaults[key] = Double(pair[1])
              }
              guard defaults[key] != nil else { throw error(line, "Invalid \(option)") }
            default: throw error(line, "Unknown parameter option: \(option)")
            }
          }
          if let lo = property["minimum"] as? Double, let hi = property["maximum"] as? Double, lo > hi {
            throw error(line, "Minimum exceeds maximum.")
          }
          if let value = defaults[key] {
            do { try VoiceAgentPolicy.validate(value, schema: property) }
            catch let failure { throw error(line, "Invalid default: \(failure)") }
            property["default"] = value
          }
          properties[key] = property
        default: throw error(line, "Unexpected directive \(tokens[0]).")
        }
      }
      guard let description else { throw error(first.line, "Missing @description.") }
      return Self(name: first.tokens[1], description: description, modes: modes, schema: [
        "type": "object", "additionalProperties": false, "properties": properties,
        "required": properties.keys.filter { defaults[$0] == nil }.sorted()
      ], defaults: defaults)
    }

    func bind(_ arguments: [String: Any]) throws -> [String: String] {
      try VoiceAgentPolicy.validate(arguments, schema: schema)
      return defaults.merging(arguments) { _, supplied in supplied }.mapValues {
        if let n = $0 as? NSNumber { return n.stringValue }
        return $0 as? String ?? ""
      }
    }
  }

  struct Script: Decodable {
    let assetName: String
    var source: String?
    private(set) var function: ScriptFunction?
    private(set) var usesPreviews = false
    private(set) var usesIsovalue = false

    @MainActor init(assetName: String, source: String?) throws {
      self.assetName = assetName
      self.source = source
      let compiled = try compile()
      function = try ScriptFunction.parse(compiled.program, asset: assetName)
      usesPreviews = compiled.usesPreviews
      usesIsovalue = compiled.usesIsovalue
    }

    init(from decoder: Decoder) throws {
      assetName = try decoder.singleValueContainer().decode(String.self)
    }

    static func validName(_ name: String) -> Bool {
      name.range(of: #"\A[a-zA-Z0-9_-]{1,80}\.gsc\z"#, options: .regularExpression) != nil
    }

    static let bundledNames = (Bundle.main.urls(forResourcesWithExtension: "gsc", subdirectory: nil) ?? [])
      .map(\.lastPathComponent).filter(validName).sorted()

    static func bundledSource(_ name: String) -> String? {
      guard validName(name), let url = Bundle.main.url(forResource: name, withExtension: nil) else { return nil }
      return try? String(contentsOf: url, encoding: .utf8)
    }

    struct ScriptError: LocalizedError {
      let location: String
      let reason: String
      var errorDescription: String? { "\(location): \(reason)" }
    }

    @MainActor func compile() throws -> (program: CommandInterpreter, usesPreviews: Bool, usesIsovalue: Bool) {
      guard let text = source else {
        throw ScriptError(location: assetName, reason: CommandResultCode.fileOpenFailed.description)
      }
      let program = CommandInterpreter()
      var result = program.loadFromString(text)
      var emitsPreview = false
      var publishes = false
      var emitsReport = false
      var usesImaging = false
      var iso = false
      var transfer = false
      if result == .success {
        result = program.validateInstructions { tokens in
          switch tokens[0] {
          case "storeiso", "restoreiso", "isovalue":
            iso = true
            return tokens.count == (tokens[0] == "isovalue" ? 2 : 1)
          case "storetf", "restoretf", "smoothstep", "apply_colored_preview", "rendermode":
            transfer = true
          case "describe", "publish", "refine", "apply_preview": usesImaging = true
          default: break
          }
          switch tokens[0] {
          case "storetf", "restoretf", "refine", "apply_preview", "apply_colored_preview": return tokens.count == 1
          case "rendermode":
            return tokens.count == 2 && VoiceAgentFeatures.Mode(rawValue: tokens[1]) != nil
          case "publish":
            publishes = true
            return tokens.count == 2
          case "describe": return tokens.count == 3
          case "smoothstep": return (4...5).contains(tokens.count)
          case "progress": return tokens.count == 3
          case "set":
            guard tokens.count >= 3 else { return false }
            if ["capture", "difference", "select", "select_images", "selected", "recall"].contains(tokens[2]) { usesImaging = true }
            switch tokens[2] {
            case "select", "select_images", "selected", "recall": return tokens.count == 4
            case "capture": return (4...5).contains(tokens.count)
            case "difference": return tokens.count == 5
            default:
              return !tokens.count.isMultiple(of: 2) &&
                stride(from: 3, to: tokens.count, by: 2).allSatisfy { ["+", "-", "*", "/"].contains(tokens[$0]) }
            }
          case "emit":
            guard tokens.count >= 3 else { return false }
            switch tokens[1] {
            case "preview": emitsPreview = true; return tokens.count <= 19 && !tokens.count.isMultiple(of: 2)
            case "note": emitsReport = true; return tokens.count == 3
            case "field": emitsReport = true; return tokens.count == 4
            case "finding": return tokens.count == 4
            case "row": emitsReport = true; return (5...19).contains(tokens.count) && !tokens.count.isMultiple(of: 2)
            default: return false
            }
          default: return false
          }
        }
      }
      let hasOutput = iso || transfer || usesImaging || emitsPreview ? emitsPreview && publishes : emitsReport
      guard result == .success, hasOutput, !(iso && transfer) else {
        let line = program.lastErrorLine.map { ":\($0)" } ?? ""
        let reason = iso && transfer ? "Use separate scripts for isovalue and transfer function previews." :
          (result == .success ? "Expected a report or emit preview and publish" : result.description)
        throw ScriptError(location: assetName + line, reason: reason)
      }
      program.remainingInstructions = 50_000
      return (program, emitsPreview, iso)
    }
  }

  // A workflow is a bounded sequence of investigation steps. New compositions do not require Swift code.
  struct Step: Decodable {
    enum Kind: String, Decodable { case screenshot, script }
    let kind: Kind
    let width: Int?
    var script: Script?

    var valid: Bool {
      switch kind {
        case .screenshot: script == nil && width.map { (64...512).contains($0) } == true
        case .script: width == nil && script.map { Script.validName($0.assetName) } == true
      }
    }
    var requiredTools: Set<String> {
      switch kind {
        case .screenshot: return ["capture_screenshot"]
        case .script:
          guard let script, script.usesPreviews else { return [] }
          return script.usesIsovalue
            ? ["set_iso_value", "wait_until_rendered", "capture_screenshot"]
            : ["get_transfer_function", "set_transfer_function", "wait_until_rendered", "capture_screenshot"]
      }
    }
  }

  struct Workflow: Decodable {
    let id: String
    let fallbackDescription: String?
    let fallbackModes: [String]?
    private enum CodingKeys: String, CodingKey {
      case id, fallbackDescription = "description", fallbackModes = "modes", offer, steps
    }
    // Optional presentation metadata; capabilities always come from the compiled steps.
    let offer: [String: String]?
    var steps: [Step]

    var function: ScriptFunction? { steps.compactMap { $0.script?.function }.first }
    var description: String { function?.description ?? fallbackDescription ?? "" }
    var modes: [String]? { function?.modes ?? fallbackModes }
    var usesIsovalue: Bool { steps.contains { $0.script?.usesIsovalue == true } }
    var usesPreviews: Bool { steps.contains { $0.script?.usesPreviews == true } }
    var usesImages: Bool { usesPreviews || steps.contains { $0.kind == .screenshot } }

    func available(native: Set<String>, mode: VoiceAgentFeatures.Mode?, imagesAllowed: Bool) -> Bool {
      if usesImages && !imagesAllowed { return false }
      if let modes, !modes.contains(mode?.rawValue ?? "") { return false }
      return steps.allSatisfy { $0.requiredTools.isSubset(of: native) }
    }

    var definition: [String: Any] {
      if let function {
        return ["name": id, "description": description, "inputSchema": function.schema]
      }
      let properties: [String: Any] = usesPreviews && !usesIsovalue
        ? ["channel": ["type": "integer", "minimum": 0, "maximum": 3]] : [:]
      return ["name": id, "description": description,
              "inputSchema": ["type": "object", "additionalProperties": false, "properties": properties]]
    }
  }

}

// Each invocation returns data or a proposed command, never an execution handle
// to the model. The dispatcher alone commits a proposed change.
@MainActor
final class AssistantScriptRuntime {
  private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "BorgVR", category: "Assistant")
  private unowned let workspace: any AssistantWorkspace
  private let model: any AssistantDecisionModel
  private let imageModel: any AssistantImageModel
  private let generalImagesAllowed: Bool
  let tools = AssistantPreviewTools()
  private(set) var effectInFlight = false
  var onDiagnostic: ((String, String) -> Void)?
  var onScriptLine: ((Int?) -> Void)?
  var onRetry: ((String) -> Void)?
  var direct: Bool { !(model is any AssistantPreviewModel) }

  struct KnowledgeAccess {
    let id: String
    let read: Bool
    let learn: Bool
  }

  struct Output {
    var report: [String: Any] = [:]
    var findings: [String: Any]?
    var images: [(id: String, png: Data)] = []
    var note: String?
    var decision: AssistantDecision?
  }

  init(workspace: any AssistantWorkspace, model: any AssistantDecisionModel, imageModel: any AssistantImageModel,
       generalImagesAllowed: Bool) {
    self.workspace = workspace
    self.model = model
    self.imageModel = imageModel
    self.generalImagesAllowed = generalImagesAllowed
  }

  // Script-owned report fields are observations, never commands. Only explicitly
  // emitted numeric findings can outlive the invocation in conversation state.
  @MainActor private final class Report {
    var fields: [String: Any] = [:]
    var measurements: [String: [Double]] = [:]
    var note: String?
    var published = false
    var previews: [Frame] = []
    var previewRows: [[String: Any]] { fields["previews"] as? [[String: Any]] ?? [] }
    private var rowCount = 0

    func register(in script: CommandInterpreter, imaging: GSCImaging<Frame>? = nil) {
      script.registerCommand("emit", [.string, .restString]) { [self] args in
        guard case .string(let kind) = args[0], case .strings(let values) = args[1],
              let key = values.first else { return .invalidArguments }
        if kind == "note", values.count == 1, note == nil {
          note = key
          return .success
        }
        guard !published || kind == "field" else { return .invalidArguments }
        func validKey(_ name: String) -> Bool {
          !name.isEmpty && name.utf8.count <= 64 && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
        }
        @MainActor func scalar(_ text: String) -> Any {
          if let id = imaging?.frame(text)?.id { return id }
          if let flag = Bool(text) { return flag }
          if let number = Double(text), number.isFinite { return number }
          return text
        }
        guard values.allSatisfy({ $0.utf8.count <= 256 }) else { return .invalidArguments }
        if kind != "preview" {
          guard validKey(key), !["previews", "previews_rendered", "note"].contains(key) else { return .invalidArguments }
        }
        switch kind {
        case "finding":
          guard values.count == 2, let value = Double(values[1]), value.isFinite,
                measurements.count < 8 || measurements[key] != nil,
                measurements[key, default: []].count < 32 else { return .invalidArguments }
          measurements[key, default: []].append(value)
        case "field":
          guard values.count == 2, fields.count < 32, fields[key] == nil else { return .invalidArguments }
          fields[key] = scalar(values[1])
        case "row", "preview":
          guard values.count <= 17, !values.count.isMultiple(of: 2) else { return .invalidArguments }
          var row: [String: Any] = [:]
          for i in stride(from: 1, to: values.count, by: 2) {
            guard validKey(values[i]), row[values[i]] == nil else { return .invalidArguments }
            row[values[i]] = scalar(values[i + 1])
          }
          let table: String
          if kind == "preview" {
            guard let frame = imaging?.frame(key), row["id"] == nil, previewRows.count < 32,
                  !previewRows.contains(where: { $0["id"] as? String == frame.id }) else { return .invalidArguments }
            previews.append(frame)
            row["id"] = frame.id
            table = "previews"
          } else {
            guard !row.isEmpty, rowCount < 32,
                  fields[key] == nil || fields[key] is [[String: Any]] else { return .invalidArguments }
            rowCount += 1
            table = key
          }
          var rows = fields[table] as? [[String: Any]] ?? []
          rows.append(row)
          fields[table] = rows
        default: return .invalidArguments
        }
        return .success
      }
    }
  }

  private struct Frame {
    let id: String
    let setting: AssistantPreviewTools.Setting
    let image: any AssistantPreviewFrame
    let mode: VoiceAgentFeatures.Mode?

    @MainActor func candidate() throws -> AssistantPreviewTools.Candidate {
      let png = try image.png()
      if image.isRaw { AssistantScriptTiming.current?.encodedPreviews += 1 }
      return .init(id: id, setting: setting, png: png, mode: mode)
    }
  }

  private func traceState(_ label: String, _ state: [String: Any]) {
    if let onDiagnostic, let line = try? VoiceAgentPolicy.encoded(state) {
      onDiagnostic(label, line)
    }
  }

  func run(_ asset: AssistantKnowledge.Script, parameters: [String: String], at version: AssistantEvidenceVersion,
           request: String, state: [String: Any], deadline: ContinuousClock.Instant, access: KnowledgeAccess,
           progress: @escaping (AssistantKnowledgeActivity.Phase, String?) -> Void) async throws -> Output {
    let script = try asset.compile().program
    for (name, value) in parameters { script.setVariable(name, value) }
    script.onLine = { [weak self] line in self?.onScriptLine?(line) }
    defer { onScriptLine?(nil) }
    guard asset.usesPreviews else {
      let report = Report()
      report.register(in: script)
      script.registerCommand("progress", [.int, .int]) { args in
        guard case .int(let count) = args[0], case .int(let limit) = args[1], limit > 0,
              (0...limit).contains(count) else { return .invalidArguments }
        progress(.executing, "\(count) / \(limit)")
        return .success
      }
      try await execute(script, asset: asset, version: version, deadline: deadline)
      guard report.note != nil || !report.fields.isEmpty else { throw VoiceAgentError.commandFailed }
      return Output(report: report.fields, findings: report.measurements, note: report.note)
    }
    guard let channel = Int(parameters["channel"] ?? "0"), (0...3).contains(channel) else {
      throw AssistantCommandRejection(detail: "Expected a transfer-function channel from 0 to 3.")
    }
    let timing = AssistantScriptTiming()
    return try await AssistantScriptTiming.local.withValue(timing) {
      try await RenderOperationTiming.local.withValue(timing.render) {
        try await runImaging(script, asset: asset, channel: channel, at: version, request: request,
                             initialMode: (state["renderMode"] as? String).flatMap(VoiceAgentFeatures.Mode.init(rawValue:)),
                             initialIso: (state["normalizedIsoValue"] as? NSNumber)?.floatValue,
                             deadline: deadline, timing: timing, access: access, progress: progress)
      }
    }
  }

  private func check(_ version: AssistantEvidenceVersion, deadline: ContinuousClock.Instant) throws {
    try Task.checkCancellation()
    try version.validate(workspace.evidenceVersion, stage: "script.check")
    guard ContinuousClock.now < deadline else { throw VoiceAgentError.timedOut }
  }

  private func execute(_ script: CommandInterpreter, asset: AssistantKnowledge.Script,
                       version: AssistantEvidenceVersion, deadline: ContinuousClock.Instant,
                       afterBatch: () -> Void = {}) async throws {
    try check(version, deadline: deadline)
    while true {
      let result = try await script.runAsyncBatch()
      try check(version, deadline: deadline)
      afterBatch()
      if result == .finished { return }
      guard result == .success else {
        Self.log.error("Assistant GSC \(asset.assetName, privacy: .public):\(script.lastErrorLine ?? 0) \(result.description, privacy: .public)")
        throw VoiceAgentError.commandFailed
      }
    }
  }

  private func runImaging(_ script: CommandInterpreter, asset: AssistantKnowledge.Script,
                          channel: Int, at version: AssistantEvidenceVersion, request: String,
                          initialMode: VoiceAgentFeatures.Mode?, initialIso: Float?,
                          deadline: ContinuousClock.Instant, timing: AssistantScriptTiming, access: KnowledgeAccess,
                          progress: @escaping (AssistantKnowledgeActivity.Phase, String?) -> Void) async throws -> Output {
    var output = Output()
    let report = Report()
    let vision = model as? any AssistantPreviewModel
    let scope = workspace.factMode == .off ? nil : workspace.factScope
    let canLearn = access.learn && workspace.factMode == .on
    script.setVariable("channel", String(channel))
    script.setVariable("model", vision == nil ? "0" : "1")
    script.setVariable("can_select_images", generalImagesAllowed && vision != nil ? "1" : "0")
    let enabledModes = workspace.features.modes
    let canSwitch = initialMode.map(enabledModes.contains) == true &&
      workspace.operations().contains { $0["name"] as? String == "set_render_mode" }
    for mode in VoiceAgentFeatures.Mode.allCases {
      let available = enabledModes.contains(mode) && (mode == initialMode || canSwitch)
      script.setVariable("can_" + mode.rawValue, available ? "1" : "0")
    }

    func check() throws { try self.check(version, deadline: deadline) }
    func command(_ name: String, _ arguments: [String: Any]) async throws -> [String: Any] {
      try Task.checkCancellation()
      try version.validate(workspace.evidenceVersion, stage: "script.\(name).before")
      let result = try await workspace.execute(name, arguments: arguments, at: version)
      try Task.checkCancellation()
      try version.validate(workspace.evidenceVersion, stage: "script.\(name).after")
      try AssistantCommandRejection.check(result)
      return result
    }
    enum Original {
      case transfer([[Int]])
      case isovalue(Float)
    }
    var original: Original?
    var previewMode = initialMode
    var stored = false
    var useRaw = timing.prefersRawCapture
    func restore() async throws {
      switch original {
      case .transfer(let samples):
        _ = try await command("set_transfer_function", ["channel": channel, "samples": samples])
      case .isovalue(let value):
        _ = try await command("set_iso_value", ["value": value])
      case nil: throw VoiceAgentError.protocolViolation
      }
      if let initialMode, let previewMode, previewMode != initialMode {
        _ = try await command("set_render_mode", ["mode": initialMode.rawValue])
      }
      previewMode = initialMode
      effectInFlight = false
      original = nil
    }
    script.registerCommand("storetf", []) { [weak script] _ in
      guard let script, !stored, !report.published else { return .invalidArguments }
      stored = true
      return script.suspend {
        let state = try await command("get_transfer_function", ["channel": channel])
        let table = state["structuredContent"] as? [String: Any]
        guard let samples = table?["samples"] as? [[Int]], (2...65536).contains(samples.count),
              table?["samplesArePreview"] as? Bool != true else { throw VoiceAgentError.commandFailed }
        original = .transfer(samples)
        return ""
      }
    }
    // Each capture retains its own mode; restoretf returns to the pre-script mode.
    script.registerCommand("rendermode", [.string]) { [weak script, self] args in
      guard let script, case .transfer = original,
            case .string(let value) = args[0], let mode = VoiceAgentFeatures.Mode(rawValue: value),
            enabledModes.contains(mode), mode == initialMode || canSwitch else { return .invalidArguments }
      guard mode != previewMode else { return .success }
      return script.suspend { [self] in
        effectInFlight = true
        _ = try await command("set_render_mode", ["mode": mode.rawValue])
        previewMode = mode
        return ""
      }
    }
    script.registerCommand("storeiso", []) { _ in
      guard !stored, !report.published, initialMode == .iso, enabledModes.contains(.iso),
            let initialIso, (0...1).contains(initialIso) else { return .invalidArguments }
      stored = true
      original = .isovalue(initialIso)
      previewMode = .iso
      return .success
    }
    script.registerCommand(asset.usesIsovalue ? "restoreiso" : "restoretf", []) { [weak script] _ in
      guard let script else { return .invalidArguments }
      return script.suspend {
        try await restore()
        return ""
      }
    }
    func capture(_ previewWidth: Int, _ previous: (any AssistantPreviewFrame)?) async throws -> any AssistantPreviewFrame {
      _ = try await command("wait_until_rendered", ["timeout_seconds": 5])
      if useRaw {
        let start = ContinuousClock.now
        let raw = try await workspace.capturePreviewFrame(maxWidth: previewWidth, previous: previous, at: version)
        timing.record(.rawCapture, duration: start.duration(to: .now))
        try Task.checkCancellation()
        try version.validate(workspace.evidenceVersion, stage: "script.afterCapture")
        if let raw {
          timing.rawFrames += 1
          return raw
        }
        useRaw = false
      }
      let result = try await command("capture_screenshot", ["include_alpha": true, "max_width": previewWidth])
      guard let content = result["content"] as? [[String: Any]], let raw = content.first?["data"] as? String,
            raw.utf8.count <= 4_000_000, let png = Data(base64Encoded: raw), let image = workspace.decodePreviewFrame(png) else {
        throw VoiceAgentError.commandFailed
      }
      return image
    }
    let imaging = GSCImaging<Frame>()
    let prefix = "scan-" + String(UUID().uuidString.prefix(8))
    var renders = 0
    var writes = 0
    var current: AssistantPreviewTools.Setting?
    var pendingProgress: (Int, Int)?
    script.registerCommand("isovalue", [.float]) { [weak script, self] args in
      guard let script, case .isovalue = original, writes < 512,
            case .float(let value) = args[0], (0...1).contains(value) else { return .invalidArguments }
      return script.suspend { [self] in
        writes += 1
        effectInFlight = true
        _ = try await command("set_iso_value", ["value": value])
        current = .isovalue(value)
        return ""
      }
    }
    imaging.register(in: script, smoothstep: { [self] target, ramp, palette in
      guard target == channel, case .transfer(let original) = original, writes < 512 else { throw VoiceAgentError.protocolViolation }
      writes += 1
      let samples = ramp.samples(count: original.count, rainbow: palette == "rainbow")
        .map { [Int($0.x), Int($0.y), Int($0.z), Int($0.w)] }
      effectInFlight = true
      _ = try await command("set_transfer_function", ["channel": channel, "samples": samples])
      current = .transfer(channel: channel, ramp: ramp, palette: palette)
    }, capture: { size, previous in
      guard let current, original != nil, renders < 512 else { throw VoiceAgentError.protocolViolation }
      let image = try await capture(size, previous?.image)
      renders += 1
      timing.captures += 1
      return Frame(id: "\(prefix)-\(renders)", setting: current, image: image, mode: previewMode)
    }, difference: { before, after in
      try await AssistantScriptTiming.difference(before.image, after.image, color: true)
    }, progress: { pendingProgress = ($0, $1) })

    report.register(in: script, imaging: imaging)
    var seriesStart = 0
    var shownImages: Set<String> = []
    var descriptions: [AssistantPreviewDescription] = []
    var observations: [AssistantPreviewRecord] = []
    var selection: AssistantPreviewSelection?
    var parentSelection: AssistantPreviewSelection?
    // Historical descriptions are selection inputs only. They are never exposed
    // as captured images, and a miss leaves the script free to gather new ones.
    script.registerValueCommand("recall", [.string]) { [weak script, self] args in
      guard let script, !stored, !report.published, case .string(let instructions) = args[0]
      else { return .status(.invalidArguments) }
      guard let vision, access.read, let scope, workspace.factMode != .off, workspace.factScope == scope,
            let rows = workspace.datasetFacts.attempt({
              try workspace.datasetFacts.versions(scope).first?.series?.first { $0.id == access.id }?.rows ?? []
            }), !rows.isEmpty else { return .value("none") }
      let modes = enabledModes.filter { $0 == initialMode || canSwitch }
      var available: [String: AssistantPreviewTools.Candidate] = [:]
      var lines: [AssistantPreviewDescription] = []
      for (index, row) in rows.enumerated() {
        let number = String(index + 1)
        guard let candidate = row.candidate(id: "\(prefix)-saved-\(number)", channel: channel,
                                             modes: modes, usesIsovalue: asset.usesIsovalue) else { continue }
        available[number] = candidate
        lines.append(.init(id: number, description: row.line, historical: true))
      }
      guard !available.isEmpty else { return .value("none") }
      return .status(script.suspend { [self] in
        progress(.selectingPreview, nil)
        let start = ContinuousClock.now
        defer { timing.recordModelTime(since: start) }
        let choice = try await selectPreview(using: vision, request: request,
          instructions: instructions, previews: .descriptions(lines), check: check)
        guard let id = choice.previewID, let candidate = available[id], let line = lines.first(where: { $0.id == id }),
              workspace.factMode != .off, workspace.factScope == scope else { return "none" }
        // Bind only the chosen setting to a fresh, invocation-local handle.
        _ = tools.publish([candidate], at: version, direct: false)
        descriptions = [.init(id: candidate.id, description: line.description, historical: true)]
        selection = .init(previewID: candidate.id, rgb: choice.rgb)
        report.published = true
        output.report = ["historical_setting": id, "source": access.id]
        traceState("dataset knowledge selection", output.report)
        return choice.rgb == nil ? "original" : "colored"
      })
    }
    script.registerValueCommand("selected", [.string]) { args in
      guard case .string(let key) = args[0], let id = selection?.previewID,
            let row = report.previewRows.first(where: { $0["id"] as? String == id }),
            let value = row[key] else { return .status(.invalidArguments) }
      return .value(String(describing: value))
    }
    // Keep earlier IDs usable, but describe and select only the new series.
    script.registerCommand("refine", []) { [self] _ in
      guard report.published, let selectionID = selection?.previewID, output.decision == nil,
            report.previewRows.count < 32 else { return .invalidArguments }
      traceState("preview refinement", ["id": selectionID])
      seriesStart = tools.candidates.count
      parentSelection = selection
      selection = nil
      stored = false
      current = nil
      report.published = false
      return .success
    }
    script.registerCommand("publish", [.string]) { [weak script, self] args in
      guard let script, case .string(let note) = args[0], !report.published,
            !report.previews.isEmpty, original == nil else { return .invalidArguments }
      return script.suspend { [self] in
        try check()
        let items = try AssistantScriptTiming.measure(.previewSelection) {
          try report.previews.map { try $0.candidate() }
        }
        let previous = tools.candidates.prefix(seriesStart)
        output.images = tools.publish(Array(previous) + items, at: version, direct: direct)
        output.report = report.fields
        output.report["note"] = note
        output.report["previews_rendered"] = renders
        output.findings = report.measurements
        report.published = true
        report.previews.removeAll()
        imaging.clear()
        onDiagnostic?("script timing", timing.summary(channel: channel, completed: true))
        traceState("script report", output.report)
        return ""
      }
    }

    script.registerCommand("describe", [.int, .string]) { [weak script, self] args in
      guard let script, report.published, descriptions.last?.id != tools.candidates.last?.id,
            case .int(let size) = args[0], (1...32).contains(size), case .string(let instructions) = args[1]
      else { return .invalidArguments }
      return script.suspend { [self] in
        try check()
        let series = Array(tools.candidates.dropFirst(seriesStart))
        let start = ContinuousClock.now
        defer { timing.recordModelTime(since: start) }
        let captions = try await describePreviews(series, using: imageModel,
          instructions: instructions, batchSize: size, check: check, progress: progress)
        for (candidate, caption) in zip(series, captions) {
          if let row = AssistantPreviewRecord(candidate, description: caption.description) {
            observations.append(row)
            descriptions.append(.init(id: caption.id, description: row.line))
          } else {
            descriptions.append(caption)
          }
        }
        return ""
      }
    }
    for (name, directImages) in [("select", false), ("select_images", true)] {
      script.registerValueCommand(name, [.string]) { [weak script, self] args in
        guard let script, let vision, report.published, selection == nil, case .string(let instructions) = args[0]
        else { return .status(.invalidArguments) }
        let series = tools.candidates.dropFirst(seriesStart)
        guard !series.isEmpty else { return .status(.invalidArguments) }
        let previews: AssistantPreviewInput
        if directImages {
          guard generalImagesAllowed else { return .status(.invalidArguments) }
          previews = .images(Array(series))
        } else {
          let captions = descriptions.suffix(series.count)
          guard captions.map(\.id) == series.map(\.id) else { return .status(.invalidArguments) }
          previews = .descriptions(Array(captions))
        }
        return .status(script.suspend { [self] in
          progress(.selectingPreview, nil)
          let start = ContinuousClock.now
          defer { timing.recordModelTime(since: start) }
          var result = try await selectPreview(using: vision, request: request, instructions: instructions,
                                               previews: previews, check: check)
          if directImages { shownImages.formUnion(previews.ids) }
          if let parentSelection {
            // Refinement changes only the preview, not the requested tint.
            result = .init(previewID: result.previewID ?? parentSelection.previewID, rgb: parentSelection.rgb)
          }
          selection = result
          guard result.previewID != nil else {
            return result.allowFallback ? "none" : "stop"
          }
          return result.rgb == nil ? "original" : "colored"
        })
      }
    }
    // A script may only propose a validated model selection. The ordinary tool
    // dispatcher checks the live context and permissions again before writing.
    for name in AssistantKnowledge.previewWriteTools {
      script.registerCommand(name, []) { [self] _ in
        guard let selection, let id = selection.previewID, output.decision == nil,
              name != AssistantKnowledge.coloredPreviewTool || selection.rgb != nil else { return .invalidArguments }
        var arguments: [String: Any] = ["id": id]
        if name == AssistantKnowledge.coloredPreviewTool { arguments["rgb"] = selection.rgb }
        guard let encoded = try? VoiceAgentPolicy.encoded(arguments) else { return .invalidArguments }
        traceState("preview selection", arguments)
        output.decision = .init(kind: .tool, operation: name, arguments: encoded, text: nil)
        return .success
      }
    }
    var nextUpdate = ContinuousClock.now
    defer {
      if !report.published && writes > 0 { onDiagnostic?("script timing", timing.summary(channel: channel, completed: false)) }
    }
    do {
      try await execute(script, asset: asset, version: version, deadline: deadline) {
        if let (count, limit) = pendingProgress, ContinuousClock.now >= nextUpdate || count == limit || report.published {
          progress(.executing, "\(count) / \(limit)")
          pendingProgress = nil
          nextUpdate = ContinuousClock.now + .milliseconds(120)
        }
      }
      guard report.published else { throw VoiceAgentError.commandFailed }
      output.report.merge(report.fields) { original, _ in original }
      output.note = report.note
      if !descriptions.isEmpty { tools.described(descriptions) }
      tools.provided(.init(attached: shownImages))
      if canLearn, let scope, !observations.isEmpty, observations.count == descriptions.count,
         workspace.factMode == .on, workspace.factScope == scope {
        workspace.datasetFacts.attempt {
          try workspace.datasetFacts.remember(.init(id: access.id, rows: observations), in: scope)
        }
      }
      return output
    } catch {
      // Keep the frame on Stop or takeover. Otherwise restore the original settings.
      if effectInFlight, original != nil, !Task.isCancelled, workspace.evidenceVersion == version { try await restore() }
      throw error
    }
  }

  private func describePreviews(_ series: [AssistantPreviewTools.Candidate], using model: any AssistantImageModel,
                                instructions: String, batchSize: Int, check: () throws -> Void,
                                progress: (AssistantKnowledgeActivity.Phase, String?) -> Void) async throws -> [AssistantPreviewDescription] {
    var descriptions: [AssistantPreviewDescription] = []
    for start in stride(from: 0, to: series.count, by: batchSize) {
      let images = try series.dropFirst(start).prefix(batchSize).map { item in
        guard let png = item.png else { throw VoiceAgentError.protocolViolation }
        return (id: item.id, png: png)
      }
      progress(.describingPreviews, "\(start + images.count) / \(series.count)")
      let context = AssistantPreviewDescriptionContext(previewCount: series.count, firstPreviewIndex: start + 1,
                                                      instructions: instructions)
      let batch = try await model.retryStructuredPhase(onRetry: { self.onRetry?($0) }) {
        try check()
        let described = try await model.describePreviews(images, context: context)
        try check()
        guard described.count == images.count else { throw AssistantRunFailure.modelDecisionInvalid }
        return try zip(images, described).map { image, text -> AssistantPreviewDescription in
          let description = text.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !description.isEmpty else { throw AssistantRunFailure.modelDecisionInvalid }
          return .init(id: image.id, description: String(description.prefix(400)))
        }
      }
      descriptions += batch
    }
    try check()
    traceState("preview descriptions", ["previews": descriptions.map { ["id": $0.id, "description": $0.description] }])
    return descriptions
  }

  private func selectPreview(using model: any AssistantPreviewModel, request: String, instructions: String,
                             previews: AssistantPreviewInput, check: () throws -> Void) async throws -> AssistantPreviewSelection {
    var correction: String?
    return try await model.retryStructuredPhase(onRetry: { self.onRetry?($0) }) {
      try check()
      let prompt = correction.map { instructions + "\n" + $0 } ?? instructions
      let selection = try await model.selectPreview(request: request, instructions: prompt, previews: previews)
      try check()
      func reject(_ reason: String) throws -> Never {
        if correction != nil { throw AssistantCommandRejection(detail: reason) }
        correction = reason
        throw AssistantRunFailure.modelDecisionInvalid
      }
      if let id = selection.previewID {
        guard previews.ids.contains(id) else {
          try reject("Unknown preview_id. Copy an exact ID from the supplied previews. Available IDs: " +
                     previews.ids.joined(separator: ", "))
        }
        if let rgb = selection.rgb, rgb.count != 3 || !rgb.allSatisfy({ (0...1).contains($0) }) {
          try reject("Invalid rgb. Supply exactly three numbers in 0...1 or null.")
        }
      } else if selection.rgb != nil {
        try reject("With a null preview_id, rgb must also be null.")
      }
      return selection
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
