import Foundation

func ke(_ key: String) -> String {
#if SWIFT_PACKAGE
  let bundle = Bundle.module
#else
  let bundle = Bundle.main
#endif
  return NSLocalizedString(key, tableName: "KnowledgeEditor", bundle: bundle, comment: "")
}

// The ID is local to the graph. Only the numbered payload crosses the model boundary.
public struct KnowledgeChoice: Equatable {
  let id: String
  let description: String
  let capabilities: [String]

  init(id: String, description: String, children: [String]) {
    self.id = id
    self.description = description
    var seen: Set<String> = [description]
    capabilities = children.filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  func payload(number: Int) -> [String: Any] {
    var result: [String: Any] = ["number": number, "description": description]
    if !capabilities.isEmpty { result["capabilities"] = capabilities }
    return result
  }
}

public struct KnowledgeOperations {
  let observations: Set<String>
  let changes: Set<String>

  let automatic: Set<String>
  let protocols: Set<String>
  let helpTools: Set<String>

  public init(observations: Set<String>, changes: Set<String>, automatic: Set<String>? = nil,
              protocols: Set<String> = [], helpTools: Set<String>? = nil) {
    self.helpTools = helpTools ?? observations.union(changes)
    self.protocols = protocols
    self.observations = observations
    self.changes = changes
    self.automatic = automatic ?? observations
  }

  func allowed(for kind: NodeKind, workflows: Set<String>, onRender: Bool = false, runOnSelection: Bool = false) -> Set<String> {
    let tools = switch kind {
      case .method: observations.union(workflows).union(changes)
      case .automatic: onRender ? automatic : automatic.intersection(observations.union(changes)).union(workflows)
      case .observe, .verify: observations.union(workflows)
      case .apply: changes
      default: Set<String>()
    }
    return runOnSelection ? tools.intersection(automatic.union(workflows)) : tools
  }
}

enum NodeKind: String, CaseIterable {
  case root, noDataset, datasetOpen, goal, method, sequence, automatic, observe, apply, verify

  var isMethod: Bool { self == .method || self == .sequence }

  var isWorkspace: Bool { self == .noDataset || self == .datasetOpen }

  var title: String {
    switch self {
      case .root: ke("Root")
      case .noDataset: ke("No dataset open")
      case .datasetOpen: ke("Dataset open")
      case .goal: ke("Goal")
      case .method: ke("Decision")
      case .sequence: ke("Sequence")
      case .automatic: ke("Automatic operation")
      case .observe: ke("Observe")
      case .apply: ke("Apply step")
      case .verify: ke("Verify")
    }
  }

  var level: Int {
    switch self {
      case .root: 0
      case .noDataset, .datasetOpen: 1
      case .goal: 2
      case .method, .sequence: 3
      case .automatic, .observe, .apply, .verify: 4
    }
  }

  var childKinds: [Self] {
    switch self {
      case .root: [.noDataset, .datasetOpen, .goal]
      case .noDataset, .datasetOpen: [.goal]
      case .goal: [.method, .sequence]
      case .sequence: [.automatic, .observe, .apply, .verify]
      case .method: [.automatic, .observe, .apply, .verify]
      default: []
    }
  }

  var isStep: Bool { self == .automatic || self == .observe || self == .apply || self == .verify }
  var acceptsExecutionRules: Bool { self == .root || isWorkspace || isMethod || (isStep && self != .automatic) }
  var acceptsOperations: Bool { self == .method || isStep }
}

struct KnowledgeTransition: Codable, Equatable {
  var target: String
  var source: String?
  var visualOnly: Bool?
  var operation: String?
  var field: String?
  var equals: String?

  var json: [String: Any] {
    var fields: [String: Any] = ["target": target]
    fields["source"] = source
    fields["operation"] = operation
    fields["field"] = field
    fields["equals"] = equals
    fields["visualOnly"] = visualOnly
    return fields
  }
}

struct KnowledgeNode: Identifiable {
  var isGoalAssessment: Bool { kind == .automatic && operations == ["inspect.goal"] }

  enum ObservationModel: String { case orientation }
  var observationModel: ObservationModel?
  var id: String
  var kind: NodeKind
  var description: String
  var capability = ""
  var children: [String] = [] {
    didSet {
      if let target = returnTo, !children.contains(target) { returnTo = nil }
    }
  }
  var operations: [String] = []
  var selection = ""
  var returnTo: String?
  var arguments = ""
  var argumentsFrom: String?
  var onRender = false
  var runOnSelection = false
  var runsAutomatically: Bool { kind == .automatic || runOnSelection }
  var oncePerGoal = false
  var firstAvailable = false
  var transitions: [KnowledgeTransition] = []
  var ifAvailable = false
  var ruleIDs: [String] = []
  var readFacts = false
  var learnFacts = false
  var factFields: [String] = []
  static let settingKeys = ["renderMode", "transform", "clipMinimum", "clipMaximum", "normalizedIsoValue", "lighting", "transferFunction"]
  fileprivate var fields: [String: Any] = [:]

  fileprivate var json: [String: Any] {
    var result = fields
    result["id"] = id
    result["kind"] = kind.rawValue
    result["observationModel"] = observationModel?.rawValue
    result["capability"] = capability.isEmpty ? nil : capability
    result["selection"] = selection.isEmpty ? nil : selection
    result["returnTo"] = returnTo
    result["arguments"] = arguments.isEmpty ? nil : arguments
    result["argumentsFrom"] = argumentsFrom
    result["readFacts"] = readFacts ? true : nil
    result["learnFacts"] = learnFacts ? true : nil
    result["factFields"] = factFields.isEmpty ? nil : factFields
    result["onRender"] = onRender ? true : nil
    result["runOnSelection"] = runOnSelection ? true : nil
    result["oncePerGoal"] = oncePerGoal ? true : nil
    result["firstAvailable"] = firstAvailable ? true : nil
    result["transitions"] = transitions.isEmpty ? nil : transitions.map(\.json)
    result["ifAvailable"] = ifAvailable ? true : nil
    result["description"] = description
    for (key, values) in [("children", children), ("operations", operations), ("ruleIDs", ruleIDs)] {
      if !values.isEmpty || fields[key] != nil { result[key] = values }
    }
    return result
  }
}

struct KnowledgeRule: Identifiable {
  var id: String
  var text: String
  var help: String?
  var operations: [String] = []
  var navigation = false
  var icon: String { navigation ? "arrow.triangle.branch" : "text.alignleft" }
  fileprivate var fields: [String: Any] = [:]

  fileprivate var json: [String: Any] {
    var result = fields
    result["id"] = id
    result["text"] = text
    result["help"] = help
    result["operations"] = operations
    result["navigation"] = navigation ? true : nil
    return result
  }
}

enum KnowledgeDocumentError: LocalizedError {
  case invalidFile, tooLarge, invalidID, duplicateID, invalidLink, conflictedDraft, invalidScriptName

  var errorDescription: String? {
    switch self {
      case .invalidFile: ke("This file is not a version 1 knowledge package.")
      case .tooLarge: ke("The knowledge package exceeds 128 KB.")
      case .invalidID: ke("Use a lowercase letter, then up to 63 lowercase letters, digits, dots or underscores.")
      case .duplicateID: ke("This identifier is already in use.")
      case .invalidScriptName: ke("Use 1 to 80 letters (A-Z), digits, underscores or hyphens and the .gsc extension.")
      case .invalidLink: ke("This connection is not valid for these node types.")
      case .conflictedDraft: ke("The active package changed while this draft was open. Export the draft or reload the active package.")
    }
  }
}

struct KnowledgeScript: Identifiable {
  var id: String { name }
  let name: String
  let original: String?
  var source: String?
  var text: String { source ?? original ?? "" }
}

struct KnowledgeDocument {
  static let maximumBytes = 128 * 1024
  var rootID: String?
  var nodes: [KnowledgeNode]
  var rules: [KnowledgeRule]
  var scripts: [KnowledgeScript] = []
  private(set) var scriptReferences: [String: String] = [:]
  private var package: [String: Any]
  private var graphFields: [String: Any]

  init(data: Data, bundledScripts: [String] = [], loadScript: (String) -> String? = { _ in nil }) throws {
    guard data.count <= Self.maximumBytes else { throw KnowledgeDocumentError.tooLarge }
    guard let package = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          package["version"] as? Int == 1,
          let ruleFields = package["rules"] as? [[String: Any]],
          let workflows = package["workflows"] as? [[String: Any]] else { throw KnowledgeDocumentError.invalidFile }
    self.package = package
    guard package["scripts"] == nil || package["scripts"] is [String: String] else {
      throw KnowledgeDocumentError.invalidFile
    }
    let sources = package["scripts"] as? [String: String] ?? [:]
    var names = Set(bundledScripts).union(sources.keys)
    for workflow in workflows {
      guard let id = workflow["id"] as? String, let steps = workflow["steps"] as? [[String: Any]] else {
        throw KnowledgeDocumentError.invalidFile
      }
      for step in steps {
        if step["kind"] as? String == "screenshot" { continue }
        guard step["kind"] as? String == "script", let name = step["script"] as? String else {
          throw KnowledgeDocumentError.invalidFile
        }
        guard scriptReferences[id] == nil else { throw KnowledgeDocumentError.duplicateID }
        names.insert(name)
        scriptReferences[id] = name
      }
    }
    scripts = names.sorted().map { .init(name: $0, original: loadScript($0), source: sources[$0]) }
    rules = try ruleFields.map { fields in
      guard let id = fields["id"] as? String, let text = fields["text"] as? String,
            let operations = fields["operations"] as? [String] else { throw KnowledgeDocumentError.invalidFile }
      return .init(id: id, text: text, help: fields["help"] as? String, operations: operations,
                   navigation: fields["navigation"] as? Bool ?? false, fields: fields)
    }
    if let raw = package["decisionGraph"], !(raw is NSNull) {
      guard let object = raw as? [String: Any], let root = object["root"] as? String,
            let nodeFields = object["nodes"] as? [[String: Any]] else { throw KnowledgeDocumentError.invalidFile }
      rootID = root
      graphFields = object
      nodes = try nodeFields.map { fields in
        guard let id = fields["id"] as? String, let rawKind = fields["kind"] as? String, let kind = NodeKind(rawValue: rawKind),
              let description = fields["description"] as? String else { throw KnowledgeDocumentError.invalidFile }
        func list(_ key: String) throws -> [String] {
          guard let value = fields[key], !(value is NSNull) else { return [] }
          guard let strings = value as? [String] else { throw KnowledgeDocumentError.invalidFile }
          return strings
        }
        let transitions = try JSONDecoder().decode([KnowledgeTransition].self,
          from: JSONSerialization.data(withJSONObject: fields["transitions"] ?? [], options: .fragmentsAllowed))
        var observationModel: KnowledgeNode.ObservationModel?
        if let rawModel = fields["observationModel"] {
          guard kind == .goal, let name = rawModel as? String, let role = KnowledgeNode.ObservationModel(rawValue: name)
          else { throw KnowledgeDocumentError.invalidFile }
          observationModel = role
        }
        return try .init(observationModel: observationModel, id: id, kind: kind, description: description, capability: fields["capability"] as? String ?? "",
                         children: list("children"),
                         operations: list("operations"),
                         selection: fields["selection"] as? String ?? "", returnTo: fields["returnTo"] as? String,
                         arguments: fields["arguments"] as? String ?? "", argumentsFrom: fields["argumentsFrom"] as? String,
                         onRender: fields["onRender"] as? Bool ?? false, runOnSelection: fields["runOnSelection"] as? Bool ?? false,
                         oncePerGoal: fields["oncePerGoal"] as? Bool ?? false,
                         firstAvailable: fields["firstAvailable"] as? Bool ?? false, transitions: transitions,
                         ifAvailable: fields["ifAvailable"] as? Bool ?? false, ruleIDs: list("ruleIDs"),
                         readFacts: fields["readFacts"] as? Bool ?? false, learnFacts: fields["learnFacts"] as? Bool ?? false,
                         factFields: list("factFields"), fields: fields)
      }
    } else {
      rootID = nil
      graphFields = [:]
      nodes = []
    }
    // Identifiers key selections and references even while the draft is incomplete.
    guard Set(nodes.map(\.id)).count == nodes.count, Set(rules.map(\.id)).count == rules.count else {
      throw KnowledgeDocumentError.duplicateID
    }
  }

  var workflowIDs: Set<String> {
    Set((package["workflows"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
  }

  mutating func addScript(_ filename: String, source: String) throws -> String {
    let name = filename.hasSuffix(".gsc") ? filename : filename + ".gsc"
    guard name.range(of: #"\A[a-zA-Z0-9_-]{1,80}\.gsc\z"#, options: .regularExpression) != nil else {
      throw KnowledgeDocumentError.invalidScriptName
    }
    guard !scripts.contains(where: { $0.name == name }) else { throw KnowledgeDocumentError.duplicateID }
    scripts.append(.init(name: name, original: nil, source: source))
    return name
  }

  mutating func assignScript(_ name: String, to id: String) throws {
    guard scriptReferences[id] != nil, scripts.contains(where: { $0.name == name }) else {
      throw KnowledgeDocumentError.invalidLink
    }
    scriptReferences[id] = name
  }

  mutating func removeScript(_ name: String) {
    guard !scriptReferences.values.contains(name) else { return }
    scripts.removeAll { $0.name == name && $0.original == nil }
  }

  func node(_ id: String) -> KnowledgeNode? { nodes.first { $0.id == id } }
  func rule(_ id: String) -> KnowledgeRule? { rules.first { $0.id == id } }
  func parents(of id: String) -> [KnowledgeNode] { nodes.filter { $0.children.contains(id) } }

  func configuredChoices(at parent: KnowledgeNode) -> [KnowledgeChoice] {
    guard parent.kind != .sequence, !parent.kind.isStep else { return [] }
    var options = parent.children.compactMap(node).filter { !$0.onRender }
    if parent.kind == .root && options.contains(where: { $0.kind.isWorkspace }) { return [] }
    if parent.kind == .method { options.removeAll { $0.kind == .automatic } }
    if parent.kind == .method && !parent.operations.isEmpty { options.insert(parent, at: 0) }
    return options.map { option in
      let children = parent.kind == .method ? [] : option.children.compactMap(node).filter { !$0.onRender && (option.kind != .method || $0.kind != .automatic) }
      return KnowledgeChoice(id: option.id, description: option.description,
        children: children.map { $0.capability.isEmpty ? $0.description : $0.capability })
    }
  }

  func relatedSteps(_ step: KnowledgeNode, earlier: Bool) -> [String] {
    let owners = parents(of: step.id)
    guard let first = owners.first else { return [] }
    return first.children.filter { id in
      guard earlier || node(id)?.selection.isEmpty == true else { return false }
      return owners.allSatisfy { owner in
        guard let a = owner.children.firstIndex(of: step.id), let b = owner.children.firstIndex(of: id) else { return false }
        if earlier { return b < a }
        if b < a { return owner.kind == .method && node(id)?.runsAutomatically == false }
        guard b > a else { return false }
        return owner.returnTo == nil || !owner.children[(a + 1)..<b].contains { node($0)?.kind == .apply }
      }
    }
  }

  func returnTargets(for sequence: KnowledgeNode) -> [String] {
    guard sequence.kind == .sequence,
          let lastChange = sequence.children.lastIndex(where: { node($0)?.kind == .apply }) else { return [] }
    return sequence.children.dropLast().prefix(lastChange + 1).filter { node($0)?.selection.isEmpty == true }
  }
  func nodes(using ruleID: String) -> [KnowledgeNode] { nodes.filter { $0.ruleIDs.contains(ruleID) } }

  func acceptsRule(at node: KnowledgeNode, navigation: Bool) -> Bool {
    if !navigation { return node.kind.acceptsExecutionRules }
    return node.kind.isWorkspace || node.kind == .goal || node.kind == .method ||
      (node.kind == .root && node.children.allSatisfy { self.node($0)?.kind == .goal })
  }

  func data() throws -> Data {
    var result = package
    var sources: [String: String] = [:]
    for script in scripts { sources[script.name] = script.source }
    result["scripts"] = sources.isEmpty ? nil : sources
    if !scriptReferences.isEmpty, var workflows = package["workflows"] as? [[String: Any]] {
      for i in workflows.indices {
        guard let id = workflows[i]["id"] as? String, let name = scriptReferences[id],
              var steps = workflows[i]["steps"] as? [[String: Any]],
              let index = steps.firstIndex(where: { $0["kind"] as? String == "script" }) else { continue }
        steps[index]["script"] = name
        workflows[i]["steps"] = steps
      }
      result["workflows"] = workflows
    }
    result["rules"] = rules.map(\.json)
    if let rootID {
      var graph = graphFields
      graph["root"] = rootID
      graph["nodes"] = nodes.map(\.json)
      result["decisionGraph"] = graph
    }
    let formatting: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
    let readable = try JSONSerialization.data(withJSONObject: result, options: formatting.union(.prettyPrinted))
    if readable.count <= Self.maximumBytes { return readable }
    let compact = try JSONSerialization.data(withJSONObject: result, options: formatting)
    guard compact.count <= Self.maximumBytes else { throw KnowledgeDocumentError.tooLarge }
    return compact
  }

  mutating func addNode(id: String, kind: NodeKind, parent: String?) throws {
    try Self.validateID(id)
    guard node(id) == nil else { throw KnowledgeDocumentError.duplicateID }
    if kind == .root {
      guard rootID == nil, parent == nil else { throw KnowledgeDocumentError.invalidLink }
      rootID = id
    } else {
      guard let parent, let index = nodes.firstIndex(where: { $0.id == parent }),
            nodes[index].kind.childKinds.contains(kind) else { throw KnowledgeDocumentError.invalidLink }
      nodes[index].children.append(id)
    }
    nodes.append(.init(id: id, kind: kind, description: ""))
  }

  mutating func renameNode(_ old: String, to id: String) throws {
    guard let index = nodes.firstIndex(where: { $0.id == old }), old != id else { return }
    try Self.validateID(id)
    guard node(id) == nil else { throw KnowledgeDocumentError.duplicateID }
    nodes[index].id = id
    if rootID == old { rootID = id }
    for index in nodes.indices {
      if nodes[index].argumentsFrom == old { nodes[index].argumentsFrom = id }
      for i in nodes[index].transitions.indices {
        if nodes[index].transitions[i].target == old { nodes[index].transitions[i].target = id }
        if nodes[index].transitions[i].source == old { nodes[index].transitions[i].source = id }
      }
      if nodes[index].returnTo == old { nodes[index].returnTo = id }
      nodes[index].children = nodes[index].children.map { $0 == old ? id : $0 }
    }
  }

  mutating func removeNode(_ id: String) {
    guard id != rootID else { return }
    nodes.removeAll { $0.id == id }
    for index in nodes.indices {
      nodes[index].children.removeAll { $0 == id }
      nodes[index].transitions.removeAll { $0.target == id || $0.source == id }
      if nodes[index].argumentsFrom == id { nodes[index].argumentsFrom = nil }
    }
  }

  mutating func link(_ child: String, to parent: String) throws {
    guard let node = node(child), let index = nodes.firstIndex(where: { $0.id == parent }),
          nodes[index].kind.childKinds.contains(node.kind), !nodes[index].children.contains(child),
          !node.kind.isMethod || parents(of: child).isEmpty else { throw KnowledgeDocumentError.invalidLink }
    nodes[index].children.append(child)
  }

  mutating func addRule(id: String, to nodeID: String?) throws {
    try Self.validateID(id)
    guard rule(id) == nil, !workflowIDs.contains(id) else { throw KnowledgeDocumentError.duplicateID }
    let navigation = nodeID.flatMap(node)?.kind == .goal
    rules.append(.init(id: id, text: "", navigation: navigation))
    if let index = nodes.firstIndex(where: { $0.id == nodeID }), acceptsRule(at: nodes[index], navigation: navigation) {
      nodes[index].ruleIDs.append(id)
    }
  }

  mutating func renameRule(_ old: String, to id: String) throws {
    guard let index = rules.firstIndex(where: { $0.id == old }), old != id else { return }
    try Self.validateID(id)
    guard rule(id) == nil, !workflowIDs.contains(id) else { throw KnowledgeDocumentError.duplicateID }
    rules[index].id = id
    for index in nodes.indices { nodes[index].ruleIDs = nodes[index].ruleIDs.map { $0 == old ? id : $0 } }
  }

  mutating func removeRule(_ id: String) {
    rules.removeAll { $0.id == id }
    for index in nodes.indices { nodes[index].ruleIDs.removeAll { $0 == id } }
  }

  func issues(operations known: KnowledgeOperations?) -> [String] {
    var result: [String] = []
    if rules.count > 64 { result.append(ke("A package can contain at most 64 rules.")) }
    for rule in rules {
      if (try? Self.validateID(rule.id)) == nil || workflowIDs.contains(rule.id) {
        result.append(rule.id + ": " + ke("Invalid or reserved identifier."))
      }
      if !Self.validText(rule.text, limit: 1600) { result.append(rule.id + ": " + ke("Rule text is required and must not exceed 1600 UTF-8 bytes.")) }
      if rule.operations.count > 16 { result.append(rule.id + ": " + ke("Select at most 16 operations.")) }
    }
    guard let rootID else { return result }
    if !(3...128).contains(nodes.count) { result.append(ke("A graph must contain between 3 and 128 nodes.")) }
    if node(rootID)?.kind != .root { result.append(ke("The graph has no valid root.")) }
    let branches = node(rootID)?.children.compactMap { node($0)?.kind } ?? []
    if branches.contains(where: \.isWorkspace) && (branches.count != 2 || Set(branches) != [.noDataset, .datasetOpen]) {
      result.append(ke("Connect both dataset states to the root, or connect goals directly."))
    }
    var visited: Set<String> = [], pending = [rootID]
    while let id = pending.popLast() {
      if visited.insert(id).inserted { pending += node(id)?.children ?? [] }
    }
    for value in nodes {
      func add(_ issue: String) { result.append(value.id + ": " + ke(issue)) }
      if (try? Self.validateID(value.id)) == nil { add("Invalid or reserved identifier.") }
      if !visited.contains(value.id) { add("This node is not reachable from the root.") }
      if ((value.readFacts || value.learnFacts) && value.kind != .datasetOpen && value.kind != .goal &&
          !value.operations.contains(where: { scriptReferences[$0] != nil })) ||
         (!value.factFields.isEmpty && (value.kind != .goal || !value.learnFacts)) ||
         Set(value.factFields).count != value.factFields.count || !Set(value.factFields).isSubset(of: KnowledgeNode.settingKeys) {
        add("Invalid dataset knowledge settings.")
      }
      if !Self.validText(value.description, limit: 1200) { add("A description is required and must not exceed 1200 UTF-8 bytes.") }
      if !value.capability.isEmpty && !Self.validText(value.capability, limit: 240) {
        add("A capability must contain text and fit within 240 UTF-8 bytes.")
      }
      if value.children.contains(where: { id in node(id).map { !value.kind.childKinds.contains($0.kind) } ?? true }) ||
         Set(value.children).count != value.children.count { add("A child connection is invalid or duplicated.") }
      if value.kind.isMethod && parents(of: value.id).count != 1 { add("A method must belong to exactly one goal.") }
      if value.children.compactMap(node).filter({ $0.onRender }).count > 1 {
        add("Only one method per goal can run on a new render.")
      }
      if value.onRender && (value.kind != .method || !value.operations.isEmpty || value.children.compactMap(node).contains {
        $0.kind != .automatic || (!$0.oncePerGoal && !(known?.changes.isDisjoint(with: $0.operations) ?? true))
      }) { add("Render branches require automatic steps. Changes must run once per subgoal.") }
      if let target = value.returnTo, !returnTargets(for: value).contains(target) {
        add("Return to an earlier step that includes a change in the loop and does not skip a required read.")
      }
      if value.runOnSelection && (!value.kind.isStep || value.kind == .automatic || parents(of: value.id).contains {
        $0.kind != .method || $0.onRender
      }) { add("Only selectable steps in a decision can run on selection.") }
      if (value.ifAvailable && value.kind != .automatic) ||
          (value.runsAutomatically && value.operations.count != 1 && !value.firstAvailable) {
        add("Select one operation or use the first available operation.")
      }
      if !value.arguments.isEmpty && (!value.runsAutomatically || value.arguments.utf8.count > 4096 ||
          !((try? JSONSerialization.jsonObject(with: Data(value.arguments.utf8))) is [String: Any])) {
        add("Arguments must be a JSON object of at most 4096 bytes.")
      }
      let earlier = relatedSteps(value, earlier: true)
      if value.operations.contains("inspect.goal") &&
        (!value.isGoalAssessment || value.oncePerGoal || !value.arguments.isEmpty || value.argumentsFrom != nil ||
         parents(of: value.id).contains(where: { !$0.onRender }) ||
         !earlier.contains(where: { node($0)?.operations.contains("inspect.render") == true })) {
        add("Run the goal check after image recognition on each new render, without arguments.")
      }
      let targets = relatedSteps(value, earlier: false)
      if let source = value.argumentsFrom, value.kind != .automatic || !earlier.contains(source) {
        add("Choose an earlier step as the source.")
      }
      if value.kind == .automatic && parents(of: value.id).contains(where: { owner in
        owner.kind == .method && !(owner.onRender && owner.children.first == value.id) && !owner.children.contains { id in
          node(id)?.transitions.contains { $0.target == value.id } == true
        }
      }) { add("Connect an incoming transition to this automatic operation.") }
      if value.transitions.count > 16 || value.transitions.contains(where: { edge in
        !targets.contains(edge.target) || (edge.source.map { !earlier.contains($0) } ?? false) ||
        (edge.operation.map { !(node(edge.source ?? value.id)?.operations.contains($0) ?? false) } ?? false) ||
        (edge.field == nil) != (edge.equals == nil) || edge.field?.isEmpty == true ||
        (edge.field?.utf8.count ?? 0) > 128 || (edge.equals?.utf8.count ?? 0) > 256
      }) { add("Check transition conditions, sources and targets (maximum 16).") }
      if !value.selection.isEmpty {
        let validSource = parents(of: value.id).allSatisfy { parent in
          guard parent.kind == .sequence, let i = parent.children.firstIndex(of: value.id), i > 0 else { return false }
          guard let source = node(parent.children[i - 1]) else { return false }
          guard source.kind == .automatic, !source.ifAvailable, source.operations.count == 1,
                let read = source.operations.first, !workflowIDs.contains(read) else { return false }
          return known?.observations.contains(read) ?? true
        }
        if value.kind != .apply || value.operations.count != 1 || !validSource ||
           value.selection.range(of: #"\A[a-zA-Z_]\w{0,63}\.[a-zA-Z_]\w{0,63}\z"#, options: .regularExpression) == nil {
          add("A selection requires an automatic read followed by one change and a list.field path.")
        }
      }
      if !value.kind.acceptsOperations && value.children.isEmpty { add("This node requires at least one child.") }
      if value.kind == .method && value.operations.isEmpty && value.children.isEmpty {
        add("This node requires at least one child.")
      }
      if value.kind.isStep && value.operations.isEmpty { add("This step requires at least one operation.") }
      if (!value.kind.acceptsOperations && !value.operations.isEmpty) || value.operations.count > 16 ||
          Set(value.operations).count != value.operations.count { add("The operation list is invalid for this node.") }
      if let known {
        let allowed = known.allowed(for: value.kind, workflows: workflowIDs,
                                    onRender: parents(of: value.id).contains(where: \.onRender), runOnSelection: value.runOnSelection)
        if !Set(value.operations).isSubset(of: allowed) { add("An operation is unknown or not allowed for this type of node.") }
      }
      let linked = value.ruleIDs.compactMap(rule)
      if linked.count != value.ruleIDs.count || Set(value.ruleIDs).count != value.ruleIDs.count ||
          !linked.allSatisfy({ acceptsRule(at: value, navigation: $0.navigation) }) {
        add("A rule link is invalid or duplicated.")
      }
    }
    return result
  }

  private static func validateID(_ id: String) throws {
    guard id.range(of: #"\A[a-z][a-z0-9_.]{0,63}\z"#, options: .regularExpression) != nil else { throw KnowledgeDocumentError.invalidID }
  }

  private static func validText(_ text: String, limit: Int) -> Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= limit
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
