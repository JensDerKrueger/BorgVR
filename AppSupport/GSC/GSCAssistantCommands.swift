import BorgVRAssistant
import Foundation

/// Installed only by the desktop host, never in the agent's own GSC runtime.
@MainActor
final class GSCAssistantCommands: ScriptAutomation {
  private let controller: VoiceAgentController
  private var session: AssistantScriptSession?

  init(controller: VoiceAgentController) { self.controller = controller }

  func begin() { session = AssistantScriptSession(controller: controller) }

  func drain() async throws { try await session?.wait() }

  func stop() {
    session?.cancel()
    session = nil
  }

  var metrics: [(String, String)] {
    guard let session else { return [] }
    return [("agent", session.agentMode), ("model", session.model), ("status", session.status.rawValue),
            ("seconds", String(session.duration)), ("calls", String(session.calls)),
            ("steps", String(session.steps)), ("error", session.error), ("answer", session.answer)]
  }

  func register(in interpreter: CommandInterpreter, output: @escaping ScriptTestCommands.Output,
                log: @escaping (String) -> Void) {
    typealias Action = @MainActor (AssistantScriptSession, [CommandArg]) async throws -> String
    func command(_ name: String, _ signature: [ArgType] = [], value: Bool = false,
                 _ action: @escaping Action) {
      let run: CommandInterpreter.CommandCallback = { [weak interpreter, self] args in
        guard let interpreter, let session else { return .callbackError }
        return interpreter.suspend { try await action(session, args) }
      }
      interpreter.registerCommand(name, signature, run)
      if value { interpreter.registerValueCommand(name, signature) { .status(run($0)) } }
    }

    func read(_ name: String, _ signature: [ArgType] = [],
              _ value: @escaping (AssistantScriptSession, [CommandArg]) -> String) {
      interpreter.registerValueCommand(name, signature) { [self] args in
        guard let session else { return .status(.callbackError) }
        return .value(value(session, args))
      }
    }

    let wait: Action = { session, args in
      let limit = args.isEmpty ? nil : args.int(0)
      if let limit, !(1...86400).contains(limit) { throw VoiceAgentError.configuration }
      try await session.wait(seconds: limit)
      log("Prompt \(session.status.rawValue): \(session.error.isEmpty ? session.answer : session.error)")
      return session.answer
    }
    command("prompt", [.string], value: true) { session, args in
      try session.start(args.string(0))
      return try await wait(session, [])
    }
    command("aprompt", [.string]) { session, args in
      try session.start(args.string(0))
      return ""
    }
    command("waitprompt", value: true, wait)
    command("waitprompt", [.int], value: true, wait)
    command("stopprompt") { session, _ in
      await session.stop()
      return ""
    }
    command("clearcontext") { session, _ in
      try session.clear()
      return ""
    }
    command("setfactcache", [.string]) { session, args in
      try session.setFactMode(args.string(0))
      return ""
    }
    command("getfacts", value: true) { session, _ in try session.facts() }
    command("setfacts", [.string]) { session, args in
      try session.setFacts(args.string(0))
      return ""
    }
    command("clearfacts") { session, _ in
      try session.clearFacts(all: false)
      return ""
    }
    command("clearallfacts") { session, _ in
      try session.clearFacts(all: true)
      return ""
    }
    command("exportfacts", [.string]) { session, args in
      guard let url = output(args.string(0), "json") else { throw CocoaError(.fileWriteInvalidFileName) }
      try session.exportFacts().write(to: url, options: .atomic)
      log("Dataset knowledge: \(url.path)")
      return ""
    }
    command("setspeech", [.bool]) { session, args in
      session.speech = args.bool(0)
      return ""
    }
    command("setprompttimeout", [.int]) { session, args in
      guard (1...86400).contains(args.int(0)) else { throw VoiceAgentError.configuration }
      session.timeout = args.int(0)
      return ""
    }
    command("setagent", [.string]) { session, args in
      try session.selectAgent(args.string(0))
      return ""
    }
    read("agentmode") { session, _ in session.agentMode }
    command("setmodel", [.string, .string]) { session, args in
      try session.select(role: args.string(0), name: args.string(1))
      return ""
    }
    command("saveconversation", [.string]) { session, args in
      guard let url = output(args.string(0), "zip") else { throw CocoaError(.fileWriteInvalidFileName) }
      let data = try await session.archive()
      try Task.checkCancellation()
      try data.write(to: url, options: .atomic)
      log("Conversation: \(url.path)")
      return ""
    }
    read("promptstatus") { session, _ in session.status.rawValue }
    read("promptresult") { session, _ in session.answer }
    read("prompterror") { session, _ in session.error }
    read("promptduration") { session, _ in String(session.duration) }
    read("promptcalls") { session, _ in String(session.calls) }
    read("promptsteps") { session, _ in String(session.steps) }
    read("promptused", [.string]) { session, args in String(session.used(args.string(0))) }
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
