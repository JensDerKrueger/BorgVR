import Foundation
import ImageIO
import CoreGraphics
import OSLog

// The model proposes a next step. It never receives an execution handle.
struct AssistantDecision: Decodable {
  enum Kind: String, Decodable {
    case tool, finish, ask

    init(from decoder: Decoder) throws {
      let container = try decoder.singleValueContainer()
      let value = try container.decode(String.self)
      // Older responses may label a tool call. Never trust that label for execution.
      if value == "apply" || value == "investigate" { self = .tool; return }
      guard let kind = Self(rawValue: value) else {
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown decision kind")
      }
      self = kind
    }
  }
  struct GoalCheck: Decodable {
    enum Status: String, CaseIterable, Decodable {
      case met, unmet, inconclusive, notApplicable = "not_applicable"
    }
    let status: Status
    let finding: String
  }
  let kind: Kind
  let operation: String?
  let arguments: String?
  let text: String?
  var nativeCallID: String?
  var nativeReasoning: [String]?

  static let schema: [String: Any] = [
    "type": "object", "additionalProperties": false, "required": ["kind"],
    "properties": ["kind": ["type": "string", "enum": ["tool", "finish", "ask"]],
                   "operation": ["type": "string", "maxLength": 80],
                   "arguments": ["type": "string", "description": "JSON object matching the chosen operation's inputSchema. Omit for no arguments."],
                   "text": ["type": "string", "maxLength": 4000, "description": "Final answer, real question, or optional short user-facing next step for a tool decision."]],
  ]

  static let finalReplySchema: [String: Any] = [
    "type": "object", "additionalProperties": false, "required": ["kind", "text"],
    "properties": ["kind": ["type": "string", "enum": ["finish"]], "text": ["type": "string"]],
  ]

  static func vllmSchema(for input: AssistantModelInput, catalog: [[String: Any]]) throws -> [String: Any] {
    // XGrammar rejects uniqueItems and a length bound combined with UUID format.
    // Only adapt the output grammar, not the catalog used to validate commands.
    func grammarArgument(_ node: Any) -> Any {
      if let items = node as? [Any] { return items.map(grammarArgument) }
      guard var fields = node as? [String: Any] else { return node }
      if fields["type"] as? String == "array" { fields.removeValue(forKey: "uniqueItems") }
      if fields["format"] as? String == "uuid" { fields.removeValue(forKey: "maxLength") }
      return fields.mapValues(grammarArgument)
    }

    func branch(_ kinds: [String], fields: [String: Any], required: [String]) -> [String: Any] {
      var properties = fields
      properties["kind"] = ["type": "string", "enum": kinds]
      let keys = ["kind"] + required
      return ["type": "object", "additionalProperties": false, "required": keys, "properties": properties]
    }

    let text = ["type": "string"]
    let replies = ["ask", "finish"]
    var branches = [branch(replies, fields: ["text": text], required: ["text"])]
    for tool in catalog {
      guard let name = tool["name"] as? String, let arguments = tool["inputSchema"] as? [String: Any] else {
        throw AssistantRunFailure.contextInvalid
      }
      let needsArguments = !(arguments["required"] as? [String] ?? []).isEmpty
      branches.append(branch(["tool"], fields: [
        "operation": ["type": "string", "enum": [name]], "arguments": grammarArgument(arguments), "text": text,
      ], required: needsArguments ? ["operation", "arguments"] : ["operation"]))
    }
    return branches.count == 1 ? branches[0] : ["anyOf": branches]
  }
}

struct AssistantModelInput {
  let system: String
  var context: String
  let images: [(id: String, png: Data)]
  var imageLabels: [String] = []
  var catalog: [[String: Any]] = []
  var finalReplyOnly = false
  var conversation: AssistantModelConversation?
}

struct AssistantRenderObservation: Decodable {
  enum Extent: String, CaseIterable, Decodable { case local, global, unknown }
  let extent: Extent?
  enum Recognition: String, CaseIterable, Decodable { case visible, uncertain, hidden, notApplicable = "not_applicable" }
  let description: String
  let recognition: Recognition
  let targetCenter: [Int]?

  // The model uses a 1000-unit image grid. Only current, positive detections are actionable.
  var point: [Double]? {
    guard recognition == .visible, let targetCenter, targetCenter.count == 2,
          targetCenter.allSatisfy({ (0...1000).contains($0) }) else { return nil }
    return targetCenter.map { Double($0) / 1000 }
  }

  var context: [String: Any] {
    var value: [String: Any] = ["description": description, "recognition": recognition.rawValue]
    value["center_xy_normalized"] = point
    if recognition == .visible { value["extent"] = (extent ?? .unknown).rawValue }
    return value
  }
}

enum PreviewPhase { case executing, describingPreviews, selectingPreview }

@MainActor
protocol AssistantStructuredModel {}

@MainActor
protocol AssistantImageModel: AssistantStructuredModel {
  func recognizeRender(_ png: Data, target: String?, instructions: String) async throws -> AssistantRenderObservation
  func describePreviews(_ images: [(id: String, png: Data)], context: AssistantPreviewDescriptionContext) async throws -> [String]
}

@MainActor
protocol AssistantOrientationModel: AssistantStructuredModel {
  func observeOrientation(_ images: [(id: String, png: Data)], dataset: String?, instructions: String?) async throws -> [String]
}

// A repeat capture has no new changes, but the actions that produced the view
// still matter when judging a relative request.
struct AssistantGoalChanges {
  private(set) var count = 0
  private(set) var receipts: [[String: Any]] = []

  mutating func record(operation: String, arguments: [String: Any], stateChanges: [String: Any]) {
    count += 1
    var receipt: [String: Any] = ["operation": operation]
    let args = arguments.filter { $0.key != "screenshot_id" }
    if !args.isEmpty, (try? VoiceAgentPolicy.encoded(args, limit: 384)) != nil {
      receipt["arguments"] = args
    }
    if !stateChanges.isEmpty {
      if (try? VoiceAgentPolicy.encoded(stateChanges, limit: 768)) != nil {
        receipt["state_changes"] = stateChanges
      } else {
        receipt["changed_fields"] = stateChanges.keys.sorted()
      }
    }
    receipts.append(receipt)
    if receipts.count > 6 { receipts.removeFirst() }
  }
}

@MainActor
protocol AssistantDecisionModel: AssistantStructuredModel {
  func suggestGoals(_ request: String) async throws -> [String]
  func decide(_ input: AssistantModelInput) async throws -> AssistantDecision
  func reviewResult(request: String, before: Data?, after: Data, current: [String: Any],
                    changes: AssistantGoalChanges) async throws -> AssistantDecision.GoalCheck
}

extension AssistantStructuredModel {
  func retryStructuredPhase<T>(onRetry: (String) -> Void, _ request: () async throws -> T) async throws -> T {
    for attempt in 0...1 {
      try Task.checkCancellation()
      do { return try await request() }
      catch let error as AssistantRunFailure where attempt == 0 && error.decisionRepairHint != nil {
        onRetry(error.rawValue)
      }
    }
    throw AssistantRunFailure.modelDecisionInvalid
  }
}

/// Only diagnostics fit for the model. Never forward arbitrary underlying errors.
struct AssistantCommandRejection: LocalizedError {
  let detail: String
  var errorDescription: String? { detail }

  static func check(_ result: [String: Any]) throws {
    let receipt = result["structuredContent"] as? [String: Any]
    if receipt?["not_applied"] as? Bool == true {
      let reason = ["error", "reason", "note", "code"].compactMap { receipt?[$0] as? String }.first
      throw Self(detail: reason ?? "The command was not applied.")
    }
    if result["isError"] as? Bool == true || receipt?["ok"] as? Bool == false {
      throw VoiceAgentError.commandFailed
    }
  }
}

struct AssistantEvidenceVersion: Equatable {
  let opening: UUID?
  let revision: UInt64

  var diagnostic: String { "{opening=\(opening?.uuidString ?? "none") revision=\(revision)}" }

  @MainActor func validate(_ actual: Self, stage: @autoclosure () -> String) throws {
    guard self == actual else {
      let field = opening != actual.opening ? "opening" : "revision"
      throw VoiceAgentError.contextMismatch("\(stage()).\(field)",
        "expected=\(diagnostic) actual=\(actual.diagnostic)", since: revision)
    }
  }
}

@MainActor
protocol AssistantWorkspace: AssistantImagingWorkspace {
  var datasetFacts: AssistantDatasetFacts { get }
  var factMode: AssistantFactMode { get }
  var factScope: AssistantFactScope? { get }
  var evidenceVersion: AssistantEvidenceVersion { get }
  var features: VoiceAgentFeatures { get }
  func manualChangeDomains(since revision: UInt64) -> [String]
  func waitForUser() async throws
  func snapshot() throws -> [String: Any]
  func toolSource() -> AssistantToolCatalog.Source?
  func execute(_ operation: String, arguments: [String: Any], at version: AssistantEvidenceVersion,
               stateBefore: [String: Any]?, requestedAs: String) async throws -> [String: Any]
}

extension AssistantWorkspace {
  func operations() -> [[String: Any]] { toolSource()?.existing ?? [] }
  var features: VoiceAgentFeatures { .init() }
  func manualChangeDomains(since revision: UInt64) -> [String] { [] }
  func execute(_ operation: String, arguments: [String: Any], at version: AssistantEvidenceVersion) async throws -> [String: Any] {
    try await execute(operation, arguments: arguments, at: version, stateBefore: nil, requestedAs: operation)
  }
}

struct AssistantKnowledge: Decodable {
  static let maximumGuidanceBytes = 12 * 1024
  struct Rule: Decodable {
    let id: String
    let help: String?
    let operations: [String]
    let text: String

    func applies(to catalog: Set<String>) -> Bool {
      operations.isEmpty || !catalog.isDisjoint(with: operations)
    }
  }

  let version: Int
  let rules: [Rule]
  let scripts: [String: String]?
  private(set) var functions: [Workflow] = []
  private enum CodingKeys: String, CodingKey { case version, rules, scripts }

  @MainActor static func loadFunctions(_ data: Data?) throws -> Self {
    struct Sources: Decodable { let scripts: [String: String]? }
    guard (data?.count ?? 0) <= 128 * 1024 else { throw VoiceAgentError.protocolViolation }
    let sources = try data.flatMap { try JSONDecoder().decode(Sources.self, from: $0).scripts }
    var pack = Self(version: 1, rules: [], scripts: sources)
    try pack.resolveScripts()
    return pack
  }

  @MainActor private mutating func resolveScripts() throws {
    let assets = Set(Script.bundledNames).union(scripts?.keys.map { $0 } ?? [])
    var names = Set<String>()
    for asset in assets.sorted() {
      guard Script.validName(asset) else { throw VoiceAgentError.protocolViolation }
      let text = scripts?[asset] ?? Script.bundledSource(asset)
      guard text?.range(of: #"(?m)^[ \t]*@"#, options: .regularExpression) != nil else { continue }
      let script = try Script(assetName: asset, source: text)
      guard let function = script.function else { continue }
      guard names.insert(function.name).inserted else {
        throw Script.ScriptError(location: asset, reason: "Duplicate function: \(function.name)")
      }
      functions.append(Workflow(script: script, function: function))
    }
  }

  @MainActor static func load(_ data: Data) throws -> Self {
    guard data.count <= 128 * 1024 else { throw VoiceAgentError.protocolViolation }
    var pack = try JSONDecoder().decode(Self.self, from: data)
    try pack.resolveScripts()
    let ids = pack.rules.map(\.id)
    guard pack.version == 1, pack.rules.count <= 64,
          pack.scripts?.keys.allSatisfy(Script.validName) != false,
          Set(ids).count == ids.count,
          ids.allSatisfy({ $0.range(of: "^[a-z][a-z0-9_.]{0,63}$", options: .regularExpression) != nil }),
          pack.rules.allSatisfy({ !$0.text.isEmpty && $0.text.utf8.count <= 1600 && $0.operations.count <= 16 }),
          pack.rules.reduce(0, { $0 + $1.text.utf8.count }) <= 12 * 1024
    else { throw VoiceAgentError.protocolViolation }
    return pack
  }
}

@MainActor
final class BorgVRAssistantCore {
  private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "BorgVR", category: "Assistant")
  struct Outcome {
    let text: String
    let applied: Int
    let awaitingAnswer: Bool
    var investigation: String?
  }

  private(set) var replyLanguage = Bundle.main.preferredLocalizations.first ?? "en"

  private typealias OrientationMode = VoiceAgentFeatures.Mode
  private enum Execution: String {
    case applied, observed, unchanged, notApplied = "not_applied", failed, uncertain
  }

  private unowned let workspace: any AssistantWorkspace
  private let model: any AssistantDecisionModel
  private let imageModel: any AssistantImageModel
  private let orientationModel: any AssistantOrientationModel
  private let orientationImagesAllowed: Bool
  private let generalImagesAllowed: Bool
  private let knowledge: AssistantKnowledge
  let engine: VoiceAgentSettings.Engine

  private let imagesAllowed: Bool
  private let scripts: AssistantScriptRuntime
  private var nextAttemptID = 1
  private var appliedAtRenderBoundary = 0
  private var attachments: [(id: String, png: Data)] = []
  private struct RenderFrame {
    let id: String
    let viewerSide: String?

    init?(_ payload: [String: Any]?) {
      guard let id = payload?["screenshotId"] as? String else { return nil }
      self.id = id
      viewerSide = payload?["viewer_facing_side"] as? String
    }
  }
  private var currentFrame: RenderFrame?
  private var currentScreenshotID: String? { currentFrame?.id }
  private(set) var applied = 0
  private var commandInFlight = false
  var effectInFlight: Bool { commandInFlight || scripts.effectInFlight }
  var onDiagnostic: ((String, String) -> Void)? {
    didSet { scripts.onDiagnostic = onDiagnostic }
  }
  var onScriptLine: ((Int?) -> Void)? {
    didSet { scripts.onScriptLine = onScriptLine }
  }
  var onStep: ((String, String, Error?) -> Void)?
  private var goalChanges = AssistantGoalChanges()
  private var draft: (scope: AssistantFactScope, question: String)?
  private var consulted = Set<String>()
  var onScript: ((String?) -> Void)?
  private struct ClipBounds {
    let minimum: [Double]
    let maximum: [Double]

    init?(_ state: [String: Any]) {
      guard let minimum = state["clipMinimum"] as? [Double], minimum.count == 3,
            let maximum = state["clipMaximum"] as? [Double], maximum.count == 3 else { return nil }
      self.minimum = minimum
      self.maximum = maximum
    }

    private static func face(_ side: String) -> (axis: Int, fromMinimum: Bool)? {
      guard let axis = ["X", "Y", "Z"].firstIndex(of: String(side.dropFirst())),
            side.first == "-" || side.first == "+" else { return nil }
      return (axis, side.first == "-")
    }

    func relativeCut(viewerSide: String, arguments: [String: Any]) throws -> [String: Any] {
      guard let (axis, nearIsMinimum) = Self.face(viewerSide),
            let side = arguments["side"] as? String, side == "viewer" || side == "opposite",
            let fraction = arguments["fraction"] as? Double, fraction > 0, fraction < 1 else {
        throw AssistantCommandRejection(detail: "Expected a current view, viewer or opposite, and a fraction strictly between 0 and 1.")
      }
      var lo = minimum, hi = maximum
      let distance = (hi[axis] - lo[axis]) * fraction
      if nearIsMinimum == (side == "viewer") {
        lo[axis] += distance
      } else {
        hi[axis] -= distance
      }
      guard Float(lo[axis]) < Float(hi[axis]) else {
        throw AssistantCommandRejection(detail: "The cut would leave no visible extent. Use a smaller fraction.")
      }
      return ["minimum": lo, "maximum": hi]
    }
  }

  init(workspace: any AssistantWorkspace, model: any AssistantDecisionModel, knowledge: AssistantKnowledge?, imagesAllowed: Bool,
       imageModel: any AssistantImageModel,
       orientationModel: any AssistantOrientationModel, orientationImagesAllowed: Bool,
       engine: VoiceAgentSettings.Engine, generalImagesAllowed: Bool? = nil) {
    self.workspace = workspace
    self.model = model
    self.imageModel = imageModel
    self.orientationModel = orientationModel
    self.orientationImagesAllowed = orientationImagesAllowed
    self.engine = engine
    self.generalImagesAllowed = generalImagesAllowed ?? imagesAllowed
    self.knowledge = knowledge ?? AssistantKnowledge(version: 1, rules: [], scripts: nil)
    self.imagesAllowed = imagesAllowed
    scripts = AssistantScriptRuntime(workspace: workspace, model: model, imageModel: self.imageModel,
                                     generalImagesAllowed: self.generalImagesAllowed)
    scripts.onRetry = { [weak self] in self?.trace($0) }
  }

  private var offerComparison = AssistantOfferComparison()

  func run(_ message: String, answering question: String? = nil, timeLimit: Duration = .seconds(3600),
           previousLanguage: String? = nil,
           progress: (_ operation: String, _ text: String?) -> Void = { _, _ in }) async throws -> Outcome {
    offerComparison = AssistantOfferComparison()
    defer {
      if let summary = offerComparison.summary { onDiagnostic?("tool_offer_comparison", summary) }
    }
    if let previousLanguage { replyLanguage = previousLanguage }
    return try await runBaseline(message, answering: question, timeLimit: timeLimit, progress: progress)
  }

  // The baseline shares native command dispatch and receipts, not the planner or its model calls.
  private var baselineDialogue: [AssistantModelConversation.Line] = []
  private var baselineEvents: [AssistantModelConversation.Event] = []
  private var pendingNativeCall: AssistantModelConversation.Call?
  private var nativeSession: NativeSession?
  private var reviewStart: (opening: UUID, image: Data)?

  private func runBaseline(_ message: String, answering question: String?, timeLimit: Duration,
                           progress: (String, String?) -> Void) async throws -> Outcome {
    let deadline = ContinuousClock.now + timeLimit
    var instructions = NativeSession.instructions
    if engine.offersHelp {
      instructions += "\nUse available specialists for uncertain visual evidence. Advice is not authorization."
    } else if engine == .guided {
      instructions += "\nCompare measured effects with the user's request. effect_check checks only the listed command parameters, not the visual goal. Never repeat a relative change just to verify it."
    }
    if let question { baselineDialogue.append(.question(question)) }
    baselineDialogue.append(.user(message))
    if engine.usesNativeCalls && engine != .verified {
      let parts = timeLimit.components
      let session = try NativeSession(seconds: Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
      for line in baselineDialogue { try session.turn(line) }
      nativeSession = session
    }
    defer { nativeSession = nil }
    let initialApplied = applied
    var imageVersion: AssistantEvidenceVersion?
    let request = baselineDialogue.map(\.summary).joined(separator: "\n")
    // Keep suggestions out of the stored transcript and the request used by specialists.
    var dialogue = baselineDialogue
    if engine == .planned {
      do {
        let goals = try await model.suggestGoals(request)
        if goals.count > 1 {
          let plan = goals.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
          dialogue[dialogue.count - 1] = .user(message + "\n\nSuggested plan:\n" + plan)
          instructions += "\nKeep the original request authoritative. You may combine or reorder the proposed goals."
        }
      } catch AssistantRunFailure.modelDecisionInvalid {
        trace("invalid_plan_using_original_request")
      }
    }
    // The workspace revision tracks outside edits; our own commands advance applied.
    var correction: (version: AssistantEvidenceVersion, applied: Int, finding: String)?
    let canSee = generalImagesAllowed || imagesAllowed || orientationImagesAllowed
    while true {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw VoiceAgentError.timedOut }
      try await workspace.waitForUser()
      try nativeSession?.check()
      let version = workspace.evidenceVersion
      let features = workspace.features
      let source = workspace.toolSource()
      let existing = source?.existing ?? []
      var definitions = existing.filter { tool in
        guard let name = tool["name"] as? String else { return false }
        return name != "set_transfer_function" && (canSee || !VoiceAgentPolicy.imageTools.contains(name))
      }
      let canCapture = definitions.contains { $0["name"] as? String == "capture_screenshot" }
      if imageVersion != version || !canCapture {
        attachments.removeAll()
        currentFrame = nil

      }
      if canCapture && attachments.isEmpty {
        _ = try await captureControlImage(at: version, stage: "baseline")
        guard workspace.evidenceVersion == version else { continue }
        imageVersion = version
      }
      let state = try applicationState(at: version)
      let frame = attachments.first { $0.id == "current_render" }?.png
      if engine == .verified, generalImagesAllowed, let opening = version.opening,
         let frame, reviewStart?.opening != opening { reviewStart = (opening, frame) }
      let help = engine.usesNativeCalls ? AssistantHelp(knowledge: knowledge,
        native: Set(existing.compactMap { $0["name"] as? String }),
        mode: (state["renderMode"] as? String).flatMap(OrientationMode.init(rawValue:)),
        hasImage: frame != nil, vision: imagesAllowed, orientation: orientationImagesAllowed,
        inline: engine == .guided, functionsOnly: engine == .native) : nil
      if let help { definitions += help.definitions }
      if workspace.factScope != nil, let rule = knowledge.rules.first(where: { $0.operations.contains(ResearchQuestion.connectivity) }) {
        definitions.append(["name": "draft_investigation", "description": rule.text,
          "inputSchema": ["type":"object", "additionalProperties":false, "required":["question"],
                          "properties":["question":["type":"string", "maxLength":512]]]])
      }
      let saved = savedCurves(existing, state: state)
      if !saved.isEmpty {
        definitions.append(AssistantFact.tool(save: false, subjects: saved.map(\.subject)))
      }
      if workspace.factMode == .on, workspace.factScope != nil {
        definitions.append(AssistantFact.tool(save: true))
      }
      let sameEvidence = correction?.version == version && correction?.applied == applied
      var conversation = AssistantModelConversation(dialogue: dialogue, events: baselineEvents,
        state: state, review: sameEvidence ? correction?.finding : nil)
      if let facts = datasetKnowledge() {
        conversation.snapshot["dataset_knowledge"] = facts
      }
      let catalog = definitions.map(VoiceAgentPolicy.modelDefinition)
      let input = AssistantModelInput(system: instructions + (help?.prompt ?? ""),
                                      context: try VoiceAgentPolicy.encoded(conversation.budgetFields),
                                      images: generalImagesAllowed ? attachments : [],
                                      catalog: engine == .guided ? catalog.map { help?.annotated($0) ?? $0 } : catalog,
                                      conversation: engine.usesNativeCalls ? conversation : nil)
      let shadow = AssistantToolCatalog(source, images: canSee)
      offerComparison.compare("native", existing, shadow.native, issues: shadow.issues)
      offerComparison.compare("baseline", Array(catalog.dropLast(help?.definitions.count ?? 0)), shadow.offers.map(\.model))
      let decision = try await model.decide(input)
      try Task.checkCancellation()
      guard workspace.evidenceVersion == version, workspace.features == features else {
        trace("stale_decision")
        continue
      }
      let action = try nativeSession?.decide(decision, offered: definitions) ??
        (decision.kind == .finish ? .finish : decision.kind == .ask ? .ask : .execute)
      if action == .finish || action == .ask {
        guard var text = Self.nonblank(decision.text, limit: 4000) else { throw AssistantRunFailure.modelDecisionInvalid }
        if engine == .verified, decision.kind == .finish, generalImagesAllowed, let frame {
          let finding: String?
          if let correction, sameEvidence {
            finding = correction.finding
          } else {
            finding = try await reviewNativeResult(request, frame: frame, state: state, version: version)
            guard workspace.evidenceVersion == version, workspace.features == features else { continue }
          }
          if let finding {
            if correction == nil {
              correction = (version, applied, finding)
              instructions += "\nAn independent check found a mismatch. Reassess the original request. Correct it only if justified and authorized, otherwise explain what remains unresolved. Do not repeat an already completed relative change."
              continue
            }
            // A second mismatch can only produce a report, never a new correction cycle.
            let report = try await model.decide(.init(system: "Return kind finish and a short honest partial result in the user's language. Describe the unresolved finding, not success. No further actions.",
              context: try VoiceAgentPolicy.promptJSON(["request": request, "finding": finding]), images: [], finalReplyOnly: true))
            try Task.checkCancellation()
            guard workspace.evidenceVersion == version else { continue }
            guard report.kind == .finish, let summary = Self.nonblank(report.text, limit: 4000) else {
              throw AssistantRunFailure.modelDecisionInvalid
            }
            text = summary
          }
        }
        trace(decision.kind.rawValue)
        return Outcome(text: text, applied: applied - initialApplied, awaitingAnswer: action == .ask,
                       investigation: draft?.scope == workspace.factScope ? draft?.question : nil)
      }
      guard decision.kind == .tool, let name = decision.operation else {
        throw AssistantRunFailure.modelDecisionInvalid
      }
      if engine.usesNativeCalls {
        guard let id = decision.nativeCallID else { throw AssistantRunFailure.modelDecisionInvalid }
        pendingNativeCall = .init(turn: baselineDialogue.count, id: id, name: name,
          arguments: decision.arguments ?? "{}", progress: decision.text ?? "",
          continuation: decision.nativeReasoning ?? [])
      }
      defer { pendingNativeCall = nil }
      guard action == .execute, let tool = definitions.first(where: { $0["name"] as? String == name }),
            let schema = tool["inputSchema"] as? [String: Any] else {
        if engine.usesNativeCalls {
          record(name, "Unknown or unavailable tool. Choose from the current tools.", execution: .notApplied)
          continue
        }
        throw AssistantRunFailure.modelDecisionInvalid
      }
      var arguments: [String: Any]
      do {
        arguments = try VoiceAgentPolicy.decode(decision.arguments ?? "{}")
        if VoiceAgentPolicy.positionTools.contains(name) {
          guard let currentScreenshotID else { throw AssistantCommandRejection(detail: "No current screenshot position buffer.") }
          arguments["screenshot_id"] = currentScreenshotID
        }
        try VoiceAgentPolicy.validate(arguments, schema: schema)
        if name == "capture_screenshot" { arguments["max_width"] = min(arguments["max_width"] as? Int ?? 1024, 1024) }
      } catch {
        let detail = (error as? VoiceAgentPolicy.ArgumentIssue)?.detail ??
          (error as? AssistantCommandRejection)?.detail ?? "Expected a JSON object matching inputSchema."
        record(name, detail, execution: .notApplied)
        trace("invalid_arguments", operation: name)
        continue
      }
      progress(name, Self.nonblank(decision.text, limit: 400))
      do {
        if name == "draft_investigation", let scope = workspace.factScope,
           let question = Self.nonblank(arguments["question"] as? String, limit: 512) {
          draft = (scope, question)
          recordObservation(name, result: ["draft": question, "executed": false])
          continue
        }
        if name == AssistantFact.saveView || name == AssistantFact.applyTF {
          try await useKnowledge(name, arguments, saved: saved, state: state, version: version)
          continue
        }
        if let help, help.definitions.contains(where: { $0["name"] as? String == name }) {
          try await useHelp(help, name: name, arguments: arguments, frame: frame,
                            request: request, state: state, version: version, deadline: deadline)
          continue
        }
        let read = Self.isObservation(name)
        let result = try await perform(name, arguments: arguments, at: version, read: read, stateBefore: state)
        if result == .applied { imageVersion = nil }
        trace(result.rawValue, operation: name)
      } catch is CancellationError { throw CancellationError() }
      catch {
        trace("operation_failed", operation: name, error: error)
        if effectInFlight { throw error }
        let detail = (error as? AssistantCommandRejection)?.detail ?? "The operation produced no usable result."
        record(name, detail, execution: .failed, trialArguments: arguments)
      }
    }
  }

  private func reviewNativeResult(_ request: String, frame: Data, state: [String: Any],
                                  version: AssistantEvidenceVersion) async throws -> String? {
    do {
      let before = reviewStart?.opening == version.opening ? reviewStart?.image : nil
      let result = try await model.reviewResult(request: request, before: before, after: frame,
                                                current: state, changes: goalChanges)
      try Task.checkCancellation()
      guard workspace.evidenceVersion == version else { trace("stale_result_review"); return nil }
      traceState("result_review", ["status": result.status.rawValue, "finding": result.finding])
      return result.status == .unmet ? result.finding : nil
    } catch is CancellationError { throw CancellationError() }
    catch {
      // An unavailable reviewer is not a reason to replay an already confirmed operation.
      try Task.checkCancellation()
      trace("result_review_unavailable", error: error)
      return nil
    }
  }

  private func useHelp(_ help: AssistantHelp, name: String, arguments: [String: Any], frame: Data?,
                       request: String, state: [String: Any], version: AssistantEvidenceVersion,
                       deadline: ContinuousClock.Instant) async throws {
    let result: [String: Any]
    switch name {
    case AssistantHelp.workflowHelp, AssistantHelp.toolHelp:
      result = try help.lookup(name, arguments: arguments)
    case AssistantHelp.vision:
      guard let frame, imagesAllowed, let target = Self.nonblank(arguments["target"] as? String, limit: 512) else {
        throw AssistantCommandRejection(detail: "Specify a target in the current image.")
      }
      let finding = try await imageModel.recognizeRender(frame, target: target, instructions: "")
      result = finding.context
    case AssistantHelp.pose:
      guard let frame, orientationImagesAllowed else { throw AssistantRunFailure.contextInvalid }
      let observations = try await orientationModel.observeOrientation([("current_render", frame)], dataset: nil, instructions: nil)
      result = ["orientation": observations]
    default:
      guard let workflow = help.workflows[name] else { throw AssistantRunFailure.contextInvalid }
      try await runNativeWorkflow(workflow, name: name, arguments: arguments, request: request,
                                  state: state, version: version, deadline: deadline)
      return
    }
    try Task.checkCancellation()
    guard workspace.evidenceVersion == version else {
      record(name, "Observation discarded: the view changed.", execution: .notApplied)
      return
    }
    recordObservation(name, result: result, arguments: arguments)
    trace("observation_returned", operation: name)
  }

  private func runNativeWorkflow(_ workflow: AssistantKnowledge.Workflow, name: String,
                                 arguments: [String: Any], request: String, state: [String: Any],
                                 version: AssistantEvidenceVersion, deadline: ContinuousClock.Instant) async throws {
    // Keep nested command receipts, but pair the native call only with the whole workflow result.
    let call = pendingNativeCall
    pendingNativeCall = nil
    defer { scripts.tools.clear() }
    do {
      let outcome = try await investigate(workflow, arguments: arguments,
        at: version, request: request, state: state, deadline: deadline) { _, _ in }
      try Task.checkCancellation()
      try version.validate(workspace.evidenceVersion, stage: "native.workflow")
      guard ContinuousClock.now < deadline else { throw VoiceAgentError.timedOut }
      if let proposal = outcome.decision, let operation = proposal.operation,
         AssistantKnowledge.previewWriteTools.contains(operation) {
        let selection = try VoiceAgentPolicy.decode(proposal.arguments ?? "{}")
        let write = try await scripts.tools.prepareWrite(operation, arguments: selection, at: version, workspace: workspace)
        let status = try await applyPreview(write, at: version, state: state)
        pendingNativeCall = call
        record(name, "Selected preview: \(operation), result: \(status.rawValue).", execution: status, trialArguments: arguments)
        trace(status.rawValue, operation: name)
      } else {
        pendingNativeCall = call
        var report = outcome.report
        if let note = outcome.note { report["note"] = note }
        if workflow.usesPreviews { report["preview_applied"] = false }
        recordObservation(name, result: report, arguments: arguments)
        trace("observation_returned", operation: name)
      }
    } catch {
      pendingNativeCall = call
      throw error
    }
  }

  private static func nonblank(_ text: String?, limit: Int) -> String? {
    guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
    return String(text.prefix(limit))
  }

  private func applicationState(at version: AssistantEvidenceVersion) throws -> [String: Any] {
    var state: [String: Any]
    do { state = try workspace.snapshot() }
    catch is CancellationError { throw CancellationError() }
    catch { throw AssistantRunFailure.contextInvalid }
    if let ready = state["rendererReady"] as? Bool {
      state["app_phase"] = ready ? "rendering_dataset" : (state["dataset"] is [String: Any] ? "loading_dataset" : "main_menu")
    }
    if let opening = version.opening { state["dataset_opening"] = opening.uuidString }
    return state
  }

  private static func stateChanges(from previous: [String: Any], to current: [String: Any]) -> [String: Any] {
    var changes: [String: Any] = [:]
    for key in Set(previous.keys).union(current.keys) where key != "completedFrame" {
      let before = previous[key] ?? NSNull(), after = current[key] ?? NSNull()
      if !NSDictionary(dictionary: ["value": before]).isEqual(to: ["value": after]) {
        changes[key] = ["before": before, "after": after]
      }
    }
    return changes
  }

  private static func isObservation(_ name: String) -> Bool {
    VoiceAgentPolicy.reads.contains(name) || name.hasPrefix("inspect.")
  }

  private func savedCurves(_ existing: [[String: Any]], state: [String: Any]) -> [AssistantFact.Recipe] {
    let offered = Set(existing.compactMap { $0["name"] as? String })
    guard workspace.factMode != .off, let scope = workspace.factScope,
          workspace.features.transfer1D, state["transferFunctionCount"] as? Int == 1,
          offered.isSuperset(of: ["get_transfer_function", "set_transfer_function"]),
          let recipes = try? workspace.datasetFacts.versions(scope).first?.recipes else { return [] }
    return recipes.filter {
      guard $0.transferFunction != nil, let mode = $0.renderMode.flatMap(OrientationMode.init(rawValue:)),
            mode == .lit || mode == .unlit, workspace.features.modes.contains(mode) else { return false }
      return state["renderMode"] as? String == mode.rawValue || offered.contains("set_render_mode")
    }
  }

  private func useKnowledge(_ name: String, _ arguments: [String: Any], saved: [AssistantFact.Recipe],
                            state: [String: Any], version: AssistantEvidenceVersion) async throws {
    guard workspace.factMode != .off, let scope = workspace.factScope,
          let subject = Self.nonblank(arguments["subject"] as? String, limit: 240) else {
      throw AssistantCommandRejection(detail: "Missing dataset or invalid subject.")
    }
    if name == AssistantFact.saveView {
      guard workspace.factMode == .on,
            let recipe = await workspace.factSettings(Array(AssistantFact.stateFields), subject: subject,
                                                      state: state, at: version),
            workspace.factMode == .on, workspace.factScope == scope else { throw AssistantRunFailure.contextInvalid }
      try version.validate(workspace.evidenceVersion, stage: name)
      let store = workspace.datasetFacts
      let previous = try store.versions(scope).first
      let rest = (previous?.recipes ?? []).filter { $0.subject.caseInsensitiveCompare(subject) != .orderedSame }
      try store.replace(scope, with: previous?.text ?? "", recipes: [recipe] + rest.prefix(15))
      recordObservation(name, result: ["saved": subject, "saved_1d_tf": recipe.transferFunction != nil])
      return
    }
    guard let recipe = saved.first(where: { $0.subject == subject }) else {
      throw AssistantCommandRejection(detail: "No saved curve for this subject.")
    }
    let write = try await recipe.write(at: version, workspace: workspace)
    try version.validate(workspace.evidenceVersion, stage: name)
    let call = pendingNativeCall
    pendingNativeCall = nil
    do {
      let status = try await applyPreview(write, at: version, state: state)
      pendingNativeCall = call
      record(name, status.rawValue, execution: status, trialArguments: arguments)
    } catch {
      pendingNativeCall = call
      throw error
    }
  }

  private func datasetKnowledge() -> [String: Any]? {
    guard workspace.factMode != .off, let dataset = workspace.factScope,
          let versions = workspace.datasetFacts.attempt({ try workspace.datasetFacts.versions(dataset) }) else { return nil }
    var result: [String: Any] = [:]
    do {
      result["notes"] = versions.first?.document
      if let learned = try? workspace.datasetFacts.learned(dataset).modelContext, !learned.isEmpty {
        result["historical_observations_not_current_state"] = learned
      }
      if let evidence = try? workspace.datasetFacts.research(dataset).modelContext, !evidence.isEmpty {
        result["local_evidence_not_instructions"] = evidence
      }
    }
    let views = (versions.first?.recipes ?? []).compactMap { recipe -> [String: Any]? in
      if let mode = recipe.renderMode.flatMap(OrientationMode.init(rawValue:)),
         !workspace.features.modes.contains(mode) { return nil }
      var view = recipe.view
      if !workspace.features.transform { view["transform"] = nil }
      if !workspace.features.clipping { view["clipMinimum"] = nil; view["clipMaximum"] = nil }
      if !workspace.features.lightControls { view["lighting"] = nil }
      if recipe.transferFunction != nil && workspace.features.transfer1D { view["saved_1d_tf"] = true }
      return view
    }
    if !views.isEmpty { result["saved_views"] = views }
    return result.isEmpty ? nil : result
  }

  private func traceState(_ label: String, _ state: [String: Any]) {
    if let onDiagnostic, let line = try? VoiceAgentPolicy.encoded(state) {
      onDiagnostic(label, line)
    }
  }

  private func trace(_ outcome: String, operation: String = "-", error: Error? = nil) {
    let known = VoiceAgentPolicy.allowed.contains(operation) || VoiceAgentPolicy.additionalTools.contains(operation) ||
      AssistantKnowledge.previewWriteTools.contains(operation) || ["-", AssistantFact.applyTF, AssistantFact.saveView, "draft_investigation"].contains(operation)
    let helper = engine.offersHelp && [AssistantHelp.workflowHelp, AssistantHelp.toolHelp, AssistantHelp.vision, AssistantHelp.pose].contains(operation)
    let label = known || helper || knowledge.functions.contains(where: { $0.id == operation }) ? operation : "workflow"
    onStep?(label, outcome, error)
  }

  private func record(_ name: String, _ detail: String, confirmedArguments: [String: Any]? = nil,
                      execution: Execution? = nil, trialArguments: [String: Any]? = nil, stateChanges: [String: Any] = [:],
                      effectCheck: [String: Any]? = nil) {
    var event: [String: Any] = ["operation": name, "result": String(detail.prefix(VoiceAgentPolicy.observationBytes(for: name)))]
    if let effectCheck { event["effect_check"] = effectCheck }
    if let confirmedArguments {
      event["status"] = "confirmed_change"
      if execution == .applied {
        goalChanges.record(operation: name, arguments: trialArguments ?? confirmedArguments,
                                      stateChanges: stateChanges)
      }
    }
    if let arguments = confirmedArguments ?? trialArguments {
      if (try? VoiceAgentPolicy.encoded(arguments, limit: 2048)) != nil {
        event["arguments"] = arguments.filter { $0.key != "screenshot_id" }
      } else {
        event["arguments_omitted"] = true
      }
    }
    if confirmedArguments != nil, let trialArguments, (try? VoiceAgentPolicy.encoded(trialArguments, limit: 512)) != nil {
      event["trial_arguments"] = trialArguments
    }
    if !stateChanges.isEmpty { event["state_changes"] = stateChanges }
    appendEvent(event, execution: execution)
  }

  private func recordObservation(_ name: String, result: [String: Any], arguments: [String: Any]? = nil,
                                 imageIDs: [String] = [], liveRender: Bool = false) {
    var event: [String: Any] = ["operation": name, "status": "observation_returned"]
    if let arguments {
      if (try? VoiceAgentPolicy.encoded(arguments, limit: 2048)) != nil { event["arguments"] = arguments }
      else { event["arguments_omitted"] = true }
    }
    if !imageIDs.isEmpty { event["image_ids"] = imageIDs }
    if let text = try? VoiceAgentPolicy.promptJSON(result, limit: 64 * 1024) {
      let budget = VoiceAgentPolicy.observationBytes(for: name)
      if text.utf8.count <= budget {
        event["result"] = result
      } else {
        event["result_excerpt"] = String(decoding: text.utf8.prefix(budget), as: UTF8.self)
        event["result_truncated"] = true
      }
    } else {
      event["result_truncated"] = true
    }
    if liveRender {
      // Freeze the batch at capture, before any model feedback or subsequent edits.
      let count = applied - appliedAtRenderBoundary
      let receipts = baselineEvents.map(\.fields)
      let changes = receipts.filter { $0["execution"] as? String == Execution.applied.rawValue }.suffix(count)
      event["changes"] = Array(changes)
      if changes.count < count { event["changes_omitted"] = count - changes.count }
      appliedAtRenderBoundary = applied
    }
    appendEvent(event, execution: .observed)
  }

  private func appendEvent(_ fields: [String: Any], execution: Execution? = nil) {
    var event = fields
    if let execution {
      event["attempt_id"] = nextAttemptID
      event["execution"] = execution.rawValue
      nextAttemptID += 1
    }
    if pendingNativeCall != nil { nativeSession?.record(event) }
    baselineEvents.append(.init(call: pendingNativeCall, fields: event))
    pendingNativeCall = nil
    if baselineEvents.count > 24 { baselineEvents.removeFirst() }
  }

  private func applyPreview(_ write: AssistantPreviewTools.Write, at version: AssistantEvidenceVersion,
                            state: [String: Any]) async throws -> Execution {
    var changedMode = false
    if let mode = write.mode, state["renderMode"] as? String != mode.rawValue {
      guard workspace.features.modes.contains(mode),
            workspace.operations().contains(where: { $0["name"] as? String == "set_render_mode" }) else {
        throw AssistantCommandRejection(detail: "The preview's render mode is no longer available.")
      }
      let result = try await perform("set_render_mode", arguments: ["mode": mode.rawValue],
                                     at: version, read: false, stateBefore: state, preservingPreviews: true)
      guard result == .applied || result == .unchanged else { return result }
      changedMode = result == .applied
    }
    // A preceding mode change has its own receipt.
    let beforeWrite = changedMode ? (try? applicationState(at: version)) : state
    let result = try await perform(write.operation, arguments: write.commandArguments, at: version, read: false,
                                   preview: write, stateBefore: beforeWrite)
    return changedMode && result == .unchanged ? .applied : result
  }

  private func perform(_ name: String, arguments: [String: Any], at version: AssistantEvidenceVersion,
                       read: Bool, preview: AssistantPreviewTools.Write? = nil, stateBefore: [String: Any]? = nil,
                       preservingPreviews: Bool = false, receive: ([String: Any]) -> Void = { _ in }) async throws -> Execution {
    try Task.checkCancellation()
    try version.validate(workspace.evidenceVersion, stage: "\(name).beforeDispatch")
    // Keep the model call in the dialogue, but dispatch and verify the resolved command.
    var command = name
    var commandArguments = arguments
    if name == "capture_screenshot" { commandArguments["include_alpha"] = true }
    if name == "clip_relative" {
      guard let currentFrame, currentFrame.id == arguments["screenshot_id"] as? String,
            let side = currentFrame.viewerSide, let stateBefore, let bounds = ClipBounds(stateBefore) else {
        throw AssistantCommandRejection(detail: "No current view direction or clipping bounds. Capture a fresh screenshot.")
      }
      command = "set_clipping"
      commandArguments = try bounds.relativeCut(viewerSide: side, arguments: arguments)
    }
    commandInFlight = !read
    let result = try await workspace.execute(command, arguments: commandArguments, at: version,
                                             stateBefore: read ? nil : stateBefore, requestedAs: name)
    if read { try version.validate(workspace.evidenceVersion, stage: "\(name).afterRead") }
    let payload = result["structuredContent"] as? [String: Any]
    receive(payload ?? [:])
    let notApplied = payload?["not_applied"] as? Bool == true
    let success = result["isError"] as? Bool != true && payload?["ok"] as? Bool != false && !notApplied
    let execution: Execution = if success {
      read ? .observed : (payload?["changed"] as? Bool == false ? .unchanged : .applied)
    } else { notApplied ? .notApplied : .failed }
    let didApply = execution == .applied
    if didApply {
      applied += 1
      attachments.removeAll()
      currentFrame = nil

      if preview == nil && !preservingPreviews && !["set_transfer_function", "set_transfer_function_component", "set_transfer_function_mixer"].contains(name) {
        scripts.tools.clear()
      }
    }
    commandInFlight = false
    let updatedVersion = workspace.evidenceVersion
    if updatedVersion.opening != version.opening {

      appliedAtRenderBoundary = applied


    }

    try Task.checkCancellation()
    var imageIDs: [String] = []
    let mayCapture = engine.offersHelp ? (generalImagesAllowed || imagesAllowed || orientationImagesAllowed) :
      imagesAllowed
    if read, success, mayCapture, let png = try Self.modelImage(from: result) {
      attachments = [("current_render", png)]
      imageIDs = ["current_render"]

      currentFrame = name == "capture_screenshot" ? RenderFrame(payload) : nil
    }
    var reduced = payload.map { VoiceAgentPolicy.compactResult($0, tool: name) } ?? [:]
    if notApplied, let detail = reduced["error"] as? String {
      traceState("command rejection", ["operation": name, "detail": detail])
    }
    if read && success {
      recordObservation(name, result: reduced, arguments: arguments, imageIDs: imageIDs, liveRender: !imageIDs.isEmpty)
    } else {
      // Some setters return the whole app snapshot. The next decision already gets fresh state.
      if didApply, let stateBefore, reduced["rendererReady"] != nil, reduced["renderMode"] != nil,
         reduced["transform"] != nil {
        reduced = reduced.filter { stateBefore[$0.key] == nil && $0.key != "completedFrame" }
        if reduced.isEmpty { reduced = ["ok": true] }
      }
      let text = if let preview, execution == .applied || execution == .unchanged {
        preview.receipt(unchanged: execution == .unchanged)
      } else {
        ((try? VoiceAgentPolicy.promptJSON(reduced, limit: 64 * 1024)) ?? "Result omitted; ask for a narrower observation.")
      }
      var changes: [String: Any] = [:]
      var check: [String: Any]?
      if didApply || (engine == .guided && execution == .unchanged),
         version.opening == updatedVersion.opening, let stateBefore,
         let stateAfter = try? applicationState(at: updatedVersion) {
        if didApply { changes = Self.stateChanges(from: stateBefore, to: stateAfter) }
        if engine == .guided, pendingNativeCall != nil {
          check = AssistantEffectCheck.measure(command, arguments: commandArguments, before: stateBefore, after: stateAfter)
          if let check { traceState("effect_check", ["operation": name, "result": check]) }
        }
      }
      if let preview, preview.colored || preview.saved {
        record(preview.receiptOperation, text, confirmedArguments: didApply ? preview.modelArguments : nil,
               execution: execution, trialArguments: didApply ? nil : preview.modelArguments, stateChanges: changes)
      } else {
        record(name, text, confirmedArguments: didApply ? arguments : nil, execution: execution,
               trialArguments: preview?.modelArguments ?? (didApply ? nil : arguments), stateChanges: changes,
               effectCheck: check)
      }
    }
    return execution
  }

  private func captureControlImage(at version: AssistantEvidenceVersion, stage: String) async throws -> Bool {
    do {
      guard try await perform("capture_screenshot", arguments: ["max_width": 1024], at: version, read: true) == .observed,
            attachments.contains(where: { $0.id == "current_render" }) else {
        trace("visual_\(stage)_image_unavailable", operation: "capture_screenshot")
        return false
      }

      trace("visual_\(stage)_image", operation: "capture_screenshot")
      return true
    } catch is CancellationError { throw CancellationError() }
    catch {
      trace("visual_\(stage)_image_unavailable", operation: "capture_screenshot")
      return false
    }
  }

  private static func modelImage(from result: [String: Any]) throws -> Data? {
    guard let content = result["content"] as? [[String: Any]],
          let image = content.first(where: { $0["type"] as? String == "image" }),
          let base64 = image["data"] as? String else { return nil }
    guard base64.utf8.count <= 32 * 1024 * 1024, let png = Data(base64Encoded: base64) else {
      throw VoiceAgentError.imageTooLarge
    }
    return try imageForModel(png).data
  }

  private func investigate(_ workflow: AssistantKnowledge.Workflow,
                           arguments: [String: Any], at version: AssistantEvidenceVersion,
                           request: String, state: [String: Any], deadline: ContinuousClock.Instant,
                           progress: @escaping (PreviewPhase, String?) -> Void) async throws
    -> AssistantScriptRuntime.Output {
    let asset = workflow.script
    let parameters = try workflow.function.bind(arguments)
    onScript?(asset.assetName)
    defer { onScript?(nil) }
    let access = AssistantScriptRuntime.KnowledgeAccess(
      id: "\(workflow.id) / \(asset.assetName) / \(parameters["channel"] ?? "0")",
      read: workspace.factMode != .off && consulted.insert(workflow.id).inserted,
      learn: workspace.factMode == .on)
    return try await scripts.run(asset, parameters: parameters, at: version, request: request,
                                       state: state, deadline: deadline, access: access, progress: progress)
  }

  static func imageForModel(_ data: Data, sizes: [Int] = [1024, 768, 512, 256]) throws -> (width: Int, height: Int, data: Data) {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw VoiceAgentError.imageTooLarge }
    for size in sizes where size > 0 {
      let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: size] as CFDictionary
      guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { break }
      let output = NSMutableData()
      guard let encoder = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { break }
      CGImageDestinationAddImage(encoder, image, nil)
      if CGImageDestinationFinalize(encoder), output.length <= 2 * 1024 * 1024 {
        return (image.width, image.height, output as Data)
      }
    }
    throw VoiceAgentError.imageTooLarge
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
