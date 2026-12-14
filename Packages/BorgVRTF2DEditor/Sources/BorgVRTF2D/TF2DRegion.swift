import Foundation
import simd

/// Selections are temporary masks on the histogram grid. Their contours
/// use the same editable polygon format as hand-drawn shapes.
enum TF2DRegion {
  private static let n = TransferFunction2D.resolution
  private static let scale = Float(n - 1)
  typealias Point = SIMD2<Float>

  private static func bin(_ point: Point) -> Int {
    let p = SIMD2<Int>(simd_clamp(point, .zero, Point(repeating: 1)) * scale + 0.5)
    return p.y * n + p.x
  }

  struct Wand: Sendable {
    private let density: [Float]

    init?(counts: [UInt64], channel: Int) {
      let area = n * n
      guard (0..<(counts.count / area)).contains(channel) else { return nil }
      let start = channel * area
      let values = counts[start..<(start + area)].map { log1p(Float($0)) }
      // Smooth the log density locally without turning empty bins into bridges.
      var smoothed = values
      for i in values.indices where values[i] > 0 {
        let x = i % n, y = i / n
        var sum: Float = 0
        for row in max(0, y-1)...min(n-1, y+1) {
          for col in max(0, x-1)...min(n-1, x+1) {
            let weight: Float = (row == y ? 2 : 1) * (col == x ? 2 : 1)
            sum += weight * values[row * n + col]
          }
        }
        smoothed[i] = sum / 16
      }
      density = smoothed
    }

    /// Grow towards denser neighbours and stop at valleys relative to the seed.
    /// Increasing the tolerance can only grow the connected component.
    func select(at point: Point, tolerance: Float) -> TF2DPrimitive? {
      let seed = bin(point)
      guard density[seed] > 0 else { return nil }
      let threshold = density[seed] * (1 - simd_clamp(tolerance, 0, 1))
      var mask = [Bool](repeating: false, count: density.count)
      _ = flood(from: seed, into: &mask) { density[$0] > 0 && density[$0] >= threshold }
      guard !Task.isCancelled else { return nil }
      return polygon(mask)
    }
  }

  private static func flood(from seed: Int, into mask: inout [Bool], accepts: (Int) -> Bool) -> [Int] {
    var queue = [seed]
    mask[seed] = true
    func visit(_ i: Int) {
      guard !mask[i], accepts(i) else { return }
      mask[i] = true
      queue.append(i)
    }
    var index = 0
    while index < queue.count {
      if index % 256 == 0 && Task.isCancelled { break }
      let i = queue[index]
      if i % n > 0 { visit(i - 1) }
      if i % n < n - 1 { visit(i + 1) }
      if i >= n { visit(i - n) }
      if i < mask.count - n { visit(i + n) }
      index += 1
    }
    return queue
  }

  /// Never interpolate between unrelated exclusions: removing two values
  /// must not erase everything between them. Merge overlapping stamps only.
  static func cutouts(_ points: [Point], radius: Float) -> [TF2DPrimitive] {
    guard !points.isEmpty else { return [] }
    var remaining = [Bool](repeating: false, count: n*n)
    let r = max(1, Int((radius * scale).rounded()))
    for point in points {
      let i = bin(point), x = i % n, y = i / n
      for row in max(0, y-r)...min(n-1, y+r) {
        let w = Int(sqrt(Float(r*r - (row-y)*(row-y))))
        for col in max(0, x-w)...min(n-1, x+w) { remaining[row*n + col] = true }
      }
    }
    var component = [Bool](repeating: false, count: n*n)
    var result: [TF2DPrimitive] = []
    for seed in remaining.indices where remaining[seed] {
      let cells = flood(from: seed, into: &component) { remaining[$0] }
      guard !Task.isCancelled else { return [] }
      if var shape = polygon(component, startingAt: seed) {
        shape.subtract = true
        shape.opacity = 1
        result.append(shape)
        // Keep one over the limit so the editor can reject an oversized selection.
        if result.count > TransferFunction2D.maximumPrimitives { break }
      }
      for i in cells { remaining[i] = false; component[i] = false }
    }
    return result
  }

  /// Follow the sample cloud along its longer axis. The envelope keeps curved
  /// bands narrow and is independent of stroke order. Interpolate unsampled gaps.
  static func stroke(_ points: [Point], radius: Float) -> TF2DPrimitive? {
    guard let first = points.first else { return nil }
    if points.count == 1 {
      return TF2DPrimitive(shape: .ellipse, center: first, size: Point(repeating: 2 * radius),
                          color: [0, 0.9, 1])
    }
    let extent = points.reduce(first, simd_max) - points.reduce(first, simd_min)
    let vertical = extent.y > extent.x
    var low = [Int](repeating: n, count: n)
    var high = [Int](repeating: -1, count: n)
    let r = max(1, Int((radius * scale).rounded()))
    for point in points {
      let i = bin(point)
      let x = vertical ? i / n : i % n, y = vertical ? i % n : i / n
      for u in max(0, x-r)...min(n-1, x+r) {
        let h = Int(sqrt(Float(r*r - (u-x)*(u-x))))
        low[u] = min(low[u], max(0, y-h))
        high[u] = max(high[u], min(n-1, y+h))
      }
    }
    var previous: Int?
    for x in 0..<n where low[x] <= high[x] {
      if let from = previous {
        for u in (from+1)..<x {
          low[u] = (low[from]*(x-u) + low[x]*(u-from)) / (x-from)
          high[u] = (high[from]*(x-u) + high[x]*(u-from)) / (x-from)
        }
      }
      previous = x
    }
    var mask = [Bool](repeating: false, count: n*n)
    for x in 0..<n where low[x] <= high[x] {
      // Join steep segments by at least one edge, never just a corner.
      var bottom = low[x], top = high[x]
      if x > 0 && high[x-1] >= 0 {
        bottom = min(bottom, high[x-1])
        top = max(top, low[x-1])
      }
      for y in bottom...top {
        mask[vertical ? x*n + y : y*n + x] = true
      }
    }
    return polygon(mask)
  }

  private static func polygon(_ mask: [Bool], startingAt seed: Int? = nil) -> TF2DPrimitive? {
    guard let first = seed ?? mask.firstIndex(of: true) else { return nil }
    // Walk cell edges counterclockwise, keeping the filled side on the left.
    // The first occupied row is necessarily on the exterior, not a hole.
    typealias Vertex = SIMD2<Int>
    let start = Vertex(first % n, first / n)
    let east = Vertex(1, 0)
    var p = start, direction = east
    var corners = [Point]()
    func occupied(_ offset: Vertex) -> Bool {
      let cell = p &+ ((offset &- 1) / 2)
      return cell.x >= 0 && cell.y >= 0 && cell.x < n && cell.y < n && mask[cell.y*n + cell.x]
    }
    repeat {
      p &+= direction
      let left = Vertex(-direction.y, direction.x)
      let next = occupied(direction &- left) ? .zero &- left :
        (occupied(direction &+ left) ? direction : left)
      if next != direction { corners.append(Point(p) - 0.5) }
      direction = next
    } while p != start || direction != east
    guard !Task.isCancelled else { return nil }
    var outline = simplified(corners)
    // A one-bin-wide region is just below the editor's minimum shape extent.
    for axis in 0...1 {
      let minValue = outline.map { $0[axis] }.min() ?? 0
      if outline.allSatisfy({ $0[axis] <= minValue + 1 }) {
        for i in outline.indices where outline[i][axis] > minValue { outline[i][axis] += 0.1 }
      }
    }
    guard var shape = TF2DPrimitive.polygon(outline.map { $0 / scale }) else { return nil }
    shape.color = [0, 0.9, 1]
    shape.softness = 0
    return shape
  }

  /// Split the segment with the largest deviation first, so even noisy
  /// boundaries stay within the editable file format's vertex budget.
  private static func simplified(_ points: [Point]) -> [Point] {
    guard points.count > 4 else { return points }
    struct Segment { let start, end, split: Int; let error: Float }
    func segment(_ start: Int, _ end: Int) -> Segment {
      let a = points[start], edge = points[end % points.count] - a
      let length = max(length_squared(edge), 0.0001)
      var split = start, error: Float = 0
      for i in (start+1)..<end {
        let d = points[i] - a
        let distance = length_squared(d - edge * simd_clamp(dot(d, edge) / length, 0, 1))
        if distance > error { split = i; error = distance }
      }
      return Segment(start: start, end: end, split: split, error: error)
    }
    var segments = [segment(0, points.count)]
    while segments.count < TF2DPrimitive.vertexCount.upperBound,
          let index = segments.indices.max(by: { segments[$0].error < segments[$1].error }) {
      let s = segments[index]
      if s.split == s.start || (segments.count >= 4 && s.error <= 0.8 * 0.8) { break }
      segments[index] = segment(s.start, s.split)
      segments.insert(segment(s.split, s.end), at: index + 1)
    }
    return segments.map { points[$0.start] }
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
