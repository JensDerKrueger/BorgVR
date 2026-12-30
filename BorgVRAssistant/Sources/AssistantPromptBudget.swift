import Foundation

/// Local preflight, not a tokenizer. Count JSON punctuation and numbers separately from prose.
/// Only provider usage is billed as measured tokens in the communication log.
struct AssistantPromptBudget {
  let limit: Int?
  let reserve: Int

  init(window: Int?, requested: Int) {
    limit = window
    reserve = window.map { min(requested, max(1, $0 / 4)) } ?? requested
  }

  static func estimate(_ text: String) -> Int {
    var units = 0, letters = 0, digits = 0
    for byte in text.utf8 {
      if (65...90).contains(byte) || (97...122).contains(byte) {
        if letters % 5 == 0 { units += 4 }
        letters += 1
        digits = 0
      } else if (48...57).contains(byte) {
        if digits % 3 == 0 { units += 4 }
        digits += 1
        letters = 0
      } else {
        units += byte == 32 ? 1 : 3
        letters = 0
        digits = 0
      }
    }
    return (units + 3) / 4
  }

  private static func imageCost(_ png: Data) -> Int {
    guard png.count >= 24 else { return 1024 }
    let size = png.dropFirst(16).prefix(8)
    let w = size.prefix(4).reduce(0) { $0 * 256 + Int($1) }
    let h = size.suffix(4).reduce(0) { $0 * 256 + Int($1) }
    return 128 + (min(w, 8192) + 27) / 28 * ((min(h, 8192) + 27) / 28)
  }

  func prepare(_ original: AssistantModelInput, system: String, retry: Bool, availableOutput: Int? = nil) throws
    -> (AssistantModelInput, KnowledgeCommunication.Tokens) {
    let fixed = 96 + Self.estimate(system) + original.images.reduce(0) { $0 + Self.imageCost($1.png) }
    var input = original
    var cost = Self.estimate(input.context)
    // Unknown window: let the provider decide. After a rejection, shrink relative
    // to the rejected request even if the advertised window was too optimistic.
    let originalCost = cost
    var target = limit.map { ($0 - reserve) * 94 / 100 - fixed } ?? cost
    if retry { target = min(target, (fixed + cost) * 65 / 100 - fixed) }
    // Only navigation and execution have optional context. In a dedicated model
    // call the same field can be the entire input (e.g. selecting from knowledge).
    if cost > target, var context = input.conversation?.budgetFields ?? (try? VoiceAgentPolicy.decode(input.context)),
       context["events"] != nil || original.optionCount > 0 {
      var events = input.conversation?.events ?? (context["events"] as? [[String: Any]])?.map {
        AssistantModelConversation.Event(call: nil, fields: $0)
      } ?? []
      func refresh() throws {
        if context["events"] != nil { context["events"] = events.map(\.budgetFields) }
        input.context = try VoiceAgentPolicy.encoded(context)
        cost = Self.estimate(input.context)
      }
      if !events.isEmpty {
        // Preserve the latest result, all changes and the live image. Never truncate a JSON string.
        var dropped = context["older_observations_omitted"] as? Int ?? 0
        while cost > target, let index = events.indices.dropLast().first(where: {
          let event = events[$0].fields
          return event["status"] as? String == "observation_returned" &&
            event["image_is_current"] as? Bool != true && event["changes"] == nil
        }) {
          events.remove(at: index)
          dropped += 1
          context["older_observations_omitted"] = dropped
          input.conversation?.snapshot["older_observations_omitted"] = dropped
          try refresh()
        }
        // Earlier render batches may carry confirmed actions. Remove only the old image findings.
        for i in events.indices.dropLast() where cost > target && events[i].fields["image_is_current"] as? Bool == false {
          events[i].fields.removeValue(forKey: "render_observation")
          events[i].fields.removeValue(forKey: "goal_check")
          try refresh()
        }
      }
      for key in ["earlier_trials", "dataset_knowledge", "conversation_state"] where cost > target && context[key] != nil {
        context.removeValue(forKey: key)
        context[key + "_omitted"] = true
        input.conversation?.snapshot.removeValue(forKey: key)
        input.conversation?.snapshot[key + "_omitted"] = true
        try refresh()
      }
      // A native offset-based tool can return the remainder without another model-visible API.
      if var last = events.last?.fields,
         last["status"] as? String == "observation_returned", let name = last["operation"] as? String,
         let tool = input.catalog.first(where: { $0["name"] as? String == name }),
         let schema = tool["inputSchema"] as? [String: Any], let properties = schema["properties"] as? [String: Any],
         properties["offset"] != nil, var result = last["result"] as? [String: Any],
         let field = input.selection?.read == name ? input.selection?.list : VoiceAgentPolicy.pageField(for: name),
         var rows = result[field] as? [Any] {
        let offset = (last["arguments"] as? [String: Any])?["offset"] as? Int ?? 0
        while cost > target && rows.count > 1 {
          rows.removeLast(rows.count / 2)
          result[field] = rows
          result["nextOffset"] = offset + rows.count
          if result["hasMore"] != nil { result["hasMore"] = true }
          if result["truncated"] != nil { result["truncated"] = true }
          if result["returnedCount"] != nil { result["returnedCount"] = rows.count }
          last["result"] = result
          events[events.count - 1].fields = last
          try refresh()
        }
      }
      input.conversation?.events = events
      if context["events"] != nil { input.selection?.restrict(to: events.map(\.fields)) }
    }
    // An estimate is useful for dropping optional input, not for refusing a
    // request or starving its reply. Only downsize after a real rejection.
    var output = reserve
    if retry {
      if let availableOutput, availableOutput > 0 {
        // A small omission may not offset the reported overrun.
        if cost >= originalCost || (limit.map { fixed + cost + reserve > $0 } ?? false) {
          output = min(reserve, availableOutput)
        }
      } else if cost >= originalCost {
        guard availableOutput == nil else { throw AssistantRunFailure.contextLimit }
        output = max(1, reserve / 2)
      }
    }
    let tokens = KnowledgeCommunication.Tokens(estimate: fixed + cost, limit: limit, reserved: output)
    return (input, tokens)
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
