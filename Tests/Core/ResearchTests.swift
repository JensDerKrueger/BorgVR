import Foundation

@main
struct ResearchTests {
  static func rejects(_ f: () throws -> Void) {
    do { try f(); fatalError("Expected failure") } catch {}
  }

  static func main() throws {
    let dir = URL(fileURLWithPath: CommandLine.arguments[1])
    var q = ResearchQuestion(id: UUID(), label: "Connection A to B?", bright: true,
                             thresholds: [0.2,0.5,0.8], padding: 1, subscription: true)
    let pair = ResearchPair(a: .init(0,0,0), b: .init(1,0,0))
    let source = ResearchSource(dataset: UUID().uuidString)
    let mapping = ResearchMapping(source: source, points: pair, confirmedBy: "observer")
    // A brighter detour wins over a weak direct link. No diagonal or
    // wraparound edge may connect the ends of the first row.
    let window = ResearchWindow(origin: [0,0,0], size: [3,2,1],
      values: [65535,0,65535,65535,32768,65535], dimensions: [3,2,1])
    let run = ResearchRun.execute(question: q, mapping: mapping) { window }
    precondition(run.measurement?.criticalValue == 32768 && run.verdict == .inconclusive)
    q.thresholds = [0.5]
    let reuse = ResearchRun.execute(question: q, mapping: mapping, previous: [run]) { fatalError() }
    precondition(reuse.verdict == .supported && reuse.reusedFrom == run.id)
    q.bright = false
    let dark = ResearchRun.execute(question: q, mapping: mapping, previous: [run]) { window }
    precondition(dark.verdict == .contradicted && dark.reusedFrom == nil)
    let stopped = ResearchRun.execute(question: q, mapping: mapping, load: { fatalError() },
                                      cancelled: { throw CancellationError() })
    precondition(stopped.status == .cancelled && stopped.verdict == nil)
    rejects { _ = try ResearchProcedure.bounds([1000,1000,1000], pair: .init(a: .zero,b: .one), question: q) }
    rejects { _ = try ResearchProcedure.bounds([1,1,1], pair: .init(a: .zero,b: .init(1,2,3)), question: q) }

    var ledger = ResearchLedger()
    let observation = ResearchEntry(id: UUID(), created: Date(), author: "first", source: source,
                                    kind: .observation, text: "private")
    try ledger.record(observation)
    precondition(ledger.modelContext.isEmpty)
    var claim = ResearchEntry(id: UUID(), created: Date(), author: "second", source: source,
                               kind: .interpretation, text: "claim", dependencies: [observation.id: .supports],
                               modelVisible: true)
    try ledger.record(claim)
    claim = .init(id: UUID(), created: Date(), author: "third", source: source, kind: .interpretation,
                  text: "disagreement", dependencies: [claim.id: .disputes])
    try ledger.record(claim)
    precondition(ledger.active.count == 3 && ledger.modelContext.count == 1)
    try ledger.record(.init(id: UUID(), created: Date(), author: "first", source: source, kind: .observation,
                            text: "corrected", replaces: observation.id))
    precondition(ledger.active.count == 1 && ledger.modelContext.isEmpty && ledger.entries.count == 4)
    rejects { try ledger.record(observation) }

    let fm = FileManager.default
    let coordinator = dir.appendingPathComponent("coordinator")
    let peers = ["north", "south", "absent"]
    func exchange(_ site: String) -> URL { dir.appendingPathComponent("exchange-\(site)") }
    func work(_ site: String) -> URL { dir.appendingPathComponent("work-\(site)") }
    for folder in [coordinator] + peers.prefix(2).flatMap({ [exchange($0),work($0)] }) {
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let config = ResearchNode.Coordinator(question: q, peers: Dictionary(uniqueKeysWithValues:
      peers.map { ($0, exchange($0).path) }))
    try ResearchNode.write(config, coordinator.appendingPathComponent("coordinator.json"))
    try ResearchNode.coordinate(coordinator)
    func sample(_ name: String, _ specimen: String, revision: Int = 1) throws -> ResearchNode.Policy.Case {
      let file = URL(fileURLWithPath: name).path
      let m = try BORGVRMetaData(filename: file)
      let s = ResearchSource(dataset: m.uniqueID, specimen: specimen)
      let p = ResearchPair(a: .init(0.42,0.48,0.49), b: .init(0.57,0.52,0.51))
      let dims = [m.width,m.height,m.depth]
      let box = try ResearchProcedure.bounds(dims, pair: p, question: q)
      let values = try BorgVRScalarWindow.read(url: URL(fileURLWithPath: file), dataset: s.dataset, dimensions: dims, box: box)
      print("\(name) \(s.dataset) \(dims) ROI \(values.count), range \(values.min()!)...\(values.max()!)")
      return .init(file: file, mapping: .init(source: s, points: p, confirmedBy: "operator", revision: revision))
    }
    let one = try sample("c60_32.data","A")
    let two = try sample("head_32.data","B")
    let catalog = dir.appendingPathComponent("catalog")
    try fm.createDirectory(at: catalog, withIntermediateDirectories: false)
    for (name, fixture) in [("a",one), ("b",one), ("c",two)] {
      try fm.copyItem(at: URL(fileURLWithPath: fixture.file), to: catalog.appendingPathComponent(name+".data"))
    }
    try ResearchNode.write(ResearchInventory.Policy(directory: catalog.path, budgetPerScan: 2),
                           dir.appendingPathComponent("inventory.json"))
    try ResearchInventory.scan(dir)
    try ResearchInventory.scan(dir)
    let candidates = try ResearchJSON.read(ResearchInventory.Inbox.self, dir.appendingPathComponent("candidates.json"))
    precondition(candidates.candidates.count == 2 && candidates.pending == 0)
    func evaluate(_ site: String, _ cases: [ResearchNode.Policy.Case], withdraw: Bool = false) throws {
      let policy = ResearchNode.Policy(site: site, exchange: exchange(site).path, approved: q,
                                       cases: cases, budget: 4, withdraw: withdraw)
      try ResearchNode.write(policy, work(site).appendingPathComponent("site.json"))
      try ResearchNode.work(work(site))
    }
    try evaluate("north", [one])
    try evaluate("south", [one, two])
    func collect() throws -> ResearchComparison {
      try ResearchNode.coordinate(coordinator)
      return try ResearchJSON.read(ResearchComparison.self, ResearchNode.path(coordinator,q,"inbox"))
    }
    var inbox = try collect()
    precondition(inbox.summary.replicas == 1 && inbox.summary.specimens.count == 2 && inbox.pending == ["absent"])
    try evaluate("south", [one,two])
    let repeated = try collect()
    precondition(repeated == inbox)
    let stale = inbox.reports.first { $0.site == "south" }!
    try evaluate("south", [one,try sample("head_32.data","B",revision: 2)])
    inbox = try collect()
    rejects { try inbox.receive(stale) }
    var control = ResearchComparison(question: q)
    let unknown = ResearchReport.Result(source: source, mappingRevision: 1, run: UUID(),
                                        status: .completed, criticalValue: 0, verdict: .supported)
    let unavailable = ResearchReport.Result(source: .init(dataset: UUID().uuidString), mappingRevision: 1,
                                            run: UUID(), status: .unavailable, criticalValue: nil, verdict: nil)
    try control.receive(.init(site: "test", question: q, generation: 1, withdrawn: false,
                              results: [unknown, unavailable]))
    precondition(control.summary.unknownOrigin == 1 && control.summary.notMeasured == 1 &&
                 control.summary.specimens.isEmpty)
    let conflict = ResearchReport.Result(source: .init(dataset: source.dataset, specimen: "A"), mappingRevision: 2,
                                        run: UUID(), status: .completed, criticalValue: 65535, verdict: .contradicted)
    try control.receive(.init(site: "other", question: q, generation: 1, withdrawn: false, results: [conflict]))
    precondition(control.summary.specimens["A"] == .inconclusive && control.summary.disputed == 1)
    control.pending = ["other"]
    precondition(control.summary.specimens.isEmpty)
    try evaluate("south", [], withdraw: true)
    inbox = try collect()
    precondition(inbox.summary.specimens.count == 1 && inbox.summary.replicas == 0)
    try ResearchNode.write(ResearchNode.Coordinator(question: q, peers: config.peers, cancelled: true),
                           coordinator.appendingPathComponent("coordinator.json"))
    try ResearchNode.coordinate(coordinator)
    try ResearchNode.work(work("north"))
    inbox = try collect()
    precondition(inbox.summary.specimens.isEmpty)
    print("Research controls passed")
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
