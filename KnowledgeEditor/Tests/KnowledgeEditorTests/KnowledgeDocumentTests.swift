import Foundation
import XCTest
@testable import KnowledgeEditor

final class KnowledgeDocumentTests: XCTestCase {
  func testSharedScriptLibraryAndIndependentCopy() throws {
    let data = Data("""
    {"version":1,"rules":[],"workflows":[
      {"id":"inspect.one","steps":[{"kind":"intensityScan","scan":{"transitionWidth":0.06,"script":"a.gsc"}}]},
      {"id":"inspect.two","steps":[{"kind":"intensityScan","scan":{"transitionWidth":0.05,"script":"a.gsc"}}]}]}
    """.utf8)
    var doc = try KnowledgeDocument(data: data, bundledScripts: ["a.gsc", "b.gsc"]) { _ in "original" }
    XCTAssertEqual(doc.scripts.map(\.name), ["a.gsc", "b.gsc"])
    doc.scripts[0].source = "shared"
    let exported = try JSONSerialization.jsonObject(with: doc.data()) as? [String: Any]
    XCTAssertEqual(exported?["scripts"] as? [String: String], ["a.gsc": "shared"])
    XCTAssertEqual(doc.scriptReferences, ["inspect.one": "a.gsc", "inspect.two": "a.gsc"])
    let name = try doc.addScript("variant", source: doc.scripts[0].text)
    try doc.assignScript(name, to: "inspect.two")
    doc.removeScript(name)
    XCTAssertThrowsError(try doc.addScript("../variant", source: ""))
    XCTAssertThrowsError(try doc.addScript("a.gsc", source: ""))
    XCTAssertThrowsError(try doc.assignScript("unknown.gsc", to: "inspect.one"))
    doc.scripts[0].source = nil
    let saved = try doc.data()
    var reopened = try KnowledgeDocument(data: saved, bundledScripts: ["a.gsc", "b.gsc"]) {
      $0 == "variant.gsc" ? nil : "updated"
    }
    XCTAssertEqual(reopened.scriptReferences, ["inspect.one": "a.gsc", "inspect.two": "variant.gsc"])
    XCTAssertEqual(reopened.scripts.map(\.text), ["updated", "updated", "shared"])
    try reopened.assignScript("b.gsc", to: "inspect.two")
    reopened.removeScript(name)
    XCTAssertEqual(reopened.scripts.count, 2)
  }

  func testLegacyInlineScriptDoesNotMaskSharedOriginal() throws {
    let data = Data("""
    {"version":1,"rules":[],"workflows":[
      {"id":"inspect.one","steps":[{"kind":"intensityScan","scan":{"transitionWidth":0.06,"script":"a.gsc","source":"edit"}}]},
      {"id":"inspect.two","steps":[{"kind":"intensityScan","scan":{"transitionWidth":0.05,"script":"a.gsc"}}]}]}
    """.utf8)
    let doc = try KnowledgeDocument(data: data) { _ in "original" }
    let saved = try KnowledgeDocument(data: doc.data()) { _ in "original" }
    XCTAssertEqual(saved.scriptReferences["inspect.two"], "a.gsc")
    XCTAssertEqual(saved.scripts.first { $0.id == saved.scriptReferences["inspect.one"] }?.text, "edit")
  }

  @MainActor func testScriptDraftRoundTripAndRestore() throws {
    let data = Data("""
    {"version":1,"rules":[],"workflows":[{"id":"inspect.test","steps":[{"kind":"intensityScan",
      "scan":{"transitionWidth":0.06,"script":"test.gsc","palette":"grayscale"}}]}]}
    """.utf8)
    let session = KnowledgeEditorSession { $0 == "test.gsc" ? "original" : nil }
    session.reload(data)
    XCTAssertEqual(session.document?.scripts.first?.text, "original")
    session.edit { $0.scripts[0].source = "set x 1\nemit preview $image" }
    session.observe(data)
    XCTAssertTrue(session.hasDraft)
    let saved = try XCTUnwrap(session.document).data()
    session.reload(saved)
    XCTAssertEqual(session.document?.scripts.first?.text, "set x 1\nemit preview $image")
    XCTAssertFalse(session.hasDraft)
    session.edit { $0.scripts[0].source = nil }
    let restored = try XCTUnwrap(session.document).data()
    XCTAssertEqual(try JSONSerialization.jsonObject(with: restored) as? NSDictionary,
                   try JSONSerialization.jsonObject(with: data) as? NSDictionary)
    XCTAssertEqual(session.document?.scripts.first?.text, "original")
  }

  @MainActor func testCommunicationExport() throws {
    let log = KnowledgeCommunication()
    let id = UUID()
    log.begin(id: id, prompt: "Show bones")
    let base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    let png = try XCTUnwrap(Data(base64Encoded: base64))
    for phase in ["decision", "final_reply"] {
      let finish = log.request(phase: phase, model: "Qwen", sent: 123, instructions: "System\nrules",
                               context: "Full context", images: [("../same-name", png)])
      finish("Model output", 12, false)
      log.operation("capture_screenshot")
      log.endOperation("observed")
    }
    log.finish(id: id)
    let run = try XCTUnwrap(log.runs.first)
    let text = run.transcript()
    for value in ["Show bones", "decision", "Qwen", "System\nrules", "Full context", "Model output", "observed",
                  "final_reply", "Model calls: 2", "Duration:", "Total:"] {
      XCTAssertTrue(text.contains(value), value)
    }
    XCTAssertFalse(text.contains(base64))
    XCTAssertFalse(text.contains(".png"))
    XCTAssertLessThan(try XCTUnwrap(text.range(of: "decision")).lowerBound, try XCTUnwrap(text.range(of: "final_reply")).lowerBound)
    #if os(macOS)
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".zip")
    try run.archive().write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    func unzip(_ arguments: [String]) throws -> Data {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
      process.arguments = arguments
      let output = Pipe()
      process.standardOutput = output
      try process.run()
      let data = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      XCTAssertEqual(process.terminationStatus, 0)
      return data
    }
    let files = String(decoding: try unzip(["-Z1", url.path]), as: UTF8.self).split(separator: "\n")
    XCTAssertEqual(files.filter { $0.hasSuffix(".png") }.count, 2)
    let transcript = try XCTUnwrap(files.first { $0.hasSuffix("communication.txt") })
    let root = String(transcript.dropLast("communication.txt".count))
    let archived = String(decoding: try unzip(["-p", url.path, String(transcript)]), as: UTF8.self)
    XCTAssertEqual(archived, run.transcript(includingImagePaths: true))
    for path in ["images/001-01.png", "images/003-01.png"] {
      XCTAssertTrue(archived.contains("-> " + path))
      XCTAssertEqual(try unzip(["-p", url.path, root + path]), png)
    }
    #endif
  }

  @MainActor func testCommunicationTimingsAcrossOperationsAndFailures() throws {
    let log = KnowledgeCommunication()
    let id = UUID()
    log.begin(id: id, prompt: "first")
    log.operation("inspect.intensity_bands")
    log.note("timing", detail: "details")
    let reply = log.request(phase: "decision", model: "test", sent: 80, instructions: "system",
                            context: "input", images: [("preview", Data([1]))])
    XCTAssertNotNil(log.runs.last?.entries.first?.duration)
    XCTAssertNil(log.runs.last?.entries.last?.duration)
    reply("result", 60, false)
    let failed = log.request(phase: "state_update", model: "test", sent: 50, instructions: "", context: "", images: [])
    failed("timeout", 0, true)
    log.finish(id: id)
    let run = try XCTUnwrap(log.runs.last)
    XCTAssertEqual(run.calls, 2)
    XCTAssertEqual(run.entries[2].response, "result")
    XCTAssertEqual(run.entries[2].images.first?.id, "preview")
    XCTAssertTrue(run.entries[3].failed)
    let elapsed = try XCTUnwrap(run.duration)
    XCTAssertGreaterThanOrEqual(elapsed, run.modelTime)
    XCTAssertEqual(run.modelTime, try XCTUnwrap(run.entries[2].duration) + XCTUnwrap(run.entries[3].duration))
    log.clear()
    log.begin(id: UUID(), prompt: "second")
    reply("late", 30, false)
    log.finish(id: id)
    XCTAssertEqual(log.runs.count, 1)
    XCTAssertTrue(log.runs[0].entries.isEmpty)
    XCTAssertNil(log.runs[0].duration)
  }

  @MainActor func testCommunicationRetention() {
    let log = KnowledgeCommunication()
    for i in 1...10 {
      let id = UUID()
      log.begin(id: id, prompt: String(i))
      for _ in 0..<260 { log.note("step", detail: "test") }
      log.finish(id: id)
    }
    XCTAssertEqual(log.runs.count, 8)
    XCTAssertEqual(log.runs.last?.omitted, 4)
    XCTAssertEqual(log.runs.last?.entries.count, 256)
  }

  private let fixture = Data("""
    {"version":1,"metadata":{"label":"example"},"rules":[{"id":"r","text":"A rule","operations":[],"hint":true}],
     "workflows":[{"id":"inspect.example","steps":[{"kind":"screenshot","width":128}]}],
     "decisionGraph":{"root":"root","label":"graph","nodes":[
       {"id":"root","kind":"root","description":"Root","children":["goal"]},
       {"id":"goal","kind":"goal","description":"Goal","children":["left","right"]},
       {"id":"left","kind":"method","description":"Left","operations":["rotate"],"children":["check"]},
       {"id":"right","kind":"method","description":"Right","operations":["rotate"],"children":["check"]},
       {"id":"check","kind":"verify","description":"Check","operations":["inspect.example"],"ruleIDs":["r"],"tag":42}]}}
    """.utf8)

  func testSharedNodeAndRuleEditsPreserveReferencesAndOtherData() throws {
    var document = try KnowledgeDocument(data: fixture)
    let catalog = KnowledgeOperations(observations: [], changes: ["rotate"])
    XCTAssertTrue(document.issues(operations: catalog).isEmpty)
    XCTAssertEqual(document.parents(of: "check").map(\.id), ["left", "right"])
    try document.renameNode("check", to: "check.pose")
    try document.renameRule("r", to: "r.pose")
    XCTAssertEqual(document.node("left")?.children, ["check.pose"])
    XCTAssertEqual(document.node("right")?.children, ["check.pose"])
    XCTAssertEqual(document.nodes(using: "r.pose").map(\.id), ["check.pose"])
    XCTAssertTrue(document.issues(operations: catalog).isEmpty)

    let output = try XCTUnwrap(JSONSerialization.jsonObject(with: document.data()) as? [String: Any])
    XCTAssertEqual((output["metadata"] as? [String: String])?["label"], "example")
    XCTAssertEqual(((output["rules"] as? [[String: Any]])?.first?["hint"]) as? Bool, true)
    XCTAssertEqual((output["workflows"] as? [[String: Any]])?.first?["id"] as? String, "inspect.example")
    let graph = output["decisionGraph"] as? [String: Any]
    XCTAssertEqual(graph?["label"] as? String, "graph")
    XCTAssertEqual((graph?["nodes"] as? [[String: Any]])?.last?["tag"] as? Int, 42)
  }

  func testValidationAndRelinking() throws {
    var document = try KnowledgeDocument(data: fixture)
    XCTAssertThrowsError(try document.link("left", to: "right"))
    XCTAssertThrowsError(try document.renameRule("r", to: "inspect.example"))
    XCTAssertThrowsError(try document.addNode(id: "Bad ID", kind: .goal, parent: "root"))
    document.removeNode("check")
    XCTAssertEqual(document.node("left")?.children, [])
    XCTAssertEqual(document.node("right")?.children, [])
    try document.addNode(id: "verify", kind: .verify, parent: "left")
    try document.link("verify", to: "right")
    XCTAssertFalse(document.issues(operations: nil).isEmpty)
    document.removeRule("r")
    XCTAssertTrue(document.rules.isEmpty)
  }

  func testLayoutDrawsSharedNodeOnlyOnce() throws {
    let document = try KnowledgeDocument(data: fixture)
    let layout = GraphLayout(document: document)
    XCTAssertEqual(layout.centers.count, document.nodes.count)
    let parent = try XCTUnwrap(layout.centers["left"])
    let otherParent = try XCTUnwrap(layout.centers["right"])
    let child = try XCTUnwrap(layout.centers["check"])
    XCTAssertEqual(parent.x, otherParent.x)
    XCTAssertGreaterThan(abs(parent.y - otherParent.y), GraphLayout.nodeSize.height)
    XCTAssertGreaterThan(child.x - parent.x, GraphLayout.nodeSize.width)
  }

  func testRequestStateControlsGraphHighlight() {
    let activity = KnowledgeActivity(package: fixture, path: ["root", "goal", "left"],
      stepIDs: ["check"], ruleIDs: ["r"], operation: "inspect.example")
    XCTAssertEqual(activity.highlighting(for: .running), activity)
    XCTAssertEqual(activity.location, ["root", "goal", "left", "check"])
    let multiple = KnowledgeActivity(package: fixture, path: activity.path, stepIDs: ["check", "other"])
    XCTAssertEqual(multiple.location, activity.path)
    for state in [KnowledgeStatus.Request.waitingForApproval, .waitingForFile] {
      let trace = activity.highlighting(for: state)
      XCTAssertEqual(trace?.path, activity.path)
      XCTAssertEqual(trace?.stepIDs, [])
      XCTAssertNil(trace?.operation)
    }
    for state in [KnowledgeStatus.Request.idle, .awaitingReply, .completed, .stopping, .cancelled, .failed] {
      XCTAssertNil(activity.highlighting(for: state))
    }
    XCTAssertNil(KnowledgeActivity(package: fixture, path: activity.path, isRunning: false).highlighting(for: nil))
  }

  @MainActor
  func testDraftSurvivesExternalPackageChangeUntilReload() throws {
    let session = KnowledgeEditorSession()
    session.observe(fixture)
    session.edit { $0.rules[0].text = "Unsaved" }
    session.observe(nil)
    XCTAssertTrue(session.hasDraft)
    XCTAssertEqual(session.document?.rules[0].text, "Unsaved")
    XCTAssertEqual(session.baseline, fixture)
    session.reload(nil)
    XCTAssertFalse(session.hasDraft)
    XCTAssertNil(session.document)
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
