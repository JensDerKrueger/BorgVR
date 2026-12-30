import Foundation

func ke(_ key: String) -> String {
#if SWIFT_PACKAGE
  let bundle = Bundle.module
#else
  let bundle = Bundle.main
#endif
  return NSLocalizedString(key, tableName: "KnowledgeEditor", bundle: bundle, comment: "")
}

struct KnowledgeRule: Identifiable, Codable {
  var id: String
  var text: String
  var help: String?
  var operations: [String] = []
}

enum KnowledgeDocumentError: LocalizedError {
  case invalidFile, tooLarge, invalidID, duplicateID, conflictedDraft, invalidScriptName

  var errorDescription: String? {
    switch self {
      case .invalidFile: ke("This file is not a version 1 knowledge package.")
      case .tooLarge: ke("The knowledge package exceeds 128 KB.")
      case .invalidID: ke("Use a lowercase letter, then up to 63 lowercase letters, digits, dots or underscores.")
      case .duplicateID: ke("This identifier is already in use.")
      case .invalidScriptName: ke("Use 1 to 80 letters (A-Z), digits, underscores or hyphens and the .gsc extension.")
      case .conflictedDraft: ke("The active package changed while this draft was open. Export the draft or reload the active package.")
    }
  }
}

struct KnowledgeScript: Identifiable {
  var id: String { name }
  let name: String
  let original: String?
  var source: String?
  var text: String { source ?? original ?? "" }
}

struct KnowledgeDocument {
  static let maximumBytes = 128 * 1024
  var rules: [KnowledgeRule]
  var scripts: [KnowledgeScript]
  private struct Package: Codable {
    let version: Int
    var rules: [KnowledgeRule]
    var scripts: [String:String]?
  }

  init(data: Data, bundledScripts: [String] = [], loadScript: (String) -> String? = { _ in nil }) throws {
    guard data.count <= Self.maximumBytes else { throw KnowledgeDocumentError.tooLarge }
    let package = try JSONDecoder().decode(Package.self, from: data)
    guard package.version == 1 else { throw KnowledgeDocumentError.invalidFile }
    rules = package.rules
    let overrides = package.scripts ?? [:]
    scripts = Set(bundledScripts).union(overrides.keys).sorted().map {
      KnowledgeScript(name: $0, original: loadScript($0), source: overrides[$0])
    }
  }

  func data() throws -> Data {
    let overrides = Dictionary(uniqueKeysWithValues: scripts.compactMap { script in
      script.source.map { (script.name, $0) }
    })
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
    let data = try encoder.encode(Package(version: 1, rules: rules, scripts: overrides.isEmpty ? nil : overrides))
    guard data.count <= Self.maximumBytes else { throw KnowledgeDocumentError.tooLarge }
    return data
  }

  mutating func addScript(_ filename: String, source: String) throws -> String {
    let name = filename.hasSuffix(".gsc") ? filename : filename + ".gsc"
    guard name.range(of: #"\A[a-zA-Z0-9_-]{1,80}\.gsc\z"#, options: .regularExpression) != nil else {
      throw KnowledgeDocumentError.invalidScriptName
    }
    guard !scripts.contains(where: { $0.name == name }) else { throw KnowledgeDocumentError.duplicateID }
    scripts.append(.init(name: name, original: nil, source: source))
    return name
  }

  mutating func removeScript(_ name: String) {
    scripts.removeAll { $0.name == name && $0.original == nil }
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
