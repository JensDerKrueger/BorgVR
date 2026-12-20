import SwiftUI

struct VoiceDatasetFactsButton: View {
  @ObservedObject var agent: VoiceAgentController
  @State private var presented = false
  @State private var draft = VoiceDatasetFactsDraft()

  var body: some View {
    Button(voiceAgentText("Dataset knowledge"), systemImage: "externaldrive") { presented = true }
      .help(voiceAgentText("Dataset knowledge"))
      .sheet(isPresented: $presented, onDismiss: { draft = VoiceDatasetFactsDraft() }) {
        NavigationStack {
          VoiceDatasetFactsView(agent: agent, settings: agent.settings, store: agent.datasetFacts,
                                draft: $draft, embedded: false)
            .navigationTitle(voiceAgentText("Dataset knowledge"))
            .toolbar {
              ToolbarItem(placement: .confirmationAction) { Button(voiceAgentText("Close")) { presented = false } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 620, minHeight: 450, idealHeight: 660)
        #endif
      }
  }
}

struct VoiceDatasetFactsDraft {
  var scope: AssistantFactScope?
  var original: AssistantDatasetFacts.Version?
  var text = ""
  var recipes: [AssistantFact.Recipe] = []
  var series: [AssistantDatasetFacts.Series] = []

  var modified: Bool {
    text != (original?.text ?? "") || recipes != (original?.recipes ?? []) || series != (original?.series ?? [])
  }

  mutating func restore(_ version: AssistantDatasetFacts.Version?) {
    text = version?.text ?? ""
    recipes = version?.recipes ?? []
    series = version?.series ?? []
  }
}

struct VoiceDatasetFactsView: View {
  @ObservedObject var agent: VoiceAgentController
  @ObservedObject var settings: VoiceAgentSettings
  @ObservedObject var store: AssistantDatasetFacts
  @Binding var draft: VoiceDatasetFactsDraft
  let embedded: Bool
  @State private var versions: [AssistantDatasetFacts.Version] = []
  @State private var error: String?
  @State private var deleting: Deletion?
  private enum Deletion: String, Identifiable {
    case dataset = "Clear dataset knowledge"
    case all = "Clear knowledge for all datasets"
    var id: String { rawValue }
  }

  private func reload(discard: Bool = false) {
    let scope = agent.factScope
    versions = []
    error = nil
    if let scope {
      do { versions = try store.versions(scope) }
      catch { self.error = error.localizedDescription }
    }
    guard discard || draft.scope != scope || !draft.modified else { return }
    draft = VoiceDatasetFactsDraft(scope: scope, original: versions.first)
    draft.restore(versions.first)
  }

  private func change(checkVersion: Bool = false, _ update: () throws -> Void) {
    guard !agent.busy, draft.scope == agent.factScope else { return }
    do {
      if checkVersion, let scope = draft.scope,
         try store.versions(scope).first?.id != draft.original?.id {
        reload()
        return
      }
      try update()
      reload(discard: true)
    }
    catch { self.error = error.localizedDescription }
  }

  private func editor(_ dataset: AssistantFactScope) -> some View {
    let updating = store.isUpdating(dataset)
    let conflict = draft.original?.id != versions.first?.id
    let editable = settings.factMode == .on && !agent.busy && !updating && !conflict
    return Section(agent.knowledgeWorkspace.datasetTitle ?? dataset.dataset) {
      if updating {
        HStack {
          ProgressView().controlSize(.small)
          Text(voiceAgentText("Updating knowledge…"))
        }
      }
      if conflict {
        Label(voiceAgentText("Knowledge changed. Copy your draft before reloading."), systemImage: "exclamationmark.triangle")
          .foregroundStyle(.orange)
      }
      if editable {
        TextEditor(text: $draft.text)
          .font(.body)
          .frame(minHeight: 220)
      } else if !draft.text.isEmpty {
        Text(verbatim: draft.text).textSelection(.enabled)
      } else if draft.series.isEmpty && draft.recipes.isEmpty {
        Text(voiceAgentText("No saved knowledge")).foregroundStyle(.secondary)
      }
      ForEach(draft.series) { group in
        DisclosureGroup {
          Text(verbatim: group.text)
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
          Button(voiceAgentText("Remove saved settings"), role: .destructive) {
            draft.series.removeAll { $0.id == group.id }
          }.disabled(!editable)
        } label: {
          Label(group.id, systemImage: "list.number")
        }
      }
      ForEach(draft.recipes, id: \.subject) { recipe in
        DisclosureGroup {
          Text(verbatim: recipe.details)
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
          Button(voiceAgentText("Remove saved settings"), role: .destructive) {
            draft.recipes.removeAll { $0.subject == recipe.subject }
          }.disabled(!editable)
        } label: {
          Label(recipe.subject, systemImage: "slider.horizontal.3")
        }
      }
      if versions.count > 1 {
        Menu(voiceAgentText("Previous versions")) {
          ForEach(versions.dropFirst()) { version in
            Button(version.date.formatted(date: .abbreviated, time: .standard)) {
              draft.restore(version)
            }
          }
        }.disabled(!editable)
      }
      HStack {
        Spacer()
        Button(voiceAgentText(conflict ? "Reload knowledge" : "Cancel")) { reload(discard: true) }
          .disabled(!draft.modified && !conflict)
        Button(voiceAgentText("Save knowledge")) {
          change(checkVersion: true) {
            try store.replace(dataset, with: draft.text, recipes: draft.recipes, series: draft.series)
          }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!editable || !draft.modified ||
                  (draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.recipes.isEmpty && draft.series.isEmpty) ||
                  draft.text.utf8.count > AssistantDatasetFacts.maximumBytes)
      }
    }
  }

  var body: some View {
    let dataset = agent.factScope
    Form {
      Section {
        Picker(voiceAgentText("Dataset knowledge"), selection: $settings.factMode) {
          Text(voiceAgentText("Off")).tag(AssistantFactMode.off)
          Text(voiceAgentText("Read only")).tag(AssistantFactMode.readonly)
          Text(voiceAgentText("Read and learn")).tag(AssistantFactMode.on)
        }.disabled(agent.busy)
        Text(voiceAgentText("The selected models receive notes or relevant preview descriptions. Knowledge updates only rewrite notes."))
          .font(.caption).foregroundStyle(.secondary)
        if let message = error ?? store.failure { Text(message).foregroundStyle(.red) }
      }
      if let dataset, draft.scope == dataset { editor(dataset) }
      Section {
        if dataset != nil && (!embedded || !versions.isEmpty) {
          Button(voiceAgentText(Deletion.dataset.rawValue), role: .destructive) { deleting = .dataset }
        }
        if !embedded {
          Button(voiceAgentText(Deletion.all.rawValue), role: .destructive) { deleting = .all }
        }
      }.disabled(agent.busy)
    }
    .formStyle(.grouped)
    .onChange(of: dataset, initial: true) { _, _ in deleting = nil; reload() }
    .onChange(of: store.revision) { _, _ in reload() }
    .alert(item: $deleting) { action in
      Alert(title: Text(voiceAgentText(action.rawValue) + "?"), primaryButton: .destructive(Text(voiceAgentText(action.rawValue))) {
        change {
          switch action {
            case .dataset: if let loaded = draft.scope { try store.clear(loaded) }
            case .all: try store.clear(nil)
          }
        }
      }, secondaryButton: .cancel())
    }
  }
}

private extension AssistantFact.Recipe {
  var details: String {
    var lines: [String] = []
    func vector(_ values: [Double]) -> String {
      values.map { String(format: "%.6g", $0) }.joined(separator: ", ")
    }
    if let renderMode { lines.append(renderMode) }
    for (name, values) in (transform ?? [:]).sorted(by: { $0.key < $1.key }) {
      lines.append("\(name): \(vector(values))")
    }
    if let clipMinimum { lines.append("clipMin: \(vector(clipMinimum))") }
    if let clipMaximum { lines.append("clipMax: \(vector(clipMaximum))") }
    if let normalizedIsoValue { lines.append("ISO: \(normalizedIsoValue)") }
    for (name, values) in (lighting ?? [:]).sorted(by: { $0.key < $1.key }) {
      lines.append("\(name): \(vector(values))")
    }
    if let transferFunction {
      lines.append("\n       x    R   G   B   A")
      for point in transferFunction.stops {
        lines.append(String(format: "%.6f ", point.x) + point.rgba.map { String(format: "%4d", $0) }.joined())
      }
    }
    return lines.joined(separator: "\n")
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
