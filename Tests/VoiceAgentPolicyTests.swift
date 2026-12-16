import Foundation

private enum Failure: Error { case failed(String) }
private func check(_ condition: Bool, _ label: String) throws {
  if !condition { throw Failure.failed(label) }
}
private func rejects(_ operation: () throws -> Void) throws {
  do { try operation() } catch { return }
  throw Failure.failed("Unsafe input accepted")
}

@main
struct VoiceAgentPolicyTests {
  private static func checkObservationPages() throws {
    let rows = Array(repeating: [255, 255, 255, 255], count: 256)
    let tool = "get_transfer_function_2d"
    let shapes: [[String: Any]] = (0..<7).map { id in
      ["shape": "ellipse", "id": id, "curve": ["mapping": "local", "samples": rows]]
    }
    let input: [String: Any] = ["channel": 0, "primitives": shapes]
    var recovered: [[String: Any]] = []
    repeat {
      let page = try VoiceAgentPolicy.observationPage(input, tool: tool, offset: recovered.count)
      let bytes = try VoiceAgentPolicy.encoded(page).utf8.count
      try check(bytes > 3800 && bytes <= VoiceAgentPolicy.observationBytes(for: tool), "Wrong 2D TF page budget")
      guard let entries = page["primitives"] as? [[String: Any]], !entries.isEmpty else {
        throw Failure.failed("Missing 2D TF primitive")
      }
      recovered += entries
      guard let next = page["nextOffset"] as? Int else { break }
      try check(next == recovered.count, "Incorrect primitive offset")
    } while true
    try check(NSArray(array: recovered).isEqual(to: shapes), "Paging lost or split an RGBA curve")
    let counts = Array(repeating: UInt64.max, count: 256)
    for name in ["get_histogram_1d", "get_histogram_2d"] {
      let page = try VoiceAgentPolicy.observationPage(["counts": counts], tool: name, offset: 0)
      try check(page["nextOffset"] == nil && page["counts"] as? [UInt64] == counts, "Split histogram overview")
    }
    try check(VoiceAgentPolicy.observationBytes(for: "get_background") == 3800, "Unrelated tool budget changed")
  }

  private static func checkFeatureCatalog() throws {
    let definitions: [[String: Any]] = VoiceAgentPolicy.allowed.union(VoiceAgentPolicy.additionalTools).map {
      ["name": $0, "inputSchema": ["type": "object", "properties": [:]]]
    }
    var features = VoiceAgentFeatures()
    features.modes = [.unlit, .iso]
    features.lighting = false
    features.clipping = false
    features.measurements = false
    features.drawing = false
    features.volumeEditing = false
    func catalog() -> [[String: Any]] {
      VoiceAgentPolicy.catalog(definitions, vision: false, transferFunctions: true, images: true, features: features)
    }
    let tools = catalog()
    let names = Set(tools.compactMap { $0["name"] as? String })
    try check(names.isDisjoint(with: ["get_histogram_2d", "get_transfer_function_2d", "set_transfer_function_2d",
                                      "set_lighting", "set_clipping", "list_measurements", "upsert_stroke_marker",
                                      "edit_volume", "get_volume_edit_state", "configure_volume_brush"]) &&
              names.isSuperset(of: ["get_histogram_1d", "set_iso_value", "upsert_sphere_marker"]), "Wrong UI tool subset")
    func validate(_ name: String, _ arguments: [String: Any]) throws {
      guard let schema = tools.first(where: { $0["name"] as? String == name })?["inputSchema"] as? [String: Any]
      else { throw Failure.failed("Missing schema for \(name)") }
      try VoiceAgentPolicy.validate(arguments, schema: schema)
    }
    try validate("set_render_mode", ["mode": "isovalue"])
    try validate("clear_annotations", ["confirm": true, "scope": "markers"])
    try rejects { try validate("clear_annotations", ["confirm": true]) }
    try rejects { try validate("clear_annotations", ["confirm": true, "scope": "all"]) }
    try rejects { try validate("set_annotation_visibility", ["measurements": true]) }
    try rejects { try validate("set_render_mode", ["mode": "transfer_function_2d"]) }
    try rejects { try validate("reset_state", ["scope": "clipping"]) }
    try rejects { try validate("reset_state", ["scope": "all"]) }
    features.modes = [.lit2D]
    features.lighting = true
    features.resets = false
    let only2D = Set(catalog().compactMap { $0["name"] as? String })
    try check(only2D.isDisjoint(with: ["set_render_mode", "set_iso_value", "get_transfer_function", "reset_state"]) &&
              only2D.isSuperset(of: ["get_histogram_2d", "set_transfer_function_2d", "set_lighting"]), "2D-only UI")
  }

  static func main() throws {
    try checkObservationPages()
    try checkFeatureCatalog()
    let endpoint = try VoiceAgentEndpoint("https://ai1:8766/")
    try check(endpoint.origin.absoluteString == "https://ai1:8766", "Wrong HTTPS origin")
    try check(try VoiceAgentEndpoint("https://[::1]:8766").host == "::1", "IPv6 host normalization")
    for value in ["http://ai1", "https://user:secret@ai1", "https://ai1?token=x", "https://ai1/path",
                  "https://ai1#fragment", "https://ai1:0", "https://ai1:65536", "https://0.0.0.0"] {
      try rejects { _ = try VoiceAgentEndpoint(value) }
    }
    try VoiceAgentEndpoint.validateToken(String(repeating: "a", count: 64))
    try rejects { try VoiceAgentEndpoint.validateToken("short") }
    try rejects { try VoiceAgentEndpoint.validateToken(String(repeating: "a", count: 64) + "\n") }
    let schema: [String: Any] = ["type": "object", "additionalProperties": false,
      "properties": ["visible": ["type": "boolean"], "value": ["type": "number", "minimum": 0, "maximum": 1]],
      "required": ["visible"]]
    try VoiceAgentPolicy.validate(["visible": true, "value": 0.5], schema: schema)
    try rejects { try VoiceAgentPolicy.validate(["visible": 1], schema: schema) }
    try rejects { try VoiceAgentPolicy.validate(["visible": true, "value": Double.nan], schema: schema) }
    try rejects { try VoiceAgentPolicy.validate(["visible": true, "value": 2], schema: schema) }
    try rejects { try VoiceAgentPolicy.validate(["visible": true, "output_path": "/secret"], schema: schema) }
    let rgba: [String: Any] = ["type": "array", "minItems": 4, "maxItems": 4,
      "items": ["type": "integer", "minimum": 0, "maximum": 255]]
    try VoiceAgentPolicy.validate([255, 255, 255, 255], schema: rgba)
    do {
      try VoiceAgentPolicy.validate([[0, 0, 0, 0], [0.1, 255, 255, 255]], schema: ["type": "array", "items": rgba])
      throw Failure.failed("An intensity coordinate in an RGBA row was accepted")
    } catch let issue as VoiceAgentPolicy.ArgumentIssue {
      try check(issue.path == "arguments[1][0]" && issue.reason.contains("expected an integer, got 0.1"),
                "A nested validation failure did not identify the value and position")
    }
    try rejects { _ = try VoiceAgentPolicy.decode("[]") }
    try rejects { _ = try VoiceAgentPolicy.encoded(["text": String(repeating: "x", count: 1024)], limit: 64) }
    try check(VoiceAgentPolicy.outputName(" Result.DATA ", extension: "data") == "Result.data", "Filename extension not normalized")
    for name in ["", ".", "..", "../test", "/tmp/test", "folder\\test", ".hidden", "a:b", "a\u{0}b"] {
      try check(VoiceAgentPolicy.outputName(name, extension: "data") == nil, "Unsafe output filename accepted")
    }
    let rows = (0..<65536).map { [$0 % 256, 0, 0, 255] }
    let preview = VoiceAgentPolicy.compactResult(["channel": 0, "samples": rows], tool: "get_transfer_function")
    try check(preview["originalSampleCount"] as? Int == 65536 && preview["samplesArePreview"] as? Bool == true,
              "TF preview was not explicitly marked")
    let samples = preview["samples"] as! [[Int]]
    try check(samples.count == VoiceAgentPolicy.maximumTransferPreviewSamples &&
              samples.first == rows.first && samples.last == rows.last,
              "TF preview size or endpoints changed")
    _ = try VoiceAgentPolicy.encoded(preview, limit: VoiceAgentPolicy.maximumResultBytes)
    try check(rows.count == 65536, "TF preview changed the original table")
    let ramp = VoiceAgentPreviewOpacity(.smoothstep, low: 0.25, high: 0.75)!
    let colored = ramp.samples(count: 5, rainbow: true, tint: SIMD3(204, 102, 51))
    try check(colored == [SIMD4(0, 0, 0, 0), SIMD4(0, 0, 0, 0), SIMD4(102, 51, 26, 128),
                          SIMD4(204, 102, 51, 255), SIMD4(204, 102, 51, 255)],
              "The tint did not use the same smooth ramp as opacity or retained the rainbow palette")
    try check(ramp.samples(count: 5, rainbow: false, tint: SIMD3(repeating: 255)) == ramp.samples(count: 5, rainbow: false),
              "The default white tint changed the grayscale preview")
    try check(VoiceAgentPolicy.allowed.contains("open_dataset") && VoiceAgentPolicy.reads.contains("search_datasets") &&
              VoiceAgentPolicy.allowed.contains("edit_volume") && !VoiceAgentPolicy.reads.contains("edit_volume") &&
              VoiceAgentPolicy.reads.contains("wait_volume_edits") &&
              !VoiceAgentPolicy.allowed.contains("discard_volume_edits") &&
              !VoiceAgentPolicy.allowed.contains("load_settings"), "Wrong permissions for volume edits or unsafe capabilities")
    var history = VoiceAgentCommandHistory<String>()
    let exact = ["degrees": 13.125]
    history.append(scope: "opening-a", tool: "rotate_view", arguments: exact, result: ["frame": 17])
    history.append(scope: "opening-a", tool: "rotate_view", arguments: ["degrees": 99],
                   result: ["not_applied": true])
    history.append(scope: "opening-a", tool: "get_command_history", arguments: [:], result: ["history": []])
    history.appendMessage(scope: "opening-a", user: true, text: "Turn the volume slightly.")
    history.appendMessage(scope: "opening-a", user: false, text: "Turned.")
    for index in 0..<30 {
      history.append(scope: "opening-a", tool: "get_application_state", arguments: [:], result: ["frame": index])
    }
    let rotation = history.lookup(scope: "opening-a", query: ["kind": "mutation"])["history"] as? [[String: Any]]
    try check(rotation?.count == 1 && rotation?.first?["arguments"] as? [String: Double] == exact &&
              (rotation?.first?["result"] as? [String: Int])?["frame"] == 17,
              "Polling, rejected actions, or readback corrupted a confirmed command")
    let browse = history.lookup(scope: "opening-a", query: ["kind": "read", "limit": 2])
    let cursor = browse["nextCursor"] as? String ?? ""
    let older = history.lookup(scope: "opening-a", query: ["kind": "read", "limit": 2, "cursor": cursor])
    try check((older["history"] as? [[String: Any]])?.first?["id"] as? String != cursor &&
              older["nextCursor"] != nil, "History did not page older records")
    let chat = history.lookup(scope: "opening-a", query: ["source": "chat"])["chat"] as? [[String: Any]]
    try check(chat?.count == 2 && chat?.last?["text"] as? String == "Turn the volume slightly." &&
              (history.lookup(scope: "opening-b", query: ["source": "chat"])["chat"] as? [[String: Any]])?.isEmpty == true,
              "History lost chat context or crossed an opening boundary")
    let large = String(repeating: "\u{00E9}\u{6F22}\"", count: 5000)
    history.append(scope: "opening-a", tool: "list_objects", arguments: [:], result: ["text": large])
    let item = (history.lookup(scope: "opening-a", query: ["tool": "list_objects"])["history"] as? [[String: Any]])!.first!
    let receiptID = item["id"] as! String
    try check(item["result"] == nil && item["resultBytes"] != nil, "Large fields were sent inline or lost")
    var assembled = ""
    var offset: Int? = 0
    while let current = offset {
      let page = history.lookup(scope: "opening-a", query: ["id": receiptID, "field": "result", "offset": current])
      assembled += page["fragment"] as? String ?? ""
      offset = page["nextOffset"] as? Int
    }
    let reconstructed = try JSONSerialization.jsonObject(with: Data(assembled.utf8)) as? [String: String]
    try check(reconstructed?["text"] == large &&
              history.lookup(scope: "opening-b", query: ["id": receiptID, "field": "result"])["ok"] as? Bool == false,
              "Large field was not recovered exactly or leaked into another context")
    history.clear()
    try check((history.lookup(scope: "opening-a", query: [:])["history"] as? [[String: Any]])?.isEmpty == true,
              "A new conversation retained old command history")
    let sphereSchema = VoiceAgentAnnotationPolicy.schema(for: "upsert_sphere_marker")!
    try VoiceAgentPolicy.validate(["position": [0.2, 0.3, 0.4], "radius": 0.01], schema: sphereSchema)
    for arguments: [String: Any] in [["position": [-0.1, 0.3, 0.4]], ["position": [0.2, 1.1, 0.4]],
      ["position": [0.2, 0.3, 0.4], "radius": -1], ["position": [0.2, 0.3, 0.4], "color": [255, 0, 0, 255]]] {
      try rejects { try VoiceAgentPolicy.validate(arguments, schema: sphereSchema) }
    }
    try check(VoiceAgentAnnotationPolicy.validationError(name: "upsert_sphere_marker",
      arguments: ["position": [0.2, 0.3, 0.4], "shows_direction": true]) != nil, "Direction origin not required")
    try check(VoiceAgentAnnotationPolicy.validationError(name: "upsert_sphere_marker",
      arguments: ["id": "invented", "position": [0.2, 0.3, 0.4]]) != nil, "Invalid annotation UUID accepted")
    try check(VoiceAgentAnnotationPolicy.validationError(name: "upsert_measurement",
      arguments: ["kind": "area", "points": [["position": [0, 0, 0]], ["position": [1, 0, 0]]]]) != nil,
      "Incomplete area accepted")
    let pointID = UUID().uuidString
    try check(VoiceAgentAnnotationPolicy.validationError(name: "upsert_measurement",
      arguments: ["kind": "length", "points": [["id": pointID, "position": [0, 0, 0]],
        ["id": pointID, "position": [1, 0, 0]]]]) != nil, "Duplicate point IDs accepted")
    for name in ["list_objects", "list_measurements", "upsert_sphere_marker", "upsert_stroke_marker", "upsert_measurement",
                 "remove_object", "remove_measurement", "clear_annotations"] {
      try check(VoiceAgentPolicy.allowed.contains(name), "Annotation capability missing")
    }
    for name in ["clear_objects", "clear_measurements", "upsert_mesh_instance"] {
      try check(!VoiceAgentPolicy.allowed.contains(name), "Annotation capability gained destructive/mesh operations")
    }
    try check(VoiceAgentAnnotationPolicy.validationError(name: "clear_annotations", arguments: ["confirm": false]) != nil,
              "Bulk deletion accepted a false confirmation flag")
    try check(VoiceAgentAnnotationPolicy.validationError(name: "remove_object", arguments: ["id": "guessed"]) != nil,
              "Deletion accepted an invalid UUID")
    try check(VoiceAgentPolicy.failure(code: "context_limit", changesApplied: false, completionUncertain: false) == .contextLimit,
              "Context overflow without a mutation was misreported")
    try check(VoiceAgentPolicy.failure(code: "context_limit", changesApplied: true, completionUncertain: false) == .changesAppliedContextLimit,
              "Confirmed changes were not acknowledged after context overflow")
    try check(VoiceAgentPolicy.failure(code: "run_failed", changesApplied: true, completionUncertain: false) == .changesAppliedVerificationFailed,
              "Confirmed changes were confused with uncertain completion")
    try check(VoiceAgentPolicy.failure(code: "context_limit", changesApplied: true, completionUncertain: true) == .completionUncertain,
              "An uncertain final mutation must take precedence over earlier confirmed changes")
    try check(VoiceAgentPolicy.transportFailure(URLError(.timedOut), changesApplied: true) == .changesAppliedModelRequestTimedOut &&
              VoiceAgentPolicy.transportFailure(URLError(.timedOut), changesApplied: false) == .modelRequestTimedOut &&
              VoiceAgentPolicy.transportFailure(URLError(.notConnectedToInternet), changesApplied: true) == .connection,
              "Timeouts were confused with connection failures or lost the confirmed changes")
    for value in [Double.nan, Double.infinity, -Double.infinity] {
      try check(VoiceAgentSpeechRate.normalized(value) == 1, "Invalid speech rate changed the default")
    }
    try check(VoiceAgentSpeechRate.normalized(3) == 2 && VoiceAgentSpeechRate.normalized(0) == 0.5,
              "Speech rate bounds not enforced")
    let markdown = VoiceAgentMarkdown("# Bones\n\nShow **only** the `head`.\n\n- first\n- second\n  - nested\n\n1. one\n2. two\n\n> quote\n\n```gsc\nrotate 20\nclip true\n```\n\n| A | B |\n| --- | --- |\n| 1 | 2 |")
    try check(markdown.blocks.first?.style == .heading(1), "Markdown heading lost")
    try check(markdown.blocks.filter { $0.marker != nil }.map(\.marker) == ["\u{2022}", "\u{2022}", "\u{2022}", "1.", "2."],
              "Markdown list markers lost")
    try check(markdown.blocks.contains { $0.indentation == 2 }, "Nested list indentation lost")
    try check(markdown.blocks.contains { $0.style == .quote }, "Markdown quote lost")
    try check(markdown.blocks.contains { $0.style == .code && String($0.cells[0].characters).contains("\nclip true") },
              "Code block line breaks lost")
    try check(markdown.blocks.contains { $0.style == .tableHeader && $0.cells.count == 2 } &&
              markdown.blocks.contains { $0.style == .tableRow && $0.cells.count == 2 }, "Table cells not grouped")
    try check(markdown.blocks[1].cells[0].runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true },
              "Inline bold formatting lost")
    try check(markdown.plainText.contains("Show only the head.") && !markdown.plainText.contains("**"),
              "Speech still contains Markdown formatting")
    let links = VoiceAgentMarkdown("[web](https://example.com) [local](file:///tmp/private) [app](borgvr://command) [credentials](https://user:secret@example.com)")
    let urls = links.blocks.flatMap(\.cells).flatMap { $0.runs.compactMap(\.link) }
    try check(urls.count == 1 && urls.first?.absoluteString == "https://example.com", "Unsafe Markdown link enabled")
    try check(VoiceAgentMarkdown("").blocks.isEmpty, "Empty message acquired visible content")
    print("Voice agent policy tests passed: endpoints, credentials, schemas, limits and history")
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
