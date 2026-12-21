import Foundation

enum ResearchFailure: String, LocalizedError {
  case invalidSelection = "Select two different points in normalized volume coordinates."
  case unsupported = "No compatible procedure for this data or protocol."
  case invalidRecord = "Invalid research record or missing dependency."
  case stale = "The question, data or mapping has changed."
  case budget = "Research budget exhausted."
  case conflict = "Conflicting research revisions."
  var errorDescription: String? { rawValue }
}

struct ResearchSource: Codable, Hashable, Sendable {
  let dataset: String
  var revision: UUID?
  var specimen: String?
  var acquisition: String?
  var reconstruction: String?
}

struct ResearchPair: Codable, Hashable, Sendable {
  let a: SIMD3<Double>
  let b: SIMD3<Double>
  var annotationIDs: [String] = []
  var uncertaintyVoxels: Double?

  func validate() throws {
    guard a != b, [a,b].allSatisfy({ p in (0..<3).allSatisfy { (0...1).contains(p[$0]) } }),
          uncertaintyVoxels.map({ $0.isFinite && $0 >= 0 }) ?? true else { throw ResearchFailure.invalidSelection }
  }
}

// Only this neutral protocol crosses the site boundary. Neither guesses nor
// positions on the example volume are instructions for a different specimen.
struct ResearchQuestion: Codable, Equatable, Identifiable, Sendable {
  static let connectivity = "scalar.path6.v1"
  let id: UUID
  var revision = 1
  var procedure = Self.connectivity
  var label: String
  var bright: Bool
  var thresholds: [Double]
  var padding: Int
  var subscription = false

  func validate() throws {
    guard procedure == Self.connectivity else { throw ResearchFailure.unsupported }
    guard revision > 0, (0...256).contains(padding), (1...32).contains(thresholds.count),
          thresholds.allSatisfy({ (0...1).contains($0) }), thresholds == Array(Set(thresholds)).sorted(),
          (1...180).contains(label.utf8.count), !label.contains(where: \.isNewline)
    else { throw ResearchFailure.invalidRecord }
  }
}

struct ResearchMapping: Codable, Hashable, Sendable {
  let source: ResearchSource
  let points: ResearchPair
  let confirmedBy: String
  var revision = 1
}

struct ResearchWindow: Sendable {
  let origin: [Int]
  let size: [Int]
  // Original unsigned codes, expanded exactly to 16 bits (8-bit code * 257).
  let values: [UInt16]
  let dimensions: [Int]
}

enum ResearchVerdict: String, Codable, Sendable {
  case supported, contradicted, inconclusive
}

struct ResearchMeasurement: Codable, Equatable, Sendable {
  let dimensions: [Int]
  let origin: [Int]
  let size: [Int]
  let criticalValue: UInt16
  let visited: Int

  func outcomes(for question: ResearchQuestion) -> [Bool] {
    let v = Double(criticalValue) / 65535
    return question.thresholds.map { question.bright ? v >= $0 : v <= $0 }
  }

  func verdict(for question: ResearchQuestion) -> ResearchVerdict {
    Self.classify(criticalValue, for: question)
  }

  static func classify(_ code: UInt16, for question: ResearchQuestion) -> ResearchVerdict {
    let v = Double(code) / 65535
    let count = question.thresholds.filter { question.bright ? v >= $0 : v <= $0 }.count
    if count == question.thresholds.count { return .supported }
    return count == 0 ? .contradicted : .inconclusive
  }
}

enum ResearchProcedure {
  static let voxelBudget = 16_777_216

  static func bounds(_ dims: [Int], pair: ResearchPair, question: ResearchQuestion) throws -> [Range<Int>] {
    try pair.validate()
    try question.validate()
    guard dims.count == 3, dims.allSatisfy({ (1...Int(Int32.max)).contains($0) }) else {
      throw ResearchFailure.invalidRecord
    }
    var budget = voxelBudget
    return try (0..<3).map { d in
      let a = min(dims[d]-1, Int(pair.a[d] * Double(dims[d])))
      let b = min(dims[d]-1, Int(pair.b[d] * Double(dims[d])))
      let range = max(0, min(a,b) - question.padding)..<min(dims[d], max(a,b) + question.padding + 1)
      guard range.count <= budget else { throw ResearchFailure.budget }
      budget /= range.count
      return range
    }
  }

  static func measure(_ window: ResearchWindow, pair: ResearchPair, question: ResearchQuestion,
                      cancelled: () throws -> Void = { try Task.checkCancellation() }) throws -> ResearchMeasurement {
    try cancelled()
    let size = window.size, dims = window.dimensions, origin = window.origin
    let box = try bounds(dims, pair: pair, question: question)
    guard size == box.map(\.count), origin == box.map(\.lowerBound),
          size.reduce(1, *) == window.values.count else { throw ResearchFailure.stale }

    func index(_ p: SIMD3<Double>, _ d: Int) -> Int { min(dims[d]-1, Int(p[d] * Double(dims[d]))) }
    let row = size[0], plane = row * size[1]
    func offset(_ p: SIMD3<Double>) -> Int {
      (index(p,0) - origin[0]) + row * (index(p,1) - origin[1]) + plane * (index(p,2) - origin[2])
    }
    let start = offset(pair.a), end = offset(pair.b)
    guard start != end else { throw ResearchFailure.invalidSelection }

    // Widest path on vertex intensities. Buckets drain from high to low;
    // a vertex's first discovery already maximizes its bottleneck because
    // every incoming path is capped by the same destination intensity.
    var buckets = [[Int32]](repeating: [], count: 65536)
    var seen = [Bool](repeating: false, count: window.values.count)
    var level = 65535
    var visited = 0
    func insert(_ i: Int) {
      if seen[i] { return }
      seen[i] = true
      let code = Int(window.values[i])
      buckets[min(level, question.bright ? code : 65535 - code)].append(Int32(i))
    }
    insert(start)
    while level >= 0 {
      guard let next = buckets[level].popLast() else { level -= 1; continue }
      let i = Int(next)
      visited += 1
      if visited % 4096 == 0 { try cancelled() }
      if i == end {
        return .init(dimensions: dims, origin: origin, size: size,
                     criticalValue: UInt16(question.bright ? level : 65535 - level), visited: visited)
      }
      if i % row > 0 { insert(i-1) }
      if i % row + 1 < row { insert(i+1) }
      if i % plane >= row { insert(i-row) }
      if i % plane + row < plane { insert(i+row) }
      if i >= plane { insert(i-plane) }
      if i + plane < seen.count { insert(i+plane) }
    }
    throw ResearchFailure.invalidRecord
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
