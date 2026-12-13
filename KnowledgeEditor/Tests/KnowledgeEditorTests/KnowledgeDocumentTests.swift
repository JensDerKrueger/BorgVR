import Foundation
import XCTest
@testable import KnowledgeEditor

final class KnowledgeDocumentTests: XCTestCase {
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
