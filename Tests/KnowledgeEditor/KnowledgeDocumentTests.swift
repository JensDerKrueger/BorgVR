import Foundation
import XCTest
@testable import KnowledgeEditor

final class KnowledgeDocumentTests: XCTestCase {
  func testSharedScriptLibraryAndIndependentCopy() throws {
    let data = Data("""
    {"version":1,"rules":[]}
    """.utf8)
    var doc = try KnowledgeDocument(data: data, bundledScripts: ["a.gsc", "b.gsc"]) { _ in "original" }
    XCTAssertEqual(doc.scripts.map(\.name), ["a.gsc", "b.gsc"])
    doc.scripts[0].source = "shared"
    let exported = try JSONSerialization.jsonObject(with: doc.data()) as? [String: Any]
    XCTAssertEqual(exported?["scripts"] as? [String: String], ["a.gsc": "shared"])
    let name = try doc.addScript("variant", source: doc.scripts[0].text)
    XCTAssertThrowsError(try doc.addScript("../variant", source: ""))
    XCTAssertThrowsError(try doc.addScript("a.gsc", source: ""))
    doc.scripts[0].source = nil
    let saved = try doc.data()
    var reopened = try KnowledgeDocument(data: saved, bundledScripts: ["a.gsc", "b.gsc"]) {
      $0 == "variant.gsc" ? nil : "updated"
    }
    XCTAssertEqual(reopened.scripts.map(\.text), ["updated", "updated", "shared"])
    reopened.removeScript(name)
    XCTAssertEqual(reopened.scripts.count, 2)
  }

  @MainActor func testScriptDraftRoundTripAndRestore() throws {
    let data = Data("""
    {"version":1,"rules":[]}
    """.utf8)
    let session = KnowledgeEditorSession(bundledScripts:["test.gsc"]) { _ in "original" }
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
      var tokens = KnowledgeCommunication.Tokens(estimate: 40, limit: 8192, reserved: 256)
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
    failed("timeout", 0, true, .init(estimate: 80, limit: 16384, reserved: 256), nil)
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

  private let fixture = Data(#"{"version":1,"rules":[{"id":"test","text":"old","operations":[]}]}"#.utf8)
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
