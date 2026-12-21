import Foundation

struct ResearchEntry: Codable, Identifiable, Sendable {
  enum Kind: String, Codable, Sendable { case observation, interpretation, question, measurement, comparison, withdrawal }
  enum Link: String, Codable, Sendable { case uses, supports, disputes }
  let id: UUID
  let created: Date
  let author: String
  let source: ResearchSource
  let kind: Kind
  let text: String
  var pair: ResearchPair?
  var view: Data?
  var question: ResearchQuestion?
  var run: ResearchRun?
  var comparison: ResearchComparison?
  var dependencies: [UUID: Link] = [:]
  var replaces: UUID?
  var modelVisible = false
  var session: UUID?
  struct Provenance: Codable, Sendable {
    let software: String
    let models: [String]
    let packageSHA256: String
    var parameters: Data?
  }
  var provenance: Provenance?

  var synopsis: String {
    guard let q = question, let measurement = run?.measurement else { return text }
    let series = zip(q.thresholds, measurement.outcomes(for: q)).map { "\($0):\($1)" }.joined(separator: ", ")
    return "\(q.label) · \(q.procedure) · \(q.bright ? ">=" : "<=") [\(series)] · ROI \(measurement.origin) + \(measurement.size)"
  }
}

// Append-only, topological order. A competing interpretation is a different
// entry, not a vote. Replacing a premise invalidates only its descendants.
struct ResearchLedger: Codable, Sendable {
  private(set) var entries = [ResearchEntry]()
  private var sharing: [UUID: Bool]?

  func shared(_ entry: ResearchEntry) -> Bool { sharing?[entry.id] ?? entry.modelVisible }

  mutating func setShared(_ id: UUID, _ allowed: Bool) throws {
    guard active.contains(where: { $0.id == id }) else { throw ResearchFailure.stale }
    if sharing == nil { sharing = [:] }
    sharing?[id] = allowed
  }

  var active: [ResearchEntry] {
    var obsolete = Set(entries.compactMap(\.replaces))
    return entries.filter { e in
      if e.kind == .withdrawal || obsolete.contains(e.id) || e.dependencies.keys.contains(where: obsolete.contains) {
        obsolete.insert(e.id)
        return false
      }
      return true
    }
  }

  mutating func record(_ e: ResearchEntry) throws {
    let current = active
    guard !entries.contains(where: { $0.id == e.id }), !e.author.isEmpty,
          !e.text.isEmpty, e.text.utf8.count <= 4096,
          e.dependencies.keys.allSatisfy({ id in current.contains { $0.id == id } }),
          e.kind != .withdrawal || e.replaces != nil else { throw ResearchFailure.invalidRecord }
    if let id = e.replaces {
      guard let old = current.first(where: { $0.id == id }), old.source == e.source,
            old.kind == e.kind || e.kind == .withdrawal else { throw ResearchFailure.stale }
      if let q = old.question, e.kind == .question {
        guard e.question?.id == q.id, e.question?.revision == q.revision + 1 else { throw ResearchFailure.stale }
      }
    }
    try e.pair?.validate()
    try e.question?.validate()
    if e.kind == .measurement {
      guard let run = e.run, let q = e.question, let pair = e.pair,
            run.mapping.source == e.source, run.mapping.points == pair, run.question == q,
            current.contains(where: { $0.kind == .question && $0.question == q && $0.pair == pair &&
              $0.source == e.source && e.dependencies[$0.id] == .uses }) else { throw ResearchFailure.invalidRecord }
    }
    if e.kind == .question && (e.question == nil || e.pair == nil) { throw ResearchFailure.invalidRecord }
    var next = self
    next.entries.append(e)
    guard e.kind == .withdrawal || next.active.last?.id == e.id else { throw ResearchFailure.conflict }
    self = next
  }

  // Explicit opt-in; a privately captured note or view must never leak to a model.
  var modelContext: [[String: String]] {
    active.reversed().filter(shared).prefix(6).map {
      ["type": $0.kind.rawValue, "evidence": String($0.synopsis.prefix(400)), "id": $0.id.uuidString]
    }
  }
}

struct ResearchRun: Codable, Identifiable, Equatable, Sendable {
  enum Status: String, Codable, Sendable { case completed, unavailable, failed, cancelled }
  let id: UUID
  let started: Date
  let duration: Double
  let question: ResearchQuestion
  let mapping: ResearchMapping
  let status: Status
  let measurement: ResearchMeasurement?
  let reason: String?
  var reusedFrom: UUID?

  var verdict: ResearchVerdict? { measurement?.verdict(for: question) }

  static func execute(question: ResearchQuestion, mapping: ResearchMapping, previous: [Self] = [],
                      load: () throws -> ResearchWindow,
                      cancelled: () throws -> Void = { try Task.checkCancellation() }) -> Self {
    let started = Date()
    func finish(_ status: Status, _ measure: ResearchMeasurement?, reason: String? = nil, reuse: UUID? = nil) -> Self {
      .init(id: UUID(), started: started, duration: Date().timeIntervalSince(started), question: question,
            mapping: mapping, status: status, measurement: measure, reason: reason, reusedFrom: reuse)
    }
    do {
      try question.validate()
      try mapping.points.validate()
      guard !mapping.confirmedBy.isEmpty, mapping.revision > 0 else { throw ResearchFailure.invalidRecord }
      try cancelled()
      // Thresholds classify a previously measured critical value. Direction,
      // domain, correspondence and data identity are part of the measurement.
      if let hit = previous.last(where: {
        $0.status == .completed && $0.measurement != nil && $0.mapping == mapping &&
        $0.question.procedure == question.procedure && $0.question.padding == question.padding &&
        $0.question.bright == question.bright
      }) {
        return finish(.completed, hit.measurement, reuse: hit.reusedFrom ?? hit.id)
      }
      let m = try ResearchProcedure.measure(load(), pair: mapping.points, question: question, cancelled: cancelled)
      try cancelled()
      return finish(.completed, m)
    } catch is CancellationError {
      return finish(.cancelled, nil)
    } catch let failure as ResearchFailure {
      return finish(.unavailable, nil, reason: failure.rawValue)
    } catch {
      return finish(.failed, nil, reason: error.localizedDescription)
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
