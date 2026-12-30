import Foundation
@testable import BorgVRAssistant

private enum TemporarySecrets: AssistantSecretStore {
  static var storage = [String:String]()
  static func string(account: String) throws -> String? { storage[account] }
  static func setString(_ value: String, account: String) throws { storage[account] = value }
  static func delete(account: String) throws { storage[account] = nil }
}

@main
struct NotebookTests {
  @MainActor static func main() throws {
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    let bundle = URL(fileURLWithPath: CommandLine.arguments[2])
    let raw = try Data(contentsOf: bundle.appendingPathComponent("assistant-knowledge.json"))
    var package = try JSONSerialization.jsonObject(with: raw) as! [String:Any]
    var scripts = [String:String]()
    for url in try FileManager.default.contentsOfDirectory(at: bundle, includingPropertiesForKeys: nil)
    where url.pathExtension == "gsc" {
      scripts[url.lastPathComponent] = try String(contentsOf: url, encoding: .utf8)
    }
    package["scripts"] = scripts
    let knowledge = try AssistantKnowledge.load(JSONSerialization.data(withJSONObject: package))
    precondition(Set(knowledge.functions.map(\.id)).isSuperset(of: ["sweep_iso", "sweep_1d_tf"]))
    let migrated = try JSONDecoder().decode(VoiceAgentSettings.Engine.self, from: Data("\"graph\"".utf8))
    precondition(migrated == .native)
    let table = (0...255).map { [$0, 0, 128, $0] }
    let curve = AssistantFact.Curve(table)
    precondition(curve?.stops.count == 2)
    let restored = try curve?.samples(count: table.count)
    precondition(restored == table)
    let dataset = UUID().uuidString
    let scope = AssistantFactScope(dataset: dataset, editState: nil)
    let store = AssistantDatasetFacts(secrets: TemporarySecrets.self, directory: root)
    try store.replace(scope, with: "legacy note")
    let entry = ResearchEntry(id: UUID(), created: Date(), author: "observer",
                              source: .init(dataset: dataset), kind: .observation, text: "private token")
    try store.commit([entry], in: scope)
    try store.learn([.init(source: "observation", text: "image finding")], in: scope, run: UUID(),
                    models: ["test"], package: raw, sources: scripts)
    let next = AssistantDatasetFacts(secrets: TemporarySecrets.self, directory: root)
    let history = try next.research(scope)
    precondition(history.entries.first?.id == entry.id && history.modelContext.isEmpty)
    try next.share(entry.id, allowed: true, in: scope)
    let shared = try next.research(scope)
    precondition(shared.modelContext.first?["evidence"] == entry.text)
    try next.share(entry.id, allowed: false, in: scope)
    let other = try next.research(.init(dataset: dataset, editState: UUID()))
    precondition(other.entries.isEmpty)
    let export = String(decoding: try next.export(scope), as: UTF8.self)
    precondition(export.contains("legacy note") && export.contains("image finding") && !export.contains(entry.text))
    try next.clear(nil)
    let fresh = AssistantDatasetFacts(secrets: TemporarySecrets.self, directory: root)
    let notes = try fresh.document(scope)
    let kept = try fresh.research(scope)
    precondition(notes.isEmpty && kept.entries.count == 1 && kept.modelContext.isEmpty)
    try fresh.deleteNotebook(scope)
    let deleted = try fresh.research(scope)
    precondition(deleted.entries.isEmpty)
    print("Bundled rules, script assets, notebook and cache isolation passed")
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
