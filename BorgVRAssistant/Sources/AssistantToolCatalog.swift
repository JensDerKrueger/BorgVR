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

    func bound(selection: AssistantSelection?, sphere: VoiceAgentAnnotationPolicy.SphereEdit?, visual: Bool) -> Self {
      var result = self
      if let sphere, id == VoiceAgentAnnotationPolicy.SphereEdit.operation {
        result.model = sphere.definition(model, visual: visual)
        if visual { result.bindings["position"] = "current.pick" }
      }
      if let selection {
        result.model = selection.definition(result.model)
        let field = id == selection.read ? selection.key + "s" : selection.key
        result.bindings[field] = "\(selection.read).\(selection.list).\(selection.key)"
      }
      return result
    }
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
  // Never query them a second time: they are bound to this attempt and may have side effects.
  mutating func extend(workflows: [AssistantKnowledge.Workflow], mode: VoiceAgentFeatures.Mode?,
                       images: Bool, runtime: [Definition], hasUnseenPreviews: Bool) {
    let executable = Set(native.compactMap { $0["name"] as? String })
    for workflow in workflows {
      let id = workflow.id
      if let modes = workflow.modes, !modes.contains(mode?.rawValue ?? "") {
        excluded[id] = "render mode"
        continue
      }
      if workflow.usesImages && !images { excluded[id] = "image role"; continue }
      let missing = Set(workflow.steps.flatMap(\.requiredTools)).subtracting(executable)
      if !missing.isEmpty { excluded[id] = missing.sorted().joined(separator: ","); continue }
      let candidates = workflow.usesPreviews
      let spec = AssistantToolSpec(workflow.offer?["target"] ?? "view", workflow.offer?["choice"] ?? workflow.description,
                                   .workflow, candidates ? [.temporary, .propose] : [.read],
                                   candidates ? .candidates : .report, workflow.usesImages ? [.images] : [])
      append(id, spec, workflow.definition)
    }
    for definition in runtime {
      guard let id = definition["name"] as? String else { issues.append("unnamed runtime"); continue }
      guard let spec = AssistantToolSpec.registered[id], spec.surface == .runtime else {
        issues.append("unclassified runtime:\(id)")
        continue
      }
      switch spec.binding {
      case .unseenPreviews where !hasUnseenPreviews:
        excluded[id] = "no unseen previews"
        continue
      case let .choice(field, source):
        let schema = definition["inputSchema"] as? Definition
        let properties = schema?["properties"] as? [String: Definition]
        guard let choices = properties?[field]?["enum"] as? [String] else {
          issues.append("missing choices:\(id)")
          continue
        }
        guard !choices.isEmpty else { excluded[id] = "empty \(source)"; continue }
      default: break
      }
      append(id, spec, definition)
    }
  }

  // Use the existing route as a scope, not the already-filtered model catalog.
  func scoped(route: Set<String>?, selection: AssistantSelection?, sphere: VoiceAgentAnnotationPolicy.SphereEdit,
              visual: Bool, pixelFrame: Bool, automatic: Bool) -> [Offer] {
    offers.compactMap { offer in
      if offer.id != selection?.read {
        if selection?.isEmpty == true || route?.contains(offer.id) == false { return nil }
      }
      if !automatic && !pixelFrame, case .pixelFrame = offer.spec.binding { return nil }
      return offer.bound(selection: selection, sphere: sphere, visual: visual)
    }
  }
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
