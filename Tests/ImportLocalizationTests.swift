import Foundation

private struct Catalog: Decodable {
  struct Entry: Decodable {
    struct Translation: Decodable {
      struct Unit: Decodable { let state: String; let value: String }
      let stringUnit: Unit
    }
    let localizations: [String: Translation]
  }
  let sourceLanguage: String
  let strings: [String: Entry]
}

private func require(_ condition: Bool, _ message: String) throws {
  if !condition { throw NSError(domain: message, code: 1) }
}

private let catalogURL = URL(fileURLWithPath: CommandLine.arguments[1])
private let catalog = try JSONDecoder().decode(Catalog.self,
  from: Data(contentsOf: catalogURL))
let resources = URL(fileURLWithPath: CommandLine.arguments[2])
let root = catalogURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let brickingSource = try String(contentsOf: root.appendingPathComponent(
  "BORGVR-IO/Importers/BrickedVolumeReorganizer.swift"), encoding: .utf8)
let brickingCalls = try NSRegularExpression(pattern: #"L\(\s*"[^"]+"\s*,\s*value:\s*"([^"]+)""#)
let brickingMessages = Set(brickingCalls.matches(in: brickingSource,
  range: NSRange(brickingSource.startIndex..., in: brickingSource)).map {
    String(brickingSource[Range($0.range(at: 1), in: brickingSource)!])
  })
try require(!brickingMessages.isEmpty, "Bricking localization coverage did not find any messages")
for message in brickingMessages {
  try require(catalog.strings[message] != nil, "Missing shared bricking translation: \(message)")
}
let formats = try NSRegularExpression(pattern: #"%(?:\.\d+)?(?:ll|l)?[@df%]"#)
func placeholders(_ text: String) -> [String] {
  formats.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
    let token = String(text[Range($0.range, in: text)!])
    return token == "%%" ? nil : token
  }
}
try require(catalog.sourceLanguage == "en", "Unexpected source language")
for language in ["de", "en", "es", "fr"] {
  guard let bundle = Bundle(path: resources.appendingPathComponent("\(language).lproj").path) else {
    fatalError("Missing compiled resources for \(language)")
  }
  for (key, entry) in catalog.strings {
    guard let unit = entry.localizations[language]?.stringUnit else {
      fatalError("Missing \(language) translation: \(key)")
    }
    try require(unit.state == "translated" && !unit.value.isEmpty, "Incomplete translation: \(key)")
    try require(placeholders(key) == placeholders(unit.value), "Format mismatch (\(language)): \(key)")
    if language == "en" { try require(unit.value == key, "English fallback changed: \(key)") }
    let translated = bundle.localizedString(forKey: key, value: "MISSING", table: "ImportMessages")
    try require(translated == unit.value, "Compiled translation not found (\(language)): \(key)")
    let arguments: [CVarArg] = placeholders(key).map {
      switch $0 {
        case "%@": "sample" as NSString
        case "%ld": 37
        case "%lld": Int64(37)
        case "%d": Int32(37)
        default: 0.75
      }
    }
    _ = String(format: translated, arguments: arguments)
  }
}
print("Import localization passed: \(catalog.strings.count) messages, four languages, compiled resources and format arguments")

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
