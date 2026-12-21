import Foundation
import Darwin

// One private working directory per investigation and role. Exchange folders
// are provisioned out of band, not created on potentially unmounted volumes.
enum ResearchNode {
  struct Coordinator: Codable {
    let question: ResearchQuestion
    let peers: [String: String]
    var cancelled: Bool?
  }

  struct Policy: Codable {
    struct Case: Codable {
      let file: String
      let mapping: ResearchMapping
    }
    let site: String
    let exchange: String
    let approved: ResearchQuestion
    let cases: [Case]
    let budget: Int
    var withdraw: Bool?
  }

  struct State: Codable {
    var runs = [ResearchRun]()
    var report: ResearchReport?
  }

  static func write<T: Encodable>(_ value: T, _ url: URL) throws {
    let data = try ResearchJSON.encode(value)
    if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
       attributes[.type] as? FileAttributeType == .typeRegular,
       attributes[.size] as? Int == data.count, (try? Data(contentsOf: url)) == data { return }
    try data.write(to: url, options: .atomic)
  }

  static func path(_ dir: URL, _ q: ResearchQuestion, _ suffix: String) -> URL {
    dir.appendingPathComponent("\(q.id.uuidString)-\(q.revision)-\(suffix).json")
  }

  static func coordinate(_ root: URL) throws {
    let config = try ResearchJSON.read(Coordinator.self, root.appendingPathComponent("coordinator.json"))
    let q = config.question
    try q.validate()
    guard (1...64).contains(config.peers.count), Set(config.peers.values).count == config.peers.count else {
      throw ResearchFailure.invalidRecord
    }
    let job = ResearchDispatch(question: q, cancelled: config.cancelled == true)
    let request = path(root, q, "dispatch")
    let fm = FileManager.default
    if fm.fileExists(atPath: request.path) {
      let old = try ResearchJSON.read(ResearchDispatch.self, request)
      guard old.question == q, !old.cancelled || job.cancelled else { throw ResearchFailure.stale }
    }
    try write(job, request)
    let inbox = path(root, q, "inbox")
    var current = ResearchComparison(question: q)
    if fm.fileExists(atPath: inbox.path) {
      current = try ResearchJSON.read(ResearchComparison.self, inbox, limit: 32_000_000)
      guard current.question == q else { throw ResearchFailure.stale }
    }
    current.reports.removeAll { config.peers[$0.site] == nil }
    current.pending = config.peers.keys.sorted()
    for site in current.pending {
      let dir = URL(fileURLWithPath: config.peers[site]!)
      do {
        try write(job, path(dir, q, "dispatch"))
        let response = path(dir, q, "report")
        guard fm.fileExists(atPath: response.path) else { continue }
        let report = try ResearchJSON.read(ResearchReport.self, response)
        guard site == report.site else { throw ResearchFailure.invalidRecord }
        try current.receive(report)
      } catch {
        fputs("Pending: \(site): \(error.localizedDescription)\n", stderr)
      }
    }
    try write(current, inbox)
    try write(current.summary, path(root, q, "summary"))
    print("Sites pending: \(current.pending.count), known specimens: \(current.summary.specimens.count)")
  }

  static func work(_ root: URL) throws {
    let config = root.appendingPathComponent("site.json")
    let policy = try ResearchJSON.read(Policy.self, config)
    let q = policy.approved
    try q.validate()
    let exchange = URL(fileURLWithPath: policy.exchange)
    let request = path(exchange, q, "dispatch")
    let response = path(exchange, q, "report")
    let journal = path(root, q, "private")
    let fm = FileManager.default
    guard policy.cases.count <= 256, (1...256).contains(policy.budget),
          Set(policy.cases.map { $0.mapping.source.dataset.lowercased() }).count == policy.cases.count
    else { throw ResearchFailure.invalidRecord }
    var state = State()
    if fm.fileExists(atPath: journal.path) {
      state = try ResearchJSON.read(State.self, journal, limit: 32_000_000)
      guard state.runs.allSatisfy({ $0.question == q }) else { throw ResearchFailure.stale }
    }
    func publish(_ rows: [ResearchReport.Result], withdraw: Bool = false) throws {
      let old = state.report
      guard old?.withdrawn != true || withdraw else { throw ResearchFailure.stale }
      if old?.results != rows || old?.withdrawn != withdraw {
        let next = ResearchReport(site: policy.site, question: q, generation: (old?.generation ?? 0)+1,
                                  withdrawn: withdraw, results: rows)
        try next.validate(for: q)
        state.report = next
        try write(state, journal)
      }
      if let report = state.report { try write(report, response) }
    }
    if policy.withdraw == true { try publish([], withdraw: true); return }
    let job = try ResearchJSON.read(ResearchDispatch.self, request)
    guard job.question == q else { throw ResearchFailure.stale }
    if job.cancelled { try publish([], withdraw: true); return }
    let frozen = try ResearchJSON.encode(policy)
    var lastCheck: ContinuousClock.Instant?
    func check() throws {
      try Task.checkCancellation()
      if let lastCheck, lastCheck.duration(to: .now) < .milliseconds(100) { return }
      try checkPolicy()
    }
    func checkPolicy() throws {
      guard (try? ResearchJSON.read(ResearchDispatch.self, request)) == job,
            let policyNow = try? ResearchJSON.read(Policy.self, config),
            (try? ResearchJSON.encode(policyNow)) == frozen else { throw CancellationError() }
      lastCheck = .now
    }
    if let report = state.report, !q.subscription {
      guard !report.withdrawn else { throw ResearchFailure.stale }
      try write(report, response)
      return
    }
    var rows = [ResearchReport.Result]()
    for item in policy.cases {
      try checkPolicy()
      let mapping = item.mapping
      guard mapping.source.revision == nil, UUID(uuidString: mapping.source.dataset) != nil,
            !mapping.confirmedBy.isEmpty, mapping.revision > 0 else { throw ResearchFailure.invalidRecord }
      try mapping.points.validate()
      let last = state.runs.last { $0.mapping.source.dataset == mapping.source.dataset }
      let run: ResearchRun
      if let last, last.mapping == mapping {
        run = last
      } else {
        guard mapping.revision > (last?.mapping.revision ?? 0) else { throw ResearchFailure.stale }
        guard state.runs.count < policy.budget else { throw ResearchFailure.budget }
        // A subscription can pick up a missing file on the next scan.
        if q.subscription && !fm.fileExists(atPath: item.file) { continue }
        run = ResearchRun.execute(question: q, mapping: mapping, load: {
          let url = URL(fileURLWithPath: item.file)
          let before = try ResearchInventory.stamp(url)
          let metadata = try BORGVRMetaData(filename: item.file)
          guard metadata.uniqueID == mapping.source.dataset else { throw ResearchFailure.stale }
          guard metadata.componentType == .unsignedInteger, metadata.componentCount == 1,
                [1,2].contains(metadata.bytesPerComponent) else { throw ResearchFailure.unsupported }
          let dims = [metadata.width, metadata.height, metadata.depth]
          let box = try ResearchProcedure.bounds(dims, pair: mapping.points, question: q)
          let values = try BorgVRScalarWindow.read(url: url, dataset: metadata.uniqueID,
                                                  dimensions: dims, box: box, cancelled: check)
          guard try ResearchInventory.stamp(url) == before else { throw ResearchFailure.stale }
          return .init(origin: box.map(\.lowerBound), size: box.map(\.count), values: values, dimensions: dims)
        }, cancelled: check)
        try checkPolicy()
        state.runs.append(run)
        try write(state, journal)
      }
      rows.append(.init(source: mapping.source, mappingRevision: mapping.revision, run: run.id,
                        status: run.status, criticalValue: run.measurement?.criticalValue, verdict: run.verdict))
    }
    try checkPolicy()
    try publish(rows)
    print("Released \(rows.count) results; \(state.runs.count)/\(policy.budget) runs.")
  }

  static func run(_ arguments: [String]) throws {
    guard arguments.count == 2 || (arguments.count == 3 && arguments.last == "--watch"),
          ["site", "coordinate", "inventory"].contains(arguments[0]) else { throw ResearchFailure.invalidRecord }
    let root = URL(fileURLWithPath: arguments[1], isDirectory: true)
    let lock = open(root.appendingPathComponent(".research.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    guard lock >= 0 else { throw ResearchFailure.invalidRecord }
    defer { close(lock) }
    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw ResearchFailure.conflict }
    let watch = arguments.count == 3
    repeat {
      do {
        switch arguments[0] {
          case "inventory": try ResearchInventory.scan(root)
          case "site": try work(root)
          default: try coordinate(root)
        }
      } catch {
        if !watch { throw error }
        fputs("Research: \(error)\n", stderr)
      }
      if watch { sleep(10) }
    } while watch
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
