import Combine
import Foundation
import OSLog

struct VoiceAgentMessage: Identifiable {
  let id = UUID()
  let user: Bool
  let text: String
  var confirmedChanges: Int? = nil
}

// Only open a specialist's credentials when its branch is actually used.
@MainActor
private final class DeferredModel: AssistantImageModel, AssistantOrientationModel {
  private let make: () throws -> VoiceAgentModelClient
  private lazy var client = Result { try make() }

  init(_ make: @escaping () throws -> VoiceAgentModelClient) { self.make = make }

  func observeOrientation(_ images: [(id: String, png: Data)], dataset: String?, instructions: String?) async throws -> [String] {
    try await client.get().observeOrientation(images, dataset: dataset, instructions: instructions)
  }

  func recognizeRender(_ png: Data, target: String?, instructions: String) async throws -> AssistantRenderObservation {
    try await client.get().recognizeRender(png, target: target, instructions: instructions)
  }

  func describePreviews(_ images: [(id: String, png: Data)], context: AssistantPreviewDescriptionContext) async throws -> [String] {
    try await client.get().describePreviews(images, context: context)
  }
}

/// UI, speech and human consent. Planning and model context live in the assistant core.
@MainActor
public final class VoiceAgentController: ObservableObject, AssistantWorkspace {
  enum ConnectionState { case disconnected, connecting, ready }
  enum KnowledgeRunState { case idle, running, awaitingReply, completed, stopping, cancelled, failed }
  private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "BorgVR", category: "Assistant")
  let settings: VoiceAgentSettings
  let datasetFacts: AssistantDatasetFacts
  private var engine: VoiceAgentSettings.Engine { activeScript?.engine ?? settings.engine }
  var factMode: AssistantFactMode { engine == .graph ? (activeScript?.factMode ?? settings.factMode) : .off }
  @Published var investigationDraft: String?
  func captureVolume() throws -> VoiceVolumeCapture {
    guard let bridge, bridge.rendererReady else { throw VoiceAgentError.contextChanged }
    return try bridge.captureVolume()
  }

  func restoreVolumeView(_ data: Data, scope: AssistantFactScope) throws {
    guard let bridge, bridge.rendererReady, factScope == scope else { throw VoiceAgentError.contextChanged }
    try bridge.restoreVolumeView(data)
  }

  var factScope: AssistantFactScope? {
    guard let bridge, let context = bridge.applicationDatasetContext else { return nil }
    return AssistantFactScope(dataset: context.datasetID, editState: bridge.persistentEditStateID)
  }
  let knowledgeEditorSession = KnowledgeEditorSession(bundledScripts: AssistantKnowledge.Script.bundledNames,
                                                      loadScript: AssistantKnowledge.Script.bundledSource)
  let communication = KnowledgeCommunication()
  let speech = VoiceAgentSpeech()
  @Published private(set) var connectionState: ConnectionState = .disconnected
  @Published private(set) var busy = false
  @Published private(set) var annotationDeletion: VoiceAgentAnnotationDeletion?
  @Published private(set) var editStateDeletion: VoiceAgentEditStateDeletion?
  @Published private(set) var volumeEditApproval: VoiceAgentVolumeEdit?
  @Published private(set) var volumeBrickStatus: VoiceAgentVolumeBrickStatus?
  @Published private(set) var importStatus: VoiceAgentImportStatus?
  @Published private(set) var fileSelection: VoiceAgentFileSelection?
  @Published private(set) var model = ""
  @Published private(set) var messages: [VoiceAgentMessage] = []
  @Published private(set) var stepText: String?
  @Published private(set) var knowledgeActivity: (package: Data, opening: UUID?, state: AssistantKnowledgeActivity)?
  @Published private(set) var knowledgeRunState: KnowledgeRunState = .idle
  @Published private(set) var knowledgeWorkspace = KnowledgeWorkspace()
  struct KnowledgeWorkspace: Equatable {
    var datasetID: String?
    var datasetTitle: String?
    var ready = false
  }
  @Published private(set) var status = voiceAgentText("Disconnected")
  @Published private(set) var conversationStorageError: String?
  @Published var errorText: String?
  @Published public var isPresented = false

  private var bridge: (any VoiceAgentApplicationBridge)?
  private var observedContext: VoiceAgentContext?
  private var revision: UInt64 = 0
  private var revisionEvents: [(revision: UInt64, detail: String)] = []
  private var manualOperations = Set<UUID>()
  private var manualChangeRevisions: [String: UInt64] = [:]
  private var lastManualChangeAt: ContinuousClock.Instant?
  private var scopeTransition = false
  private var settingsIdentity: VoiceAgentConnectionIdentity?
  private var subscriptions = Set<AnyCancellable>()
  private var settingsSubscription: AnyCancellable?
  private var running: Task<Void, Never>?
  private var runningID: UUID?
  private var deadline: Task<Void, Never>?
  private var bricks: Task<Void, Never>?
  private var generation = UUID()
  private var declined: Set<String> = []
  private var approval: CheckedContinuation<Bool, Never>?
  private var selectedFile: CheckedContinuation<URL?, Never>?
  private let chat = AssistantConversation()
  private var activeScript: AssistantScriptSession?
  private var conversation: AssistantConversation { activeScript?.conversation ?? chat }
  private var conversationDirty = false
  private var saveAfterRun: UUID?
  private var storeOwner: UUID
  private let conversationStore: VoiceAgentConversationStore

  public convenience init(secrets: any AssistantSecretStore.Type) {
    self.init(settings: VoiceAgentSettings(secrets: secrets))
  }

  private var pushToTalk: Task<Void, Never>?

  public func cancelSpeech() {
    cancelSpeechInput()
    speech.stopSpeaking()
  }

  public func cancelSpeechInput() {
    pushToTalk?.cancel()
    pushToTalk = nil
    speech.cancelInput()
  }

  private var canStartShortcut: Bool {
    isAvailable && !busy && connectionState != .connecting && !speech.isMicrophoneActive && pushToTalk == nil
  }

  #if os(macOS) || os(visionOS)
  @Published private(set) var shortcutActive = false

  public func beginPushToTalk() -> Bool {
    guard canStartShortcut else { return false }
    shortcutActive = true
    pushToTalk = Task { @MainActor [weak self] in
      guard let self, !Task.isCancelled else { return }
      #if os(visionOS)
      // The gesture can also end early when the user opens their hand.
      await self.startMicrophone()
      if !Task.isCancelled && !self.speech.isRecording { self.pushToTalk = nil }
      #else
      await self.startMicrophone(pushToTalk: true)
      #endif
    }
    return true
  }

  public func endPushToTalk(cancelled: Bool) {
    guard let task = pushToTalk else { return }
    task.cancel()
    pushToTalk = nil
    if cancelled { speech.cancelInput() } else { speech.finish() }
  }
  #elseif os(iOS)
  public func startVoiceShortcut() {
    guard canStartShortcut, !isPresented else { return }
    isPresented = true
    Task { @MainActor [weak self] in
      guard let self, self.isPresented, self.isAvailable, !self.busy, !self.speech.isMicrophoneActive else { return }
      await self.startMicrophone()
    }
  }
  #endif

  init(settings: VoiceAgentSettings, conversationStore: VoiceAgentConversationStore? = nil) {
    let conversationStore = conversationStore ?? VoiceAgentConversationStore(secrets: settings.secrets)
    self.settings = settings
    self.conversationStore = conversationStore
    self.datasetFacts = AssistantDatasetFacts(secrets: settings.secrets)
    storeOwner = settings.archiveOwnerID
    if settings.savesConversation {
      do {
        if let archive = try conversationStore.load(owner: storeOwner) {
          chat.history = archive
          messages = archive.transcript.map { .init(user: $0.user, text: $0.text) }
        }
      } catch { conversationStorageError = voiceAgentText("Could not save or restore the local conversation.") }
    }
    #if os(visionOS)
    // A later hand release or tracking loss must not interrupt finalization.
    speech.onRecordingStopped = { [weak self] in self?.pushToTalk = nil }
    #endif
    speech.onFinal = { [weak self] text in Task { @MainActor in await self?.submit(text) } }
    speech.onFailure = { [weak self] error in self?.errorText = error.localizedDescription }
    settingsSubscription = settings.objectWillChange.sink { [weak self] _ in
      Task { @MainActor in self?.settingsChanged() }
    }
  }

  public var isAvailable: Bool { bridge != nil && settings.enabled && settings.selectedProfileID != nil }
  var evidenceVersion: AssistantEvidenceVersion { .init(opening: bridge?.applicationDatasetContext?.openingID, revision: revision) }

  public func configure(bridge: any VoiceAgentApplicationBridge) {
    disconnect()
    subscriptions.removeAll()
    self.bridge = bridge
    observedContext = bridge.applicationDatasetContext
    refreshKnowledgeWorkspace()
    manualChangeRevisions.removeAll()
    manualOperations.removeAll()
    lastManualChangeAt = nil
    bridge.importUpdates.sink { [weak self] in self?.importStatus = $0 }.store(in: &subscriptions)
    bridge.changes.sink { [weak self] event in
      guard let self else { return }
      self.advanceRevision("domain=\(event.domain) \(event.origin) phase=\(event.phase) event=\(event.id)")
      if event.phase == .began { self.manualOperations.insert(event.id) }
      else { self.manualOperations.remove(event.id) }
      if event.phase == .committed { self.recordManualChange(domain: event.domain) }
      if self.approval != nil { self.resolveApproval(false) }
    }.store(in: &subscriptions)
  }

  public func invalidateContext() {
    refreshKnowledgeWorkspace()
    let next = bridge?.applicationDatasetContext
    guard observedContext != next else { return }
    let previous = observedContext
    observedContext = next
    guard !scopeTransition else { return }
    advanceRevision("dataset_or_edit_state from=\(VoiceAgentContext.diagnostic(previous)) to=\(VoiceAgentContext.diagnostic(next))")
    recordManualChange(domain: "dataset_or_edit_state")
    manualOperations.removeAll()
    bricks?.cancel()
    volumeBrickStatus = nil
    if approval != nil { resolveApproval(false) }
  }

  private func advanceRevision(_ detail: @autoclosure () -> String) {
    investigationDraft = nil
    revision &+= 1
    guard busy else { return }
    if revisionEvents.count == 16 { revisionEvents.removeFirst() }
    revisionEvents.append((revision, detail()))
  }

  private func reportContextChange(_ check: String, since expected: UInt64?) {
    var lines = [check, "scopeTransition=\(scopeTransition) current=\(VoiceAgentContext.diagnostic(bridge?.applicationDatasetContext))"]
    if let expected, revision > expected {
      let events = revisionEvents.filter { $0.revision > expected }
      let omitted = revision - expected - UInt64(events.count)
      if omitted > 0 { lines.append("earlier revisions omitted=\(omitted)") }
      lines += events.map { "revision=\($0.revision) \($0.detail)" }
    }
    let detail = lines.joined(separator: "\n")
    Self.log.error("Assistant contextChanged: \(detail, privacy: .public)")
    communication.note("contextChanged", detail: detail)
  }

  private func refreshKnowledgeWorkspace() {
    let datasetID = bridge?.applicationDatasetContext?.datasetID
    let ready = datasetID != nil && bridge?.rendererReady == true
    guard datasetID != knowledgeWorkspace.datasetID || ready != knowledgeWorkspace.ready else { return }
    let dataset = (try? bridge?.stateSnapshot())?["dataset"] as? [String: Any]
    let title = datasetID != nil && dataset?["id"] as? String == datasetID ? dataset?["description"] as? String : nil
    let next = KnowledgeWorkspace(datasetID: datasetID, datasetTitle: title, ready: ready)
    if next != knowledgeWorkspace { knowledgeWorkspace = next }
  }

  func manualChangeDomains(since revision: UInt64) -> [String] {
    manualChangeRevisions.compactMap { $0.value > revision ? $0.key : nil }.sorted()
  }

  private func recordManualChange(domain: String) {
    manualChangeRevisions[domain] = revision
    lastManualChangeAt = .now
  }

  func waitForUser() async throws {
    while true {
      try Task.checkCancellation()
      guard settingsIdentity == settings.identity else { throw CancellationError() }
      if !manualOperations.isEmpty {
        try await Task.sleep(for: .milliseconds(100))
      } else if let settled = lastManualChangeAt?.advanced(by: .milliseconds(180)), settled > .now {
        // Drag and scroll callbacks may publish several committed changes in one gesture.
        try await ContinuousClock().sleep(until: settled)
      } else {
        return
      }
    }
  }

  func snapshot() throws -> [String: Any] { try bridge?.stateSnapshot() ?? [:] }
  func capturePreviewFrame(maxWidth: Int, previous: (any AssistantPreviewFrame)?, at version: AssistantEvidenceVersion) async throws
    -> (any AssistantPreviewFrame)? {
    let id = generation
    try check(id, version, stage: "preview.beforeCapture")
    let preview = try await bridge?.capturePreviewFrame(maxWidth: maxWidth, previous: previous)
    try check(id, version, stage: "preview.afterCapture")
    return preview
  }

  func decodePreviewFrame(_ png: Data) -> (any AssistantPreviewFrame)? { bridge?.decodePreviewFrame(png) }

  var features: VoiceAgentFeatures { bridge?.features ?? .init() }

  func toolSource() -> AssistantToolCatalog.Source? {
    guard let bridge else { return nil }
    #if os(visionOS)
    let vision = true
    #else
    let vision = false
    #endif
    return .init(definitions: bridge.toolDefinitions, vision: vision, transferFunctions: bridge.hasTransferFunctions,
      images: sharesImages(.imageRecognition) || sharesImages(.orientation) ||
        (engine.offersHelp && (activeScript?.profile(nil) ?? settings.selectedProfile)?.sharesImages == true),
      datasetReady: bridge.rendererReady && bridge.context != nil,
      features: features)
  }

  func connect() async {
    guard isAvailable, settings.hasToken, connectionState == .disconnected, !busy else { return }
    let identity = settings.identity
    settingsIdentity = identity
    connectionState = .connecting
    do {
      let client = try settings.modelClient()
      let name = try await client.verifyConnection()
      guard identity == settings.identity, settingsIdentity == identity else { throw CancellationError() }
      model = name
      connectionState = .ready
      if !busy { status = voiceAgentText("Connected") }
      errorText = nil
    } catch {
      if settingsIdentity == identity && settings.identity == identity {
        connectionState = .disconnected
        status = voiceAgentText("Disconnected")
        if !(error is CancellationError) { errorText = error.localizedDescription }
      }
    }
  }

  private func sharesImages(_ role: VoiceAgentSettings.ModelRole) -> Bool {
    if !engine.usesSpecialists {
      return (activeScript?.profile(nil) ?? settings.selectedProfile)?.sharesImages == true
    }
    if let activeScript { return activeScript.profile(role)?.sharesImages == true }
    return settings.profile(for: role)?.sharesImages == true
  }

  func stopScriptPrompt(_ owner: AssistantScriptSession) {
    guard activeScript === owner else { return }
    communication.note(owner.timedOut ? "timeout" : "cancelled", detail: "")
    cancel()
  }

  func needsApproval(_ owner: AssistantScriptSession) -> Bool {
    activeScript === owner && (approval != nil || presentedFileSelection != nil)
  }

  func submit(_ raw: String, script: AssistantScriptSession? = nil) async {
    let prompt = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isAvailable, !prompt.isEmpty, prompt.utf8.count <= 8192 else { return }
    if let old = running {
      // A published question can still be finishing speech setup. Keep its continuation.
      if script != nil { return }
      if activeScript != nil || conversation.continuation == nil { cancel() }
      let wait = generation
      await old.value
      guard generation == wait else { return }
    }
    // A provider switch must discard the old transcript before building any network request.
    reconcileArchiveOwner()
    activeScript = script
    speech.stopSpeaking()
    let id = UUID()
    generation = id
    runningID = id
    declined.removeAll()
    settingsIdentity = settings.identity
    let mode = engine
    let previous = conversation.continuation.flatMap { $0.core.engine == mode ? $0 : nil }
    let responseLength = settings.responseLength
    conversation.continuation = nil
    append(prompt, user: true)
    busy = true
    stepText = nil
    knowledgeActivity = nil
    knowledgeRunState = .running
    revisionEvents.removeAll(keepingCapacity: true)
    communication.begin(id: id, prompt: prompt)
    communication.note("agent_mode", detail: mode.rawValue)
    errorText = nil
    status = voiceAgentText("Working…")
    running = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.communication.finish(id: id)
        if let script, let run = self.communication.runs.last, run.id == id { script.record(run) }
        self.activeScript = nil
        if self.generation == id && self.speech.hasProgressSpeech { self.speech.stopSpeaking() }
      }
      var core: BorgVRAssistantCore?
      do {
        let client = try self.settings.modelClient(for: script?.profile(nil))
        client.onRequest = { [weak communication = self.communication] phase, model, bytes, instructions, input in
          communication?.request(phase: phase, model: model, sent: bytes, instructions: instructions,
                                 context: input.context, images: input.images) ?? { _, _, _, _, _ in }
        }
        let package: Data
        let assistant: BorgVRAssistantCore
        if let previous {
          package = previous.package
          assistant = previous.core
        } else if !mode.usesSpecialists && mode != .guided {
          let data = mode == .native ? self.settings.knowledgeData : nil
          package = data ?? Data()
          let functions = mode == .native ? try AssistantKnowledge.loadFunctions(data) : nil
          assistant = BorgVRAssistantCore(workspace: self, model: client, knowledge: functions,
            imagesAllowed: self.sharesImages(.imageRecognition), imageModel: client,
            orientationModel: client, orientationImagesAllowed: false, engine: mode)
        } else {
          guard let data = self.settings.knowledgeData else { throw AssistantRunFailure.knowledgeMissing }
          package = data
          guard let knowledge = try? AssistantKnowledge.load(package) else { throw AssistantRunFailure.knowledgeInvalid }
          var specialists: [UUID: DeferredModel] = [:]
          @MainActor func clientFor(_ role: VoiceAgentSettings.ModelRole) -> any AssistantImageModel & AssistantOrientationModel {
            guard mode.usesSpecialists else { return client }
            let profile = script.map { $0.profile(role) } ?? self.settings.profile(for: role)
            guard let profile, profile.id != (script?.profile(nil)?.id ?? self.settings.selectedProfileID) else { return client }
            if let existing = specialists[profile.id] { return existing }
            let deferred = DeferredModel { [settings = self.settings] in
              let specialist = try settings.modelClient(for: profile)
              specialist.onRequest = client.onRequest
              return specialist
            }
            specialists[profile.id] = deferred
            return deferred
          }
          assistant = BorgVRAssistantCore(workspace: self, model: client, knowledge: knowledge,
            imagesAllowed: self.sharesImages(.imageRecognition),
            conversationState: mode == .guided ? nil : self.conversation.history.assistantState, imageModel: clientFor(.imageRecognition),
            orientationModel: clientFor(.orientation), orientationImagesAllowed: self.sharesImages(.orientation),
            engine: mode, generalImagesAllowed: (script?.profile(nil) ?? self.settings.selectedProfile)?.sharesImages == true)
        }
        core = assistant
        self.knowledgeEditorSession.executingLine(nil)
        assistant.onScriptLine = { [weak self] line in
          guard let self, self.generation == id else { return }
          self.knowledgeEditorSession.executingLine(line)
        }
        assistant.onDiagnostic = { [weak communication = self.communication] title, detail in
          communication?.note(title, detail: detail)
        }
        assistant.onStep = { [weak communication = self.communication, weak session = script] name, outcome, error in
          session?.recordStep(name)
          communication?.step(name, outcome: outcome, error: error)
        }
        let report: @MainActor @Sendable (String, UInt64?) -> Void = { [weak self] check, revision in
          self?.reportContextChange(check, since: revision)
        }
        let result = try await VoiceAgentError.$contextDiagnostic.withValue(report) {
          try await assistant.run(prompt, answering: previous?.question,
            timeLimit: .seconds(self.settings.workMinutes * 60), previousLanguage: self.conversation.history.replyLanguage,
            responseLength: responseLength,
            onConversationStateChange: { state in
              guard self.generation == id, !Task.isCancelled, self.conversation.history.assistantState != state else { return }
              self.conversation.history.assistantState = state
              if script == nil { self.conversationDirty = true }
            }, onKnowledgeActivity: { state in
              guard self.generation == id, !Task.isCancelled else { return }
              self.knowledgeActivity = (package, self.evidenceVersion.opening, state)
              switch state.phase {
              case .executing where state.progress != nil: break
              case .capturingStart, .capturingResult, .executing:
                self.communication.operation(state.operation ?? state.phase.rawValue)
              default: self.communication.endOperation()
              }
            }) { operation, text in
            guard self.generation == id, !Task.isCancelled else { return }
            self.stepText = text
            if script?.speech ?? self.settings.speaksProgress, let text {
              self.speech.speakProgress(text, language: assistant.replyLanguage, rateMultiplier: self.settings.speechRateMultiplier,
                minimumInterval: .seconds(self.settings.progressIntervalSeconds))
            }
            if operation.hasPrefix("inspect.") { self.status = voiceAgentText("Comparing volume previews…") }
          }
        }
        guard self.generation == id, !Task.isCancelled else { return }
        if script == nil {
          if !client.model.isEmpty { self.model = client.model }
          self.connectionState = .ready
        }
        self.conversation.history.replyLanguage = assistant.replyLanguage
        if script == nil { self.investigationDraft = result.investigation }
        if result.awaitingAnswer {
          self.conversation.continuation = (result.text, assistant, package)
        }
        self.knowledgeRunState = result.awaitingAnswer ? .awaitingReply : .completed
        self.append(result.text, user: false, confirmedChanges: result.applied)
        script?.answer = result.text
        self.communication.note("assistant", detail: result.text)
        self.communication.finish(id: id)
        if self.factMode == .on, !assistant.findings.isEmpty {
          let calls = self.communication.runs.first(where: { $0.id == id })?.entries ?? []
          let models = Set(calls.compactMap { call in call.model.map { "\(call.title): \($0)" } }).sorted()
          for (scope, updates) in assistant.findings {
            do {
              try self.datasetFacts.learn(updates, in: scope, run: id, models: models,
                                          package: package, sources: assistant.resolvedSources)
            } catch {
              self.communication.note("knowledge_not_saved", detail: error.localizedDescription)
            }
          }
        }
        if script?.speech ?? self.settings.speaks {
          if self.speech.hasProgressSpeech { self.speech.stopSpeaking() }
          await self.speech.speak(result.text, language: assistant.replyLanguage, rateMultiplier: self.settings.speechRateMultiplier)
        }
      } catch is CancellationError { }
      catch {
        guard self.generation == id else { return }
        self.knowledgeRunState = .failed
        let diagnostic = error as? AssistantRunFailure
        let networkError = error as? URLError
        let code = diagnostic?.rawValue ?? networkError.map { "url_\($0.code.rawValue)" } ??
          (error is VoiceAgentError ? "assistant_error" : "unexpected_error")
        let provider = (script?.profile(nil)?.provider ?? self.settings.identity.provider).rawValue
        Self.log.error("Assistant request failed: provider=\(provider, privacy: .public) code=\(code, privacy: .public)")
        if core?.effectInFlight == true { self.errorText = VoiceAgentError.completionUncertain.localizedDescription }
        else if diagnostic == .contextLimit {
          self.errorText = VoiceAgentPolicy.failure(code: code, changesApplied: (core?.applied ?? 0) > 0,
                                                   completionUncertain: false).localizedDescription
        }
        else if let error = error as? VoiceAgentError, error == .connection || error == .configuration {
          self.errorText = error.localizedDescription
        }
        else if let networkError {
          self.errorText = VoiceAgentPolicy.transportFailure(networkError, changesApplied: (core?.applied ?? 0) > 0)
            .localizedDescription
        }
        else if (core?.applied ?? 0) > 0 { self.errorText = VoiceAgentError.changesAppliedVerificationFailed.localizedDescription }
        else if let diagnostic { self.errorText = diagnostic.localizedDescription }
        else { self.errorText = (error as? VoiceAgentError ?? .connection).localizedDescription }
        if let script {
          script.timedOut = (error as? VoiceAgentError) == .timedOut || networkError?.code == .timedOut
          self.communication.note("failed", detail: self.errorText ?? code)
        }
      }
    }
    let task = running
    deadline = Task { @MainActor [weak self] in
      guard let self else { return }
      let limit = min(script?.timeout ?? Int.max, self.settings.workMinutes * 60)
      do { try await Task.sleep(for: .seconds(limit)) } catch { return }
      guard self.generation == id else { return }
      script?.timedOut = true
      if script != nil { self.communication.note("timeout", detail: VoiceAgentError.timedOut.localizedDescription) }
      self.cancel()
      self.knowledgeRunState = .failed
      self.errorText = VoiceAgentError.timedOut.localizedDescription
    }
    await task?.value
    // A replacement request waits for this task to give up its local command slot.
    guard runningID == id else { return }
    runningID = nil
    deadline?.cancel()
    deadline = nil
    running = nil
    busy = false
    if knowledgeRunState == .stopping || knowledgeRunState == .running { knowledgeRunState = .cancelled }
    stepText = nil
    if generation == id { status = voiceAgentText(connectionState == .ready ? "Connected" : "Disconnected") }
    if saveAfterRun == id {
      saveAfterRun = nil
      saveConversation()
    }
  }

  func execute(_ name: String, arguments: [String: Any], at version: AssistantEvidenceVersion,
               stateBefore: [String: Any]?, requestedAs: String) async throws -> [String: Any] {
    guard let bridge else { throw VoiceAgentError.commandFailed }
    let id = generation
    let scope = bridge.applicationDatasetContext
    let transitions = VoiceAgentPolicy.datasetTransitions.contains(name)
    try check(id, version, stage: "\(name).beforeExecution")
    // Workflows can dispatch commands without a model decision. Use the same
    // live mode and reset restrictions as the model-facing schemas.
    if ["set_render_mode", "reset_state", "get_histogram_2d", "get_transfer_function_2d", "set_transfer_function_2d"].contains(name) {
      guard let tool = operations().first(where: { $0["name"] as? String == name }),
            let schema = tool["inputSchema"] as? [String: Any],
            (try? VoiceAgentPolicy.validate(arguments, schema: schema)) != nil else {
        return ["structuredContent": ["ok": false, "not_applied": true, "code": "unavailable",
                                      "error": "Operation or arguments unavailable in this view."]]
      }
    }
    activeScript?.recordTool(name)
    if requestedAs != name { activeScript?.recordTool(requestedAs) }
    if transitions { scopeTransition = true }
    defer {
      if transitions {
        scopeTransition = false
        observedContext = bridge.applicationDatasetContext
        refreshKnowledgeWorkspace()
        advanceRevision("scopeTransition completed operation=\(name)")
        manualOperations.removeAll()
      }
    }
    let validateRequest = { (phase: String) in
      try self.check(id, version, stage: "\(name).\(phase)", checkOpening: false)
    }
    let validate = {
      try validateRequest("validateContext")
      let now = bridge.applicationDatasetContext
      if name == "close_dataset", now == nil { return }
      if ["select_edit_state", "create_edit_state"].contains(name), let scope, now?.hasSameOpening(as: scope) == true { return }
      guard now == scope else {
        throw VoiceAgentError.contextMismatch("\(name).validateContext.scope",
          "expected=\(VoiceAgentContext.diagnostic(scope)) actual=\(VoiceAgentContext.diagnostic(now))")
      }
    }
    var result: [String: Any]
    if name == "open_dataset", let destination = arguments["id"] as? String {
      result = try await bridge.openDataset(id: destination, validateContext: validate, validateRequest: validateRequest)
    } else if name == VoiceAgentPolicy.commandHistoryTool {
      result = ["structuredContent": conversation.history.lookup(scope: bridge.context, query: arguments)]
    } else if VoiceAgentPolicy.fileTools.contains(name) {
      guard !declined.contains("file") else { return Self.notApplied("user_declined") }
      result = try await bridge.executeFileTool(name: name, arguments: arguments, select: { selection in
        let url = await self.requestFile(selection)
        if url == nil { self.declined.insert("file") }
        return url
      }, validateContext: validate, willCommit: {})
    } else if name == "delete_edit_state" {
      guard !declined.contains("edit_state") else { return Self.notApplied("user_declined") }
      guard let state = (arguments["id"] as? String).flatMap(UUID.init(uuidString:)),
            let preview = bridge.prepareEditStateDeletion(id: state) else { return Self.notApplied("edit_state_unavailable") }
      guard await requestApproval(status: "Waiting for deletion approval", show: { self.editStateDeletion = preview }) else {
        declined.insert("edit_state")
        return Self.notApplied("user_declined")
      }
      try validate()
      result = try await bridge.executeEditStateDeletion(preview, validateContext: validate)
    } else if name == "edit_volume" {
      guard !declined.contains("volume_edit") else { return Self.notApplied("user_declined") }
      let preview = try bridge.prepareVolumeEdit(arguments: arguments)
      if settings.confirmsVolumeEdits {
        guard await requestApproval(status: "Waiting for volume edit approval", show: { self.volumeEditApproval = preview }) else {
          declined.insert("volume_edit")
          return Self.notApplied("user_declined")
        }
      }
      try validate()
      result = try await bridge.executeVolumeEdit(preview, validateContext: validate)
      if (result["structuredContent"] as? [String: Any])?["not_applied"] as? Bool != true { trackBricks() }
    } else if ["remove_object", "remove_measurement", "clear_annotations"].contains(name) {
      guard !declined.contains("annotations") else { return Self.notApplied("user_declined") }
      let target = name == "remove_object" ? "markers" : name == "remove_measurement" ? "measurements" : arguments["scope"] as? String ?? "all"
      if let preview = try bridge.prepareAnnotationDeletion(scope: target, targetID: name == "clear_annotations" ? nil : arguments["id"] as? String) {
        guard preview.markerCount + preview.measurementCount > 0 else { return Self.notApplied("no_annotations") }
        guard await requestApproval(status: "Waiting for deletion approval", show: { self.annotationDeletion = preview }) else {
          declined.insert("annotations")
          return Self.notApplied("user_declined")
        }
        try validate()
        result = try await bridge.executeAnnotationDeletion(preview, validateContext: validate)
      } else {
        result = try await bridge.executeTool(name: name, arguments: arguments, validateContext: validate)
      }
    } else {
      result = try await bridge.executeTool(name: name, arguments: arguments, validateContext: validate)
    }
    // Classify once, before both the command history and graph consume the receipt.
    if let stateBefore, version.opening == evidenceVersion.opening,
       var payload = result["structuredContent"] as? [String: Any],
       VoiceAgentPolicy.unchangedSnapshot(payload, tool: name, arguments: arguments, before: stateBefore) {
      payload["changed"] = false
      result["structuredContent"] = payload
    }
    if name != VoiceAgentPolicy.commandHistoryTool, result["isError"] as? Bool != true,
       let summary = result["structuredContent"] as? [String: Any], summary["not_applied"] as? Bool != true,
       summary["ok"] as? Bool != false {
      AssistantScriptTiming.measure(.historyAppend) {
        conversation.history.append(scope: bridge.context, tool: name, arguments: arguments, result: VoiceAgentPolicy.compactResult(summary, tool: name))
        if activeScript == nil { conversationDirty = true }
      }
    }
    if !Task.isCancelled { status = voiceAgentText("Working…") }
    return result
  }

  private func check(_ id: UUID, _ version: AssistantEvidenceVersion, stage: String, checkOpening: Bool = true) throws {
    try Task.checkCancellation()
    guard generation == id else {
      throw VoiceAgentError.contextMismatch("\(stage).generation", "expected=\(id) actual=\(generation)")
    }
    guard settingsIdentity == settings.identity else {
      throw VoiceAgentError.contextMismatch("\(stage).settingsIdentity", "connection settings changed")
    }
    guard manualOperations.isEmpty else {
      throw VoiceAgentError.contextMismatch("\(stage).manualOperations",
        "expected=empty active=\(manualOperations.map(\.uuidString).sorted())", since: version.revision)
    }
    if checkOpening {
      try version.validate(evidenceVersion, stage: stage)
    } else if revision != version.revision {
      throw VoiceAgentError.contextMismatch("\(stage).revision",
        "expected=\(version.revision) actual=\(revision)", since: version.revision)
    }
  }

  private static func notApplied(_ code: String) -> [String: Any] {
    ["structuredContent": ["ok": false, "not_applied": true, "code": code]]
  }

  private func requestApproval(status: String, show: () -> Void) async -> Bool {
    guard !Task.isCancelled else { return false }
    return await withCheckedContinuation { reply in
      approval = reply
      self.status = voiceAgentText(status)
      show()
    }
  }

  private func resolveApproval(_ accepted: Bool) {
    let reply = approval
    approval = nil
    annotationDeletion = nil; editStateDeletion = nil; volumeEditApproval = nil
    reply?.resume(returning: accepted)
  }

  func resolveAnnotationDeletion(id: UUID, accepted: Bool) {
    if annotationDeletion?.id == id { resolveApproval(accepted) }
  }

  func resolveEditStateDeletion(id: UUID, accepted: Bool) {
    if editStateDeletion?.id == id { resolveApproval(accepted) }
  }

  func resolveVolumeEditApproval(id: UUID, accepted: Bool, alwaysApprove: Bool = false) {
    guard volumeEditApproval?.id == id else { return }
    if accepted && alwaysApprove { settings.confirmsVolumeEdits = false }
    resolveApproval(accepted)
  }

  var presentedFileSelection: VoiceAgentFileSelection? { fileSelection ?? importStatus?.fileSelection }

  private func requestFile(_ selection: VoiceAgentFileSelection) async -> URL? {
    guard !Task.isCancelled else { return nil }
    return await withCheckedContinuation { reply in
      selectedFile = reply
      fileSelection = selection
      status = voiceAgentText("Waiting for file selection")
    }
  }

  func resolveFileSelection(id: UUID, url: URL?) {
    guard fileSelection?.id == id else { return }
    fileSelection = nil
    let reply = selectedFile
    selectedFile = nil
    reply?.resume(returning: url)
  }

  func resolvePresentedFileSelection(id: UUID, url: URL?) {
    if fileSelection?.id == id { resolveFileSelection(id: id, url: url) }
    else { bridge?.resolveImportFileSelection(id: id, url: url) }
  }

  func cancelImport(id: UUID) { bridge?.cancelImport(id: id) }

  private func trackBricks() {
    bricks?.cancel()
    bricks = Task { @MainActor [weak self] in
      while let self, !Task.isCancelled {
        self.volumeBrickStatus = self.bridge?.volumeBrickStatus()
        guard case .pending = self.volumeBrickStatus else { return }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
      }
    }
  }

  func cancel() {
    if knowledgeRunState == .running { knowledgeRunState = .stopping }
    else if knowledgeRunState == .awaitingReply { knowledgeRunState = .cancelled }
    generation = UUID()
    stepText = nil
    running?.cancel()
    deadline?.cancel()
    resolveApproval(false)
    if let selection = fileSelection { resolveFileSelection(id: selection.id, url: nil) }
    if let job = importStatus, job.active { bridge?.cancelImport(id: job.id) }
    cancelSpeech()
    conversation.continuation = nil
    status = voiceAgentText(connectionState == .ready ? "Connected" : "Disconnected")
  }

  public func disconnect() {
    #if os(macOS) || os(visionOS)
    shortcutActive = false
    #endif
    cancel()
    settingsIdentity = nil
    connectionState = .disconnected
    model = ""
    status = voiceAgentText("Disconnected")
  }

  func newConversation() {
    investigationDraft = nil
    cancel()
    communication.clear()
    knowledgeActivity = nil
    knowledgeRunState = .idle
    messages.removeAll()
    chat.history.clear()
    chat.continuation = nil
    conversationDirty = false
    saveAfterRun = nil
    errorText = nil
    removeConversation()
  }

  func chatDidClose() {
    guard settings.savesConversation else { return }
    if let runningID { saveAfterRun = runningID }
    else { saveConversation() }
  }

  public func applicationWillTerminate() {
    saveConversation()
  }

  func toggleMicrophone() async {
    if speech.isMicrophoneActive { speech.finish(); return }
    await startMicrophone()
  }

  private func startMicrophone(pushToTalk: Bool = false) async {
    errorText = nil
    do { try await speech.start(onDeviceOnly: settings.onDeviceOnly, pushToTalk: pushToTalk) }
    catch is CancellationError { return }
    catch { errorText = error.localizedDescription }
  }

  private func append(_ text: String, user: Bool, confirmedChanges: Int? = nil) {
    conversation.history.appendMessage(scope: bridge?.context, user: user, text: text)
    guard activeScript == nil else { return }
    messages.append(.init(user: user, text: text, confirmedChanges: confirmedChanges))
    if messages.count > 128 { messages.removeFirst() }
    conversationDirty = true
  }

  private func settingsChanged() {
    if let identity = settingsIdentity, identity != settings.identity { disconnect() }
    let speechEnabled = speech.hasProgressSpeech ? settings.speaksProgress : settings.speaks
    if !speechEnabled { speech.stopSpeaking() }
    reconcileArchiveOwner()
    if !settings.savesConversation {
      saveAfterRun = nil
      if FileManager.default.fileExists(atPath: conversationStore.file.path) {
        removeConversation()
        conversationDirty = !chat.history.isEmpty
      }
    }
  }

  private func reconcileArchiveOwner() {
    guard storeOwner != settings.archiveOwnerID else { return }
    storeOwner = settings.archiveOwnerID
    communication.clear()
    knowledgeActivity = nil
    knowledgeRunState = .idle
    messages.removeAll(); chat.history.clear(); removeConversation()
    conversationDirty = false
    saveAfterRun = nil
    chat.continuation = nil
  }

  private func saveConversation() {
    guard settings.savesConversation, storeOwner == settings.archiveOwnerID, conversationDirty, !chat.history.isEmpty else { return }
    do {
      try AssistantScriptTiming.measure(.historySave) { try conversationStore.save(chat.history, owner: storeOwner) }
      conversationDirty = false
      conversationStorageError = nil
    }
    catch { conversationStorageError = voiceAgentText("Could not save or restore the local conversation.") }
  }

  private func removeConversation() {
    do { try conversationStore.remove(); conversationStorageError = nil }
    catch { conversationStorageError = voiceAgentText("Could not remove the local conversation.") }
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
