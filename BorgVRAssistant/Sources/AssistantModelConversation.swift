import Foundation

/// A snapshot for one decision. Only the adapter chooses API roles. A tool exchange
/// is one history entry, so trimming can never separate a result from its call.
struct AssistantModelConversation {
  typealias Object = [String: Any]

  enum Line {
    case user(String)
    case question(String)

    var summary: String {
      switch self {
      case .user(let text): text
      case .question(let text): "Clarification question: " + text
      }
    }

    var fields: [String: String] {
      switch self {
      case .user(let text): ["user": text]
      case .question(let text): ["assistant": text]
      }
    }
  }

  struct Call {
    let turn: Int
    let id: String
    let name: String
    let arguments: String
    let progress: String
    let continuation: [String]
  }

  struct Event {
    let call: Call?
    var fields: Object

    // Keep the existing size estimate and diagnostic view. Never parse this
    // projection to reconstruct messages or match calls to their results.
    var budgetFields: Object {
      guard let call else { return fields }
      var result = fields
      result["native_call"] = ["turn": call.turn, "id": call.id, "name": call.name,
                               "arguments": call.arguments, "text": call.progress,
                               "reasoning": call.continuation] as Object
      return result
    }
  }

  let dialogue: [Line]
  var events: [Event]
  var snapshot: Object

  init(dialogue: [Line], events: [Event], state: Object, review: String?) {
    self.dialogue = dialogue
    self.events = events.suffix(8).map { Event(call: $0.call, fields: VoiceAgentPolicy.promptFields($0.fields)) }
    snapshot = ["state": VoiceAgentPolicy.promptFields(state)]
    if let review { snapshot["independent_review"] = review }
  }

  var budgetFields: Object {
    var context = snapshot
    context["dialogue"] = dialogue.map(\.fields)
    context["events"] = events.map(\.budgetFields)
    return context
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
