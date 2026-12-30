import SwiftUI

public struct VoiceKnowledgeButton: View {
  @ObservedObject private var settings: VoiceAgentSettings
  private let agent: VoiceAgentController
  let iconOnly: Bool

  public init(agent: VoiceAgentController, iconOnly: Bool = false) {
    _settings = ObservedObject(wrappedValue: agent.settings)
    self.agent = agent
    self.iconOnly = iconOnly
  }
  #if os(iOS)
  @State private var presented = false
  #else
  @Environment(\.openWindow) private var openWindow
  #endif

  public var body: some View {
    if settings.enabled { button }
  }

  private var button: some View {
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
  @State private var factsDraft = VoiceDatasetFactsDraft()

  public init(agent: VoiceAgentController) {
    self.agent = agent
    _settings = ObservedObject(wrappedValue: agent.settings)
  }

  public var body: some View {
    let observations = VoiceAgentPolicy.reads.union(["inspect.previews", AssistantKnowledge.orientationTool])
    let changes = VoiceAgentPolicy.allowed.union(VoiceAgentPolicy.additionalTools).union(AssistantKnowledge.previewWriteTools)
      .union([AssistantFact.applyTF]).subtracting(observations)
    let helpTools = VoiceAgentPolicy.allowed.union(VoiceAgentPolicy.additionalTools)
      .filter(VoiceAgentFeatures().offers).subtracting(["set_transfer_function"])
      .union([AssistantKnowledge.orientationTool, AssistantKnowledge.recognitionTool, VoiceAgentPolicy.commandHistoryTool])
    let activity = agent.knowledgeActivity.flatMap { trace -> KnowledgeActivity? in
      guard trace.opening == agent.evidenceVersion.opening else { return nil }
      return KnowledgeActivity(package: trace.package, path: trace.state.path, stepIDs: trace.state.stepIDs,
        ruleIDs: trace.state.ruleIDs, operation: trace.state.operation, isRunning: agent.knowledgeRunState == .running,
        phase: .init(rawValue: trace.state.phase.rawValue) ?? .deciding, goal: trace.state.goal,
        previousOperation: trace.state.previousOperation, progress: trace.state.progress, choices: trace.state.choices)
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
      bundledPackage: VoiceAgentSettings.bundledKnowledge,
      operations: .init(observations: observations, changes: changes, automatic: AssistantKnowledge.automaticTools,
                        protocols: [ResearchQuestion.connectivity], helpTools: helpTools),
      activity: activity, status: KnowledgeStatus(workspace: workspace, request: request),
      communication: agent.communication,
      datasetKnowledge: (voiceAgentText("Dataset knowledge"), AnyView(
        VoiceDatasetFactsView(agent: agent, settings: settings, store: agent.datasetFacts,
                              draft: $factsDraft, embedded: true)
      )),
      validate: { _ = try AssistantKnowledge.load($0) },
      apply: { try settings.selectKnowledge($0) })
      .onChange(of: agent.factScope) { _, scope in
        if factsDraft.scope != scope { factsDraft = VoiceDatasetFactsDraft() }
      }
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
