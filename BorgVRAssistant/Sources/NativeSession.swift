import Foundation
internal import BVRNative

/// The caller owns the transport and renderer. One handle per sequential run.
/// Never keep a borrowed C string over a suspension point.
final class NativeSession {
  private let handle: OpaquePointer
  private var failed = false
  static let instructions = String(cString: bvr_instructions())
  static let functionRule = String(cString: bvr_function_rule())
  static let previewPrefix = String(cString: bvr_preview_prefix())
  static let previewSuffix = String(cString: bvr_preview_suffix())

  static func requestOptions(responses: Bool) throws -> [String: Any] {
    try VoiceAgentPolicy.decode(String(cString: bvr_request_options(responses ? 1 : 0)))
  }

  static func previewSchema() -> [String: Any] {
    // The schema is a compile-time literal, not a model response.
    let json = String(cString: bvr_preview_schema())
    guard let schema = try? VoiceAgentPolicy.decode(json) else { preconditionFailure("Invalid preview schema") }
    return schema
  }

  init(seconds: Double = 0) throws {
    guard let handle = bvr_create(seconds) else { throw AssistantRunFailure.contextInvalid }
    self.handle = handle
  }

  deinit { bvr_destroy(handle) }

  static func disableThinking(_ model: String) -> Bool { bvr_disable_thinking(model) != 0 }

  static func estimate(_ text: String) -> Int {
    text.withCString { bvr_estimate($0, text.utf8.count) }
  }

  func turn(_ line: AssistantModelConversation.Line) throws {
    let code: Int32
    switch line {
    case .question(let text): code = bvr_turn(handle, 1, text)
    case .user(let text): code = bvr_turn(handle, 0, text)
    }
    guard code == BVR_MODEL.rawValue else { throw AssistantRunFailure.contextInvalid }
  }

  func check() throws {
    let phase = bvr_phase(handle)
    if phase == BVR_TIMEOUT.rawValue { throw VoiceAgentError.timedOut }
    guard !failed, phase == BVR_MODEL.rawValue else { throw AssistantRunFailure.contextInvalid }
  }

  enum Action { case execute, reject, ask, finish }

  func decide(_ decision: AssistantDecision, offered: [[String: Any]]) throws -> Action {
    try check()
    for name in offered.compactMap({ $0["name"] as? String }) {
      guard bvr_offer(handle, name) == BVR_MODEL.rawValue else { throw AssistantRunFailure.contextInvalid }
    }
    let name: String
    switch decision.kind {
    case .tool:
      guard let operation = decision.operation, !operation.isEmpty,
            !operation.utf8.contains(0), operation != AssistantModelAdapter.ask else {
        throw AssistantRunFailure.modelDecisionInvalid
      }
      name = operation
    case .ask: name = AssistantModelAdapter.ask
    case .finish: name = ""
    }
    let code = bvr_decide(handle, decision.nativeCallID ?? "", name, decision.arguments ?? "{}",
                          decision.text ?? "", "[]")
    switch code {
    case Int32(BVR_UNAVAILABLE.rawValue): return .reject
    case Int32(BVR_TIMEOUT.rawValue): throw VoiceAgentError.timedOut
    case Int32(BVR_TOOL.rawValue): return .execute
    case Int32(BVR_ASK.rawValue): return .ask
    case Int32(BVR_FINISH.rawValue): return .finish
    default: throw AssistantRunFailure.modelDecisionInvalid
    }
  }

  func record(_ fields: [String: Any]) {
    guard let json = try? VoiceAgentPolicy.promptJSON(fields), bvr_record(handle, json) == BVR_MODEL.rawValue else {
      failed = true
      return
    }
  }

  // Budgeting can prune older pairs or page an observation. Serialize that exact
  // snapshot, not the live run, so a retry never changes the run history.
  static func messages(_ conversation: AssistantModelConversation, responses: Bool,
                       images: [[String: Any]]) throws -> [[String: Any]] {
    let snapshot = try NativeSession()
    for line in conversation.dialogue { try snapshot.turn(line) }
    for event in conversation.events {
      let call = event.call
      let continuation = "[" + (call?.continuation ?? []).joined(separator: ",") + "]"
      let code = bvr_import_event(snapshot.handle, call?.turn ?? 0, call?.id ?? "", call?.name ?? "",
                                  call?.arguments ?? "{}", call?.progress ?? "", continuation,
                                  try VoiceAgentPolicy.encoded(event.fields))
      guard code == BVR_MODEL.rawValue else { throw AssistantRunFailure.contextInvalid }
    }
    let attachments = try JSONSerialization.data(withJSONObject: images, options: .withoutEscapingSlashes)
    guard let json = bvr_messages(snapshot.handle, responses ? 1 : 0,
                                  try VoiceAgentPolicy.encoded(conversation.snapshot),
                                  String(decoding: attachments, as: UTF8.self)),
          var items = try JSONSerialization.jsonObject(with: Data(bytes: json, count: strlen(json))) as? [[String: Any]]
    else { throw AssistantRunFailure.contextInvalid }
    // Preserve the original sorted, escaped inner JSON on both provider APIs.
    for i in items.indices {
      let field: String
      if items[i]["role"] as? String == "tool" { field = "content" }
      else if items[i]["type"] as? String == "function_call_output" { field = "output" }
      else { continue }
      if let value = items[i][field] as? String {
        items[i][field] = try VoiceAgentPolicy.encoded(VoiceAgentPolicy.decode(value))
      }
    }
    return items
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
