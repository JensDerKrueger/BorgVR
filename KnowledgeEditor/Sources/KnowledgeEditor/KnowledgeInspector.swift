import SwiftUI

@MainActor
struct KnowledgeInspector: View {
  @ObservedObject var session: KnowledgeEditorSession
  let document: KnowledgeDocument
  let selection: EditorSelection
  let operations: KnowledgeOperations?
  let activity: KnowledgeActivity?
  let openScript: (String) -> Void
  let select: (EditorSelection) -> Void
  let remove: () -> Void
  @State private var confirmsRemoval = false

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        switch selection {
          case .node(let id):
            if let node = document.node(id) { nodeInspector(node) }
          case .rule(let id):
            if let rule = document.rule(id) { ruleInspector(rule) }
        }
      }
      .padding(16)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .confirmationDialog(ke("Delete selected item?"), isPresented: $confirmsRemoval) {
      Button(ke("Delete"), role: .destructive) {
        session.edit { doc in
          switch selection {
            case .node(let id): doc.removeNode(id)
            case .rule(let id): doc.removeRule(id)
          }
        }
        remove()
      }
      Button(ke("Cancel"), role: .cancel) {}
    }
  }

  private func nodeInspector(_ node: KnowledgeNode) -> some View {
    let parents = document.parents(of: node.id)
    let candidates = document.nodes.filter {
      node.kind.childKinds.contains($0.kind) && !node.children.contains($0.id) &&
        (!$0.kind.isMethod || document.parents(of: $0.id).isEmpty)
    }
    return Group {
      identity(node.id, subtitle: node.kind.title, icon: node.kind.icon, active: activity?.contains(node.id) == true,
               canDelete: node.id != document.rootID) { id in
        try session.edit { try $0.renameNode(node.id, to: id) }
        select(.node(id))
      }
      multiline(node.isGoalAssessment ? "Success criteria" : "Description", text: nodeValue(node, \.description))
      if node.kind == .goal {
        Picker(ke("Image analysis"), selection: nodeValue(node, \.observationModel)) {
          Text(ke("Image recognition model")).tag(KnowledgeNode.ObservationModel?.none)
          Text(ke("Orientation model")).tag(Optional(KnowledgeNode.ObservationModel.orientation))
        }
      }
      if node.kind.isMethod || node.kind.isStep {
        multiline("Capability in parent summary", text: nodeValue(node, \.capability), height: 58)
        if node.capability.isEmpty {
          Text(ke("Uses the description when empty.")).font(.caption).foregroundStyle(.secondary)
        }
      }
      navigationPreview(node)
      if node.kind == .datasetOpen || node.kind == .goal {
        factPolicy(node)
      } else if node.operations.contains(where: { document.scriptReferences[$0] != nil }) || node.readFacts || node.learnFacts {
        section("Dataset knowledge") {
          Toggle(ke("Reuse stored preview descriptions"), isOn: nodeValue(node, \.readFacts))
          Toggle(ke("Store preview descriptions and settings"), isOn: nodeValue(node, \.learnFacts))
        }
      }
      ForEach(node.operations.filter { document.scriptReferences[$0] != nil }, id: \.self) { operation in
        if let name = document.scriptReferences[operation] {
          section(operation) {
            HStack {
              linkRow(name, icon: "chevron.left.forwardslash.chevron.right") { openScript(name) }
              Spacer()
              Menu {
                ForEach(document.scripts) { item in
                  Button {
                    try? session.edit { try $0.assignScript(item.name, to: operation) }
                  } label: {
                    if name == item.name { Label(item.name, systemImage: "checkmark") }
                    else { Text(verbatim: item.name) }
                  }
                }
              } label: { Image(systemName: "arrow.triangle.2.circlepath") }
              .help(ke("Choose script"))
              .accessibilityLabel(ke("Choose script"))
            }
          }
        }
      }
      if !parents.isEmpty {
        section("Parent nodes") {
          ForEach(parents) { parent in linkRow(parent.id, icon: parent.kind.icon) { select(.node(parent.id)) } }
        }
      }
      if node.runOnSelection || (node.kind.isStep && node.kind != .automatic && parents.allSatisfy({ $0.kind == .method && !$0.onRender })) {
        Toggle(ke("Run on selection"), isOn: nodeValue(node, \.runOnSelection))
      }
      if node.kind.acceptsOperations {
        let suggestions = operations?.allowed(for: node.kind, workflows: document.workflowIDs,
                                               onRender: parents.contains(where: \.onRender), runOnSelection: node.runOnSelection)
        TokenEditor(title: "Operations", values: nodeValue(node, \.operations), suggestions: suggestions)
      }
      if node.kind == .automatic && (!node.isGoalAssessment || node.oncePerGoal || node.argumentsFrom != nil || !node.arguments.isEmpty) {
        Toggle(ke("Once per subgoal"), isOn: nodeValue(node, \.oncePerGoal))
        if parents.contains(where: { $0.kind == .sequence }) {
          Toggle(ke("Skip if unavailable"), isOn: nodeValue(node, \.ifAvailable))
        }
        optionalChoice("Reuse arguments from", empty: "None", selection: nodeValue(node, \.argumentsFrom),
                       options: document.relatedSteps(node, earlier: true))
      }
      if (node.runsAutomatically && !node.isGoalAssessment) || !node.arguments.isEmpty {
        multiline("Arguments (JSON)", text: nodeValue(node, \.arguments), height: 66)
        if node.argumentsFrom != nil {
          Text(ke("Use $result.field for a value from the selected step.")).font(.caption).foregroundStyle(.secondary)
        }
      }
      if node.kind.acceptsOperations && (node.operations.count > 1 || node.firstAvailable) {
        Toggle(ke("First available operation"), isOn: nodeValue(node, \.firstAvailable))
      }
      if node.kind.isStep {
        transitions(node)
      }
      if node.kind == .apply && (!node.selection.isEmpty || parents.contains { $0.kind == .sequence }) {
        section("Selection from previous read") {
          TextField("list.field", text: nodeValue(node, \.selection))
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel(ke("Selection from previous read"))
          Text(ke("Optional: bind a string argument to the matching field of a returned row."))
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      if node.kind.isMethod {
        if node.kind == .method {
          Toggle(ke("On new render"), isOn: nodeValue(node, \.onRender))
        }
        Picker(ke("Method"), selection: nodeValue(node, \.kind)) {
          ForEach([NodeKind.method, .sequence], id: \.self) { kind in
            Text(kind.title).tag(kind)
          }
        }
        .pickerStyle(.segmented)
        .disabled(node.onRender || !node.operations.isEmpty || node.returnTo != nil || node.children.contains {
          document.node($0)?.runsAutomatically == true || document.node($0)?.selection.isEmpty == false
        })
      }
      if !node.kind.childKinds.isEmpty {
        section(node.kind == .sequence ? "Execution order" : "Child nodes") {
          linkedItems(nodeValue(node, \.children), icon: { document.node($0)?.kind.icon ?? "questionmark.circle" },
                      select: { select(.node($0)) }, numbered: node.kind == .sequence)
          if node.kind == .sequence {
            let targets = document.returnTargets(for: node)
            Picker(selection: nodeValue(node, \.returnTo)) {
              Text(ke("End sequence")).tag(String?.none)
              ForEach(targets, id: \.self) { id in
                Text(verbatim: id).tag(Optional(id))
              }
              if let current = node.returnTo, !targets.contains(current) {
                Label(current, systemImage: "exclamationmark.triangle").tag(Optional(current)).disabled(true)
              }
            } label: {
              Label(ke("After last step"), systemImage: "arrow.uturn.backward")
            }
            .pickerStyle(.menu)
          }
          HStack {
            IdentifierButton(title: "Add child", icon: "plus", choices: node.kind.childKinds) { id, kind in
              guard let kind else { return }
              try session.edit { try $0.addNode(id: id, kind: kind, parent: node.id) }
              select(.node(id))
            }
            if !candidates.isEmpty {
              Menu {
                ForEach(candidates) { target in
                  Button(target.id) { try? session.edit { try $0.link(target.id, to: node.id) } }
                }
              } label: { Label(ke("Link existing"), systemImage: "link") }
            }
          }
        }
      }
      if node.kind.acceptsExecutionRules || document.acceptsRule(at: node, navigation: true) {
        let candidates = document.rules.filter {
          !node.ruleIDs.contains($0.id) && document.acceptsRule(at: node, navigation: $0.navigation)
        }
        section("Expert rules") {
          linkedItems(nodeValue(node, \.ruleIDs), icon: {
            activity?.ruleIDs.contains($0) == true ? "record.circle" : (document.rule($0)?.icon ?? "text.alignleft")
          }, select: { select(.rule($0)) }, canReorder: false)
          HStack {
            IdentifierButton(title: "Add rule", icon: "plus") { id, _ in
              try session.edit { try $0.addRule(id: id, to: node.id) }
              select(.rule(id))
            }
            if !candidates.isEmpty {
              Menu {
                ForEach(candidates) { rule in
                  Button(rule.id) { nodeValue(node, \.ruleIDs).wrappedValue.append(rule.id) }
                }
              } label: { Label(ke("Link existing"), systemImage: "link") }
            }
          }
        }
      }
    }
  }

  @ViewBuilder private func navigationPreview(_ node: KnowledgeNode) -> some View {
    let live = activity?.path.last == node.id ? activity?.choices ?? [] : []
    let options = document.configuredChoices(at: node)
    if !live.isEmpty {
      section("Options sent to the model") { numberedOptions(live) }
    } else {
      if node.kind == .goal || node.kind.isMethod, !node.children.isEmpty {
        section("Capabilities") {
          ForEach(node.children, id: \.self) { id in
            if let child = document.node(id) {
              Button { select(.node(id)) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                  Image(systemName: child.kind.icon).foregroundStyle(child.kind.tint)
                  Text(verbatim: child.capability.isEmpty ? child.description : child.capability)
                    .frame(maxWidth: .infinity, alignment: .leading)
                  Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading).font(.callout)
              }
              .buttonStyle(.plain)
              .help(child.id)
            }
          }
        }
      }
      if options.count > 1 {
        DisclosureGroup(ke("Configured options")) { numberedOptions(options) }
      }
    }
  }

  private func numberedOptions(_ options: [KnowledgeChoice]) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      ForEach(Array(options.enumerated()), id: \.offset) { index, option in
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
          VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: option.description).font(.callout.weight(.medium))
            ForEach(option.capabilities, id: \.self) { text in
              Text(verbatim: text).font(.caption).foregroundStyle(.secondary)
            }
          }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .textSelection(.enabled)
  }

  private func ruleInspector(_ rule: KnowledgeRule) -> some View {
    let linked = document.nodes(using: rule.id)
    let candidates = document.nodes.filter {
      document.acceptsRule(at: $0, navigation: rule.navigation) && !$0.ruleIDs.contains(rule.id)
    }
    let scope = !linked.isEmpty ? "Linked rule" : rule.navigation ? "Unlinked rule" :
      (rule.operations.isEmpty ? "General rule" : "Operation rule")
    let suggestions = operations.map { $0.observations.union($0.changes).union(document.workflowIDs).union($0.protocols) }
    let targets = (operations?.helpTools ?? []).union(document.workflowIDs)
      .union([rule.help].compactMap { $0 }).subtracting(["workflow"]).sorted()
    return Group {
      identity(rule.id, subtitle: ke(scope), icon: rule.icon, active: activity?.ruleIDs.contains(rule.id) == true,
               canDelete: true) { id in
        try session.edit { try $0.renameRule(rule.id, to: id) }
        select(.rule(id))
      }
      Picker(ke("Rule use"), selection: ruleValue(rule, \.navigation)) {
        Text(ke("Navigation")).tag(true)
        Text(ke("Execution")).tag(false)
      }
      .pickerStyle(.segmented)
      .disabled(!linked.allSatisfy { document.acceptsRule(at: $0, navigation: !rule.navigation) })
      Picker(ke("Assistant help"), selection: ruleValue(rule, \.help)) {
        Text(ke("Graph only")).tag(String?.none)
        Text(ke("General workflow")).tag(Optional("workflow"))
        Divider()
        ForEach(targets, id: \.self) { name in Text(verbatim: name).tag(Optional(name)) }
      }
      .pickerStyle(.menu)
      multiline("Rule text", text: ruleValue(rule, \.text), height: 176)
      TokenEditor(title: "Operations", values: ruleValue(rule, \.operations), suggestions: suggestions)
      section("Linked nodes") {
        ForEach(linked) { node in
          HStack {
            linkRow(node.id, icon: node.kind.icon) { select(.node(node.id)) }
            actionButton("minus.circle", "Remove link") {
              nodeValue(node, \.ruleIDs).wrappedValue.removeAll { $0 == rule.id }
            }
          }
        }
        if !candidates.isEmpty {
          Menu {
            ForEach(candidates) { node in
              Button(node.id) { nodeValue(node, \.ruleIDs).wrappedValue.append(rule.id) }
            }
          } label: { Label(ke("Link existing"), systemImage: "link") }
        }
      }
    }
  }

  private func identity(_ id: String, subtitle: String, icon: String, active: Bool, canDelete: Bool,
                        rename: @escaping (String) throws -> Void) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack {
        Label(subtitle, systemImage: active ? "record.circle" : icon)
          .foregroundStyle(active ? Color.teal : Color.secondary)
          .font(.caption.weight(.semibold))
        Spacer()
        IdentifierButton(title: "Rename identifier", icon: "pencil", initial: id, iconOnly: true) { name, _ in try rename(name) }
        if canDelete { actionButton("trash", "Delete") { confirmsRemoval = true } }
      }
      Text(verbatim: id).font(.system(.headline, design: .monospaced)).textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .lineLimit(2)
    }
  }

  private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Divider()
      Text(ke(title)).font(.subheadline.weight(.semibold))
      content()
    }
  }

  private func optionalChoice(_ title: String, empty: String, selection: Binding<String?>, options: [String]) -> some View {
    Picker(ke(title), selection: selection) {
      Text(ke(empty)).tag(String?.none)
      ForEach(options, id: \.self) { Text(verbatim: $0).tag(Optional($0)) }
      if let value = selection.wrappedValue, !options.contains(value) {
        Label(value, systemImage: "exclamationmark.triangle").tag(Optional(value)).disabled(true)
      }
    }.pickerStyle(.menu)
  }

  @ViewBuilder private func transitions(_ node: KnowledgeNode) -> some View {
    let targets = document.relatedSteps(node, earlier: false)
    let items = nodeValue(node, \.transitions)
    if !targets.isEmpty || !node.transitions.isEmpty {
      section("Transitions") {
        ForEach(Array(node.transitions.enumerated()), id: \.offset) { index, edge in
          let entry = Binding<KnowledgeTransition>(get: {
            items.wrappedValue.indices.contains(index) ? items.wrappedValue[index] : edge
          }, set: { updated in
            if items.wrappedValue.indices.contains(index) { items.wrappedValue[index] = updated }
          })
          HStack {
            Text("\(index + 1).").monospacedDigit()
            linkRow(edge.target, icon: "arrow.turn.down.right") { select(.node(edge.target)) }
            actionButton("arrow.up", "Move up") { move(items, from: index, to: index - 1) }.disabled(index == 0)
            actionButton("arrow.down", "Move down") { move(items, from: index, to: index + 1) }
              .disabled(index + 1 == node.transitions.count)
            actionButton("minus.circle", "Remove link") {
              if items.wrappedValue.indices.contains(index) { items.wrappedValue.remove(at: index) }
            }
          }
          transitionFields(entry, node: node, targets: targets)
          Divider()
        }
        Menu {
          ForEach(targets, id: \.self) { id in
            Button(id) { items.wrappedValue.append(.init(target: id)) }
          }
        } label: { Label(ke("Add transition"), systemImage: "plus") }
        .disabled(targets.isEmpty || node.transitions.count >= 16)
      }
    }
  }

  private func transitionFields(_ entry: Binding<KnowledgeTransition>, node: KnowledgeNode, targets: [String]) -> some View {
    let edge = entry.wrappedValue
    let earlier = document.relatedSteps(node, earlier: true)
    return VStack(alignment: .leading, spacing: 6) {
      Picker(ke("Target"), selection: entry.target) {
        ForEach(targets, id: \.self) { Text(verbatim: $0).tag($0) }
        if !targets.contains(edge.target) { Text(verbatim: edge.target).tag(edge.target).disabled(true) }
      }.pickerStyle(.menu)
      optionalChoice("Result from", empty: "Current step", selection: entry.source, options: earlier)
      optionalChoice("Operation", empty: "Any operation", selection: entry.operation,
                     options: document.node(edge.source ?? node.id)?.operations ?? [])
      Toggle(ke("Visual tasks only"), isOn: Binding(get: { edge.visualOnly == true },
                                                    set: { entry.wrappedValue.visualOnly = $0 ? true : nil }))
      Toggle(ke("Compare result"), isOn: Binding(get: { edge.field != nil }, set: { enabled in
        var item = entry.wrappedValue
        item.field = enabled ? "$status" : nil
        item.equals = enabled ? "observed" : nil
        entry.wrappedValue = item
      }))
      if edge.field != nil {
        HStack {
          TextField(ke("Result field"), text: Binding(get: { entry.wrappedValue.field ?? "" }, set: { entry.wrappedValue.field = $0 }))
          Text("=")
          TextField(ke("Value"), text: Binding(get: { entry.wrappedValue.equals ?? "" }, set: { entry.wrappedValue.equals = $0 }))
        }.textFieldStyle(.roundedBorder)
      }
    }
  }

  private func multiline(_ title: String, text: Binding<String>, height: CGFloat = 120) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(ke(title)).font(.subheadline.weight(.semibold))
      TextEditor(text: text).font(.callout)
        .frame(minHeight: height)
        .padding(4)
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.28)) }
        .accessibilityLabel(ke(title))
    }
  }

  private func linkedItems(_ items: Binding<[String]>, icon: @escaping (String) -> String, select: @escaping (String) -> Void,
                           canReorder: Bool = true, numbered: Bool = false) -> some View {
    ForEach(Array(items.wrappedValue.enumerated()), id: \.offset) { index, id in
      HStack(spacing: 7) {
        if numbered { Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary) }
        linkRow(id, icon: icon(id)) { select(id) }
        if canReorder && items.wrappedValue.count > 1 {
          actionButton("arrow.up", "Move up") { move(items, from: index, to: index - 1) }.disabled(index == 0)
          actionButton("arrow.down", "Move down") { move(items, from: index, to: index + 1) }.disabled(index == items.wrappedValue.count - 1)
        }
        actionButton("minus.circle", "Remove link") {
          if items.wrappedValue.indices.contains(index) { items.wrappedValue.remove(at: index) }
        }
      }
    }
  }

  private func move<T>(_ items: Binding<[T]>, from: Int, to: Int) {
    guard items.wrappedValue.indices.contains(from), items.wrappedValue.indices.contains(to) else { return }
    items.wrappedValue.swapAt(from, to)
  }

  private func linkRow(_ id: String, icon: String, select: @escaping () -> Void) -> some View {
    Button(action: select) {
      Label(id, systemImage: icon)
        .font(.system(.caption, design: .monospaced))
        .lineLimit(1).truncationMode(.middle)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .buttonStyle(.plain)
    .foregroundStyle(Color.accentColor)
    .help(id)
  }

  private func factPolicy(_ node: KnowledgeNode) -> some View {
    section("Dataset knowledge") {
      Toggle(ke("Read knowledge document"), isOn: nodeValue(node, \.readFacts))
      Toggle(ke(node.kind == .datasetOpen ? "Learn from user corrections" : "Learn from verified findings"),
             isOn: nodeValue(node, \.learnFacts))
        .onChange(of: node.learnFacts) { _, enabled in
          if !enabled { nodeValue(node, \.factFields).wrappedValue = [] }
        }
      if node.kind == .goal && node.learnFacts {
        let fields = nodeValue(node, \.factFields)
        ForEach(KnowledgeNode.settingKeys, id: \.self) { key in
          Toggle(isOn: Binding(get: { fields.wrappedValue.contains(key) }, set: { enabled in
            if enabled { fields.wrappedValue.append(key) }
            else { fields.wrappedValue.removeAll { $0 == key } }
          })) { Text(verbatim: key) }
        }
      }
    }.textFieldStyle(.roundedBorder)
  }

  private func nodeValue<T>(_ node: KnowledgeNode, _ path: WritableKeyPath<KnowledgeNode, T>) -> Binding<T> {
    Binding(get: { session.document?.node(node.id)?[keyPath: path] ?? node[keyPath: path] }, set: { value in
      session.edit { doc in
        if let index = doc.nodes.firstIndex(where: { $0.id == node.id }) { doc.nodes[index][keyPath: path] = value }
      }
    })
  }

  private func ruleValue<T>(_ rule: KnowledgeRule, _ path: WritableKeyPath<KnowledgeRule, T>) -> Binding<T> {
    Binding(get: { session.document?.rule(rule.id)?[keyPath: path] ?? rule[keyPath: path] }, set: { value in
      session.edit { doc in
        if let index = doc.rules.firstIndex(where: { $0.id == rule.id }) { doc.rules[index][keyPath: path] = value }
      }
    })
  }
}

private func actionButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
  Button(action: action) { Image(systemName: icon).frame(minWidth: 22, minHeight: 24) }
    .buttonStyle(.plain).help(ke(title)).accessibilityLabel(ke(title))
}

struct IdentifierButton: View {
  let title: String
  let icon: String
  var initial = ""
  var choices: [NodeKind] = []
  var iconOnly = false
  let accept: (String, NodeKind?) throws -> Void

  @State private var shown = false
  @State private var text = ""
  @State private var kind: NodeKind?
  @State private var error: String?

  var body: some View {
    Button {
      text = initial
      kind = choices.first
      error = nil
      shown = true
    } label: {
      if iconOnly { Image(systemName: icon).frame(minWidth: 22, minHeight: 24) }
      else { Label(ke(title), systemImage: icon).lineLimit(1) }
    }
    .help(ke(title))
    .accessibilityLabel(ke(title))
    .popover(isPresented: $shown, arrowEdge: .bottom) {
      VStack(alignment: .leading, spacing: 12) {
        Text(ke(title)).font(.headline)
        if choices.count > 1 {
          Picker(ke("Type"), selection: $kind) {
            ForEach(choices, id: \.self) { Text($0.title).tag(Optional($0)) }
          }
        }
        TextField(ke("Identifier"), text: $text).textFieldStyle(.roundedBorder).onSubmit(commit)
          #if os(iOS) || os(visionOS)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          #endif
        if let error { Text(verbatim: error).font(.caption).foregroundStyle(.red) }
        HStack {
          Button(ke("Cancel")) { shown = false }
          Spacer()
          Button(ke("Confirm"), action: commit).buttonStyle(.borderedProminent)
            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      .padding(16)
      .frame(idealWidth: 300)
    }
  }

  private func commit() {
    do {
      try accept(text.trimmingCharacters(in: .whitespacesAndNewlines), kind)
      shown = false
    } catch { self.error = error.localizedDescription }
  }
}

private struct TokenEditor: View {
  let title: String
  @Binding var values: [String]
  var suggestions: Set<String>?
  @State private var entry = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(ke(title)).font(.subheadline.weight(.semibold))
      ForEach(Array(values.enumerated()), id: \.offset) { index, value in
        HStack {
          Text(verbatim: value).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
          Spacer(minLength: 4)
          if values.count > 1 {
            actionButton("arrow.up", "Move up") { values.swapAt(index, index - 1) }.disabled(index == 0)
            actionButton("arrow.down", "Move down") { values.swapAt(index, index + 1) }.disabled(index + 1 == values.count)
          }
          actionButton("minus.circle", "Remove") {
            if values.indices.contains(index) { values.remove(at: index) }
          }
        }
      }
      HStack(spacing: 7) {
        TextField(ke("Add value"), text: $entry).textFieldStyle(.roundedBorder)
          #if os(iOS) || os(visionOS)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          #endif
          .onSubmit { insert(entry) }
        actionButton("plus.circle", "Add value") { insert(entry) }.disabled(entry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        if let suggestions {
          let available = suggestions.subtracting(values).sorted()
          if !available.isEmpty {
            Menu {
              ForEach(available, id: \.self) { value in Button(value) { insert(value) } }
            } label: { Image(systemName: "list.bullet") }
            .help(ke("Choose operation")).accessibilityLabel(ke("Choose operation"))
          }
        }
      }
    }
  }

  private func insert(_ value: String) {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !values.contains(trimmed) else { return }
    values.append(trimmed)
    entry = ""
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
