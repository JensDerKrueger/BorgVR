import Foundation

/// A graph selection binds an argument to one column of a preceding read.
/// Numbers are task-local handles; the bridge still receives and validates native IDs.
final class AssistantSelection {
  let read: String
  let list: String
  let key: String
  private let start: Int
  private var values: [Int: String] = [:]
  private var readReferences: [Int: String] = [:]
  var isEmpty: Bool { values.isEmpty }
  private var plural: String { key + "s" }

  init(read: String, list: String, key: String, start: Int) {
    self.read = read
    self.list = list
    self.key = key
    self.start = start
  }

  func project(_ events: inout [[String: Any]], numbers: inout [String: Int]) {
    func number(_ value: String) -> Int {
      if let n = numbers[value] { return n }
      let n = numbers.count + 1
      numbers[value] = n
      return n
    }
    for i in events.indices where events[i]["operation"] as? String == read {
      let current = events[i]["execution"] as? String == "observed" && (events[i]["attempt_id"] as? Int ?? 0) >= start
      if var args = events[i]["arguments"] as? [String: Any], let ids = args[plural] as? [String] {
        args[plural] = ids.map(number)
        if current {
          for id in ids { readReferences[number(id)] = id }
        }
        events[i]["arguments"] = args
      }
      guard var result = events[i]["result"] as? [String: Any],
            var rows = result[list] as? [[String: Any]] else { continue }
      for j in rows.indices {
        guard let value = rows[j][key] as? String, !value.isEmpty else { continue }
        let n = number(value)
        rows[j][key] = n
        if current { values[n] = value }
      }
      result[list] = rows
      events[i]["result"] = result
    }
  }

  // Compaction can remove a whole page or shorten the latest one.
  func restrict(to events: [[String: Any]]) {
    var visible = Set<Int>()
    var requested = Set<Int>()
    for event in events where event["operation"] as? String == read &&
      event["execution"] as? String == "observed" &&
      (event["attempt_id"] as? Int ?? 0) >= start {
      guard let result = event["result"] as? [String: Any], let rows = result[list] as? [[String: Any]] else { continue }
      visible.formUnion(rows.compactMap { $0[key] as? Int })
      if let args = event["arguments"] as? [String: Any], let ids = args[plural] as? [Int] {
        requested.formUnion(ids)
      }
    }
    // Paging a detail request needs its full input, even if only one result row fits.
    readReferences = readReferences.filter { requested.contains($0.key) }
    values = values.filter { visible.contains($0.key) }
  }

  func definition(_ original: [String: Any]) -> [String: Any] {
    var tool = original
    guard var schema = tool["inputSchema"] as? [String: Any],
          var properties = schema["properties"] as? [String: Any] else { return original }
    let handle: [String: Any] = ["type": "integer", "minimum": 1]
    if tool["name"] as? String == read {
      guard var field = properties[plural] as? [String: Any], field["type"] as? String == "array" else { return original }
      field["items"] = handle
      properties[plural] = field
    } else {
      properties[key] = handle
    }
    schema["properties"] = properties
    tool["inputSchema"] = schema
    return tool
  }

  func resolve(_ arguments: [String: Any], operation: String) -> [String: Any]? {
    func value(_ raw: Any?) -> String? {
      guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
            let index = Int(exactly: n) else { return nil }
      return values[index] ?? (operation == read ? readReferences[index] : nil)
    }
    var args = arguments
    if operation == read {
      if let input = args[plural] {
        guard let ids = input as? [Any] else { return nil }
        let resolved = ids.compactMap(value)
        guard resolved.count == ids.count else { return nil }
        args[plural] = resolved
      }
    } else {
      guard let id = value(args[key]) else { return nil }
      args[key] = id
    }
    return args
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
