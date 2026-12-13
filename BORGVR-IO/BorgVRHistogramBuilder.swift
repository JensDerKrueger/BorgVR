import Foundation

/// One reduction over LoD 0. Workers own their counters; no atomics in the voxel loop.
enum BorgVRHistogramBuilder {
  private final class Reduction: @unchecked Sendable {
    let lock = NSLock()
    var counts: [UInt64]
    var failure: Error?
    init(_ count: Int) { counts = Array(repeating: 0, count: count) }
  }

  private struct Tile {
    let origin: SIMD3<Int>
    let size: SIMD3<Int>
    let row: Int
    let slice: Int
    let first: Int
  }

  /// The raw pointer, when supplied, refers to the validated input mapping and is
  /// borrowed only until concurrentPerform returns.
  static func compute(_ m: BORGVRMetaData, raw: UnsafeRawPointer? = nil,
                      source: BORGVRDatasetProtocol? = nil,
                      checkCancellation: () throws -> Void = {}) throws -> BorgVRHistogram2D? {
    guard m.supportsHistogram else { return nil }
    let dimensions = SIMD3(m.width, m.height, m.depth)
    let jobs = raw == nil ? brickCount(m) : m.depth
    let count = BorgVRHistogram2D.planeSize * m.componentCount
    let workBytes = count * 8 + (raw == nil ? try m.voxelBrickByteCount() : 0)
    let workers = min(jobs, ProcessInfo.processInfo.activeProcessorCount, max(1, (64 << 20) / workBytes))
    let result = Reduction(count)
    DispatchQueue.concurrentPerform(iterations: workers) { worker in
      do {
        var local = [UInt64](repeating: 0, count: count)
        var scratch = [UInt8]()
        for i in stride(from: worker, to: jobs, by: workers) {
          try checkCancellation()
          if result.lock.withLock({ result.failure != nil }) { return }
          if let raw {
            let tile = Tile(origin: SIMD3(0, 0, i), size: SIMD3(m.width, m.height, 1),
                            row: m.width, slice: m.width * m.height, first: i * m.width * m.height)
            accumulate(raw, tile, dimensions, m, &local)
          } else if let source {
            try accumulateBrick(i, source, m, &scratch, &local)
          } else {
            throw BORGVRError.other("Missing histogram source.")
          }
        }
        result.lock.withLock {
          for i in local.indices { result.counts[i] &+= local[i] }
        }
      } catch {
        result.lock.withLock { result.failure = error }
      }
    }
    if let failure = result.failure { throw failure }
    return try BorgVRHistogram2D(counts: result.counts, metadata: m)
  }

  static func brickCount(_ m: BORGVRMetaData) -> Int {
    let grid = m.levelMetadata[0].totalBricks
    return grid.x * grid.y * grid.z
  }

  /// For mask changes only the touched tiles and their derivative halo need revisiting.
  static func updating(_ histogram: BorgVRHistogram2D, original: BORGVRDatasetProtocol,
                       ids: Set<Int>, previous: ((Int, UnsafeMutablePointer<UInt8>) throws -> Void)?,
                       current: @escaping (Int, UnsafeMutablePointer<UInt8>) throws -> Void,
                       checkCancellation: () throws -> Void) throws -> BorgVRHistogram2D {
    let m = original.getMetadata()
    let grid = m.levelMetadata[0].totalBricks
    var tiles = ids.filter { $0 >= 0 && $0 < brickCount(m) }
    if m.overlap == 0 {
      for id in tiles {
        for (step, extent) in [(1, grid.x), (grid.x, grid.y), (grid.x * grid.y, grid.z)] {
          if (id / step) % extent > 0 { tiles.insert(id - step) }
          if (id / step) % extent + 1 < extent { tiles.insert(id + step) }
        }
      }
    }
    var old = [UInt64](repeating: 0, count: histogram.counts.count)
    var new = old, scratch = [UInt8]()
    for id in tiles.sorted() {
      try checkCancellation()
      try accumulateBrick(id, original, m, &scratch, &old, transform: previous)
      try accumulateBrick(id, original, m, &scratch, &new, transform: current)
    }
    for i in new.indices {
      guard old[i] <= histogram.counts[i] else { throw BORGVRError.other("Histogram revision mismatch.") }
      new[i] += histogram.counts[i] - old[i]
    }
    return try BorgVRHistogram2D(counts: new, metadata: m)
  }

  private static func accumulateBrick(_ id: Int, _ source: BORGVRDatasetProtocol, _ m: BORGVRMetaData,
                                      _ scratch: inout [UInt8], _ counts: inout [UInt64],
                                      transform: ((Int, UnsafeMutablePointer<UInt8>) throws -> Void)? = nil) throws {
    let b = m.brickSize, stride = b - 2 * m.overlap
    let grid = m.levelMetadata[0].totalBricks
    let origin = SIMD3(id % grid.x, id / grid.x % grid.y, id / (grid.x * grid.y)) &* stride
    let extent = SIMD3(m.width, m.height, m.depth)
    let size = SIMD3(min(stride, m.width - origin.x), min(stride, m.height - origin.y), min(stride, m.depth - origin.z))
    let length = try m.voxelBrickByteCount()
    if scratch.isEmpty { scratch = [UInt8](repeating: 0, count: length) }
    try scratch.withUnsafeMutableBufferPointer { bytes in
      let buffer = bytes.baseAddress!
      func load(_ index: Int) throws {
        try source.getBrick(index: index, outputBuffer: buffer)
        try transform?(index, buffer)
      }
      try load(id)
      if m.overlap > 0 {
        let tile = Tile(origin: origin, size: size, row: b, slice: b*b, first: m.overlap * (1 + b + b*b))
        accumulate(buffer, tile, extent, m, &counts)
        return
      }
      // Legacy zero-overlap datasets need the six adjacent faces for central differences.
      let p = b + 2, width = m.bytesPerComponent * m.componentCount
      var padded = [UInt8](repeating: 0, count: p*p*p*width)
      try padded.withUnsafeMutableBytes { destination in
        let start = destination.baseAddress!.advanced(by: (1 + p + p*p) * width)
        for z in 0..<size.z { for y in 0..<size.y {
          memcpy(start + (z*p*p + y*p)*width, buffer + (z*b*b + y*b)*width, size.x*width)
        } }
        let steps = [1, grid.x, grid.x * grid.y]
        for axis in 0..<3 {
          let u = (axis + 1) % 3, v = (axis + 2) % 3
          for side in [-1, 1] {
            if side < 0 ? origin[axis] == 0 : origin[axis] + size[axis] == extent[axis] { continue }
            try load(id + side * steps[axis])
            for j in 0..<size[v] { for i in 0..<size[u] {
              var point = SIMD3<Int>.zero
              point[u] = i; point[v] = j
              point[axis] = side < 0 ? b - 1 : 0
              let from = point.x + b * (point.y + b * point.z)
              point[axis] = side < 0 ? -1 : b
              let to = point.x + p * (point.y + p * point.z)
              memcpy(start + to * width, buffer + from * width, width)
            } }
          }
        }
        accumulate(start, Tile(origin: origin, size: size, row: p, slice: p*p, first: 0), extent, m, &counts)
      }
    }
  }

  private static func accumulate(_ bytes: UnsafeRawPointer, _ tile: Tile, _ extent: SIMD3<Int>,
                                 _ m: BORGVRMetaData, _ counts: inout [UInt64]) {
    let channels = m.componentCount
    func scan(_ sample: (Int) -> Double) {
      for c in 0..<channels {
        let range = m.componentRanges[c]
        // Match TransferFunction1D.updateRanges and reserve zero for erased voxels.
        let lower = m.componentType == .unsignedInteger ? 0 : range.minimum
        let span = range.maximum - lower
        let scale = span > 0 ? 255 / span : 0
        let gradientScale = scale / sqrt(3)
        let base = c * BorgVRHistogram2D.planeSize
        for z in 0..<tile.size.z {
          let dz0 = tile.origin.z + z == 0 ? 0 : tile.slice * channels
          let dz1 = tile.origin.z + z + 1 == extent.z ? 0 : tile.slice * channels
          for y in 0..<tile.size.y {
            let dy0 = tile.origin.y + y == 0 ? 0 : tile.row * channels
            let dy1 = tile.origin.y + y + 1 == extent.y ? 0 : tile.row * channels
            var i = (tile.first + z * tile.slice + y * tile.row) * channels + c
            for x in 0..<tile.size.x {
              let dx = sample(i + (tile.origin.x + x + 1 == extent.x ? 0 : channels))
                - sample(i - (tile.origin.x + x == 0 ? 0 : channels))
              let dy = sample(i + dy1) - sample(i - dy0)
              let dz = sample(i + dz1) - sample(i - dz0)
              let magnitude = sqrt(dx*dx + dy*dy + dz*dz)
              let value = Int(min(255, max(0, (sample(i) - lower) * scale + 0.5)))
              let gradient = Int(min(255, max(0, magnitude * gradientScale + 0.5)))
              counts[base + BorgVRHistogram2D.resolution * gradient + value] &+= 1
              i += channels
            }
          }
        }
      }
    }
    switch (m.componentType, m.bytesPerComponent) {
      case (.unsignedInteger, 1): scan { Double(bytes.load(fromByteOffset: $0, as: UInt8.self)) }
      case (.unsignedInteger, 2): scan { Double(bytes.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self)) }
      case (.unsignedInteger, 4): scan { Double(bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
      case (.signedInteger, 1): scan { Double(bytes.load(fromByteOffset: $0, as: Int8.self)) }
      case (.signedInteger, 2): scan { Double(bytes.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
      case (.signedInteger, 4): scan { Double(bytes.loadUnaligned(fromByteOffset: $0 * 4, as: Int32.self)) }
      case (.floatingPoint, 4): scan { Double(bytes.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self)) }
      case (.floatingPoint, 8): scan { bytes.loadUnaligned(fromByteOffset: $0 * 8, as: Double.self) }
      default: preconditionFailure("Unvalidated histogram component type")
    }
  }
}
