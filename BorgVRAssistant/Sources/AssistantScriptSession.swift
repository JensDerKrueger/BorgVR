import Foundation

@MainActor
final class AssistantConversation {
  var history = VoiceAgentCommandHistory<VoiceAgentContext?>()
  var continuation: (question: String, core: BorgVRAssistantCore, package: Data)?
}

/// A trusted host can drive the chat pipeline without reading, saving or
/// clearing the user's chat. The expert-script interpreter has no such host.
@MainActor
public final class AssistantScriptSession {
  public enum Status: String {
    case idle, running, completed, cancelled, timeout, failed
    case awaitingReply = "awaiting_reply"
    case awaitingApproval = "awaiting_approval"
  }

  private let controller: VoiceAgentController
  private var selection: VoiceAgentSettings.ModelSelection
  private var task: Task<Void, Never>?
  private var runs: [KnowledgeCommunication.Run] = []
  private var tools = Set<String>()
  private var started: ContinuousClock.Instant?
  private var outcome = Status.idle
  private var elapsed = Duration.zero
  var conversation = AssistantConversation()
  var timedOut = false
  public var timeout: Int?
  public var speech: Bool?
  private(set) var factMode: AssistantFactMode?

  public func setFactMode(_ mode: String) throws {
    guard task == nil, let next = AssistantFactMode(rawValue: mode.lowercased()) else { throw VoiceAgentError.configuration }
    factMode = next
  }

  private func scope(writing: Bool = false) throws -> AssistantFactScope {
    let mode = factMode ?? controller.settings.factMode
    guard mode != .off, !writing || (mode == .on && task == nil && !controller.busy),
          let scope = controller.factScope else { throw VoiceAgentError.commandFailed }
    return scope
  }

  private func settledScope() async throws -> AssistantFactScope {
    let dataset = try scope()
    try await controller.datasetFacts.wait(dataset)
    guard try scope() == dataset else { throw VoiceAgentError.commandFailed }
    return dataset
  }

  public func facts() async throws -> String {
    try await controller.datasetFacts.document(settledScope())
  }

  public func setFacts(_ text: String) throws {
    try controller.datasetFacts.replace(scope(writing: true), with: text)
  }

  public func clearFacts(all: Bool) throws {
    guard (factMode ?? controller.settings.factMode) == .on, task == nil, !controller.busy else {
      throw VoiceAgentError.commandFailed
    }
    try controller.datasetFacts.clear(all ? nil : scope(writing: true))
  }

  public func exportFacts() async throws -> Data { try await controller.datasetFacts.export(settledScope()) }
  public internal(set) var answer = ""
  public private(set) var error = ""
  public private(set) var steps = 0
  public private(set) var calls = 0

  public init(controller: VoiceAgentController) {
    self.controller = controller
    selection = controller.settings.modelSelection
  }

  public var status: Status {
    if task == nil { return outcome }
    return controller.needsApproval(self) ? .awaitingApproval : .running
  }

  public var duration: Double {
    let parts = (started?.duration(to: .now) ?? elapsed).components
    return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
  }

  public var model: String { profile(nil)?.title ?? "" }

  func profile(_ role: VoiceAgentSettings.ModelRole?) -> VoiceAgentProfile? {
    let id = role.flatMap { selection.profileID(for: $0) } ?? selection.general
    return controller.settings.profiles.first { $0.id == id }
  }

  public func select(role: String, name: String) throws {
    guard task == nil else { throw VoiceAgentError.commandFailed }
    let matches = controller.settings.profiles.filter {
      $0.title.caseInsensitiveCompare(name) == .orderedSame || $0.id == UUID(uuidString: name)
    }
    let id = matches.count == 1 ? matches.first?.id : nil
    var next = selection
    switch role.lowercased() {
    case "general":
      guard let id else { throw VoiceAgentError.configuration }
      next.general = id
    case "recognition", "orientation", "knowledge":
      let key: VoiceAgentSettings.ModelRole = role.lowercased() == "recognition" ? .imageRecognition : role.lowercased() == "knowledge" ? .knowledge : .orientation
      let fallback = name.lowercased() == "fallback"
      guard fallback || id != nil else { throw VoiceAgentError.configuration }
      next.assignments[key.rawValue] = fallback ? nil : id
    default: throw VoiceAgentError.configuration
    }
    if selection != next {
      selection = next
      // Do not forward another profile's conversation or pending question.
      conversation = AssistantConversation()
    }
  }

  public func clear() throws {
    guard task == nil else { throw VoiceAgentError.commandFailed }
    conversation = AssistantConversation()
    runs.removeAll()
    resetResult()
  }

  private func resetResult() {
    outcome = .idle
    elapsed = .zero
    answer = ""
    error = ""
    steps = 0
    calls = 0
    timedOut = false
    tools.removeAll()
  }

  public func start(_ text: String) throws {
    guard task == nil, !controller.busy, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          text.utf8.count <= 8192 else { throw VoiceAgentError.commandFailed }
    resetResult()
    started = .now
    task = Task {
      defer {
        elapsed = started?.duration(to: .now) ?? .zero
        started = nil
        task = nil
      }
      guard !Task.isCancelled else { outcome = .cancelled; return }
      guard !controller.busy, controller.isAvailable, profile(nil) != nil,
            VoiceAgentSettings.ModelRole.allCases.allSatisfy({ profile($0) != nil }) else {
        outcome = .failed
        error = VoiceAgentError.configuration.localizedDescription
        return
      }
      await controller.submit(text, script: self)
      if timedOut { outcome = .timeout }
      else if Task.isCancelled { outcome = .cancelled }
      else if conversation.continuation != nil { outcome = .awaitingReply }
      else if !answer.isEmpty { outcome = .completed }
      else if controller.knowledgeRunState == .failed { outcome = .failed }
      else { outcome = .cancelled }
      if outcome == .timeout || outcome == .failed { error = controller.errorText ?? "" }
    }
  }

  public func cancel() {
    guard task != nil else { return }
    task?.cancel()
    controller.stopScriptPrompt(self)
  }

  public func stop() async {
    cancel()
    await task?.value
  }

  public func wait(seconds: Int? = nil) async throws {
    let deadline = seconds.map { ContinuousClock.now.advanced(by: .seconds($0)) }
    while status == .running {
      try Task.checkCancellation()
      if let deadline, ContinuousClock.now >= deadline {
        timedOut = true
        await stop()
        return
      }
      try await Task.sleep(for: .milliseconds(50))
    }
  }

  func recordTool(_ name: String) { tools.insert(name) }
  func recordStep(_ name: String) {
    guard name != "-" else { return }
    steps += 1
    tools.insert(name)
  }
  public func used(_ name: String) -> Bool { tools.contains(name) }

  func record(_ run: KnowledgeCommunication.Run) {
    calls = run.calls
    runs.append(run)
  }

  func refresh(_ run: KnowledgeCommunication.Run) {
    if let index = runs.firstIndex(where: { $0.id == run.id }) { runs[index] = run }
  }

  public func archive() async throws -> Data {
    guard task == nil else { throw VoiceAgentError.commandFailed }
    let snapshot = runs
    return try await Task.detached { try KnowledgeCommunication.Run.archive(snapshot) }.value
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
