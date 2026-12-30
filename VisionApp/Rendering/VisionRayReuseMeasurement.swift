import Foundation
import simd

/// A counterfactual measurement only. No matrices or ray data are returned to Metal.
struct VisionRayReuseMeasurement<Scene: Equatable & Sendable>: Sendable {
  private struct Series: Sendable {
    let pixels: Float
    var reference: [SIMD2<Float>] = []
    var reused = 0
    var afterMiss = 0
    var length = 0
    var longest = 0

    mutating func record(_ positions: [SIMD2<Float>], restart: Bool, previousMiss: Bool) {
      // Compare to the start of this sequence, not to the immediately preceding frame.
      if !restart, reference.count == positions.count,
         positions.indices.allSatisfy({ simd_distance_squared(positions[$0], reference[$0]) <= pixels * pixels }) {
        reused += 1
        if previousMiss { afterMiss += 1 }
        length += 1
      } else {
        reference = positions
        length = 1
      }
      longest = max(longest, length)
    }
  }

  private var series = [Float(0.1), 0.25, 0.5, 1, 2].map { Series(pixels: $0) }
  private var previousScene: Scene?
  private var previousViewports: [SIMD4<Float>] = []
  private var previousMiss = false
  private var previousTime: TimeInterval?
  private(set) var frames = 0
  private(set) var skipped = 0
  private var restarts = 0
  private var misses = 0

  mutating func skip() {
    skipped += 1
    previousTime = nil
    previousScene = nil
    previousMiss = false
  }

  /// Each viewport is (originX, originY, width, height) in logical pixels, before foveation.
  mutating func record(scene: Scene, matrices: [simd_float4x4], viewports: [SIMD4<Float>],
                       low: SIMD3<Float>, high: SIMD3<Float>, time: TimeInterval, missing: Bool) {
    guard !matrices.isEmpty, matrices.count == viewports.count,
          all(low .< high) else { return skip() }
    var positions: [SIMD2<Float>] = []
    positions.reserveCapacity(8 * matrices.count)
    for (matrix, viewport) in zip(matrices, viewports) {
      guard viewport.z > 0, viewport.w > 0 else { return skip() }
      for i in 0..<8 {
        let p = SIMD4<Float>(i & 1 == 0 ? low.x : high.x, i & 2 == 0 ? low.y : high.y,
                             i & 4 == 0 ? low.z : high.z, 1)
        let q = matrix * p
        guard q.w.isFinite, q.w > 0 else { return skip() }
        let xy = SIMD2(q.x, -q.y) / q.w * SIMD2(viewport.z, viewport.w) * 0.5
        guard xy.x.isFinite, xy.y.isFinite else { return skip() }
        positions.append(xy)
      }
    }
    let gap = previousTime.map { time - $0 > 0.1 || time <= $0 } ?? true
    let restart = gap || previousScene != scene || previousViewports != viewports
    if frames > 0 && restart { restarts += 1 }
    for index in series.indices {
      series[index].record(positions, restart: restart, previousMiss: previousMiss)
    }
    frames += 1
    if missing { misses += 1 }
    previousScene = scene
    previousViewports = viewports
    previousTime = time
    previousMiss = missing
  }

  struct Result: Sendable {
    let pixels: Float
    let reused: Int
    let afterMiss: Int
    let mean: Double
    let longest: Int
  }

  var results: [Result] {
    series.map {
      Result(pixels: $0.pixels, reused: $0.reused, afterMiss: $0.afterMiss,
             mean: Double(frames) / Double(max(1, frames - $0.reused)), longest: $0.longest)
    }
  }

  var report: String {
    var lines = ["Ray reuse: frames=\(frames) skipped=\(skipped) resets=\(restarts) missing=\(misses)"]
    guard frames > 0 else { return lines[0] }
    for row in results {
      let pct = 100 * Double(row.reused) / Double(frames)
      lines.append(String(format: "%.2f px: %.2f%% (%d/%d), mean=%.2f max=%d afterMiss=%d",
                          row.pixels, pct, row.reused, frames, row.mean, row.longest, row.afterMiss))
    }
    return lines.joined(separator: "\n")
  }
}
