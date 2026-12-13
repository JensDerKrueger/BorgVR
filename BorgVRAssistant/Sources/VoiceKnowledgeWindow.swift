import SwiftUI

public struct VoiceKnowledgeButton: View {
  @ObservedObject var agent: VoiceAgentController
  let iconOnly: Bool

  public init(agent: VoiceAgentController, iconOnly: Bool = false) {
    self.agent = agent
    self.iconOnly = iconOnly
  }
  #if os(iOS)
  @State private var presented = false
  #else
  @Environment(\.openWindow) private var openWindow
  #endif

  public var body: some View {
    Button {
      #if os(iOS)
      presented = true
      #else
      openWindow(id: VoiceKnowledgeWindow.windowID)
      #endif
    } label: {
      if iconOnly { Image(systemName: "point.3.connected.trianglepath.dotted") }
      else { Label(VoiceKnowledgeWindow.title, systemImage: "point.3.connected.trianglepath.dotted") }
    }
    .help(VoiceKnowledgeWindow.title)
    .accessibilityLabel(VoiceKnowledgeWindow.title)
    #if os(iOS)
    .fullScreenCover(isPresented: $presented) {
      NavigationStack {
        VoiceKnowledgeWindow(agent: agent)
          .navigationTitle(VoiceKnowledgeWindow.title)
          .navigationBarTitleDisplayMode(.inline)
          .toolbar {
            ToolbarItem(placement: .confirmationAction) {
              Button(KnowledgeEditorView.doneTitle) { presented = false }
            }
          }
      }
    }
    #endif
  }
}

public struct VoiceKnowledgeWindow: View {
  public static let windowID = "VoiceKnowledgeEditor"
  public static var title: String { KnowledgeEditorView.title }
  @ObservedObject var agent: VoiceAgentController
  @ObservedObject private var settings: VoiceAgentSettings

  public init(agent: VoiceAgentController) {
    self.agent = agent
    _settings = ObservedObject(wrappedValue: agent.settings)
  }

  public var body: some View {
    let observations = VoiceAgentPolicy.reads.union(["inspect.previews", AssistantKnowledge.orientationTool])
    let changes = VoiceAgentPolicy.allowed.union(VoiceAgentPolicy.additionalTools).union(["apply_preview"]).subtracting(observations)
    let activity = agent.knowledgeActivity.flatMap { trace -> KnowledgeActivity? in
      guard trace.opening == agent.evidenceVersion.opening else { return nil }
      return KnowledgeActivity(package: trace.package, path: trace.state.path, stepIDs: trace.state.stepIDs,
        ruleIDs: trace.state.ruleIDs, operation: trace.state.operation, isRunning: agent.knowledgeRunState == .running,
        phase: .init(rawValue: trace.state.phase.rawValue) ?? .deciding)
    }
    let workspace: KnowledgeStatus.Workspace = if let dataset = agent.knowledgeWorkspace.datasetTitle ?? agent.knowledgeWorkspace.datasetID {
      agent.knowledgeWorkspace.ready ? .rendering(dataset) : .loading(dataset)
    } else { .noDataset }
    let request: KnowledgeStatus.Request = switch agent.knowledgeRunState {
      case .idle: .idle
      case .running:
        if agent.presentedFileSelection != nil { .waitingForFile }
        else if agent.annotationDeletion != nil || agent.editStateDeletion != nil || agent.volumeEditApproval != nil {
          .waitingForApproval
        } else { .running }
      case .awaitingReply: .awaitingReply
      case .completed: .completed
      case .stopping: .stopping
      case .cancelled: .cancelled
      case .failed: .failed
    }
    KnowledgeEditorView(session: agent.knowledgeEditorSession, activePackage: settings.knowledgeData,
      bundledPackage: VoiceAgentSettings.bundledKnowledge, operations: .init(observations: observations, changes: changes),
      activity: activity, status: KnowledgeStatus(workspace: workspace, request: request),
      validate: { _ = try AssistantKnowledge.load($0) },
      apply: { try settings.selectKnowledge($0) })
  }
}
