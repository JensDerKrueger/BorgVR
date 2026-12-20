import SwiftUI
import UniformTypeIdentifiers

public struct KnowledgeStatus {
  public enum Workspace {
    case noDataset, loading(String), rendering(String)

    var nodeKind: NodeKind {
      switch self {
        case .noDataset: .noDataset
        case .loading, .rendering: .datasetOpen
      }
    }

    var label: String {
      switch self {
        case .noDataset: ke("No dataset open")
        case .loading(let name): ke("Loading dataset") + ": " + name
        case .rendering(let name): ke("Rendering") + ": " + name
      }
    }
  }

  public enum Request: Equatable {
    case idle, running, waitingForApproval, waitingForFile, awaitingReply, completed, stopping, cancelled, failed

    var title: String {
      switch self {
        case .idle: ke("No active request")
        case .running: ke("Live")
        case .waitingForApproval: ke("Waiting for approval")
        case .waitingForFile: ke("Waiting for a file")
        case .awaitingReply: ke("Waiting for your answer")
        case .completed: ke("Request ended")
        case .stopping: ke("Stopping request")
        case .cancelled: ke("Request cancelled")
        case .failed: ke("Request failed")
      }
    }

    var tint: Color {
      switch self {
        case .running: .teal
        case .waitingForApproval, .waitingForFile, .awaitingReply, .stopping: .orange
        case .failed: .red
        default: .secondary
      }
    }
  }

  let workspace: Workspace
  let request: Request

  public init(workspace: Workspace, request: Request) {
    self.workspace = workspace
    self.request = request
  }
}

public struct KnowledgeActivity: Equatable {
  public enum Phase: String {
    case intake, updatingState, navigating, deciding, executing, reviewing, reviewingReply
    case capturingStart, capturingResult, recognizingRender, recognizingOrientation, describingPreviews, selectingPreview

    var title: String {
      switch self {
        case .intake: ke("Reading request")
        case .updatingState: ke("Updating state")
        case .navigating: ke("Choosing path")
        case .deciding: ke("Choosing next step")
        case .executing: ke("Running operation")
        case .reviewing: ke("Checking result")
        case .recognizingRender: ke("Recognizing image")
        case .recognizingOrientation: ke("Recognizing orientation")
        case .reviewingReply: ke("Checking reply")
        case .capturingStart: ke("Capturing initial view")
        case .capturingResult: ke("Capturing result")
        case .describingPreviews: ke("Analyzing previews")
        case .selectingPreview: ke("Selecting preview")
      }
    }
  }

  public let package: Data
  public let path: [String]
  public let stepIDs: Set<String>
  public let ruleIDs: Set<String>
  public let operation: String?
  public let isRunning: Bool
  public let phase: Phase
  public let goal: String?
  public let previousOperation: String?
  public let progress: String?
  public let choices: [KnowledgeChoice]

  public init(package: Data, path: [String], stepIDs: Set<String> = [], ruleIDs: Set<String> = [],
              operation: String? = nil, isRunning: Bool = true, phase: Phase = .executing,
              goal: String? = nil, previousOperation: String? = nil, progress: String? = nil, choices: [KnowledgeChoice] = []) {
    self.package = package
    self.path = path
    self.stepIDs = stepIDs
    self.ruleIDs = ruleIDs
    self.operation = operation
    self.isRunning = isRunning
    self.phase = phase
    self.goal = goal
    self.previousOperation = previousOperation
    self.progress = progress
    self.choices = choices
  }

  var location: [String] { stepIDs.count == 1 ? path + stepIDs : path }

  func contains(_ id: String) -> Bool { path.contains(id) || stepIDs.contains(id) }

  func highlighting(for request: KnowledgeStatus.Request?) -> Self? {
    guard isRunning else { return nil }
    switch request {
      case nil, .running: return self
      case .waitingForApproval, .waitingForFile: return Self(package: package, path: path, phase: phase)
      default: return nil
    }
  }
}

// Only the code view observes instruction changes, not the graph or chat.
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

private enum WorkspaceTab: Hashable { case graph, rules, scripts, dataset }
enum EditorSelection: Equatable { case node(String), rule(String) }

@MainActor
public struct KnowledgeEditorView: View {
  public static var title: String { ke("Knowledge editor") }
  public static var doneTitle: String { ke("Done") }
  @ObservedObject private var session: KnowledgeEditorSession
  private let activePackage: Data?
  private let bundledPackage: Data?
  private let operations: KnowledgeOperations?
  private let activity: KnowledgeActivity?
  private let status: KnowledgeStatus?
  private let communication: KnowledgeCommunication?
  private let datasetKnowledge: (title: String, content: AnyView)?
  private let validate: (Data) throws -> Void
  private let apply: ((Data) throws -> Void)?
  @State private var workspace: WorkspaceTab = .graph
  @State private var selectedScript: String?
  @State private var selection: EditorSelection?
  @State private var followedNode: String?
  @State private var detailPresented = false
  @State private var listPreference: Bool?
  @State private var query = ""
  @State private var zoom: CGFloat?
  @State private var graphScale: CGFloat = 1
  @State private var importsPackage = false
  @State private var exportsPackage = false
  @State private var export: PackageFile?
  @State private var pendingReplacement: Replacement?
  @State private var issues: [String]?
  @State private var showsIssues = false

  private enum Replacement { case importFile, bundled, reload }

  public init(session: KnowledgeEditorSession, activePackage: Data?, bundledPackage: Data? = nil,
              operations: KnowledgeOperations? = nil, activity: KnowledgeActivity? = nil, status: KnowledgeStatus? = nil,
              communication: KnowledgeCommunication? = nil,
              datasetKnowledge: (title: String, content: AnyView)? = nil,
              validate: @escaping (Data) throws -> Void = { _ in }, apply: ((Data) throws -> Void)? = nil) {
    self.session = session
    self.activePackage = activePackage
    self.bundledPackage = bundledPackage
    self.operations = operations
    self.activity = activity
    self.status = status
    self.communication = communication
    self.datasetKnowledge = datasetKnowledge
    self.validate = validate
    self.apply = apply
  }

  private var visibleActivity: KnowledgeActivity? {
    guard !session.hasDraft, let activity, activity.package == session.baseline else { return nil }
    return activity
  }

  private var live: KnowledgeActivity? {
    visibleActivity?.highlighting(for: status?.request)
  }

  private var runningScript: String? {
    guard let live, [.executing, .describingPreviews, .selectingPreview].contains(live.phase),
          let operation = live.operation
    else { return nil }
    return session.document?.scriptReferences[operation]
  }

  private func openScript(_ id: String) {
    detailPresented = false
    selectedScript = id
    workspace = .scripts
  }

  public var body: some View {
    GeometryReader { geometry in
      let inlineInspector = geometry.size.width >= 1040
      let list = listPreference ?? (geometry.size.width < 600)
      VStack(spacing: 0) {
        header
        Divider()
        if let status {
          activityBar(status, inline: inlineInspector)
          Divider()
        }
        if workspace == .dataset, let datasetKnowledge {
          Group {
            switch status?.workspace {
              case .noDataset: ContentUnavailableView(ke("No dataset open"), systemImage: "cube")
              case .loading: ProgressView(ke("Loading dataset"))
              default: datasetKnowledge.content
            }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let document = session.document {
          HStack(spacing: 0) {
            VStack(spacing: 0) {
              if workspace != .scripts {
                navigationBar(asList: list, inline: inlineInspector)
                Divider()
              }
              if workspace == .scripts {
                KnowledgeScriptView(session: session, scripts: document.scripts, selected: $selectedScript,
                                    running: runningScript)
              } else if workspace == .graph {
                graph(document, asList: list, inline: inlineInspector)
              } else {
                ruleList(document, inline: inlineInspector)
              }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if inlineInspector && workspace != .scripts {
              Divider()
              inspector.frame(width: 340)
            }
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
      .onChange(of: inlineInspector) { _, wide in if wide { detailPresented = false } }
    }
    .onChange(of: activePackage, initial: true) { _, value in session.observe(value) }
    .onChange(of: runningScript) { _, id in
      if let id, !session.hasDraft { selectedScript = id }
    }
    .onChange(of: live?.location.last, initial: true) { _, id in
      // Starting a draft stops live highlighting without replacing the inspector being edited.
      if !session.hasDraft { followedNode = id }
    }
    .sheet(isPresented: $detailPresented) {
      NavigationStack {
        inspector
          .navigationTitle(ke("Inspector"))
          .toolbar {
            ToolbarItem(placement: .confirmationAction) {
              Button(ke("Done")) { detailPresented = false }
            }
          }
      }
      #if !os(iOS)
      .frame(minWidth: 430, idealWidth: 510, minHeight: 510, idealHeight: 620)
      #endif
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
        selection = nil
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
      Text(ke("Graph")).tag(WorkspaceTab.graph)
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

  private func navigationBar(asList: Bool, inline: Bool) -> some View {
    HStack(spacing: 9) {
      Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
      TextField(ke(workspace == .graph ? "Find nodes" : "Find rules"), text: $query)
        .textFieldStyle(.plain)
      if !query.isEmpty {
        iconButton("xmark.circle.fill", "Clear search") { query = "" }
      }
      if workspace == .graph {
        Divider().frame(height: 20)
        iconButton(asList ? "point.3.connected.trianglepath.dotted" : "list.bullet", asList ? "Graph view" : "List view") {
          listPreference = !asList
        }
        if !asList {
          iconButton("minus.magnifyingglass", "Zoom out") { zoom = max(0.26, (zoom ?? graphScale) / 1.22) }
          iconButton("arrow.up.left.and.down.right.magnifyingglass", "Fit graph") { zoom = nil }
          iconButton("plus.magnifyingglass", "Zoom in") { zoom = min(1.8, (zoom ?? graphScale) * 1.22) }
        }
      } else {
        IdentifierButton(title: "Add rule", icon: "plus", iconOnly: true) { id, _ in
          try session.edit { try $0.addRule(id: id, to: nil) }
          pick(.rule(id), inline: inline)
        }
      }
    }
    .padding(.horizontal, 12)
    .frame(minHeight: 46)
    .onChange(of: workspace) { _, tab in
      query = ""
      switch (tab, selection) {
        case (.graph, .rule), (.rules, .node): selection = nil
        default: break
      }
    }
  }

  private func graph(_ document: KnowledgeDocument, asList: Bool, inline: Bool) -> some View {
    let workspaceKind = session.hasDraft ? nil : status?.workspace.nodeKind
    let visible = document.nodes.filter { matches([$0.id, $0.description, $0.capability, $0.kind.title] + $0.operations + $0.ruleIDs) }
    return Group {
      if document.nodes.isEmpty {
        VStack(spacing: 12) {
          ContentUnavailableView(ke("No decision graph"), systemImage: "point.3.connected.trianglepath.dotted")
          IdentifierButton(title: "Add root", icon: "plus") { id, _ in
            try session.edit { try $0.addNode(id: id, kind: .root, parent: nil) }
            pick(.node(id), inline: inline)
          }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if asList && visible.isEmpty {
        ContentUnavailableView(ke("No results"), systemImage: "magnifyingglass")
      } else if asList {
        ScrollViewReader { reader in
          List {
            ForEach(NodeKind.allCases, id: \.self) { kind in
              let nodes = visible.filter { $0.kind == kind }
              if !nodes.isEmpty {
                Section(kind.title) {
                  ForEach(nodes) { node in
                    itemRow(node.id, summary: node.description, icon: node.kind.icon,
                            active: live?.contains(node.id) == true || workspaceKind == node.kind,
                            selection: .node(node.id), inline: inline)
                      .id(node.id)
                  }
                }
              }
            }
          }.listStyle(.plain)
          .onChange(of: live?.location.last, initial: true) { _, id in
            if let id, query.isEmpty { reader.scrollTo(id) }
          }
        }
      } else {
        let visibleSelection = inline ? inspectorSelection : selection
        let selectedID = if case .node(let id) = visibleSelection { id } else { Optional<String>.none }
        KnowledgeGraphView(document: document, selected: selectedID, activity: live, workspaceKind: workspaceKind,
                           matching: query.isEmpty ? nil : Set(visible.map(\.id)), zoom: zoom,
                           scaleChanged: { graphScale = $0 }) { id in
          pick(.node(id), inline: inline)
        }
      }
    }
  }

  private func ruleList(_ document: KnowledgeDocument, inline: Bool) -> some View {
    let rules = document.rules.filter { matches([$0.id, $0.text] + $0.operations) }
    return Group {
      if rules.isEmpty {
        ContentUnavailableView(ke(document.rules.isEmpty ? "No expert rules" : "No results"), systemImage: "text.magnifyingglass")
      } else {
        List {
          ForEach(rules) { rule in
            itemRow(rule.id, summary: rule.text, icon: rule.icon, active: live?.ruleIDs.contains(rule.id) == true,
                    selection: .rule(rule.id), inline: inline)
          }
        }.listStyle(.plain)
      }
    }
  }

  private func itemRow(_ title: String, summary: String, icon: String, active: Bool,
                       selection target: EditorSelection, inline: Bool) -> some View {
    Button { pick(target, inline: inline) } label: {
      HStack(spacing: 10) {
        Image(systemName: active ? "record.circle" : icon)
          .foregroundStyle(active ? Color.teal : Color.secondary)
          .frame(width: 21)
        VStack(alignment: .leading, spacing: 4) {
          Text(verbatim: title).font(.system(.callout, design: .monospaced).weight(.semibold)).lineLimit(1)
          Text(verbatim: summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        Spacer(minLength: 4)
        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
      }.padding(.vertical, 3).contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits((inline ? inspectorSelection : selection) == target ? .isSelected : [])
    .listRowBackground((inline ? inspectorSelection : selection) == target ? Color.accentColor.opacity(0.12) : Color.clear)
  }

  private var inspectorSelection: EditorSelection? {
    guard let document = session.document else { return nil }
    switch selection {
      case .node(let id) where document.node(id) != nil: return selection
      case .rule(let id) where document.rule(id) != nil: return selection
      default:
        return workspace == .graph ? (followedNode.flatMap { document.node($0)?.id } ?? document.rootID).map(EditorSelection.node) :
          document.rules.first.map { .rule($0.id) }
    }
  }

  private var inspector: some View {
    GeometryReader { _ in
      if let selection = inspectorSelection, let document = session.document {
        KnowledgeInspector(session: session, document: document, selection: selection, operations: operations, activity: live,
                           openScript: openScript, select: { self.selection = $0 },
                           remove: { self.selection = nil; detailPresented = false })
          .id(selectionID(selection))
      } else {
        ContentUnavailableView(ke("No selection"), systemImage: "sidebar.right")
      }
    }
    .frame(maxHeight: .infinity)
  }

  private func activityBar(_ status: KnowledgeStatus, inline: Bool) -> some View {
    let trace = visibleActivity
    let path = trace?.location ?? []
    let running = status.request == .running
    return VStack(alignment: .leading, spacing: 5) {
      HStack {
        Label(status.workspace.label, systemImage: "cube").font(.caption)
          .foregroundStyle(.secondary).lineLimit(1)
        if inline, let goal = activity?.goal {
          Spacer()
          Text(verbatim: goal).font(.callout).lineLimit(1).help(goal)
        }
      }
      if !inline, let goal = activity?.goal {
        Text(verbatim: goal).font(.callout).lineLimit(2).help(goal)
      }
      HStack(spacing: 8) {
        if running { ProgressView().controlSize(.small) }
        Text(running ? activity?.phase.title ?? status.request.title : status.request.title)
          .font(.callout.weight(.semibold)).foregroundStyle(status.request.tint).lineLimit(1).layoutPriority(1)
        if running, let progress = activity?.progress {
          Text(verbatim: progress).font(.callout.monospacedDigit()).fixedSize()
        }
        if let id = runningScript, workspace != .scripts {
          iconButton("chevron.left.forwardslash.chevron.right", "Show GSC script") { openScript(id) }
        }
        if inline { operationLabel }
      }
      if !inline { operationLabel }
      if !path.isEmpty {
        Button {
          if let id = path.last {
            if workspace != .graph { workspace = .graph }
            pick(.node(id), inline: inline)
          }
        } label: {
          Text(verbatim: path.joined(separator: "  ›  "))
            .font(.system(.caption, design: .monospaced))
            .lineLimit(1).truncationMode(.head)
            .foregroundStyle(live != nil ? Color.accentColor : .secondary)
        }
        .buttonStyle(.plain)
        .help(path.joined(separator: " / "))
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder private var operationLabel: some View {
    if let operation = activity?.operation ?? activity?.previousOperation {
      HStack(spacing: 5) {
        if activity?.operation == nil || activity?.isRunning == false { Text(ke("Last operation")).foregroundStyle(.secondary) }
        Text(verbatim: operation).fontDesign(.monospaced).truncationMode(.middle)
      }
      .font(.caption).lineLimit(1).help(operation)
    }
  }

  private func statusBar(_ document: KnowledgeDocument) -> some View {
    HStack(spacing: 9) {
      if session.hasDraft {
        Label(ke("Unsaved draft"), systemImage: "pencil.circle").foregroundStyle(.orange)
      } else {
        Text(String(format: ke("%lld nodes · %lld rules"), Int64(document.nodes.count), Int64(document.rules.count)))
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

  private func selectionID(_ selection: EditorSelection) -> String {
    switch selection {
      case .node(let id): "node:" + id
      case .rule(let id): "rule:" + id
    }
  }

  private func matches(_ fields: [String]) -> Bool {
    let input = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return input.isEmpty || fields.contains { $0.localizedStandardContains(input) }
  }

  private func pick(_ target: EditorSelection, inline: Bool) {
    selection = target
    if !inline { detailPresented = true }
  }

  private func request(_ replacement: Replacement) {
    if session.hasDraft { pendingReplacement = replacement }
    else { replace(with: replacement) }
  }

  private func replace(with replacement: Replacement) {
    switch replacement {
      case .importFile: importsPackage = true
      case .bundled:
        if let bundledPackage { run { try session.openDraft(bundledPackage); selection = nil } }
      case .reload:
        session.reload(activePackage)
        selection = nil
    }
  }

  private func check(save: Bool) {
    guard let document = session.document else { return }
    let issues = document.issues(operations: operations)
    guard issues.isEmpty else { show(issues); return }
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
