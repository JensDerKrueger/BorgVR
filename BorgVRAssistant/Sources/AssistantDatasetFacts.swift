import Combine
import CryptoKit
import Foundation
internal import BVRNative

enum AssistantFactMode: String, CaseIterable {
  case off, readonly, on
}

struct AssistantFactScope: Codable, Hashable {
  let dataset: String
  let editState: UUID?
}

enum AssistantFact {
  static let stateFields: Set<String> = ["renderMode", "transform", "clipMinimum", "clipMaximum",
    "normalizedIsoValue", "lighting", "transferFunction"]
  static let saveView = "remember_view"

  static func tool(save: Bool, subjects: [String] = []) -> [String: Any] {
    var subject: [String: Any] = ["type": "string", "maxLength": 120]
    if !save { subject["enum"] = subjects; subject["maxLength"] = nil }
    return ["name": save ? saveView : applyTF, "description": String(cString: bvr_knowledge_tool(save ? 1 : 0)),
            "inputSchema": ["type": "object", "required": ["subject"], "additionalProperties": false,
                            "properties": ["subject": subject]]]
  }

  static let applyTF = "apply_saved_transfer_function"

  struct Finding {
    let source: String
    let text: String
    var subject: String?
    var recipe: Recipe?

  }

  struct Recipe: Codable, Equatable {
    let subject: String
    let renderMode: String?
    let transform: [String: [Double]]?
    let clipMinimum: [Double]?
    let clipMaximum: [Double]?
    let normalizedIsoValue: Double?
    let lighting: [String: [Double]]?
    var transferFunction: Curve?

    var view: [String: Any] {
      var fields: [String: Any] = ["subject": subject]
      fields["renderMode"] = renderMode
      fields["transform"] = transform
      fields["clipMinimum"] = clipMinimum
      fields["clipMaximum"] = clipMaximum
      fields["normalizedIsoValue"] = normalizedIsoValue
      fields["lighting"] = lighting
      return fields
    }

    @MainActor
    func write(at version: AssistantEvidenceVersion, workspace: any AssistantWorkspace) async throws -> AssistantPreviewTools.Write {
      guard let transferFunction, workspace.features.transfer1D else {
        throw AssistantCommandRejection(detail: "This saved curve is unavailable.")
      }
      let table = try await workspace.execute("get_transfer_function", arguments: ["channel": 0], at: version)
      guard let tf = table["structuredContent"] as? [String: Any],
            let count = tf["originalSampleCount"] as? Int ?? (tf["samples"] as? [[Int]])?.count else {
        throw AssistantCommandRejection(detail: "Cannot determine current transfer function resolution.")
      }
      return .init(id: subject, modelArguments: ["subject": subject], colored: false,
                   mode: renderMode.flatMap(VoiceAgentFeatures.Mode.init(rawValue:)),
                   commandArguments: ["channel": 0, "samples": try transferFunction.samples(count: count)],
                   operation: "set_transfer_function", saved: true)
    }
  }

  // Shared abscissae preserve the relative positions of all four curves. Never
  // silently substitute a coarse approximation for a highly detailed TF.
  struct Curve: Codable, Equatable {
    struct Stop: Codable, Equatable {
      let x: Double
      let rgba: [Int]
    }
    let stops: [Stop]

    init?(_ rows: [[Int]]) {
      guard (2...65536).contains(rows.count),
            rows.allSatisfy({ $0.count == 4 && $0.allSatisfy { (0...255).contains($0) } }) else { return nil }
      var indices = [UInt32](repeating: 0, count: 128)
      let count = bvr_curve(rows.joined().map { UInt8($0) }, rows.count, &indices)
      guard count > 0 else { return nil }
      stops = indices.prefix(count).map { Stop(x: Double($0) / Double(rows.count - 1), rgba: rows[Int($0)]) }
    }

    func samples(count: Int) throws -> [[Int]] {
      guard (2...65536).contains(count), (2...128).contains(stops.count),
            stops.first?.x == 0, stops.last?.x == 1,
            zip(stops, stops.dropFirst()).allSatisfy({ $0.x < $1.x }),
            stops.allSatisfy({ $0.rgba.count == 4 && $0.rgba.allSatisfy { (0...255).contains($0) } })
      else { throw VoiceAgentError.protocolViolation }
      var right = 1
      return (0..<count).map { i in
        let x = Double(i) / Double(count - 1)
        while stops[right].x < x { right += 1 }
        let a = stops[right - 1], b = stops[right]
        let t = (x - a.x) / (b.x - a.x)
        return zip(a.rgba, b.rgba).map { Int((Double($0) * (1 - t) + Double($1) * t).rounded()) }
      }
    }
  }
}

extension AssistantWorkspace {
  func factSettings(_ fields: [String], subject: String, state: [String: Any],
                    at version: AssistantEvidenceVersion) async -> AssistantFact.Recipe? {
    guard !fields.isEmpty, !subject.isEmpty, subject.utf8.count <= 240 else { return nil }
    var settings = state.filter { fields.contains($0.key) }
    let mode = (state["renderMode"] as? String).flatMap(VoiceAgentFeatures.Mode.init(rawValue:))
    if mode != .iso { settings["normalizedIsoValue"] = nil }
    settings["subject"] = subject
    guard let data = try? JSONSerialization.data(withJSONObject: settings),
          var recipe = try? JSONDecoder().decode(AssistantFact.Recipe.self, from: data) else { return nil }
    if fields.contains("transferFunction"), mode == .lit || mode == .unlit,
       features.transfer1D, state["transferFunctionCount"] as? Int == 1,
       operations().contains(where: { $0["name"] as? String == "get_transfer_function" }),
       let result = try? await execute("get_transfer_function", arguments: ["channel": 0], at: version),
       let tf = result["structuredContent"] as? [String: Any], let samples = tf["samples"] as? [[Int]] {
      recipe.transferFunction = AssistantFact.Curve(samples)
    }
    return settings.count > 1 || recipe.transferFunction != nil ? recipe : nil
  }
}

/// One bounded, authenticated archive per dataset and edit state. Never keyed by opening or camera.
@MainActor
final class AssistantDatasetFacts: ObservableObject {
  struct Series: Codable, Equatable, Identifiable {
    let id: String
    let rows: [AssistantPreviewRecord]

    var text: String {
      ([id] + rows.enumerated().map { "\($0.offset + 1). \($0.element.line)" }).joined(separator: "\n")
    }
  }

  struct Version: Codable, Identifiable {
    let id: UUID
    let date: Date
    let text: String
    // Optional for existing text-only archives.
    var recipes: [AssistantFact.Recipe]?
    // Kept out of model-written prose: a row always retains its measured parameters.
    var series: [Series]?

    var document: String {
      ([text] + (series ?? []).map(\.text)).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
  }

  private struct Archive: Codable {
    let version: Int
    let scope: AssistantFactScope
    var documents: [Version]
    var observations: ResearchLedger?
  }

  private static let archiveLimit = 32 * 1024 * 1024

  private struct Legacy: Decodable {
    struct Entry: Decodable {
      let topic: String
      let value: String
      let settings: String?
    }
    let version: Int
    let scope: AssistantFactScope
    let entries: [Entry]
  }

  static let maximumBytes = 16_384
  private struct Notebook: Codable {
    let scope: AssistantFactScope
    let ledger: ResearchLedger
  }
  private let notebookCipher: AssistantArchiveCipher
  private var notebook: Notebook?
  private let directory: URL
  private let cipher: AssistantArchiveCipher
  private var cached: Archive?
  @Published private(set) var revision = 0
  @Published private(set) var failure: String?

  init(secrets: any AssistantSecretStore.Type,
       directory: URL = URL.applicationSupportDirectory.appending(path: "BorgVR/DatasetFacts")) {
    self.directory = directory
    notebookCipher = .init(secrets: secrets, keyAccount: "assistant-notebook-key")
    cipher = .init(secrets: secrets, keyAccount: "assistant-dataset-facts-key")
  }

  private func file(_ scope: AssistantFactScope) -> URL {
    let identity = scope.dataset + "/" + (scope.editState?.uuidString ?? "base")
    let name = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    return directory.appending(path: name + ".sealed")
  }

  func versions(_ scope: AssistantFactScope) throws -> [Version] {
    if let cached, cached.scope == scope { return cached.documents }
    let handle: FileHandle
    do { handle = try FileHandle(forReadingFrom: file(scope)) }
    catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
      cached = Archive(version: 2, scope: scope, documents: [])
      return []
    }
    defer { try? handle.close() }
    let sealed = try handle.read(upToCount: Self.archiveLimit + 1) ?? Data()
    guard sealed.count <= Self.archiveLimit else { throw VoiceAgentError.protocolViolation }
    let data = try cipher.open(sealed)
    let archive: Archive
    if let current = try? JSONDecoder().decode(Archive.self, from: data) {
      guard (2...3).contains(current.version), current.scope == scope else { throw VoiceAgentError.protocolViolation }
      archive = current
    } else {
      let old = try JSONDecoder().decode(Legacy.self, from: data)
      guard old.version == 1, old.scope == scope else { throw VoiceAgentError.protocolViolation }
      let text = old.entries.map { "\($0.topic): \($0.value)" + ($0.settings.map { "\n\($0)" } ?? "") }
        .joined(separator: "\n\n")
      archive = Archive(version: 2, scope: scope, documents: text.isEmpty ? [] : [.init(id: UUID(), date: Date(), text: text)])
    }
    cached = archive
    return archive.documents
  }

  func document(_ dataset: AssistantFactScope) throws -> String {
    let document = try versions(dataset).first?.document ?? ""
    return ([document] + (cached?.observations?.active.map(\.text) ?? []))
      .filter { !$0.isEmpty }.joined(separator: "\n\n")
  }

  func remember(_ series: Series, in dataset: AssistantFactScope) throws {
    let current = try versions(dataset).first
    guard !series.rows.isEmpty, series.rows.count <= 32, series.text.utf8.count <= Self.maximumBytes else {
      throw VoiceAgentError.configuration
    }
    var groups = [series] + (current?.series ?? []).filter { $0.id != series.id }
    // Replace a workflow's previous observations as a unit. Never split a row.
    while groups.map(\.text).joined(separator: "\n\n").utf8.count > Self.maximumBytes { groups.removeLast() }
    try save(current?.text ?? "", recipes: current?.recipes ?? [], series: groups, in: dataset)
  }

  func replace(_ dataset: AssistantFactScope, with text: String, recipes: [AssistantFact.Recipe]? = nil,
               series: [Series]? = nil) throws {
    guard recipes != nil || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw VoiceAgentError.configuration
    }
    let current = try versions(dataset).first
    let notes = recipes == nil && current?.document == text ? current?.text ?? "" : text
    try save(notes, recipes: recipes ?? current?.recipes ?? [], series: series, in: dataset)
  }

  private func save(_ value: String, recipes: [AssistantFact.Recipe], series: [Series]? = nil,
                    in dataset: AssistantFactScope) throws {
    let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
    let previous = try versions(dataset)
    let groups = series ?? previous.first?.series ?? []
    guard text.utf8.count <= Self.maximumBytes, !text.isEmpty || !recipes.isEmpty || !groups.isEmpty else {
      throw VoiceAgentError.configuration
    }
    if previous.first?.text == text, (previous.first?.recipes ?? []) == recipes,
       (previous.first?.series ?? []) == groups { failure = nil; return }
    let next = Version(id: UUID(), date: Date(), text: text, recipes: recipes, series: groups)
    try persist(Archive(version: 3, scope: dataset, documents: [next] + previous.prefix(3),
                        observations: cached?.observations))
  }

  private func notebookFile(_ scope: AssistantFactScope) -> URL {
    directory.appendingPathExtension("research").appendingPathComponent(file(scope).lastPathComponent)
  }

  func research(_ scope: AssistantFactScope) throws -> ResearchLedger {
    if notebook?.scope == scope, let notebook { return notebook.ledger }
    let url = notebookFile(scope)
    let handle: FileHandle
    do { handle = try FileHandle(forReadingFrom: url) }
    catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
      notebook = Notebook(scope: scope, ledger: .init())
      return .init()
    }
    defer { try? handle.close() }
    let sealed = try handle.read(upToCount: Self.archiveLimit+1) ?? Data()
    guard sealed.count <= Self.archiveLimit else { throw VoiceAgentError.protocolViolation }
    let book = try JSONDecoder().decode(Notebook.self, from: notebookCipher.open(sealed))
    guard book.scope == scope else { throw ResearchFailure.stale }
    notebook = book
    return book.ledger
  }

  func deleteNotebook(_ scope: AssistantFactScope) throws {
    let url = notebookFile(scope)
    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    notebook = nil
    revision += 1
  }

  func commit(_ additions: [ResearchEntry], in scope: AssistantFactScope) throws {
    var ledger = try research(scope)
    for entry in additions {
      guard entry.source.dataset == scope.dataset, entry.source.revision == scope.editState else {
        throw ResearchFailure.stale
      }
      try ledger.record(entry)
    }
    try persist(Notebook(scope: scope, ledger: ledger))
  }

  func share(_ id: UUID, allowed: Bool, in scope: AssistantFactScope) throws {
    var ledger = try research(scope)
    try ledger.setShared(id, allowed)
    try persist(Notebook(scope: scope, ledger: ledger))
  }

  private func persist(_ book: Notebook) throws {
    let sealed = try notebookCipher.seal(JSONEncoder().encode(book))
    try write(sealed, to: notebookFile(book.scope))
    notebook = book
    revision += 1
  }

  private func write(_ sealed: Data, to url: URL) throws {
    guard sealed.count <= Self.archiveLimit else { throw VoiceAgentError.configuration }
    var folder = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try folder.setResourceValues(values)
    try sealed.write(to: url, options: .atomic)
  }

  private func persist(_ archive: Archive) throws {
    let sealed = try cipher.seal(JSONEncoder().encode(archive))
    try write(sealed, to: file(archive.scope))
    cached = archive
    failure = nil
    revision += 1
  }

  func learned(_ dataset: AssistantFactScope) throws -> ResearchLedger {
    _ = try versions(dataset)
    return cached?.observations ?? .init()
  }

  func learn(_ findings: [AssistantFact.Finding], in dataset: AssistantFactScope, run: UUID,
             models: [String], package: Data, sources: [String:String]) throws {
    let info = Bundle.main.infoDictionary
    let software = (info?["CFBundleShortVersionString"] as? String ?? "?") + "+" +
      (info?["CFBundleVersion"] as? String ?? "?")
    let digest = SHA256.hash(data: try ResearchJSON.encode([package, ResearchJSON.encode(sources)]))
      .map { String(format: "%02x", $0) }.joined()
    let versions = try versions(dataset)
    var recipes = versions.first?.recipes ?? []
    var entries = cached?.observations?.active ?? []
    for finding in findings {
      if let recipe = finding.recipe {
        recipes.removeAll { $0.subject.caseInsensitiveCompare(recipe.subject) == .orderedSame }
        recipes.insert(recipe, at: 0)
      }
      let text = finding.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty, text.utf8.count <= 4096 else { continue }
      let author = finding.source == "user" ? "user (intake)" : "render observation"
      let params = try finding.recipe.map(ResearchJSON.encode)
      if entries.contains(where: { $0.text == text && $0.author == author &&
        $0.provenance?.parameters == params && $0.provenance?.packageSHA256 == digest &&
        $0.provenance?.models == models }) { continue }
      entries.append(.init(id: UUID(), created: Date(), author: author,
        source: .init(dataset: dataset.dataset, revision: dataset.editState),
        kind: finding.source == "user" ? .interpretation : .observation,
        text: text, modelVisible: true, session: run, provenance: .init(software: software, models: models,
          packageSHA256: digest, parameters: params)))
    }
    // This is a bounded working cache. Explicit notebook entries have a
    // separate lifetime and must never be evicted by a script or model.
    var observations = ResearchLedger()
    for entry in entries.suffix(32) { try observations.record(entry) }
    var documents = versions
    let nextRecipes = Array(recipes.prefix(16))
    if (versions.first?.recipes ?? []) != nextRecipes {
      documents = [Version(id: UUID(), date: Date(), text: versions.first?.text ?? "",
                           recipes: nextRecipes, series: versions.first?.series)] + versions.prefix(3)
    }
    try persist(.init(version: 3, scope: dataset, documents: documents, observations: observations))
  }

  func clear(_ scope: AssistantFactScope?) throws {
    do { try FileManager.default.removeItem(at: scope.map(file) ?? directory) }
    catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
    cached = nil
    revision += 1
    failure = nil
    if scope == nil { try cipher.removeKey() }
  }

  func export(_ dataset: AssistantFactScope) throws -> Data {
    let current = try versions(dataset).first
    let recipes = try JSONEncoder().encode(current?.recipes ?? [])
    return try JSONSerialization.data(withJSONObject: ["dataset": dataset.dataset, "editState": dataset.editState?.uuidString ?? "base",
      "facts": try document(dataset), "observations": try JSONSerialization.jsonObject(with: JSONEncoder().encode(learned(dataset))), "recipes": JSONSerialization.jsonObject(with: recipes)], options: [.prettyPrinted, .sortedKeys])
  }

  // A locked keychain or a damaged file must not turn a successful view change into a failed command.
  func attempt<T>(_ body: () throws -> T) -> T? {
    do { return try body() }
    catch {
      if failure != error.localizedDescription { failure = error.localizedDescription }
      return nil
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
