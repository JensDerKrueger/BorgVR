import Foundation

/// A read-only second resolver. Its output never goes to the model or the dispatcher.
struct AssistantToolCatalog {
  typealias Definition = [String: Any]

  struct Source {
    let definitions: [Definition]
    let vision: Bool
    let transferFunctions: Bool
    let images: Bool
    let datasetReady: Bool
    let features: VoiceAgentFeatures

    var existing: [Definition] {
      VoiceAgentPolicy.catalog(definitions, vision: vision, transferFunctions: transferFunctions,
                               images: images, datasetReady: datasetReady, features: features)
    }
  }

  struct Offer {
    let id: String
    let spec: AssistantToolSpec
    let execution: Definition
    var model: Definition
    var bindings: [String: String] = [:]

    init(_ id: String, _ spec: AssistantToolSpec, _ definition: Definition) {
      self.id = id
      self.spec = spec
      execution = definition
      model = VoiceAgentPolicy.modelDefinition(definition)
      switch spec.binding {
      case .pixelFrame: bindings["screenshot_id"] = "current.pixelFrame"
      case let .choice(field, source): bindings[field] = source
      default: break
      }
    }

    // Only the experimental short view uses the target-first labels.
    var choice: Definition { ["name": id, "description": spec.summary] }

  }

  private(set) var offers: [Offer] = []
  private(set) var native: [Definition] = []
  private(set) var excluded: [String: String] = [:]
  private(set) var issues: [String] = []
  private var ids = Set<String>()

  init(_ source: Source?, images: Bool) {
    guard let source else { return }
    var features = source.features
    if !source.transferFunctions { features.modes = [] }
    for raw in VoiceAgentPolicy.sources(source.definitions) {
      guard let id = raw["name"] as? String else { issues.append("unnamed"); continue }
      guard let spec = AssistantToolSpec.registered[id] else { issues.append("unknown:\(id)"); continue }
      if spec.surface == .mcp { excluded[id] = "MCP only"; continue }
      guard VoiceAgentPolicy.allowed.contains(id) || VoiceAgentPolicy.additionalTools.contains(id) else {
        excluded[id] = "not authorized"
        continue
      }
      switch spec.surface {
      case .menu where source.datasetReady: excluded[id] = "menu only"; continue
      case .hostOnly, .dataset:
        guard source.datasetReady else { excluded[id] = "no dataset"; continue }
      default: break
      }
      if let missing = spec.requirements.first(where: { !$0.met(in: features, vision: source.vision, images: source.images) }) {
        excluded[id] = missing.rawValue
        continue
      }
      guard let definition = VoiceAgentPolicy.executionDefinition(raw, name: id, vision: source.vision, features: features) else {
        excluded[id] = "no valid parameters"
        continue
      }
      native.append(definition)
      if spec.surface == .hostOnly { excluded[id] = "host only"; continue }
      if !images && spec.requirements.contains(.images) { excluded[id] = "image role"; continue }
      append(id, spec, definition)
    }
  }

  private mutating func append(_ id: String, _ spec: AssistantToolSpec, _ definition: Definition) {
    guard ids.insert(id).inserted else { issues.append("duplicate:\(id)"); return }
    offers.append(Offer(id, spec, definition))
  }

  // Preview IDs, recipes and recognition results are supplied by their owning providers.
}

/// One compact, argument-free diagnostic per request. Never retain prompts, IDs of
/// user data, screenshots or parameter values in this comparison.
struct AssistantOfferComparison {
  typealias Definition = AssistantToolCatalog.Definition
  private var counts: [String: Int] = [:]
  private var mismatches: [String: Int] = [:]

  mutating func compare(_ phase: String, _ existing: [Definition], _ proposed: [Definition], issues: [String] = []) {
    counts[phase, default: 0] += 1
    let old = Dictionary(grouping: existing) { $0["name"] as? String ?? "?" }
    let new = Dictionary(grouping: proposed) { $0["name"] as? String ?? "?" }
    var changes = issues
    for name in Set(old.keys).union(new.keys) {
      guard let a = old[name] else { changes.append("+\(name)"); continue }
      guard let b = new[name] else { changes.append("-\(name)"); continue }
      guard a.count == 1, b.count == 1 else { changes.append("duplicate:\(name)"); continue }
      if !(a[0] as NSDictionary).isEqual(b[0] as NSDictionary) {
        changes.append("definition:\(name)")
      }
    }
    for change in changes { mismatches["\(phase) \(change)", default: 0] += 1 }
  }

  var summary: String? {
    guard !counts.isEmpty else { return nil }
    let checks = counts.map { "\($0.key)=\($0.value)" }.sorted()
    let diffs = mismatches.map { "\($0.key) x\($0.value)" }.sorted()
    return checks.joined(separator: " ") + (diffs.isEmpty ? " matched" : "\n" + diffs.joined(separator: "\n"))
  }
}
