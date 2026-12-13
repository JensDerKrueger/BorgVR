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

  /// One pair of outward-rounded gradient bins per brick and scalar channel, including all LoDs.
  /// Work on the stored voxels, so downsampling, border extension and the atlas agree.
  static func gradientBounds(_ m: BORGVRMetaData, source: BORGVRDatasetProtocol,
                             checkCancellation: () throws -> Void = {}) throws -> Data {
    guard m.channelInterpretation == .independentChannels, !m.brickMetadata.isEmpty else { return Data() }
    let bytes = try m.voxelBrickByteCount()
    let count = m.brickMetadata.count, width = m.componentCount * 2
    let workers = min(count, ProcessInfo.processInfo.activeProcessorCount, max(1, (128 << 20) / bytes))
    let error = Reduction(0)
    var bounds = Data(count: width * count)
    try bounds.withUnsafeMutableBytes { raw in
      let out = raw.bindMemory(to: UInt8.self)
      DispatchQueue.concurrentPerform(iterations: workers) { worker in
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: bytes)
        defer { scratch.deallocate() }
        do {
          for index in stride(from: worker, to: count, by: workers) {
            try checkCancellation()
            if error.lock.withLock({ error.failure != nil }) { return }
            let brick = m.brickMetadata[index]
            if brick.componentRanges.allSatisfy({ $0.minimum == $0.maximum }) { continue }
            try source.getBrick(index: index, outputBuffer: scratch)
            gradientBounds(scratch, metadata: m, into: out.baseAddress! + index * width)
          }
        } catch let failure {
          error.lock.withLock { error.failure = failure }
        }
      }
      if let failure = error.failure { throw failure }
    }
    return bounds
  }

  static func gradientBounds(_ bytes: UnsafeRawPointer, metadata m: BORGVRMetaData,
                             into output: UnsafeMutablePointer<UInt8>) {
    let n = m.brickSize, channels = m.componentCount
    guard n > 2 else {
      for c in 0..<channels { output[2*c] = 0; output[2*c+1] = 255 }
      return
    }
    let row = n * channels, slice = row * n
    // Include the one-voxel interpolation halo. With less than two overlap voxels
    // the renderer cannot rely on local central differences at every brick face.
    let inset = min(n / 2, max(1, m.overlap - 1))
    func scan(_ sample: (Int) -> Double) {
      for c in 0..<channels {
        let range = m.componentRanges[c]
        let span = range.maximum - (m.componentType == .unsignedInteger ? 0 : range.minimum)
        var low = SIMD3<Double>(repeating: .infinity), high = -low
        var maxSquared = 0.0
        for z in inset..<(n-inset) {
          for y in inset..<(n-inset) {
            var i = z * slice + y * row + inset * channels + c
            for _ in inset..<(n-inset) {
              let dx = sample(i + channels) - sample(i - channels)
              let dy = sample(i + row) - sample(i - row)
              let dz = sample(i + slice) - sample(i - slice)
              low.x = min(low.x, dx); low.y = min(low.y, dy); low.z = min(low.z, dz)
              high.x = max(high.x, dx); high.y = max(high.y, dy); high.z = max(high.z, dz)
              maxSquared = max(maxSquared, dx*dx + dy*dy + dz*dz)
              i += channels
            }
          }
        }
        // Trilinear sampling interpolates vectors before computing their length.
        // The distance from the origin to the component box is a safe lower bound;
        // the smallest voxel magnitude alone would incorrectly exclude cancellations.
        let dx = max(0, low.x, -high.x), dy = max(0, low.y, -high.y), dz = max(0, low.z, -high.z)
        func bin(_ squared: Double, _ rounding: FloatingPointRoundingRule) -> UInt8 {
          let scaled = sqrt(squared) / span * (255 / sqrt(3.0))
          return UInt8(min(255, max(0, scaled.rounded(rounding))))
        }
        if !span.isFinite || !maxSquared.isFinite {
          output[2*c] = 0; output[2*c+1] = 255
        } else if span <= 0 {
          output[2*c] = 0; output[2*c+1] = 0
        } else {
          output[2*c] = bin(dx*dx + dy*dy + dz*dz, .down)
          output[2*c+1] = bin(maxSquared, .up)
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
      default: preconditionFailure("Unvalidated gradient component type")
    }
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

  /// Off the UI thread: getBrick can decompress data or initiate a remote request.
  @concurrent
  static func sample(at position: SIMD3<Float>, channel: Int, in source: BORGVRDatasetProtocol) async -> SIMD2<Float>? {
    let revision = source.contentRevision
    for attempt in 0...40 {
      guard !Task.isCancelled else { return nil }
      do {
        let point = try bin(at: position, channel: channel, in: source)
        return revision == source.contentRevision ? point : nil
      } catch BORGVRDataError.brickNotYetAvailable where attempt < 40 {
        try? await Task.sleep(for: .milliseconds(100))
      } catch { return nil }
    }
    return nil
  }

  /// Pick the LoD 0 voxel at an interaction-depth hit. Use exactly the histogram's
  /// channel ranges, central differences and boundary handling, including edited halos.
  static func bin(at position: SIMD3<Float>, channel: Int, in source: BORGVRDatasetProtocol) throws -> SIMD2<Float>? {
    let m = source.getMetadata()
    guard m.supportsHistogram, (0..<m.componentCount).contains(channel),
          !m.levelMetadata.isEmpty, (0..<3).allSatisfy({ (0...1).contains(position[$0]) }) else { return nil }
    let extent = SIMD3(m.width, m.height, m.depth)
    var voxel = SIMD3<Int>.zero
    for axis in 0..<3 {
      voxel[axis] = min(extent[axis] - 1, Int(position[axis] * Float(extent[axis])))
    }
    let brick = voxel / (m.brickSize - 2 * m.overlap)
    let grid = m.levelMetadata[0].totalBricks
    let id = brick.x + grid.x * (brick.y + grid.y * brick.z)
    var scratch = [UInt8]()
    var result: SIMD2<Float>?
    try withBrick(id, source, m, &scratch, transform: nil) { bytes, tile in
      let offset = voxel &- tile.origin
      let first = tile.first + offset.x + offset.y * tile.row + offset.z * tile.slice
      let single = Tile(origin: voxel, size: SIMD3(repeating: 1), row: tile.row, slice: tile.slice, first: first)
      forEachBin(bytes, single, extent, m) { c, value, gradient in
        if c == channel { result = SIMD2(Float(value), Float(gradient)) / 255 }
      }
    }
    return result
  }

  private static func accumulateBrick(_ id: Int, _ source: BORGVRDatasetProtocol, _ m: BORGVRMetaData,
                                      _ scratch: inout [UInt8], _ counts: inout [UInt64],
                                      transform: ((Int, UnsafeMutablePointer<UInt8>) throws -> Void)? = nil) throws {
    try withBrick(id, source, m, &scratch, transform: transform) { bytes, tile in
      accumulate(bytes, tile, SIMD3(m.width, m.height, m.depth), m, &counts)
    }
  }

  private static func withBrick(_ id: Int, _ source: BORGVRDatasetProtocol, _ m: BORGVRMetaData,
                                _ scratch: inout [UInt8],
                                transform: ((Int, UnsafeMutablePointer<UInt8>) throws -> Void)?,
                                visit: (UnsafeRawPointer, Tile) -> Void) throws {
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
        visit(buffer, tile)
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
        visit(start, Tile(origin: origin, size: size, row: p, slice: p*p, first: 0))
      }
    }
  }

  private static func accumulate(_ bytes: UnsafeRawPointer, _ tile: Tile, _ extent: SIMD3<Int>,
                                 _ m: BORGVRMetaData, _ counts: inout [UInt64]) {
    forEachBin(bytes, tile, extent, m) { c, value, gradient in
      counts[c * BorgVRHistogram2D.planeSize + BorgVRHistogram2D.resolution * gradient + value] &+= 1
    }
  }

  @inline(__always)
  private static func forEachBin(_ bytes: UnsafeRawPointer, _ tile: Tile, _ extent: SIMD3<Int>,
                                 _ m: BORGVRMetaData, visit: (Int, Int, Int) -> Void) {
    let channels = m.componentCount
    func scan(_ sample: (Int) -> Double) {
      for c in 0..<channels {
        let range = m.componentRanges[c]
        // Match TransferFunction1D.updateRanges and reserve zero for erased voxels.
        let lower = m.componentType == .unsignedInteger ? 0 : range.minimum
        let span = range.maximum - lower
        let scale = span > 0 ? 255 / span : 0
        let gradientScale = scale / sqrt(3)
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
              visit(c, value, gradient)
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
