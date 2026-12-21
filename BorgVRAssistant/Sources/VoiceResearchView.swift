import SwiftUI
import UniformTypeIdentifiers

struct VoiceResearchButton: View {
  @ObservedObject var agent: VoiceAgentController
  let scope: AssistantFactScope
  @State private var presented = false

  var body: some View {
    Button { presented = true } label: {
      Label(voiceAgentText("Research notebook"), systemImage: agent.investigationDraft == nil ? "book.closed" : "book.closed.fill")
    }
    .help(voiceAgentText("Research notebook"))
    .disabled(agent.busy)
    .sheet(isPresented: $presented) {
      VoiceResearchView(agent: agent, store: agent.datasetFacts, settings: agent.settings, scope: scope)
        .id(scope).labelStyle(.titleAndIcon)
    }
    .onChange(of: scope) { _, _ in presented = false }
  }
}

private struct ResearchDocument: FileDocument {
  static let readableContentTypes = [UTType.json]
  let data: Data
  init<T: Encodable>(_ value: T) throws { data = try ResearchJSON.encode(value) }
  init(configuration: ReadConfiguration) throws {
    guard let contents = configuration.file.regularFileContents else { throw ResearchFailure.invalidRecord }
    data = contents
  }
  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

private struct VoiceResearchView: View {
  @ObservedObject var agent: VoiceAgentController
  @ObservedObject var store: AssistantDatasetFacts
  @ObservedObject var settings: VoiceAgentSettings
  let scope: AssistantFactScope
  @Environment(\.dismiss) private var dismiss
  @State private var ledger = ResearchLedger()
  @State private var capture: VoiceVolumeCapture?
  @State private var version: AssistantEvidenceVersion?
  @State private var a = ""
  @State private var b = ""
  @State private var author = ""
  @State private var note = ""
  @State private var visible = false
  @State private var bright = true
  @State private var threshold = 0.5
  @State private var padding = 8
  @State private var subscription = false
  @State private var correction: ResearchEntry?
  @State private var relation: ResearchEntry.Link = .uses
  @State private var premise: ResearchEntry?
  @State private var history = false
  @State private var error: String?
  @State private var job: Task<Void, Never>?
  @State private var document: ResearchDocument?
  @State private var exportName = "question"
  @State private var releasing: ResearchEntry?
  @State private var site = ""
  @State private var specimen = ""
  @State private var generation = 1
  @State private var exporting = false
  @State private var importing = false
  @State private var importingFor: ResearchEntry?
  @State private var imported: ResearchQuestion?
  @State private var restoring: ResearchEntry?
  @State private var deleting = false
  @State private var recent = [ResearchEntry]()

  private var source: ResearchSource { .init(dataset: scope.dataset, revision: scope.editState) }
  private var editable: Bool { settings.factMode == .on && job == nil && !agent.busy && scope == agent.factScope }
  private var points: [VoiceVolumeCapture.Point] { capture?.points ?? [] }
  private var text: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var by: String { author.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var selected: ResearchPair? {
    guard let first = points.first(where: { $0.id == a }), let second = points.first(where: { $0.id == b }), a != b
    else { return nil }
    return ResearchPair(a: first.position, b: second.position, annotationIDs: [a,b])
  }

  var body: some View {
    NavigationStack {
      Form {
        Section(agent.knowledgeWorkspace.datasetTitle ?? scope.dataset) {
          Picker(voiceAgentText("Dataset knowledge"), selection: $settings.factMode) {
            Text(voiceAgentText("Off")).tag(AssistantFactMode.off)
            Text(voiceAgentText("Read only")).tag(AssistantFactMode.readonly)
            Text(voiceAgentText("Read and learn")).tag(AssistantFactMode.on)
          }.disabled(agent.busy || job != nil)
          if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
          if let job {
            HStack {
              ProgressView().controlSize(.small)
              Button(voiceAgentText("Cancel")) { job.cancel() }
            }
          }
        }
        if settings.factMode != .off {
          if settings.factMode == .on { acquisition.disabled(!editable) }
          if !recent.isEmpty {
            Section(voiceAgentText("Recent findings")) {
              ForEach(recent) { item in
                DisclosureGroup(String(item.text.prefix(64))) {
                  Text(verbatim: item.text)
                  Text(verbatim: item.author + " · " + item.created.formatted()).font(.caption)
                  Button(voiceAgentText("Keep in notebook")) {
                    perform {
                      var copy = item
                      copy.modelVisible = false
                      try save(copy)
                    }
                  }.disabled(!editable || ledger.entries.contains(where: { $0.id == item.id }))
                }
              }
            }
          }
          Section {
            Toggle(voiceAgentText("Include superseded entries"), isOn: $history)
            ForEach((history ? ledger.entries : ledger.active).reversed()) { entry in
              row(entry, active: ledger.active.contains { $0.id == entry.id })
            }
            if !ledger.entries.isEmpty {
              Button(voiceAgentText("Delete notebook"), role: .destructive) { deleting = true }.disabled(!editable)
            }
          }
        }
      }
      .formStyle(.grouped)
      .navigationTitle(voiceAgentText("Research notebook"))
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button(voiceAgentText("Close")) { dismiss() }
        }
      }
    }
    #if os(macOS) || os(visionOS)
    .frame(minWidth: 540, idealWidth: 640, minHeight: 540, idealHeight: 720)
    #endif
    .onAppear {
      note = agent.investigationDraft ?? ""
      perform { try reload(); try refresh() }
    }
    .confirmationDialog(voiceAgentText("Delete notebook"), isPresented: $deleting, titleVisibility: .visible) {
      Button(voiceAgentText("Delete notebook"), role: .destructive) {
        perform {
          guard editable else { throw ResearchFailure.stale }
          try store.deleteNotebook(scope)
          reset()
          try reload()
        }
      }
    }
    .onChange(of: store.revision) { _, _ in perform { try reload() } }
    .onDisappear { job?.cancel() }
    .sheet(item: $releasing) { entry in releaseForm(entry) }
    .fileExporter(isPresented: $exporting, document: document, contentType: .json, defaultFilename: exportName) {
      if case .failure(let failure) = $0 { error = failure.localizedDescription }
    }
    .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
      perform { try receive(result.get()) }
    }
    .alert(voiceAgentText("Restore captured view?"), isPresented: Binding(get: { restoring != nil },
      set: { if !$0 { restoring = nil } }), presenting: restoring) { entry in
      Button(voiceAgentText("Restore view")) {
        perform {
          guard !agent.busy, let view = entry.view else { throw ResearchFailure.stale }
          try agent.restoreVolumeView(view, scope: scope)
          try refresh()
        }
      }
      Button(voiceAgentText("Cancel"), role: .cancel) {}
    }
  }

  private func picker(_ name: String, _ id: Binding<String>) -> some View {
    Picker(name, selection: id) {
      Text("–").tag("")
      ForEach(points) { point in Text(verbatim: point.name).tag(point.id) }
    }
  }

  @ViewBuilder private var acquisition: some View {
    Section(voiceAgentText("Local observation")) {
      TextField(voiceAgentText("Author"), text: $author)
      if let correction { Text(voiceAgentText("Correction") + ": " + correction.text).foregroundStyle(.secondary) }
      if let premise {
        Text(premise.synopsis).lineLimit(3)
        Picker(voiceAgentText("Relation"), selection: $relation) {
          Text(voiceAgentText("Based on")).tag(ResearchEntry.Link.uses)
          Text(voiceAgentText("Supports")).tag(ResearchEntry.Link.supports)
          Text(voiceAgentText("Disputes")).tag(ResearchEntry.Link.disputes)
        }
      }
      TextField(voiceAgentText("Observation or neutral question"), text: $note, axis: .vertical)
        .lineLimit(2...6).disabled(imported != nil)
      Toggle(voiceAgentText("Share this text with the selected models"), isOn: $visible)
      if !points.isEmpty {
        picker("A", $a)
        picker("B", $b)
      }
      Button { perform { try refresh() } } label: {
        Label(voiceAgentText("Refresh view and points"), systemImage: "arrow.clockwise")
      }
      HStack {
        if correction?.kind != .question && imported == nil {
          Button(voiceAgentText("Record observation")) { perform { try record(nil) } }
            .disabled(by.isEmpty || text.isEmpty)
        }
        if correction != nil || premise != nil || imported != nil {
          Button(voiceAgentText("Cancel")) { reset() }
        }
      }
    }
    if (correction == nil || correction?.kind == .question) && premise == nil {
      Section(voiceAgentText("Voxel connection")) {
        if imported == nil {
          Button(voiceAgentText("Import question")) { importingFor = nil; importing = true }
            .disabled(correction != nil)
          Picker(voiceAgentText("Voxel values"), selection: $bright) {
            Text("≥").tag(true)
            Text("≤").tag(false)
          }.pickerStyle(.segmented)
          HStack {
            Slider(value: $threshold, in: 0...1, step: 0.01)
            Text(threshold.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
          }
          Stepper(voiceAgentText("Margin in voxels") + ": \(padding)", value: $padding, in: 0...256)
          Toggle(voiceAgentText("Ongoing question"), isOn: $subscription)
        } else if let imported {
          Text(verbatim: describe(imported))
        }
        Text(voiceAgentText("Two measurement or marker points. Six neighbors inside the padded box. This tests digital connectivity only."))
          .font(.caption).foregroundStyle(.secondary)
        Button(voiceAgentText("Record question")) { perform { try record(makeQuestion()) } }
          .disabled(selected == nil || by.isEmpty || text.isEmpty)
        if capture?.read == nil {
          Text(voiceAgentText("Local measurement requires an unmodified local scalar volume.")).font(.caption)
        }
      }
    }
  }

  private func describe(_ q: ResearchQuestion) -> String {
    "\(q.procedure) · v\(q.revision) · \(q.bright ? "≥" : "≤") \(q.thresholds) · +\(q.padding) vox"
  }

  private func row(_ e: ResearchEntry, active: Bool) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(verbatim: e.synopsis).textSelection(.enabled)
      Text(verbatim: "\(e.author) · \(e.created.formatted()) · \(e.id.uuidString.prefix(8))")
        .font(.caption).foregroundStyle(.secondary)
      if let origin = e.provenance {
        DisclosureGroup("BorgVR \(origin.software)") {
          Text(verbatim: ([origin.packageSHA256, e.session?.uuidString ?? ""] + origin.models)
            .joined(separator: "\n")).font(.caption.monospaced()).textSelection(.enabled)
          if let parameters = origin.parameters {
            Text(verbatim: String(decoding: parameters, as: UTF8.self)).font(.caption.monospaced()).textSelection(.enabled)
          }
        }
      }
      if let pair = e.pair {
        Text(verbatim: [pair.a,pair.b].map { p in
          String(format: "(%.4f, %.4f, %.4f)", p.x,p.y,p.z)
        }.joined(separator: " → ")).font(.caption.monospacedDigit())
      }
      if let q = e.question, e.kind == .question { Text(verbatim: describe(q)).font(.caption) }
      if let run = e.run {
        Text(verbatim: "\(run.status.rawValue) · \(run.verdict?.rawValue ?? run.reason ?? "") · \(run.duration.formatted()) s")
        if let m = run.measurement {
          Text(verbatim: "\(m.criticalValue)/65535 · \(m.visited) vox · \(run.id.uuidString.prefix(8))").font(.caption)
        }
      }
      if let c = e.comparison {
        let counts = c.summary
        Text(verbatim: "\(voiceAgentText("Identified specimens")): \(counts.specimens.count) · \(voiceAgentText("Copies")): \(counts.replicas)")
        Text(verbatim: "\(voiceAgentText("Unknown origin")): \(counts.unknownOrigin) · \(voiceAgentText("Not measured")): \(counts.notMeasured) · \(voiceAgentText("Conflicts")): \(counts.disputed)")
        if !c.pending.isEmpty {
          Text(voiceAgentText("Pending sites") + ": " + c.pending.joined(separator: ", ")).foregroundStyle(.orange)
        }
        ForEach(c.reports, id: \.site) { report in
          Text(verbatim: "\(report.site) · " + (report.withdrawn ? voiceAgentText("Withdrawn") :
            report.results.map { "\($0.source.specimen ?? "?"): \($0.verdict?.rawValue ?? $0.status.rawValue)" }.joined(separator: ", ")))
        }
      }
      if active && ledger.shared(e) { Label(voiceAgentText("Shared with models"), systemImage: "eye").font(.caption) }
      if let id = e.replaces { Text(voiceAgentText("Correction") + " → " + id.uuidString.prefix(8)).font(.caption) }
      ForEach(e.dependencies.keys.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
        Text(verbatim: "\(e.dependencies[id]?.rawValue ?? "") → \(id.uuidString.prefix(8))").font(.caption)
      }
      if active {
        ViewThatFits(in: .horizontal) {
          HStack { actions(e) }
          VStack(alignment: .leading) { actions(e) }
        }
      }
    }.foregroundStyle(active ? Color.primary : Color.secondary)
  }

  @ViewBuilder private func actions(_ e: ResearchEntry) -> some View {
    if e.view != nil {
      Button(voiceAgentText("Restore view")) { restoring = e }.disabled(agent.busy || job != nil)
    }
    if e.kind == .question, let q = e.question {
      Button(voiceAgentText("Measure")) { perform { try measure(e) } }.disabled(!editable || capture?.read == nil)
      Button(voiceAgentText("Export question")) {
        perform { exportName = "question"; document = try ResearchDocument(q); exporting = true }
      }
      Button(voiceAgentText("Import results")) { importingFor = e; importing = true }.disabled(!editable || by.isEmpty)
    }
    if let run = e.run, run.status == .completed, run.mapping.source.revision == nil {
      Button(voiceAgentText("Share result")) { releasing = e }
    }
    Menu {
      if e.kind != .comparison {
        Button(voiceAgentText(ledger.shared(e) ? "Stop sharing with models" : "Share this text with the selected models")) {
          perform {
            guard editable else { throw ResearchFailure.stale }
            try store.share(e.id, allowed: !ledger.shared(e), in: scope)
            try reload()
          }
        }
      }
      Button(voiceAgentText("Add interpretation")) { reset(); premise = e }
      if [.question,.observation,.interpretation].contains(e.kind) {
        Button(voiceAgentText("Correction")) {
          reset()
          correction = e
          note = e.text
          visible = false
          if let q = e.question {
            bright = q.bright; threshold = q.thresholds[0]; padding = q.padding; subscription = q.subscription
          }
          if let ids = e.pair?.annotationIDs, ids.count == 2 { a = ids[0]; b = ids[1] }
        }
      }
      Button(voiceAgentText("Withdraw"), role: .destructive) {
        perform {
          try save(.init(id: UUID(), created: Date(), author: by, source: source, kind: .withdrawal,
                         text: voiceAgentText("Withdrawn"), replaces: e.id))
        }
      }.disabled(by.isEmpty)
    } label: { Label(voiceAgentText("Edit"), systemImage: "ellipsis.circle") }
      .disabled(!editable)
  }

  private func releaseForm(_ e: ResearchEntry) -> some View {
    NavigationStack {
      Form {
        Text(verbatim: e.synopsis)
        TextField(voiceAgentText("Site alias"), text: $site)
        TextField(voiceAgentText("Specimen ID (optional)"), text: $specimen)
        Stepper(voiceAgentText("Report revision") + ": \(generation)", value: $generation, in: 1...999999)
        Text(voiceAgentText("Includes question, site, dataset ID, specimen ID, run ID and measured threshold. Replaces this site's previous report for this question."))
        Text(verbatim: e.source.dataset).font(.caption.monospaced())
      }
      .formStyle(.grouped)
      .navigationTitle(voiceAgentText("Share result"))
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(voiceAgentText("Cancel")) { releasing = nil }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(voiceAgentText("Export result")) {
            releasing = nil
            perform { try release(e) }
          }.disabled(site.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
    }
    #if os(macOS) || os(visionOS)
    .frame(width: 520, height: 440)
    #endif
  }

  private func release(_ e: ResearchEntry) throws {
    guard let run = e.run, run.status == .completed, e.source.revision == nil,
          try store.research(scope).active.contains(where: { $0.id == e.id }) else { throw ResearchFailure.stale }
    let identifier = specimen.trimmingCharacters(in: .whitespacesAndNewlines)
    let released = ResearchSource(dataset: e.source.dataset, specimen: identifier.isEmpty ? nil : identifier)
    let row = ResearchReport.Result(source: released, mappingRevision: run.mapping.revision, run: run.id,
      status: run.status, criticalValue: run.measurement?.criticalValue, verdict: run.verdict)
    let report = ResearchReport(site: site.trimmingCharacters(in: .whitespacesAndNewlines),
                                question: run.question, generation: generation, withdrawn: false, results: [row])
    try report.validate(for: run.question)
    document = try ResearchDocument(report)
    exportName = "result"
    exporting = true
  }

  private func perform(_ action: () throws -> Void) {
    do { error = nil; try action() } catch { self.error = error.localizedDescription }
  }

  private func reset() {
    correction = nil; premise = nil; imported = nil; note = ""; visible = false; relation = .uses
  }

  private func reload() throws {
    ledger = try store.research(scope)
    recent = try store.learned(scope).active.reversed()
  }

  private func refresh() throws {
    guard agent.factScope == scope else { throw ResearchFailure.stale }
    capture = try agent.captureVolume()
    version = agent.evidenceVersion
    if !points.contains(where: { $0.id == a }) { a = points.count == 2 ? points[0].id : "" }
    if !points.contains(where: { $0.id == b }) { b = points.count == 2 ? points[1].id : "" }
  }

  private func makeQuestion() -> ResearchQuestion {
    if let imported { return imported }
    let old = correction?.question
    return .init(id: old?.id ?? UUID(), revision: (old?.revision ?? 0)+1, label: text, bright: bright,
                 thresholds: [(threshold*100).rounded()/100], padding: padding, subscription: subscription)
  }

  private func save(_ e: ResearchEntry) throws {
    guard editable else { throw ResearchFailure.stale }
    try store.commit([e], in: scope)
    try reload()
  }

  private func record(_ question: ResearchQuestion?) throws {
    guard let version, let capture else { throw ResearchFailure.stale }
    try version.validate(agent.evidenceVersion, stage: "research.capture")
    let links = premise.map { [$0.id: relation] } ?? correction?.dependencies ?? [:]
    let kind: ResearchEntry.Kind = question != nil ? .question : (links.isEmpty ? .observation : .interpretation)
    try save(.init(id: UUID(), created: Date(), author: by, source: source, kind: kind, text: text,
                   pair: selected, view: capture.view, question: question, dependencies: links,
                   replaces: correction?.id, modelVisible: visible))
    agent.investigationDraft = nil
    reset()
  }

  private func measure(_ e: ResearchEntry) throws {
    guard let q = e.question, let pair = e.pair, let capture, let read = capture.read,
          let version, agent.factScope == scope else { throw ResearchFailure.stale }
    try version.validate(agent.evidenceVersion, stage: "research.measure")
    let mapping = ResearchMapping(source: source, points: pair, confirmedBy: e.author)
    let prior = ledger.active.compactMap(\.run)
    let dims = capture.dimensions
    let worker = Task.detached(priority: .utility) {
      ResearchRun.execute(question: q, mapping: mapping, previous: prior) {
        let box = try ResearchProcedure.bounds(dims, pair: pair, question: q)
        return try .init(origin: box.map(\.lowerBound), size: box.map(\.count), values: read(box), dimensions: dims)
      }
    }
    job = Task {
      let run = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
      job = nil
      guard !Task.isCancelled else { return }
      perform {
        try version.validate(agent.evidenceVersion, stage: "research.commit")
        try save(.init(id: UUID(), created: Date(), author: q.procedure, source: source, kind: .measurement,
                       text: q.label, pair: pair, question: q, run: run, dependencies: [e.id: .uses]))
      }
    }
  }

  private func receive(_ url: URL) throws {
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    guard let entry = importingFor, let q = entry.question else {
      let question = try ResearchJSON.read(ResearchQuestion.self, url)
      try question.validate()
      reset()
      imported = question
      note = question.label
      a = ""; b = ""
      return
    }
    let old = ledger.active.last { $0.kind == .comparison && $0.dependencies[entry.id] != nil }
    var next = old?.comparison ?? ResearchComparison(question: q)
    if let report = try? ResearchJSON.read(ResearchReport.self, url) {
      try next.receive(report)
    } else {
      let inbox = try ResearchJSON.read(ResearchComparison.self, url, limit: 4_194_304)
      guard inbox.question == q, inbox.reports.count <= 64,
            Set(inbox.reports.map(\.site)).count == inbox.reports.count else { throw ResearchFailure.stale }
      for report in inbox.reports { try next.receive(report) }
      next.pending = inbox.pending
    }
    if next == old?.comparison { return }
    try save(.init(id: UUID(), created: Date(), author: by, source: source, kind: .comparison,
                   text: q.label, question: q, comparison: next, dependencies: [entry.id: .uses], replaces: old?.id))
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
