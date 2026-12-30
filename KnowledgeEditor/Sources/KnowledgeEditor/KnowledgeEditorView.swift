import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class KnowledgeScriptCursor {
  var line: Int?
}

/// An editing session can be shared by several presentations without losing an unsaved draft.
@MainActor
public final class KnowledgeEditorSession: ObservableObject {
  @Published var document: KnowledgeDocument?
  @Published private(set) var hasDraft = false
  @Published private(set) var loadError: String?
  private(set) var baseline: Data?

  let cursor = KnowledgeScriptCursor()
  private let bundledScripts: [String]
  private let loadScript: (String) -> String?

  public init(bundledScripts: [String] = [], loadScript: @escaping (String) -> String? = { _ in nil }) {
    self.bundledScripts = bundledScripts
    self.loadScript = loadScript
  }

  public func executingLine(_ line: Int?) { cursor.line = line }

  func observe(_ active: Data?) {
    guard !hasDraft, baseline != active else { return }
    reload(active)
  }

  func reload(_ active: Data?) {
    baseline = active
    hasDraft = false
    do {
      document = try active.map { try KnowledgeDocument(data: $0, bundledScripts: bundledScripts, loadScript: loadScript) }
      loadError = nil
    } catch {
      document = nil
      loadError = error.localizedDescription
    }
  }

  func openDraft(_ data: Data) throws {
    document = try KnowledgeDocument(data: data, bundledScripts: bundledScripts, loadScript: loadScript)
    hasDraft = true
  }

  func edit(_ body: (inout KnowledgeDocument) throws -> Void) rethrows {
    guard var next = document else { return }
    try body(&next)
    document = next
    hasDraft = true
  }
}

private struct PackageFile: FileDocument {
  static var readableContentTypes: [UTType] { [.json] }
  let data: Data

  init(_ data: Data) { self.data = data }
  init(configuration: ReadConfiguration) throws {
    guard let data = configuration.file.regularFileContents else { throw KnowledgeDocumentError.invalidFile }
    self.data = data
  }
  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { .init(regularFileWithContents: data) }
}

private enum WorkspaceTab: Hashable { case rules, scripts, dataset }

@MainActor
public struct KnowledgeEditorView: View {
  public static var title: String { ke("Knowledge editor") }
  public static var doneTitle: String { ke("Done") }
  @ObservedObject private var session: KnowledgeEditorSession
  private let activePackage: Data?
  private let bundledPackage: Data?
  private let runningScript: String?
  private let communication: KnowledgeCommunication?
  private let datasetKnowledge: (title: String, content: AnyView)?
  private let validate: (Data) throws -> Void
  private let apply: ((Data) throws -> Void)?
  @State private var workspace: WorkspaceTab = .rules
  @State private var selectedScript: String?
  @State private var importsPackage = false
  @State private var exportsPackage = false
  @State private var export: PackageFile?
  @State private var pendingReplacement: Replacement?
  @State private var issues: [String]?
  @State private var showsIssues = false

  private enum Replacement { case importFile, bundled, reload }

  public init(session: KnowledgeEditorSession, activePackage: Data?, bundledPackage: Data? = nil,
              runningScript: String? = nil,
              communication: KnowledgeCommunication? = nil,
              datasetKnowledge: (title: String, content: AnyView)? = nil,
              validate: @escaping (Data) throws -> Void = { _ in }, apply: ((Data) throws -> Void)? = nil) {
    self.session = session
    self.activePackage = activePackage
    self.bundledPackage = bundledPackage
    self.runningScript = runningScript
    self.communication = communication
    self.datasetKnowledge = datasetKnowledge
    self.validate = validate
    self.apply = apply
  }

  public var body: some View {
    GeometryReader { geometry in
      VStack(spacing: 0) {
        header
        Divider()
        if workspace == .dataset, let datasetKnowledge {
          datasetKnowledge.content
        } else if let document = session.document {
          if workspace == .scripts {
            KnowledgeScriptView(session: session, scripts: document.scripts, selected: $selectedScript, running: runningScript)
          } else {
            rules(document)
          }
          Divider()
          statusBar(document)
        } else {
          ContentUnavailableView(ke("No knowledge package"), systemImage: "doc",
                                 description: session.loadError.map { Text(verbatim: $0) })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        if let communication {
          Divider()
          KnowledgeCommunicationPanel(log: communication, height: min(320, geometry.size.height * 0.32))
        }
      }
    }
    .onChange(of: activePackage, initial: true) { _, value in session.observe(value) }
    .onChange(of: runningScript) { _, id in
      if let id, !session.hasDraft { selectedScript = id }
    }
    .sheet(isPresented: $showsIssues) { validationSheet }
    .fileImporter(isPresented: $importsPackage, allowedContentTypes: [.json]) { result in
      run {
        let url = try result.get()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: KnowledgeDocument.maximumBytes + 1) ?? Data()
        try session.openDraft(data)
        selectedScript = nil
      }
    }
    .fileExporter(isPresented: $exportsPackage, document: export, contentType: .json, defaultFilename: "assistant-knowledge") { result in
      if case .failure(let error) = result { show([error.localizedDescription]) }
    }
    .confirmationDialog(ke("Replace unsaved draft?"), isPresented: Binding(
      get: { pendingReplacement != nil }, set: { if !$0 { pendingReplacement = nil } }), presenting: pendingReplacement) { replacement in
        Button(ke("Replace draft"), role: .destructive) { replace(with: replacement) }
        Button(ke("Cancel"), role: .cancel) {}
      }
  }

  private var workspacePicker: some View {
    Picker(ke("Workspace"), selection: $workspace) {
      Text(ke("Rules")).tag(WorkspaceTab.rules)
      Text(verbatim: "GSC").tag(WorkspaceTab.scripts)
      if let datasetKnowledge {
        Text(verbatim: datasetKnowledge.title).tag(WorkspaceTab.dataset)
      }
    }.labelsHidden()
  }

  private var header: some View {
    HStack(spacing: 9) {
      ViewThatFits(in: .horizontal) {
        workspacePicker.pickerStyle(.segmented).fixedSize()
        workspacePicker.pickerStyle(.menu)
      }
      Spacer(minLength: 0)
      if workspace != .dataset { packageActions }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
  }

  @ViewBuilder private var packageActions: some View {
    Menu {
      Button(ke("Open JSON"), systemImage: "folder") { request(.importFile) }
      Button(ke("Export JSON"), systemImage: "square.and.arrow.up") {
        run {
          guard let document = session.document else { return }
          export = PackageFile(try document.data())
          exportsPackage = true
        }
      }.disabled(session.document == nil)
      Divider()
      Button(ke("Reload active package"), systemImage: "arrow.clockwise") { request(.reload) }
        .disabled(activePackage == nil && !session.hasDraft)
      Button(ke("Open bundled package"), systemImage: "arrow.counterclockwise") { request(.bundled) }
        .disabled(bundledPackage == nil)
    } label: { Image(systemName: "ellipsis.circle") }
    .help(ke("Package actions"))
    .accessibilityLabel(ke("Package actions"))
    if apply != nil {
      Button { check(save: true) } label: {
        ViewThatFits(in: .horizontal) {
          Label(ke("Use package"), systemImage: "checkmark")
            .fixedSize()
          Image(systemName: "checkmark")
        }
      }
      .buttonStyle(.borderedProminent)
      .help(ke("Use package"))
      .accessibilityLabel(ke("Use package"))
      .disabled(!session.hasDraft || session.document == nil)
    }
  }

  private func rules(_ document: KnowledgeDocument) -> some View {
    Form {
      IdentifierButton(title: "New rule", icon: "plus") { id in
        guard id.range(of: #"\A[a-z][a-z0-9._]{0,63}\z"#, options: .regularExpression) != nil
        else { throw KnowledgeDocumentError.invalidID }
        try session.edit { doc in
          guard !doc.rules.contains(where: { $0.id == id }) else { throw KnowledgeDocumentError.duplicateID }
          doc.rules.append(.init(id: id, text: "", help: "workflow"))
        }
      }
      ForEach(document.rules) { rule in
        Section {
          TextField(ke("Rule text"), text: field(rule, get: { $0.text }, set: { $0.text = $1 }), axis: .vertical)
          TextField(ke("Help topic"), text: field(rule, get: { $0.help ?? "" }, set: { $0.help = $1.isEmpty ? nil : $1 }))
          TextField(ke("Operations"), text: field(rule, get: { $0.operations.joined(separator: ",") }, set: {
            $0.operations = $1.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
          }))
        } header: {
          HStack {
            Text(verbatim: rule.id)
            Spacer()
            Button(role: .destructive) {
              session.edit { $0.rules.removeAll { $0.id == rule.id } }
            } label: { Image(systemName: "trash") }.help(ke("Delete rule"))
          }
        }
      }
    }.formStyle(.grouped)
  }

  private func field(_ rule: KnowledgeRule, get: @escaping (KnowledgeRule) -> String,
                     set: @escaping (inout KnowledgeRule, String) -> Void) -> Binding<String> {
    Binding(get: { get(session.document?.rules.first { $0.id == rule.id } ?? rule) }, set: { value in
      session.edit { doc in
        if let index = doc.rules.firstIndex(where: { $0.id == rule.id }) { set(&doc.rules[index], value) }
      }
    })
  }

  private func statusBar(_ document: KnowledgeDocument) -> some View {
    HStack(spacing: 9) {
      if session.hasDraft {
        Label(ke("Unsaved draft"), systemImage: "pencil.circle").foregroundStyle(.orange)
      } else {
        Text(ke("Rules") + ": " + String(document.rules.count))
          .lineLimit(1)
      }
      Spacer(minLength: 0)
      iconButton("checkmark.shield", "Check package") { check(save: false) }
    }
    .font(.caption)
    .foregroundStyle(.secondary)
    .padding(.horizontal, 12)
    .frame(minHeight: 36)
  }

  private var validationSheet: some View {
    NavigationStack {
      Group {
        if let issues, !issues.isEmpty {
          List(Array(issues.enumerated()), id: \.offset) { _, issue in Text(verbatim: issue) }
        } else {
          ContentUnavailableView(ke("Package is valid"), systemImage: "checkmark.shield")
        }
      }
      .navigationTitle(ke("Package check"))
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button(ke("Done")) { showsIssues = false } }
      }
    }
    #if !os(iOS)
    .frame(minWidth: 430, idealWidth: 570, minHeight: 280)
    #endif
  }

  private func iconButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) { Image(systemName: icon).frame(width: 24, height: 24) }
      .buttonStyle(.plain)
      .help(ke(title))
      .accessibilityLabel(ke(title))
  }

  private func request(_ replacement: Replacement) {
    if session.hasDraft { pendingReplacement = replacement }
    else { replace(with: replacement) }
  }

  private func replace(with replacement: Replacement) {
    switch replacement {
      case .importFile: importsPackage = true
      case .bundled:
        if let bundledPackage { run { try session.openDraft(bundledPackage); selectedScript = nil } }
      case .reload:
        session.reload(activePackage)
        selectedScript = nil
    }
  }

  private func check(save: Bool) {
    guard let document = session.document else { return }
    run {
      let data = try document.data()
      try validate(data)
      if save, let apply {
        guard session.baseline == activePackage else { throw KnowledgeDocumentError.conflictedDraft }
        try apply(data)
        session.reload(data)
      } else { show([]) }
    }
  }

  private func run(_ action: () throws -> Void) {
    do { try action() }
    catch { show([error.localizedDescription]) }
  }

  private func show(_ issues: [String]) {
    self.issues = issues
    showsIssues = true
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
