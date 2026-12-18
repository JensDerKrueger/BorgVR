import Foundation

@MainActor
protocol ScriptAutomation: AnyObject {
  func register(in interpreter: CommandInterpreter, output: @escaping ScriptTestCommands.Output, log: @escaping (String) -> Void)
  func begin()
  func drain() async throws
  func stop()
  var metrics: [(String, String)] { get }
}

@MainActor
final class ScriptTestCommands {
  typealias Output = (String, String) -> URL?
  var automation: (any ScriptAutomation)?
  private var log: (String) -> Void = { _ in }
  private var name = ""
  private var rows: [[String]] = []
  private var failed = 0

  func begin() {
    name = ""
    rows.removeAll()
    failed = 0
    automation?.begin()
  }

  func stop() { automation?.stop() }

  func finish() async throws -> Bool {
    try await automation?.drain()
    try Task.checkCancellation()
    stop()
    if !rows.isEmpty { log("Expectations: \(rows.count - failed) passed, \(failed) failed") }
    return failed == 0
  }

  func register(in interpreter: CommandInterpreter, state: @escaping () throws -> Data,
                output: @escaping Output, log: @escaping (String) -> Void) {
    self.log = log
    automation?.register(in: interpreter, output: output, log: log)
    interpreter.registerCommand("test", [.string]) { [self] args in
      name = args.string(0)
      log("Test: \(name)")
      return .success
    }
    interpreter.registerCommand("expect", [.restString]) { [self, weak interpreter] args in
      guard let interpreter, case .strings(let condition) = args[0] else { return .invalidArguments }
      var passed = false
      let code = interpreter.evaluateCondition(condition, outValue: &passed)
      guard code == .success else { return code }
      if !passed { failed += 1 }
      let result = passed ? "PASS" : "FAIL"
      let detail = condition.map { $0.count > 160 ? "\($0.prefix(64))... (\($0.count) chars)" : $0 }
        .joined(separator: " ")
      log("\(result) \(name): \(detail)")
      rows.append([name, result, detail] + (automation?.metrics.map { $0.1 } ?? []))
      return .success
    }
    interpreter.registerValueCommand("getstate", [.string]) { args in
      let path = args.string(0)
      do {
        var value = try JSONSerialization.jsonObject(with: state())
        for part in path.components(separatedBy: ".") {
          if let field = (value as? [String: Any])?[part] { value = field }
          else if let list = value as? [Any], let index = Int(part), list.indices.contains(index) { value = list[index] }
          else {
            log("No state field: \(path)")
            return .status(.invalidArguments)
          }
        }
        if let text = value as? String { return .value(text) }
        let json = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        return .value(String(decoding: json, as: UTF8.self))
      } catch {
        log(error.localizedDescription)
        return .status(.callbackError)
      }
    }
    interpreter.registerCommand("savetestresults", [.string]) { [self] args in
      guard let url = output(args.string(0), "csv") else { return .callbackError }
      let header = ["test", "result", "condition"] + (automation?.metrics.map { $0.0 } ?? [])
      let csv = ([header] + rows).map { row in
        row.map { value in
          let prefix = value.first.map { "=+-@\t\r\n".contains($0) } == true ? "'" : ""
          return "\"" + prefix + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }.joined(separator: ",")
      }.joined(separator: "\r\n") + "\r\n"
      do {
        try csv.write(to: url, atomically: true, encoding: .utf8)
        return .success
      } catch {
        log(error.localizedDescription)
        return .callbackError
      }
    }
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
