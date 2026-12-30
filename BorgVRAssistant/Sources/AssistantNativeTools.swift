import Foundation

/// Model-specific options are independent of the API used to transport messages.
/// vLLM applies Qwen's tokenizer/template and parses generated function calls.
struct AssistantModelAdapter {
  typealias Object = [String: Any]
  static let ask = "ask_user"
  private enum Profile { case qwen, serverDefault }
  private let model: String
  private let responses: Bool
  private let profile: Profile

  init(model: String, provider: VoiceAgentModelProvider) {
    self.model = model
    responses = provider == .openAI
    let name = model.lowercased().split(separator: "/").last
    profile = provider == .vllm && name?.hasPrefix("qwen") == true ? .qwen : .serverDefault
  }

  func configure(_ payload: inout Object) {
    switch profile {
    case .qwen: payload["chat_template_kwargs"] = ["enable_thinking": false]
    case .serverDefault: break
    }
  }

  func imageContent(_ images: [(id: String, png: Data)], includeIDs: Bool) throws -> [Object] {
    var content: [Object] = []
    for (id, png) in images {
      guard png.count <= 2 * 1024 * 1024 else { throw VoiceAgentError.imageTooLarge }
      let url = "data:image/png;base64," + png.base64EncodedString()
      if includeIDs {
        content.append(["type": responses ? "input_text" : "text", "text": "Image ID: \(id)"])
      }
      content.append(responses ? ["type": "input_image", "image_url": url, "detail": "auto"] :
                                 ["type": "image_url", "image_url": ["url": url]])
    }
    return content
  }

  func payload(system: String, conversation: AssistantModelConversation, tools: [Object],
               images: [Object], maxTokens: Int) throws -> Object {
    let messages = try messages(conversation, images: images)
    var payload: Object = ["model": model, "tools": tools, "tool_choice": "auto",
                           "parallel_tool_calls": false, "stream": false]
    if responses {
      payload["store"] = false
      payload["instructions"] = system
      payload["max_output_tokens"] = maxTokens
      payload["include"] = ["reasoning.encrypted_content"]
      payload["input"] = messages
    } else {
      payload["messages"] = [["role": "system", "content": system]] + messages
      payload["temperature"] = 0
      payload["max_tokens"] = maxTokens
    }
    configure(&payload)
    return payload
  }

  func tools(_ catalog: [Object]) throws -> [Object] {
    let question: Object = [
      "name": Self.ask, "description": "Ask a necessary clarification in the user's language and wait for their reply.",
      "inputSchema": ["type": "object", "properties": ["question": ["type": "string"]],
                      "required": ["question"], "additionalProperties": false]
    ]
    return try (catalog + [question]).map { tool in
      guard let name = tool["name"] as? String, let schema = tool["inputSchema"] as? Object else {
        throw AssistantRunFailure.contextInvalid
      }
      var function: Object = ["name": name, "description": tool["description"] as? String ?? "", "parameters": schema]
      if responses {
        function["type"] = "function"
        function["strict"] = false
        return function
      }
      return ["type": "function", "function": function]
    }
  }

  private func messages(_ conversation: AssistantModelConversation, images: [Object]) throws -> [Object] {
    guard case .user = conversation.dialogue.last else { throw AssistantRunFailure.contextInvalid }
    var context = conversation.snapshot
    var turns: [Int: [(AssistantModelConversation.Call, Object)]] = [:]
    var observations: [Object] = []
    for event in conversation.events {
      if let call = event.call {
        guard conversation.dialogue.indices.contains(call.turn - 1),
              case .user = conversation.dialogue[call.turn - 1] else { throw AssistantRunFailure.contextInvalid }
        turns[call.turn, default: []].append((call, event.fields))
      } else {
        observations.append(event.fields)
      }
    }
    if !observations.isEmpty { context["observations"] = observations }
    var items: [Object] = []
    let textType = responses ? "input_text" : "text"
    for (index, line) in conversation.dialogue.enumerated() {
      let latest = index + 1 == conversation.dialogue.count
      let calls = turns[index + 1] ?? []
      switch line {
      case .question(let text):
        items.append(["role": "assistant", "content": text])
      case .user(let text) where latest && calls.isEmpty:
        let content: [Object] = [["type": textType, "text": text],
                                 ["type": textType, "text": try VoiceAgentPolicy.encoded(context)]]
        items.append(["role": "user", "content": content + images])
      case .user(let text):
        items.append(["role": "user", "content": text])
      }
      for (offset, pair) in calls.enumerated() {
        let call = pair.0
        var result = pair.1
        if latest && offset + 1 == calls.count { result["current_context"] = context }
        let output = try VoiceAgentPolicy.encoded(result)
        if responses {
          for item in call.continuation { items.append(try VoiceAgentPolicy.decode(item)) }
          if !call.progress.isEmpty { items.append(["role": "assistant", "content": call.progress]) }
          items.append(["type": "function_call", "call_id": call.id, "name": call.name, "arguments": call.arguments])
          items.append(["type": "function_call_output", "call_id": call.id, "output": output])
        } else {
          let tool: Object = ["id": call.id, "type": "function",
                              "function": ["name": call.name, "arguments": call.arguments]]
          items.append(["role": "assistant", "content": call.progress, "tool_calls": [tool]])
          items.append(["role": "tool", "tool_call_id": call.id, "name": call.name, "content": output])
        }
      }
      // Chat Completions tool messages are text-only. Image attachments are
      // observations, not a new user turn in the agent's conversation.
      if latest && !calls.isEmpty && !images.isEmpty { items.append(["role": "user", "content": images]) }
    }
    return items
  }

  func decision(_ data: Data, capture: (String) -> Void) throws -> AssistantDecision {
    guard let body = try JSONSerialization.jsonObject(with: data) as? Object else {
      throw AssistantRunFailure.modelResponseInvalid
    }
    let text: String
    let calls: [Object]
    var reasoning: [String] = []
    if responses {
      guard body["status"] as? String == "completed", let output = body["output"] as? [Object] else {
        throw AssistantRunFailure.modelResponseInvalid
      }
      let parts = output.filter { $0["type"] as? String == "message" }.flatMap { $0["content"] as? [Object] ?? [] }
      guard !parts.contains(where: { $0["type"] as? String == "refusal" }) else { throw VoiceAgentError.modelDeclined }
      text = parts.filter { $0["type"] as? String == "output_text" }.compactMap { $0["text"] as? String }.joined()
      calls = output.filter { $0["type"] as? String == "function_call" }
      for var item in output where item["type"] as? String == "reasoning" && item["encrypted_content"] != nil {
        item.removeValue(forKey: "id")
        reasoning.append(try VoiceAgentPolicy.encoded(item))
      }
    } else {
      guard let choice = (body["choices"] as? [Object])?.first,
            let message = choice["message"] as? Object else { throw AssistantRunFailure.modelDecisionMissing }
      let finish = choice["finish_reason"] as? String
      if finish == "length" { throw AssistantRunFailure.modelOutputLimit }
      guard finish == "stop" || finish == "tool_calls" else { throw AssistantRunFailure.modelResponseInvalid }
      text = message["content"] as? String ?? ""
      if let raw = message["tool_calls"], !(raw is NSNull) {
        guard let parsed = raw as? [Object] else { throw AssistantRunFailure.modelDecisionInvalid }
        calls = parsed
      } else {
        calls = []
      }
      guard finish != "tool_calls" || !calls.isEmpty else { throw AssistantRunFailure.modelDecisionMissing }
    }
    let reply: AssistantDecision
    if let call = calls.first {
      let function = responses ? call : call["function"] as? Object
      guard calls.count == 1, call["type"] as? String == (responses ? "function_call" : "function"),
            let id = call[responses ? "call_id" : "id"] as? String, !id.isEmpty,
            let name = function?["name"] as? String, !name.isEmpty,
            let args = function?["arguments"] as? String else { throw AssistantRunFailure.modelDecisionInvalid }
      if name == Self.ask {
        guard let question = try VoiceAgentPolicy.decode(args)["question"] as? String else {
          throw AssistantRunFailure.modelDecisionInvalid
        }
        reply = .init(kind: .ask, operation: nil, arguments: nil, text: question)
      } else {
        reply = .init(kind: .tool, operation: name, arguments: args, text: text,
                      nativeCallID: id, nativeReasoning: reasoning)
      }
    } else {
      reply = .init(kind: .finish, operation: nil, arguments: nil, text: text)
    }
    var summary: Object = ["kind": reply.kind.rawValue, "text": reply.text ?? ""]
    summary["operation"] = reply.operation
    summary["arguments"] = reply.arguments
    summary["nativeCallID"] = reply.nativeCallID
    capture(try VoiceAgentPolicy.encoded(summary))
    return reply
  }
}

/// Native callers see just the capabilities currently usable, never graph edges.
@MainActor
struct AssistantHelp {
  typealias Object = [String: Any]
  nonisolated static let workflowHelp = "workflow_help"
  nonisolated static let toolHelp = "tool_help"
  static let vision = "inspect_image"
  static let pose = "inspect_orientation"

  private(set) var definitions: [Object] = []
  private(set) var workflows: [String: AssistantKnowledge.Workflow] = [:]
  private(set) var prompt = ""
  private var entries: [String: [[String: String]]] = [:]

  init(knowledge: AssistantKnowledge, native: Set<String>, mode: VoiceAgentFeatures.Mode?,
       hasImage: Bool, vision: Bool, orientation: Bool, inline: Bool = false, functionsOnly: Bool = false) {
    var available = native
    for function in knowledge.functions where function.available(native: native, mode: mode, imagesAllowed: vision) {
      guard !native.contains(function.id) else { continue }
      workflows[function.id] = function
      definitions.append(function.definition)
    }
    if functionsOnly { return }
    if !inline && hasImage && vision {
      add(Self.vision, "Locate a structure in the current rendering. Supply just its English name. If returned, center_xy_normalized is ready to use as x,y from the top left.", properties: ["target": ["type": "string", "minLength": 1, "maxLength": 512]])
      available.insert(AssistantKnowledge.recognitionTool)
    }
    if !inline && hasImage && orientation {
      add(Self.pose, "Estimate the viewing side, up direction and tilt from the single current image. Does not change the view or lighting.")
      available.insert(AssistantKnowledge.orientationTool)
    }
    // The target indexes the manual; operations independently gate prerequisites.
    // The full sample table is internal to scripts, not a native model tool.
    available.remove("set_transfer_function")
    var aliases = [AssistantKnowledge.orientationTool: Self.pose, AssistantKnowledge.recognitionTool: Self.vision]
    // Rules can refer to a legacy graph ID, but graph links never publish a native function.
    for workflow in knowledge.workflows {
      if let name = workflow.function?.name, workflows[name] != nil {
        aliases[workflow.id] = name
        available.insert(workflow.id)
      }
    }
    for rule in knowledge.rules where rule.applies(to: available) {
      guard let target = rule.help, target == "workflow" || available.contains(target) else { continue }
      var text = rule.text
      for (id, name) in aliases where available.contains(id) {
        text = text.replacingOccurrences(of: id, with: name)
      }
      entries[aliases[target] ?? target, default: []].append(["source": rule.id, "text": text])
    }
    if inline { return }
    if entries["workflow"] != nil {
      add(Self.workflowHelp, "Read general guidance for choosing a visualization approach.", paged: true)
      prompt += "\nUse workflow_help to choose an approach."
    }
    let names = entries.keys.filter { $0 != "workflow" }.sorted()
    if !names.isEmpty {
      add(Self.toolHelp, "Read guidance for one available tool.", properties: ["tool": ["type": "string", "enum": names]], paged: true)
      prompt += "\nUse tool_help for a specific tool or its parameters."
    }
  }

  func annotated(_ tool: Object) -> Object {
    guard let name = tool["name"] as? String, name != "workflow",
          let notes = entries[name], let description = tool["description"] as? String else { return tool }
    var result = tool
    result["description"] = description + " " + notes.compactMap { $0["text"] }.joined(separator: " ")
    return result
  }

  private mutating func add(_ name: String, _ description: String, properties: Object = [:], paged: Bool = false) {
    var fields = properties
    if paged { fields["offset"] = ["type": "integer", "minimum": 0, "maximum": 63] }
    let schema: Object = ["type": "object", "additionalProperties": false,
                          "properties": fields, "required": properties.keys.sorted()]
    definitions.append(["name": name, "description": description, "inputSchema": schema])
  }

  func lookup(_ name: String, arguments: Object) throws -> Object {
    let target = name == Self.workflowHelp ? "workflow" : arguments["tool"] as? String
    let offset = arguments["offset"] as? Int ?? 0
    guard let target, let rules = entries[target], rules.indices.contains(offset) else {
      throw AssistantCommandRejection(detail: "Choose an available help entry and a valid offset.")
    }
    return try VoiceAgentPolicy.observationPage(["rules": rules], tool: name, offset: offset)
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
