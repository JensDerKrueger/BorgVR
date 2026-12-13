import Foundation

func ke(_ key: String) -> String {
#if SWIFT_PACKAGE
  let bundle = Bundle.module
#else
  let bundle = Bundle.main
#endif
  return NSLocalizedString(key, tableName: "KnowledgeEditor", bundle: bundle, comment: "")
}

public struct KnowledgeOperations {
  let observations: Set<String>
  let changes: Set<String>

  public init(observations: Set<String>, changes: Set<String>) {
    self.observations = observations
    self.changes = changes
  }
}

enum NodeKind: String, CaseIterable {
  case root, goal, method, observe, apply, verify

  var title: String {
    switch self {
      case .root: ke("Root")
      case .goal: ke("Goal")
      case .method: ke("Method")
      case .observe: ke("Observe")
      case .apply: ke("Apply step")
      case .verify: ke("Verify")
    }
  }

  var column: Int {
    switch self {
      case .root: 0
      case .goal: 1
      case .method: 2
      case .observe, .apply, .verify: 3
    }
  }

  var childKinds: [Self] {
    switch self {
      case .root: [.goal]
      case .goal: [.method]
      case .method: [.observe, .apply, .verify]
      default: []
    }
  }

  var acceptsRules: Bool { self == .root || column == 3 }
  var acceptsOperations: Bool { column >= 2 }
}

struct KnowledgeNode: Identifiable {
  var id: String
  var kind: NodeKind
  var description: String
  var children: [String] = []
  var operations: [String] = []
  var methodNames: [String] = []
  var ruleIDs: [String] = []
  fileprivate var fields: [String: Any] = [:]

  fileprivate var json: [String: Any] {
    var result = fields
    result["id"] = id
    result["kind"] = kind.rawValue
    result["description"] = description
    for (key, values) in [("children", children), ("operations", operations), ("methodNames", methodNames), ("ruleIDs", ruleIDs)] {
      if !values.isEmpty || fields[key] != nil { result[key] = values }
    }
    return result
  }
}

struct KnowledgeRule: Identifiable {
  var id: String
  var text: String
  var operations: [String] = []
  fileprivate var fields: [String: Any] = [:]

  fileprivate var json: [String: Any] {
    var result = fields
    result["id"] = id
    result["text"] = text
    result["operations"] = operations
    return result
  }
}

enum KnowledgeDocumentError: LocalizedError {
  case invalidFile, tooLarge, invalidID, duplicateID, invalidLink, conflictedDraft

  var errorDescription: String? {
    switch self {
      case .invalidFile: ke("This file is not a version 1 knowledge package.")
      case .tooLarge: ke("The knowledge package exceeds 128 KB.")
      case .invalidID: ke("Use a lowercase letter, then up to 63 lowercase letters, digits, dots or underscores.")
      case .duplicateID: ke("This identifier is already in use.")
      case .invalidLink: ke("This connection is not valid for these node types.")
      case .conflictedDraft: ke("The active package changed while this draft was open. Export the draft or reload the active package.")
    }
  }
}

struct KnowledgeDocument {
  static let maximumBytes = 128 * 1024
  var rootID: String?
  var nodes: [KnowledgeNode]
  var rules: [KnowledgeRule]
  private var package: [String: Any]
  private var graphFields: [String: Any]

  init(data: Data) throws {
    guard data.count <= Self.maximumBytes else { throw KnowledgeDocumentError.tooLarge }
    guard let package = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          package["version"] as? Int == 1,
          let ruleFields = package["rules"] as? [[String: Any]],
          package["workflows"] is [[String: Any]] else { throw KnowledgeDocumentError.invalidFile }
    self.package = package
    rules = try ruleFields.map { fields in
      guard let id = fields["id"] as? String, let text = fields["text"] as? String,
            let operations = fields["operations"] as? [String] else { throw KnowledgeDocumentError.invalidFile }
      return .init(id: id, text: text, operations: operations, fields: fields)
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
        return try .init(id: id, kind: kind, description: description, children: list("children"),
                         operations: list("operations"), methodNames: list("methodNames"), ruleIDs: list("ruleIDs"), fields: fields)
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

  func node(_ id: String) -> KnowledgeNode? { nodes.first { $0.id == id } }
  func rule(_ id: String) -> KnowledgeRule? { rules.first { $0.id == id } }
  func parents(of id: String) -> [KnowledgeNode] { nodes.filter { $0.children.contains(id) } }
  func nodes(using ruleID: String) -> [KnowledgeNode] { nodes.filter { $0.ruleIDs.contains(ruleID) } }

  func data() throws -> Data {
    var result = package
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
    for index in nodes.indices { nodes[index].children = nodes[index].children.map { $0 == old ? id : $0 } }
  }

  mutating func removeNode(_ id: String) {
    guard id != rootID else { return }
    nodes.removeAll { $0.id == id }
    for index in nodes.indices { nodes[index].children.removeAll { $0 == id } }
  }

  mutating func link(_ child: String, to parent: String) throws {
    guard let node = node(child), let index = nodes.firstIndex(where: { $0.id == parent }),
          nodes[index].kind.childKinds.contains(node.kind), !nodes[index].children.contains(child),
          node.kind != .method || parents(of: child).isEmpty else { throw KnowledgeDocumentError.invalidLink }
    nodes[index].children.append(child)
  }

  mutating func addRule(id: String, to nodeID: String?) throws {
    try Self.validateID(id)
    guard rule(id) == nil, !workflowIDs.contains(id) else { throw KnowledgeDocumentError.duplicateID }
    rules.append(.init(id: id, text: ""))
    if let index = nodes.firstIndex(where: { $0.id == nodeID }), nodes[index].kind.acceptsRules {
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
    let ruleIDs = Set(rules.map(\.id))
    if rules.count > 64 { result.append(ke("A package can contain at most 64 rules.")) }
    for rule in rules {
      if (try? Self.validateID(rule.id)) == nil || workflowIDs.contains(rule.id) {
        result.append(rule.id + ": " + ke("Invalid or reserved identifier."))
      }
      if !Self.validText(rule.text, limit: 1600) { result.append(rule.id + ": " + ke("Rule text is required and must not exceed 1600 UTF-8 bytes.")) }
      if rule.operations.count > 16 { result.append(rule.id + ": " + ke("Select at most 16 operations.")) }
    }
    guard let rootID else { return result }
    if !(3...64).contains(nodes.count) { result.append(ke("A graph must contain between 3 and 64 nodes.")) }
    if node(rootID)?.kind != .root { result.append(ke("The graph has no valid root.")) }
    var visited: Set<String> = [], pending = [rootID]
    while let id = pending.popLast() {
      if visited.insert(id).inserted { pending += node(id)?.children ?? [] }
    }
    for value in nodes {
      func add(_ issue: String) { result.append(value.id + ": " + ke(issue)) }
      if (try? Self.validateID(value.id)) == nil { add("Invalid or reserved identifier.") }
      if !visited.contains(value.id) { add("This node is not reachable from the root.") }
      if !Self.validText(value.description, limit: 1200) { add("A description is required and must not exceed 1200 UTF-8 bytes.") }
      if value.children.contains(where: { id in node(id).map { !value.kind.childKinds.contains($0.kind) } ?? true }) ||
         Set(value.children).count != value.children.count { add("A child connection is invalid or duplicated.") }
      if value.kind == .method && parents(of: value.id).count != 1 { add("A method must belong to exactly one goal.") }
      if (value.kind == .root || value.kind == .goal) && value.children.isEmpty { add("This node requires at least one child.") }
      if value.kind == .method && value.operations.isEmpty && !value.children.contains(where: { node($0)?.kind == .apply }) {
        add("A method requires a change operation or an Apply step.")
      }
      if value.kind.column == 3 && value.operations.isEmpty { add("This step requires at least one operation.") }
      if (!value.kind.acceptsOperations && !value.operations.isEmpty) || value.operations.count > 16 ||
          Set(value.operations).count != value.operations.count { add("The operation list is invalid for this node.") }
      if let known {
        let allowed = (value.kind == .observe || value.kind == .verify) ? known.observations.union(workflowIDs) : known.changes
        if !Set(value.operations).isSubset(of: allowed) { add("An operation is unknown or not allowed for this type of node.") }
      }
      if (!value.kind.acceptsRules && !value.ruleIDs.isEmpty) || !Set(value.ruleIDs).isSubset(of: ruleIDs) ||
          Set(value.ruleIDs).count != value.ruleIDs.count { add("A rule link is invalid or duplicated.") }
      if (!value.methodNames.isEmpty && value.kind != .method) || value.methodNames.count > 32 ||
          value.methodNames.contains(where: { $0.utf8.count > 96 || !$0.contains(where: { $0.isLetter || $0.isNumber }) }) {
        add("Method names must contain letters or digits and fit within 96 UTF-8 bytes each (maximum 32).")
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
