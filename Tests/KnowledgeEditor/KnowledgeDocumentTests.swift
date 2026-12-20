import Foundation
import XCTest
@testable import KnowledgeEditor

final class KnowledgeDocumentTests: XCTestCase {
  func testSharedScriptLibraryAndIndependentCopy() throws {
    let data = Data("""
    {"version":1,"rules":[],"workflows":[
      {"id":"inspect.one","steps":[{"kind":"script","script":"a.gsc"}]},
      {"id":"inspect.two","steps":[{"kind":"script","script":"a.gsc"}]}]}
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

  @MainActor func testScriptDraftRoundTripAndRestore() throws {
    let data = Data("""
    {"version":1,"rules":[],"workflows":[{"id":"inspect.test","steps":[{"kind":"script","script":"test.gsc"}]}]}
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

  @MainActor func testOperationFailureWithoutOpenTimingEntry() throws {
    let log = KnowledgeCommunication()
    log.begin(id: UUID(), prompt: "Inspect")
    let error = NSError(domain: "Preview", code: 17, userInfo: [
      NSLocalizedDescriptionKey: "Missing preview", "private": "do-not-export"
    ])
    log.step("workflow", outcome: "operation_failed", error: error)
    let entry = try XCTUnwrap(log.runs.last?.entries.last)
    XCTAssertTrue(entry.failed)
    XCTAssertEqual(entry.title, "workflow")
    XCTAssertTrue(entry.response.contains("Preview (17)"))
    XCTAssertTrue(entry.response.contains("Missing preview"))
    XCTAssertFalse(entry.response.contains("do-not-export"))
  }

  @MainActor func testCommunicationExport() throws {
    enum TestError: LocalizedError {
      case contextChanged
      var errorDescription: String? { "Dataset changed" }
    }
    let log = KnowledgeCommunication()
    let id = UUID()
    log.begin(id: id, prompt: "Show bones")
    let base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    let png = try XCTUnwrap(Data(base64Encoded: base64))
    let raw = Data(#"""
    {"structured_outputs":{"json":{"properties":{"status":{}, "finding":{}}}},
     "messages":[{"content":[{"image_url":{"url":"data:image\/png;base64,\#(base64)"}}]}],
     "temperature":0.00}
    """#.utf8)
    for phase in ["decision", "final_reply"] {
      let finish = log.request(phase: phase, model: "Qwen", sent: raw.count, instructions: "System\nrules",
                               context: "Full context", images: [("../same-name", png)])
      var tokens = KnowledgeCommunication.Tokens(estimate: 40, limit: 8192, fallback: false, reserved: 256)
      tokens.input = 32
      tokens.output = 7
      let exchange = KnowledgeCommunication.Exchange(request: raw,
        response: Data(#"{"borgvr_trace":{"calls":[{"prompt":"First pass","response":"raw text","images":[1]}]}}"#.utf8),
        status: 200, endpoint: "/v1/chat/completions")
      finish("Model output", 12, false, tokens, exchange)
      log.operation("capture_screenshot")
      log.endOperation("observed")
    }
    log.operation("open_dataset")
    let diagnostic = "check=open_dataset.waitForRenderer.revision expected=2 actual=3\nrevision=3 domain=transform source=mouse"
    log.note("contextChanged", detail: diagnostic)
    log.step("open_dataset", outcome: "operation_failed", error: TestError.contextChanged)
    log.finish(id: id)
    let run = try XCTUnwrap(log.runs.first)
    let failed = try XCTUnwrap(run.entries.last(where: { $0.title == "open_dataset" }))
    XCTAssertEqual(failed.title, "open_dataset")
    XCTAssertTrue(failed.failed)
    XCTAssertNotNil(failed.duration)
    XCTAssertTrue(failed.response.contains("operation_failed: TestError.contextChanged\nDataset changed"))
    let text = run.transcript()
    XCTAssertTrue(text.contains("Reported tokens (2/2 calls): input=64 output=14 total=78"))
    XCTAssertTrue(text.contains("Tokens: input=32 output=7 estimated_input=40 context=8192 reserved_output=256"))
    XCTAssertTrue(text.contains(diagnostic))
    XCTAssertTrue(text.contains("Status: failed\nResult:\n" + failed.response))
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
    XCTAssertTrue(archived.contains(diagnostic))
    XCTAssertTrue(archived.contains("First pass"))
    let payload = try unzip(["-p", url.path, root + "exchanges/001.json"])
    let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
    XCTAssertEqual(object["status"] as? Int, 200)
    let replay = try XCTUnwrap(object["request_body"] as? [String: Any])
    XCTAssertEqual(replay["path"] as? String, "requests/001.json")
    XCTAssertEqual(replay["bytes"] as? Int, raw.count)
    XCTAssertEqual(replay["sha256"] as? String, run.entries.first?.exchange?.requestSHA256)
    XCTAssertEqual(try unzip(["-p", url.path, root + "requests/001.json"]), raw)
    XCTAssertFalse(String(decoding: payload, as: UTF8.self).contains(base64))
    XCTAssertTrue(String(decoding: payload, as: UTF8.self).contains("image:1"))
    XCTAssertEqual((object["images"] as? [[String: String]])?.first?["path"], "images/001-01.png")
    XCTAssertTrue(String(decoding: payload, as: UTF8.self).contains("raw text"))
    for path in ["images/001-01.png", "images/003-01.png"] {
      XCTAssertTrue(archived.contains("-> " + path))
      XCTAssertEqual(try unzip(["-p", url.path, root + path]), png)
    }
    let secondID = UUID()
    log.begin(id: secondID, prompt: "Now skin")
    let otherImage = Data([1, 2, 3])
    let respond = log.request(phase: "decision", model: "Qwen", sent: 50, instructions: "",
                              context: "", images: [("../same-name", otherImage)])
    respond("Second answer", 13, false, nil, nil)
    log.finish(id: secondID)
    try KnowledgeCommunication.Run.archive(log.runs).write(to: url)
    XCTAssertEqual(try unzip(["-p", url.path, "*/001/requests/003.json"]), raw)
    for (folder, data) in [("001", png), ("002", otherImage)] {
      XCTAssertEqual(try unzip(["-p", url.path, "*/\(folder)/images/001-01.png"]), data)
    }
    let reply = try unzip(["-p", url.path, "*/002/communication.txt"])
    XCTAssertEqual(String(decoding: reply, as: UTF8.self), log.runs[1].transcript(includingImagePaths: true))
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
    reply("result", 60, false, nil, nil)
    let failed = log.request(phase: "state_update", model: "test", sent: 50, instructions: "", context: "", images: [])
    failed("timeout", 0, true, .init(estimate: 80, limit: 16384, fallback: true, reserved: 256), nil)
    log.finish(id: id)
    let run = try XCTUnwrap(log.runs.last)
    XCTAssertEqual(run.calls, 2)
    XCTAssertEqual(run.measuredCalls, 0)
    XCTAssertTrue(run.transcript().contains("input=unknown output=unknown estimated_input=80"))
    XCTAssertEqual(run.entries[2].response, "result")
    XCTAssertEqual(run.entries[2].images.first?.id, "preview")
    XCTAssertTrue(run.entries[3].failed)
    let elapsed = try XCTUnwrap(run.duration)
    XCTAssertGreaterThanOrEqual(elapsed, run.modelTime)
    XCTAssertEqual(run.modelTime, try XCTUnwrap(run.entries[2].duration) + XCTUnwrap(run.entries[3].duration))
    log.clear()
    log.begin(id: UUID(), prompt: "second")
    reply("late", 30, false, nil, nil)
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
    XCTAssertEqual(log.runs.last?.visibleEntries.count, 256)
    XCTAssertEqual(log.runs.last?.entries.count, 260)
    XCTAssertTrue(log.runs.last?.transcript().contains("=== 1 |") == true)
    XCTAssertTrue(log.runs.last?.transcript().contains("=== 260 |") == true)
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

  func testRunOnSelectionPreservesChoiceAndValidatesAutomaticTools() throws {
    var doc = try KnowledgeDocument(data: fixture)
    let index = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "check" })
    let left = try XCTUnwrap(doc.node("left"))
    let options = doc.configuredChoices(at: left).map(\.id)
    doc.nodes[index].runOnSelection = true
    doc.nodes[index].arguments = #"{"width":128}"#
    var saved = try KnowledgeDocument(data: doc.data())
    let tools = KnowledgeOperations(observations: ["inspect", "read"], changes: ["rotate"], automatic: ["read"])
    XCTAssertTrue(saved.node("check")?.runOnSelection == true)
    XCTAssertEqual(saved.node("check")?.arguments, doc.nodes[index].arguments)
    XCTAssertEqual(saved.configuredChoices(at: left).map(\.id), options)
    XCTAssertEqual(saved.issues(operations: tools), [])
    saved.nodes[index].operations = ["inspect"]
    XCTAssertFalse(saved.issues(operations: tools).isEmpty)
    saved.nodes[index].operations = ["read", "inspect.example"]
    XCTAssertFalse(saved.issues(operations: tools).isEmpty)
    saved.nodes[index].firstAvailable = true
    XCTAssertEqual(saved.issues(operations: tools), [])
  }

  func testGoalAssessmentRoundTripRequiresImageEvidence() throws {
    let data = Data("""
      {"version":1,"rules":[],"workflows":[],"decisionGraph":{"root":"root","nodes":[
        {"id":"root","kind":"root","description":"Root","children":["goal"]},
        {"id":"goal","kind":"goal","description":"Show","children":["display","image"]},
        {"id":"display","kind":"method","description":"Display","operations":["rotate"]},
        {"id":"image","kind":"method","onRender":true,"description":"Inspect","children":["read","judge"]},
        {"id":"read","kind":"automatic","description":"Describe","operations":["inspect.render"],
         "transitions":[{"target":"judge","visualOnly":true}]},
        {"id":"judge","kind":"automatic","description":"Verify","operations":["inspect.goal"]}]}}
      """.utf8)
    var doc = try KnowledgeDocument(data: data)
    let judge = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "judge" })
    doc.nodes[judge].description = "Visibility suffices."
    let saved = try KnowledgeDocument(data: doc.data())
    XCTAssertTrue(saved.node("judge")?.isGoalAssessment == true)
    XCTAssertEqual(saved.node("judge")?.description, "Visibility suffices.")
    XCTAssertEqual(saved.issues(operations: nil), [])
    let read = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "read" })
    doc.nodes[read].operations = ["capture_screenshot"]
    XCTAssertFalse(doc.issues(operations: nil).isEmpty)
  }

  func testOrderedSequencePreservesSelectionAndRejectsBrokenDependencies() throws {
    var document = try KnowledgeDocument(data: fixture)
    let tools = KnowledgeOperations(observations: ["list"], changes: ["rotate"])
    try document.addNode(id: "ordered", kind: .sequence, parent: "goal")
    try document.addNode(id: "fetch", kind: .automatic, parent: "ordered")
    try document.addNode(id: "choose", kind: .apply, parent: "ordered")
    for i in document.nodes.indices where document.nodes[i].description.isEmpty {
      document.nodes[i].description = "Step"
    }
    let fetch = try XCTUnwrap(document.nodes.firstIndex { $0.id == "fetch" })
    let choose = try XCTUnwrap(document.nodes.firstIndex { $0.id == "choose" })
    document.nodes[fetch].operations = ["list"]
    document.nodes[choose].operations = ["rotate"]
    document.nodes[choose].selection = "rows.axis"
    try document.renameNode("fetch", to: "read")
    var saved = try KnowledgeDocument(data: document.data())
    XCTAssertEqual(saved.issues(operations: tools), [])
    XCTAssertEqual(saved.node("ordered")?.children, ["read", "choose"])
    XCTAssertEqual(saved.node("choose")?.selection, "rows.axis")
    var dangling = saved
    try dangling.link("read", to: "left")
    XCTAssertFalse(dangling.issues(operations: tools).isEmpty) // A method needs an incoming transition.
    let ordered = try XCTUnwrap(saved.nodes.firstIndex { $0.id == "ordered" })
    saved.nodes[ordered].children.reverse()
    XCTAssertFalse(saved.issues(operations: tools).isEmpty)
    saved.nodes[ordered].children.reverse()
    saved.nodes[fetch].operations = ["rotate"]
    XCTAssertFalse(saved.issues(operations: tools).isEmpty)
  }

  func testConditionalStepsPreservePriorityAndScratchpadReferences() throws {
    var doc = try KnowledgeDocument(data: fixture)
    let tools = KnowledgeOperations(observations: ["list"], changes: ["rotate"], automatic: ["list", "rotate"])
    for id in ["start", "rotate", "repeat"] {
      try doc.addNode(id: id, kind: id == "start" ? .observe : .automatic, parent: "left")
      let i = try XCTUnwrap(doc.nodes.firstIndex { $0.id == id })
      doc.nodes[i].description = id
      doc.nodes[i].operations = [id == "rotate" ? "rotate" : "list"]
    }
    let start = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "start" })
    let rotate = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "rotate" })
    let last = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "repeat" })
    doc.nodes[start].transitions = [.init(target: "rotate", field: "count", equals: "0"), .init(target: "repeat")]
    doc.nodes[rotate].arguments = #"{"axis":[1,0,0],"degrees":90}"#
    doc.nodes[rotate].transitions = [.init(target: "repeat", source: "start", operation: "list")]
    doc.nodes[last].argumentsFrom = "start"
    doc.nodes[last].firstAvailable = true
    doc.nodes[last].operations.append("inspect.example")
    try doc.renameNode("start", to: "source")
    try doc.renameNode("repeat", to: "next")
    var saved = try KnowledgeDocument(data: doc.data())
    XCTAssertEqual(saved.issues(operations: tools), [])
    XCTAssertEqual(saved.node("next")?.argumentsFrom, "source")
    XCTAssertEqual(saved.node("rotate")?.transitions.first?.source, "source")
    XCTAssertEqual(saved.node("rotate")?.arguments, doc.nodes[rotate].arguments)
    XCTAssertEqual(saved.node("source")?.transitions.map(\.target), ["rotate", "next"])
    XCTAssertEqual(GraphLayout(document: saved).returns.compactMap(\.priority), [1, 2, 1])
    XCTAssertFalse(saved.configuredChoices(at: try XCTUnwrap(saved.node("left"))).contains { $0.id == "rotate" })
    saved.nodes[last].transitions = [.init(target: "source", visualOnly: true)]
    XCTAssertEqual(saved.issues(operations: tools), [])
    XCTAssertTrue(try KnowledgeDocument(data: saved.data()).node("next")?.transitions.first?.visualOnly == true)
    saved.nodes[last].transitions = [.init(target: "rotate")]
    XCTAssertFalse(saved.issues(operations: tools).isEmpty)
    saved.nodes[last].transitions = []
    saved.nodes[rotate].arguments = "[]"
    XCTAssertFalse(saved.issues(operations: tools).isEmpty)
    saved.removeNode("source")
    XCTAssertNil(saved.node("next")?.argumentsFrom)
    XCTAssertEqual(saved.node("rotate")?.transitions, [])
  }

  func testSequenceReturnEdgeTracksEditsAndRequiresAChange() throws {
    var doc = try KnowledgeDocument(data: fixture)
    try doc.addNode(id: "loop", kind: .sequence, parent: "goal")
    try doc.addNode(id: "image", kind: .automatic, parent: "loop")
    try doc.addNode(id: "adjust", kind: .apply, parent: "loop")
    let loop = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "loop" })
    let image = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "image" })
    let adjust = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "adjust" })
    doc.nodes[loop].description = "Inspect and adjust"
    doc.nodes[image].description = "Render"
    doc.nodes[image].operations = ["capture"]
    doc.nodes[image].ifAvailable = true
    doc.nodes[adjust].description = "Align"
    doc.nodes[adjust].operations = ["rotate"]
    doc.nodes[loop].returnTo = "image"
    try doc.renameNode("image", to: "snapshot")
    var saved = try KnowledgeDocument(data: doc.data())
    XCTAssertEqual(saved.issues(operations: KnowledgeOperations(observations: ["capture"], changes: ["rotate"])), [])
    XCTAssertEqual(saved.node("loop")?.returnTo, "snapshot")
    XCTAssertEqual(saved.node("snapshot")?.ifAvailable, true)
    let layout = GraphLayout(document: saved)
    XCTAssertEqual(layout.returns.first?.from, "adjust")
    XCTAssertEqual(layout.returns.first?.to, "snapshot")
    saved.nodes[adjust].selection = "rows.id"
    XCTAssertFalse(saved.issues(operations: nil).isEmpty)
    saved.nodes[adjust].selection = ""
    saved.nodes[adjust].kind = .automatic
    XCTAssertTrue(saved.returnTargets(for: saved.nodes[loop]).isEmpty)
    XCTAssertFalse(saved.issues(operations: nil).isEmpty)
    saved.removeNode("snapshot")
    XCTAssertNil(saved.node("loop")?.returnTo)
  }

  func testNumberedChoicesUseEditableCapabilitiesNotIdentifiers() throws {
    var doc = try KnowledgeDocument(data: fixture)
    let left = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "left" })
    doc.nodes[left].capability = "Adjust orientation"
    try doc.renameNode("left", to: "internal.branch")
    let saved = try KnowledgeDocument(data: doc.data())
    let root = try XCTUnwrap(saved.node("root"))
    let goal = try XCTUnwrap(saved.configuredChoices(at: root).first)
    XCTAssertEqual(goal.capabilities, ["Adjust orientation", "Right"])
    let choices = saved.configuredChoices(at: try XCTUnwrap(saved.node("goal")))
    XCTAssertEqual(choices.map(\.id), ["internal.branch", "right"])
    let payload = choices[0].payload(number: 1)
    XCTAssertEqual(Set(payload.keys), ["number", "description", "capabilities"])
    XCTAssertEqual(payload["number"] as? Int, 1)
    XCTAssertEqual(payload["description"] as? String, "Left")
    XCTAssertEqual(payload["capabilities"] as? [String], ["Check"])
    doc.nodes[left].capability = String(repeating: "x", count: 241)
    XCTAssertFalse(doc.issues(operations: nil).isEmpty)
  }

  func testNavigationRulesRoundTripAndLinkScope() throws {
    var doc = try KnowledgeDocument(data: fixture)
    try doc.addRule(id: "choose", to: "goal")
    let rule = try XCTUnwrap(doc.rules.firstIndex { $0.id == "choose" })
    doc.rules[rule].text = "Choose a suitable route."
    doc.rules[rule].operations = ["rotate"]
    let method = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "left" })
    doc.nodes[method].ruleIDs.append("choose")
    let saved = try KnowledgeDocument(data: doc.data())
    XCTAssertEqual(saved.rule("choose")?.navigation, true)
    XCTAssertEqual(saved.rule("r")?.navigation, false)
    XCTAssertEqual(saved.nodes(using: "choose").map(\.id), ["goal", "left"])
    XCTAssertTrue(saved.issues(operations: nil).isEmpty)
    doc.rules[rule].navigation = false
    XCTAssertFalse(doc.issues(operations: nil).isEmpty)
    doc = saved
    let check = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "check" })
    doc.nodes[check].ruleIDs.append("choose")
    XCTAssertFalse(doc.issues(operations: nil).isEmpty)
  }

  func testMethodRuleRoundTrip() throws {
    var document = try KnowledgeDocument(data: fixture)
    try document.addRule(id: "method.hint", to: "left")
    document.rules[document.rules.count - 1].text = "Use this method."
    let restored = try KnowledgeDocument(data: document.data())
    XCTAssertEqual(restored.node("left")?.ruleIDs, ["method.hint"])
    XCTAssertEqual(restored.node("right")?.ruleIDs, [])
    XCTAssertEqual(restored.node("check")?.ruleIDs, ["r"])
    XCTAssertTrue(restored.issues(operations: KnowledgeOperations(observations: [], changes: ["rotate"])).isEmpty)
  }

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

  @MainActor func testDeferredKnowledgeStaysWithOriginalRequest() throws {
    let log = KnowledgeCommunication()
    let first = UUID()
    log.begin(id: first, prompt: "first")
    log.finish(id: first)
    let duration = log.runs[0].duration
    log.begin(id: UUID(), prompt: "second")
    log.operation("render")
    let finish = log.request(phase: "knowledge_update", model: "test", sent: 42, instructions: "",
                             context: "previous", images: [], runID: first)
    finish("updated", 7, false, nil, nil)
    XCTAssertEqual(log.runs[0].entries.last?.response, "updated")
    XCTAssertEqual(log.runs[0].duration, duration)
    XCTAssertEqual(log.runs[1].entries.count, 1)
    XCTAssertNil(log.runs[1].entries.first?.duration)
  }

  func testDatasetKnowledgePolicyRoundTrip() throws {
    var doc = try KnowledgeDocument(data: fixture)
    let goal = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "goal" })
    doc.nodes[goal].readFacts = true
    doc.nodes[goal].learnFacts = true
    doc.nodes[goal].factFields = ["transform", "renderMode"]
    let saved = try KnowledgeDocument(data: doc.data())
    XCTAssertEqual(saved.issues(operations: nil), [])
    XCTAssertEqual(saved.node("goal")?.readFacts, true)
    XCTAssertEqual(saved.node("goal")?.learnFacts, true)
    XCTAssertEqual(saved.node("goal")?.factFields, ["transform", "renderMode"])
    doc.nodes[goal].learnFacts = false
    XCTAssertFalse(doc.issues(operations: nil).isEmpty)
    doc.nodes[goal].factFields = []
    doc.nodes[goal].readFacts = false
    XCTAssertEqual(try KnowledgeDocument(data: doc.data()).node("goal")?.readFacts, false)
  }

  func testScriptObservationPolicyRoundTrip() throws {
    let data = Data("""
    {"version":1,"rules":[],"workflows":[{"id":"inspect.example","steps":[{"kind":"script","script":"sample.gsc"}]}],
     "decisionGraph":{"root":"root","nodes":[
       {"id":"root","kind":"root","description":"Root","children":["goal"]},
       {"id":"goal","kind":"goal","description":"Goal","children":["method"]},
       {"id":"method","kind":"method","description":"Study","children":["read"]},
       {"id":"read","kind":"observe","description":"Inspect","operations":["inspect.example"]}]}}
    """.utf8)
    var doc = try KnowledgeDocument(data: data)
    let index = try XCTUnwrap(doc.nodes.firstIndex { $0.id == "read" })
    doc.nodes[index].readFacts = true
    doc.nodes[index].learnFacts = true
    let saved = try KnowledgeDocument(data: doc.data())
    XCTAssertEqual(saved.issues(operations: nil), [])
    XCTAssertEqual(saved.node("read")?.readFacts, true)
    XCTAssertEqual(saved.node("read")?.learnFacts, true)
    doc.nodes[index].operations = ["capture_screenshot"]
    XCTAssertFalse(doc.issues(operations: nil).isEmpty)
  }

  func testWorkspaceBranchesShareGoalsAndPreserveOlderLayouts() throws {
    var document = try KnowledgeDocument(data: fixture)
    XCTAssertEqual(GraphLayout(document: document).headers.count, 4)
    let root = try XCTUnwrap(document.nodes.firstIndex { $0.id == "root" })
    document.nodes[root].children.removeAll { $0 == "goal" }
    try document.addNode(id: "menu", kind: .noDataset, parent: "root")
    document.nodes[try XCTUnwrap(document.nodes.firstIndex { $0.id == "menu" })].description = "Menu"
    try document.link("goal", to: "menu")
    XCTAssertEqual(document.issues(operations: nil).count, 1)
    try document.addNode(id: "loaded", kind: .datasetOpen, parent: "root")
    document.nodes[try XCTUnwrap(document.nodes.firstIndex { $0.id == "loaded" })].description = "Dataset"
    try document.link("goal", to: "loaded")
    let saved = try KnowledgeDocument(data: document.data())
    XCTAssertEqual(saved.issues(operations: nil), [])
    XCTAssertEqual(saved.parents(of: "goal").map(\.id), ["menu", "loaded"])
    let layout = GraphLayout(document: saved)
    XCTAssertEqual(layout.headers.count, 5)
    XCTAssertEqual(layout.centers["menu"]?.y, layout.centers["loaded"]?.y)
    let menu = try XCTUnwrap(layout.centers["menu"])
    let loaded = try XCTUnwrap(layout.centers["loaded"])
    XCTAssertEqual(layout.centers["goal"]?.x, (menu.x + loaded.x) / 2)
    XCTAssertEqual(KnowledgeStatus.Workspace.noDataset.nodeKind, .noDataset)
    XCTAssertEqual(KnowledgeStatus.Workspace.loading("A").nodeKind, .datasetOpen)
    XCTAssertEqual(KnowledgeStatus.Workspace.rendering("A").nodeKind, .datasetOpen)
  }

  private func checkLayout(_ layout: GraphLayout, document: KnowledgeDocument) throws {
    XCTAssertEqual(Set(layout.centers.keys), Set(document.nodes.map(\.id)))
    let size = GraphLayout.nodeSize
    var frames: [CGRect] = []
    for node in document.nodes {
      let center = try XCTUnwrap(layout.centers[node.id])
      let frame = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                         width: size.width, height: size.height)
      XCTAssertFalse(frames.contains { $0.intersects(frame) }, "Overlap at \(node.id)")
      frames.append(frame)
      for id in node.children {
        let child = try XCTUnwrap(layout.centers[id])
        XCTAssertGreaterThan(child.y, center.y)
      }
    }
  }

  func testTopDownLayoutGroupsSiblings() throws {
    var document = try KnowledgeDocument(data: fixture)
    document.removeNode("check")
    for (name, parent) in [("a", "left"), ("c", "right"), ("b", "left"), ("d", "right")] {
      try document.addNode(id: name, kind: .observe, parent: parent)
    }
    let layout = GraphLayout(document: document)
    let x = try ["a", "b", "c", "d"].map { try XCTUnwrap(layout.centers[$0]).x }
    let siblingDistance = max(abs(x[1] - x[0]), abs(x[3] - x[2]))
    for left in x.prefix(2) {
      for right in x.suffix(2) {
        XCTAssertGreaterThan(abs(left - right), siblingDistance)
      }
    }
    try checkLayout(layout, document: document)
  }

  func testSharedNodeLayoutSurvivesExpansion() throws {
    var document = try KnowledgeDocument(data: fixture)
    try document.addNode(id: "read", kind: .observe, parent: "right")
    for id in ["third", "fourth"] {
      try document.addNode(id: id, kind: .method, parent: "goal")
      try document.link("check", to: id)
    }
    let layout = GraphLayout(document: document)
    try checkLayout(layout, document: document)
    let expanded = layout.expanded(toHeight: layout.size.height * 2)
    XCTAssertGreaterThan(expanded.size.height, layout.size.height)
    try checkLayout(expanded, document: document)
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
