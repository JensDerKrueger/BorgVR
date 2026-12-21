import Foundation

struct ResearchDispatch: Codable, Equatable {
  let question: ResearchQuestion
  let cancelled: Bool
}

// No file paths, annotations, images, local explanations or author names on the wire.
struct ResearchReport: Codable, Equatable {
  struct Result: Codable, Equatable {
    let source: ResearchSource
    let mappingRevision: Int
    let run: UUID
    let status: ResearchRun.Status
    let criticalValue: UInt16?
    let verdict: ResearchVerdict?
  }
  let site: String
  let question: ResearchQuestion
  let generation: Int
  let withdrawn: Bool
  let results: [Result]

  func validate(for expected: ResearchQuestion) throws {
    try expected.validate()
    guard question == expected, !site.isEmpty, site.utf8.count <= 100, !site.contains(where: \.isNewline),
          (1...Int(Int32.max)).contains(generation),
          results.count <= 256, !withdrawn || results.isEmpty,
          Set(results.map { $0.source.dataset.lowercased() }).count == results.count else { throw ResearchFailure.invalidRecord }
    for row in results {
      guard UUID(uuidString: row.source.dataset) != nil, row.mappingRevision > 0,
            [row.source.specimen, row.source.acquisition, row.source.reconstruction].compactMap({ $0 })
              .allSatisfy({ (1...160).contains($0.utf8.count) && !$0.contains(where: \.isNewline) }),
            row.source.revision == nil,
            (row.status == .completed) == (row.criticalValue != nil),
            row.verdict == row.criticalValue.map({ ResearchMeasurement.classify($0, for: question) })
      else { throw ResearchFailure.invalidRecord }
    }
  }
}

struct ResearchComparison: Codable, Equatable {
  let question: ResearchQuestion
  var reports: [ResearchReport] = []
  var pending: [String] = []

  mutating func receive(_ report: ResearchReport) throws {
    try report.validate(for: question)
    if let i = reports.firstIndex(where: { $0.site == report.site }) {
      let old = reports[i]
      guard report.generation >= old.generation else { throw ResearchFailure.stale }
      guard report.generation > old.generation || old == report else { throw ResearchFailure.conflict }
      reports[i] = report
    } else {
      reports.append(report)
    }
    pending.removeAll { $0 == report.site }
  }

  struct Summary: Codable, Equatable {
    var specimens = [String: ResearchVerdict]()
    var unknownOrigin = 0
    var replicas = 0
    var disputed = 0
    var notMeasured = 0
  }

  var summary: Summary {
    var result = Summary()
    let rows = reports.filter { !$0.withdrawn && !pending.contains($0.site) }.flatMap(\.results)
    var evidence = [String: Set<ResearchVerdict>]()
    for group in Dictionary(grouping: rows, by: { $0.source.dataset.lowercased() }).values {
      result.replicas += group.count - 1
      let provenance = Set(group.compactMap { $0.source.specimen }.filter { !$0.isEmpty })
      let outcomes = Set(group.compactMap(\.verdict))
      if outcomes.isEmpty { result.notMeasured += 1; continue }
      if provenance.count > 1 { result.disputed += 1; continue }
      guard let specimen = provenance.first else { result.unknownOrigin += 1; continue }
      evidence[specimen, default: []].formUnion(outcomes)
    }
    for (specimen, outcomes) in evidence {
      if outcomes.count > 1 { result.disputed += 1 }
      result.specimens[specimen] = outcomes.count == 1 ? outcomes.first : .inconclusive
    }
    return result
  }
}

enum ResearchJSON {
  static func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return try encoder.encode(value)
  }

  static func read<T: Decodable>(_ type: T.Type, _ url: URL, limit: Int = 1_048_576) throws -> T {
    guard try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile == true,
          try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
    else { throw ResearchFailure.invalidRecord }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    let data = try file.read(upToCount: limit+1) ?? Data()
    guard data.count <= limit else { throw ResearchFailure.budget }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(type, from: data)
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
