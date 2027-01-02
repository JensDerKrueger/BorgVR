import Foundation
import Combine
import Security

public func voiceAgentText(_ key: String) -> String {
  NSLocalizedString(key, tableName: "VoiceAgent", comment: "")
}

struct VoiceAgentConnectionIdentity: Equatable {
  let profileID: UUID?
  let provider: VoiceAgentModelProvider
  let model: String
  let address: String
  let revision: UUID
  let enabled: Bool
  let images: Bool
  let orientationImages: Bool
  let workMinutes: Int
}

struct VoiceAgentProfile: Codable, Identifiable {
  var id = UUID()
  var provider: VoiceAgentModelProvider
  var name: String
  var address = ""
  var model = "gpt-6.2-sol"
  var sharesImages = false
  var certificate = Data()
  var certificateOrigin: String?
  var tokenOrigin: String?
  var usesLegacyCredential = false

  var title: String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { return trimmed }
    if provider == .openAI { return model.isEmpty ? "OpenAI" : model }
    return (try? VoiceAgentEndpoint(address))?.host ?? "vLLM"
  }

  var selectionTitle: String {
    guard provider == .openAI, !model.isEmpty, model != title else { return title }
    return "\(title) (\(model))"
  }

  var isConfigured: Bool {
    if provider == .vllm { return origin != nil }
    return VoiceAgentModelClient.isValidOpenAIModelID(model.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  var trustedCertificate: Data {
    guard provider == .vllm, let origin, origin == certificateOrigin else { return Data() }
    return certificate
  }

  var origin: String? {
    if provider == .openAI { return "https://api.openai.com" }
    return (try? VoiceAgentEndpoint(address))?.origin.absoluteString
  }
}

@MainActor
final class VoiceAgentSettings: ObservableObject {
  static let workMinutesRange = 5...180
  static let defaultWorkMinutes = 60
  static let progressIntervalRange = 1...300
  static let defaultProgressInterval = 30
  static let maximumProfiles = 32

  enum ModelRole: String, CaseIterable {
    case imageRecognition, orientation
  }

  enum Engine: String, Codable {
    case baseline, native, guided, assisted, planned, verified

    static let defaultMode: Self = .native

    // A retired engine must not invalidate the user's entire profile store.
    init(from decoder: Decoder) throws {
      let name = try decoder.singleValueContainer().decode(String.self)
      self = Self(rawValue: name) ?? .defaultMode
    }

    var offersHelp: Bool { self == .assisted || self == .planned || self == .verified }
    var usesSpecialists: Bool { offersHelp }
    var usesNativeCalls: Bool { self == .native || self == .guided || offersHelp }
  }

  struct ModelSelection: Equatable {
    var engine: Engine = .defaultMode
    var general: UUID?
    var assignments: [String: UUID]

    func profileID(for role: ModelRole) -> UUID? { assignments[role.rawValue] ?? general }
  }

  private struct ProfileStore: Codable {
    var engine: Engine?
    var profiles: [VoiceAgentProfile]
    var selected: UUID?
    var assignments: [String: UUID]?
  }

  private let defaults: UserDefaults
  private let tokenAccount: String
  @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: "voiceAgent.enabled") } }
  @Published private(set) var profiles: [VoiceAgentProfile]
  @Published private(set) var engine: Engine
  @Published private(set) var selectedProfileID: UUID?
  @Published private var assignments: [String: UUID]
  @Published var speaks: Bool { didSet { defaults.set(speaks, forKey: "voiceAgent.speaks") } }
  @Published var speaksProgress: Bool { didSet { defaults.set(speaksProgress, forKey: "voiceAgent.speaksProgress") } }
  @Published var progressIntervalSeconds: Int {
    didSet {
      let value = Self.normalizedProgressInterval(progressIntervalSeconds)
      if progressIntervalSeconds != value { progressIntervalSeconds = value }
      defaults.set(value, forKey: "voiceAgent.progressIntervalSeconds")
    }
  }
  @Published var responseLength: VoiceAgentResponseLength {
    didSet { defaults.set(responseLength.rawValue, forKey: "voiceAgent.responseLength") }
  }
  @Published var speechRateMultiplier: Double {
    didSet {
      let value = VoiceAgentSpeechRate.normalized(speechRateMultiplier)
      if speechRateMultiplier != value { speechRateMultiplier = value }
      defaults.set(value, forKey: "voiceAgent.speechRateMultiplier")
    }
  }
  @Published var savesConversation: Bool { didSet { defaults.set(savesConversation, forKey: "voiceAgent.saveConversation") } }
  @Published var factMode: AssistantFactMode { didSet { defaults.set(factMode.rawValue, forKey: "assistant.factMode") } }
  @Published var confirmsVolumeEdits: Bool { didSet { defaults.set(confirmsVolumeEdits, forKey: "voiceAgent.confirmVolumeEdits") } }
  @Published var onDeviceOnly: Bool { didSet { defaults.set(onDeviceOnly, forKey: "voiceAgent.onDeviceOnly") } }
  @Published var workMinutes: Int {
    didSet {
      let value = Self.normalizedWorkMinutes(workMinutes)
      if workMinutes != value { workMinutes = value }
      defaults.set(value, forKey: "voiceAgent.workMinutes")
    }
  }
  @Published private(set) var customKnowledge: Data?
  @Published private(set) var hasToken: Bool
  @Published private(set) var revision = UUID()
  private(set) var archiveOwnerID: UUID

  var selectedProfile: VoiceAgentProfile? { profiles.first { $0.id == selectedProfileID } }

  func profile(for role: ModelRole) -> VoiceAgentProfile? {
    let id = modelSelection.profileID(for: role)
    return profiles.first { $0.id == id }
  }

  var modelSelection: ModelSelection {
    get { .init(engine: engine, general: selectedProfileID, assignments: assignments) }
    set {
      let ids = Set(profiles.map(\.id))
      guard let general = newValue.general, ids.contains(general),
            newValue.assignments.values.allSatisfy(ids.contains), newValue != modelSelection else { return }
      if general != selectedProfileID {
        selectedProfileID = general
        changeArchiveOwner()
        refreshTokenState()
      }
      if engine != newValue.engine || assignments != newValue.assignments {
        engine = newValue.engine
        assignments = newValue.assignments
        revision = UUID()
      }
      saveProfiles()
    }
  }

  var sharesProviderImages: Bool { profile(for: .imageRecognition)?.sharesImages ?? false }
  var sharesOrientationImages: Bool { profile(for: .orientation)?.sharesImages ?? false }

  var identity: VoiceAgentConnectionIdentity {
    .init(profileID: selectedProfileID, provider: selectedProfile?.provider ?? .vllm,
          model: selectedProfile?.model ?? "", address: selectedProfile?.address ?? "", revision: revision,
          enabled: enabled, images: sharesProviderImages, orientationImages: sharesOrientationImages, workMinutes: workMinutes)
  }

  let secrets: any AssistantSecretStore.Type

  init(secrets: any AssistantSecretStore.Type, defaults: UserDefaults = .standard,
       tokenAccount: String = "assistant-vllm-token") {
    self.secrets = secrets
    self.defaults = defaults
    self.tokenAccount = tokenAccount
    enabled = VoiceAgentController.isOffered && defaults.bool(forKey: "voiceAgent.enabled")
    let stored = Self.loadProfiles(defaults, tokenAccount: tokenAccount, secrets: secrets)
    engine = stored.engine ?? .defaultMode
    profiles = stored.profiles
    selectedProfileID = stored.selected
    assignments = (stored.assignments ?? [:]).filter { role, id in
      ModelRole(rawValue: role) != nil && stored.profiles.contains { $0.id == id }
    }
    speaks = defaults.object(forKey: "voiceAgent.speaks") as? Bool ?? true
    speaksProgress = defaults.bool(forKey: "voiceAgent.speaksProgress")
    progressIntervalSeconds = Self.normalizedProgressInterval(
      defaults.object(forKey: "voiceAgent.progressIntervalSeconds") as? Int ?? Self.defaultProgressInterval)
    responseLength = defaults.string(forKey: "voiceAgent.responseLength").flatMap(VoiceAgentResponseLength.init(rawValue:)) ?? .standard
    speechRateMultiplier = VoiceAgentSpeechRate.normalized(
      defaults.object(forKey: "voiceAgent.speechRateMultiplier") as? Double ?? VoiceAgentSpeechRate.defaultMultiplier)
    savesConversation = defaults.bool(forKey: "voiceAgent.saveConversation")
    factMode = AssistantFactMode(rawValue: defaults.string(forKey: "assistant.factMode") ?? "") ?? .on
    confirmsVolumeEdits = defaults.object(forKey: "voiceAgent.confirmVolumeEdits") as? Bool ?? true
    archiveOwnerID = defaults.string(forKey: "voiceAgent.archiveOwner").flatMap(UUID.init(uuidString:)) ?? UUID()
    defaults.set(archiveOwnerID.uuidString, forKey: "voiceAgent.archiveOwner")
    onDeviceOnly = defaults.object(forKey: "voiceAgent.onDeviceOnly") as? Bool ?? true
    workMinutes = Self.normalizedWorkMinutes(defaults.object(forKey: "voiceAgent.workMinutes") as? Int ?? Self.defaultWorkMinutes)
    customKnowledge = defaults.data(forKey: "assistant.knowledgePack").flatMap {
      (try? AssistantKnowledge.load($0)) == nil ? nil : $0
    }
    hasToken = false
    refreshTokenState()
    saveProfiles()
  }

  private static func loadProfiles(_ defaults: UserDefaults, tokenAccount: String,
                                   secrets: any AssistantSecretStore.Type) -> ProfileStore {
    if let data = defaults.data(forKey: "assistant.modelProfiles"), data.count <= 4 * 1024 * 1024,
       let store = try? JSONDecoder().decode(ProfileStore.self, from: data),
       store.profiles.count <= maximumProfiles,
       Set(store.profiles.map(\.id)).count == store.profiles.count,
       (store.profiles.isEmpty ? store.selected == nil : store.profiles.contains(where: { $0.id == store.selected })),
       Set(store.profiles.filter(\.usesLegacyCredential).map(\.provider)).count == store.profiles.filter(\.usesLegacyCredential).count {
      return store
    }
    // The two existing Keychain accounts remain attached to their migrated profiles only.
    var local = VoiceAgentProfile(provider: .vllm, name: "vLLM")
    local.address = defaults.string(forKey: "voiceAgent.address") ?? ""
    local.sharesImages = defaults.object(forKey: "voiceAgent.images") as? Bool ?? true
    local.certificate = defaults.data(forKey: "voiceAgent.certificate") ?? Data()
    local.certificateOrigin = local.origin
    local.tokenOrigin = local.origin
    local.usesLegacyCredential = !local.address.isEmpty || ((try? secrets.string(account: tokenAccount)) ?? "") != ""
    var cloud = VoiceAgentProfile(provider: .openAI, name: "OpenAI")
    cloud.model = defaults.string(forKey: "assistant.openAIModel") ?? cloud.model
    cloud.sharesImages = defaults.bool(forKey: "assistant.openAIImages")
    cloud.tokenOrigin = cloud.origin
    let cloudWasSelected = defaults.string(forKey: "assistant.provider") == VoiceAgentModelProvider.openAI.rawValue
    cloud.usesLegacyCredential = cloudWasSelected || defaults.object(forKey: "assistant.openAIModel") != nil ||
      ((try? secrets.string(account: tokenAccount + "-openai")) ?? "") != ""
    let profiles = [local, cloud].filter(\.usesLegacyCredential)
    return .init(profiles: profiles, selected: cloudWasSelected ? cloud.id : profiles.first?.id)
  }

  private func saveProfiles() {
    defaults.set(try? JSONEncoder().encode(ProfileStore(engine: engine, profiles: profiles, selected: selectedProfileID, assignments: assignments)),
                 forKey: "assistant.modelProfiles")
  }

  func saveProfile(_ draft: VoiceAgentProfile, token newToken: String?) throws {
    var profile = draft
    profile.name = String(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
    profile.address = draft.address.trimmingCharacters(in: .whitespacesAndNewlines)
    profile.model = draft.model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard profile.isConfigured, let origin = profile.origin else { throw VoiceAgentError.configuration }
    let index = profiles.firstIndex { $0.id == profile.id }
    let previous = index.map { profiles[$0] }
    guard previous.map({ $0.provider == profile.provider }) ?? (profiles.count < Self.maximumProfiles) else {
      throw VoiceAgentError.configuration
    }
    profile.usesLegacyCredential = previous?.usesLegacyCredential ?? false
    profile.tokenOrigin = previous?.tokenOrigin
    if profile.certificateOrigin != origin || profile.provider != .vllm {
      profile.certificateOrigin = nil
      profile.certificate = Data()
    }
    let account = keychainAccount(for: profile)
    if let token = newToken?.trimmingCharacters(in: .whitespacesAndNewlines) {
      if token.isEmpty {
        try secrets.delete(account: account)
        profile.tokenOrigin = nil
      } else {
        try VoiceAgentEndpoint.validateToken(token)
        try secrets.setString(token, account: account)
        profile.tokenOrigin = origin
      }
    } else if profile.tokenOrigin != nil && profile.tokenOrigin != origin {
      try secrets.delete(account: account)
      profile.tokenOrigin = nil
    }
    if let index { profiles[index] = profile } else { profiles.append(profile) }
    if selectedProfileID == nil { selectedProfileID = profile.id }
    if assignments.values.contains(profile.id) { revision = UUID() }
    if selectedProfileID == profile.id {
      if previous?.origin != origin || previous?.model != profile.model || previous?.certificate != profile.certificate || newToken != nil {
        changeArchiveOwner()
        revision = UUID()
      }
      refreshTokenState()
    }
    saveProfiles()
  }

  func removeProfile(_ id: UUID) throws {
    guard let profile = profiles.first(where: { $0.id == id }) else { return }
    try secrets.delete(account: keychainAccount(for: profile))
    profiles.removeAll { $0.id == id }
    if assignments.values.contains(id) {
      assignments = assignments.filter { $0.value != id }
      revision = UUID()
    }
    if selectedProfileID == id {
      selectedProfileID = profiles.first?.id
      changeArchiveOwner()
      refreshTokenState()
    }
    saveProfiles()
  }

  private static func normalizedWorkMinutes(_ value: Int) -> Int {
    min(max(value, workMinutesRange.lowerBound), workMinutesRange.upperBound)
  }

  private static func normalizedProgressInterval(_ value: Int) -> Int {
    min(max(value, progressIntervalRange.lowerBound), progressIntervalRange.upperBound)
  }

  private func keychainAccount(for profile: VoiceAgentProfile) -> String {
    if profile.usesLegacyCredential { return profile.provider == .openAI ? tokenAccount + "-openai" : tokenAccount }
    return tokenAccount + "-profile-" + profile.id.uuidString
  }

  private func storedToken(for draft: VoiceAgentProfile) throws -> String {
    guard let profile = profiles.first(where: { $0.id == draft.id && $0.provider == draft.provider }),
          let origin = draft.origin, profile.tokenOrigin == origin,
          let value = try secrets.string(account: keychainAccount(for: profile)) else {
      throw VoiceAgentError.configuration
    }
    try VoiceAgentEndpoint.validateToken(value)
    return value
  }

  func hasSavedToken(for draft: VoiceAgentProfile) -> Bool { (try? storedToken(for: draft)) != nil }

  private func refreshTokenState() { hasToken = selectedProfile.map { hasSavedToken(for: $0) } ?? false }

  func modelClient(for draft: VoiceAgentProfile? = nil, tokenOverride: String? = nil) throws -> VoiceAgentModelClient {
    guard let profile = draft ?? selectedProfile, profile.isConfigured else { throw VoiceAgentError.configuration }
    return try makeModelClient(for: profile, tokenOverride: tokenOverride)
  }

  func openAIModels(for draft: VoiceAgentProfile, tokenOverride: String?) async throws -> [String] {
    guard draft.provider == .openAI else { throw VoiceAgentError.configuration }
    let client = try makeModelClient(for: draft, tokenOverride: tokenOverride)
    return try await client.listOpenAIModels()
  }

  private func makeModelClient(for profile: VoiceAgentProfile, tokenOverride: String?) throws -> VoiceAgentModelClient {
    guard let origin = profile.origin else { throw VoiceAgentError.configuration }
    let endpoint = try VoiceAgentEndpoint(origin)
    let token = try tokenOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? storedToken(for: profile)
    try VoiceAgentEndpoint.validateToken(token)
    let tls = VoiceAgentTLS(endpoint: endpoint, anchor: profile.trustedCertificate)
    return VoiceAgentModelClient(endpoint: endpoint, token: token, session: tls.session(), provider: profile.provider,
      configuredModel: profile.provider == .openAI ? profile.model.trimmingCharacters(in: .whitespacesAndNewlines) : "")
  }

  func selectKnowledge(_ data: Data?) throws {
    if let data { _ = try AssistantKnowledge.load(data) }
    customKnowledge = data
    defaults.set(data, forKey: "assistant.knowledgePack")
  }

  static let bundledKnowledge = Bundle.main.url(forResource: "assistant-knowledge", withExtension: "json")
    .flatMap { try? Data(contentsOf: $0) }

  var knowledgeData: Data? { customKnowledge ?? Self.bundledKnowledge }

  private func changeArchiveOwner() {
    archiveOwnerID = UUID()
    defaults.set(archiveOwnerID.uuidString, forKey: "voiceAgent.archiveOwner")
  }

}

extension VoiceAgentSettings {
  func profileArchive(includeTokens: Bool) throws -> VoiceProfileArchive {
    guard let selected = profiles.firstIndex(where: { $0.id == selectedProfileID }) else {
      throw VoiceAgentError.configuration
    }
    let entries = try profiles.map { profile in
      guard profile.isConfigured else { throw VoiceAgentError.configuration }
      var token: String?
      if includeTokens, profile.tokenOrigin == profile.origin {
        token = try secrets.string(account: keychainAccount(for: profile))
        if let token { try VoiceAgentEndpoint.validateToken(token) }
      }
      let certificate = profile.trustedCertificate
      return VoiceProfileArchive.Entry(provider: profile.provider, name: profile.name,
        address: profile.provider == .vllm ? profile.address : nil,
        model: profile.provider == .openAI ? profile.model : nil,
        sharesImages: profile.sharesImages, certificate: certificate.isEmpty ? nil : certificate,
        accessToken: token)
    }
    let roles = assignments.compactMapValues { id in profiles.firstIndex { $0.id == id } }
    return VoiceProfileArchive(entries: entries, selected: selected, assignments: roles)
  }

  func importProfiles(_ archive: VoiceProfileArchive) throws {
    let incoming = try archive.validatedProfiles()
    var merged = profiles
    var ids: [UUID] = []
    var writes: [(account: String, token: String)] = []
    for (entry, draft) in zip(archive.entries, incoming) {
      // Match only the same connection and permissions. Never redirect a stored key.
      let index = profiles.firstIndex {
        !ids.contains($0.id) && $0.provider == draft.provider && $0.name == draft.name &&
        $0.origin == draft.origin && ($0.provider != .openAI || $0.model == draft.model) &&
        $0.sharesImages == draft.sharesImages && $0.trustedCertificate == draft.trustedCertificate
      }
      var profile = index.map { profiles[$0] } ?? draft
      if let token = entry.accessToken {
        let account = keychainAccount(for: profile)
        if try secrets.string(account: account) == nil {
          writes.append((account, token))
          profile.tokenOrigin = profile.origin
        }
      }
      ids.append(profile.id)
      if let index { merged[index] = profile } else { merged.append(profile) }
    }

    guard merged.count <= Self.maximumProfiles else { throw VoiceProfileArchive.ArchiveError.capacity }
    let selected = selectedProfileID ?? ids[archive.selected]
    let roles = profiles.isEmpty ? archive.assignments.mapValues { ids[$0] } : assignments
    let data = try JSONEncoder().encode(ProfileStore(engine: engine, profiles: merged,
                                                     selected: selected, assignments: roles))
    guard data.count <= 4 * 1024 * 1024 else { throw VoiceProfileArchive.ArchiveError.capacity }
    // All writes target empty accounts. Publish the new list only after all keys were saved.
    var written: [String] = []
    do {
      for (account, token) in writes {
        try secrets.setString(token, account: account)
        written.append(account)
      }
    } catch {
      for account in written { try? secrets.delete(account: account) }
      throw error
    }
    let firstImport = profiles.isEmpty
    guard firstImport || merged.count != profiles.count || !writes.isEmpty else { return }
    defaults.set(data, forKey: "assistant.modelProfiles")
    profiles = merged
    selectedProfileID = selected
    assignments = roles
    if firstImport { changeArchiveOwner() }
    revision = UUID()
    refreshTokenState()
  }
}

/// A private session: no cookies, credential persistence, redirects or invalid-certificate bypass.
final class VoiceAgentTLS: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  let endpoint: VoiceAgentEndpoint
  let anchor: Data

  init(endpoint: VoiceAgentEndpoint, anchor: Data) {
    self.endpoint = endpoint
    self.anchor = anchor
  }

  static func certificateData(_ data: Data) throws -> Data {
    guard !data.isEmpty, data.count <= 64 * 1024 else { throw VoiceAgentError.configuration }
    var der = data
    if let text = String(data: data, encoding: .utf8), text.contains("-----BEGIN CERTIFICATE-----") {
      guard text.components(separatedBy: "-----BEGIN CERTIFICATE-----").count == 2,
            let start = text.range(of: "-----BEGIN CERTIFICATE-----"),
            let end = text.range(of: "-----END CERTIFICATE-----"), start.upperBound < end.lowerBound,
            let decoded = Data(base64Encoded: text[start.upperBound..<end.lowerBound]
              .components(separatedBy: .whitespacesAndNewlines).joined())
      else { throw VoiceAgentError.configuration }
      der = decoded
    }
    guard SecCertificateCreateWithData(nil, der as CFData) != nil else { throw VoiceAgentError.configuration }
    return der
  }

  func accepts(_ trust: SecTrust, host: String) -> Bool {
    guard host.caseInsensitiveCompare(endpoint.host) == .orderedSame else { return false }
    guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, endpoint.host as CFString)) == errSecSuccess
    else { return false }
    if !anchor.isEmpty {
      guard let certificate = SecCertificateCreateWithData(nil, anchor as CFData),
            SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
            SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return false }
      SecTrustSetNetworkFetchAllowed(trust, false)
    }
    return SecTrustEvaluateWithError(trust, nil)
  }

  func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                  completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
          let trust = challenge.protectionSpace.serverTrust,
          accepts(trust, host: challenge.protectionSpace.host) else {
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
    }
    completionHandler(.useCredential, URLCredential(trust: trust))
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                  completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
    urlSession(session, didReceive: challenge, completionHandler: completionHandler)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }

  func session(resourceTimeout: TimeInterval = 300) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 180
    configuration.timeoutIntervalForResource = resourceTimeout
    return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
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
