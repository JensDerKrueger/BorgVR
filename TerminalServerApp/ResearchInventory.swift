import Foundation

// Local catalog discovery is deliberately separate from release to a peer.
// A similar intensity distribution is a retrieval cue, never a path result.
enum ResearchInventory {
  struct Policy: Codable {
    let directory: String
    let budgetPerScan: Int
    var reference: String?
    var minimumSimilarity: Double?
  }

  struct Stamp: Codable, Equatable {
    let size: Int
    let modified: Double
  }

  struct Profile: Codable, Equatable {
    let stamp: Stamp
    let dataset: String
    let dimensions: [Int]
    let spacingMeters: [Float]
    let description: String
    let scalarBits: Int?
    let histogram: [UInt64]?
  }

  struct Candidate: Codable, Equatable {
    let dataset: String
    let description: String
    let similarity: Double?
  }

  struct Inbox: Codable, Equatable {
    let reference: String?
    let candidates: [Candidate]
    let missingHistogram: Int
    let pending: Int
  }

  static func stamp(_ url: URL) throws -> Stamp {
    let attrs = try url.resourceValues(forKeys: [.fileSizeKey,.contentModificationDateKey,.isRegularFileKey,.isSymbolicLinkKey])
    guard attrs.isRegularFile == true, attrs.isSymbolicLink != true, let size = attrs.fileSize,
          let date = attrs.contentModificationDate else { throw ResearchFailure.invalidRecord }
    return Stamp(size: size, modified: date.timeIntervalSince1970)
  }

  static func profile(_ url: URL, stamp before: Stamp) throws -> Profile {
    let meta = try BORGVRMetaData(filename: url.path)
    let scalar = meta.componentType == .unsignedInteger && meta.componentCount == 1 && [1,2].contains(meta.bytesPerComponent)
    let bins = scalar ? meta.histogram?.binnedCounts(channel: 0, valueBins: 64, gradientBins: 1) : nil
    guard try stamp(url) == before else { throw ResearchFailure.stale }
    return .init(stamp: before, dataset: meta.uniqueID, dimensions: [meta.width,meta.height,meta.depth],
                 spacingMeters: [meta.voxelSpacingX,meta.voxelSpacingY,meta.voxelSpacingZ],
                 description: String(meta.datasetDescription.prefix(320)), scalarBits: scalar ? meta.bytesPerComponent*8 : nil,
                 histogram: bins)
  }

  static func scan(_ root: URL) throws {
    let policy = try ResearchJSON.read(Policy.self, root.appendingPathComponent("inventory.json"))
    let directory = URL(fileURLWithPath: policy.directory, isDirectory: true)
    let minimum = policy.minimumSimilarity ?? 0
    guard (1...256).contains(policy.budgetPerScan), (0...1).contains(minimum) else { throw ResearchFailure.invalidRecord }
    let cache = root.appendingPathComponent("profiles.json")
    let fm = FileManager.default
    let old = fm.fileExists(atPath: cache.path)
      ? try ResearchJSON.read([String: Profile].self, cache, limit: 32_000_000) : [:]
    let urls = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
      .filter { $0.pathExtension.lowercased() == "data" }.sorted { $0.path < $1.path }
    var profiles = [String: Profile]()
    var remaining = policy.budgetPerScan
    for url in urls {
      do {
        let fingerprint = try stamp(url)
        if let hit = old[url.path], hit.stamp == fingerprint {
          profiles[url.path] = hit
        } else if remaining > 0 {
          profiles[url.path] = try profile(url, stamp: fingerprint)
          remaining -= 1
        }
      } catch {
        fputs("Unindexed: \(url.lastPathComponent) (\(error.localizedDescription))\n", stderr)
      }
    }
    guard try ResearchJSON.encode(profiles).count <= 32_000_000 else { throw ResearchFailure.budget }
    try ResearchNode.write(profiles, cache)
    let unique = Dictionary(profiles.keys.sorted().compactMap { path in
      profiles[path].map { ($0.dataset, $0) }
    }, uniquingKeysWith: { first,_ in first })
    let reference = policy.reference.flatMap { unique[$0] }
    var candidates = [Candidate]()
    var unknown = 0
    for entry in unique.values where entry.dataset != policy.reference && entry.scalarBits != nil {
      var score: Double?
      if policy.reference != nil {
        guard let a = reference?.histogram, let b = entry.histogram else { unknown += 1; continue }
        let sa = a.reduce(0.0) { $0 + Double($1) }, sb = b.reduce(0.0) { $0 + Double($1) }
        guard sa > 0, sb > 0 else { unknown += 1; continue }
        let overlap = zip(a,b).reduce(0.0) { $0 + min(Double($1.0)/sa,Double($1.1)/sb) }
        guard overlap >= minimum else { continue }
        score = overlap
      }
      candidates.append(.init(dataset: entry.dataset, description: entry.description, similarity: score))
    }
    candidates.sort {
      $0.similarity == $1.similarity ? $0.dataset < $1.dataset : ($0.similarity ?? 0) > ($1.similarity ?? 0)
    }
    let inbox = Inbox(reference: policy.reference, candidates: candidates, missingHistogram: unknown,
                      pending: urls.count - profiles.count)
    try ResearchNode.write(inbox, root.appendingPathComponent("candidates.json"))
    print("Indexed \(unique.count) volumes; candidates: \(candidates.count), pending: \(inbox.pending), missing histogram: \(unknown)")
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
