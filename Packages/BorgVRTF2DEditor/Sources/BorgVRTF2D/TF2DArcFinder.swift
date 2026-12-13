import Foundation
import simd

/// Fit a downward-facing circular ridge to a single histogram plane. The two
/// search variables are the normal at the anchor and the radius of curvature.
package struct TF2DArcFinder: Sendable {
  private static let n = TransferFunction2D.resolution
  private static let limit = Float(n - 1)
  private let density: [Float]

  package init?(counts: [UInt64], channel: Int) {
    let area = Self.n * Self.n
    guard (0..<(counts.count / area)).contains(channel) else { return nil }
    let base = channel * area
    let values = counts[base..<(base + area)].map { Float(log1p(Double($0))) }
    guard let peak = values.max(), peak > 0 else { return nil }
    density = values.map { $0 / peak }
  }

  private struct Candidate {
    let angle: Float
    let radius: Float
    let left: Float
    let right: Float
    let score: Float
  }

  package func fit(through point: SIMD2<Float>, thickness: Float) -> TF2DPrimitive? {
    guard (0...1).contains(point.x), (0...1).contains(point.y),
          TF2DArc.thicknessRange.contains(thickness) else { return nil }
    let anchor = point * Self.limit
    let brush = thickness * Self.limit / 2
    let minRadius = max(4, brush * 1.5)
    let maxRadius = Self.limit * 4
    let quarter = Float.pi / 2
    var best: Candidate?
    func consider(_ angle: Float, _ radius: Float, samples: Int) {
      guard abs(angle) <= quarter, radius >= minRadius, radius <= maxRadius else { return }
      let origin = anchor - SIMD2(sin(angle), cos(angle)) * radius
      // End at the baseline, a vertical tangent or the horizontal plot boundary.
      let extent = acos(simd_clamp(-origin.y / radius, 0, 1))
      let left = max(-extent, asin(simd_clamp(-origin.x / radius, -1, 1)))
      let right = min(extent, asin(simd_clamp((Self.limit - origin.x) / radius, -1, 1)))
      let length = (right - left) * radius
      guard length >= max(12, 4 * brush) else { return }
      let score = support(origin: origin, radius: radius, brush: brush,
                          left: left, right: right, anchorAngle: angle,
                          samples: min(samples, Int(length)))
      guard score > (best?.score ?? 0) else { return }
      best = Candidate(angle: angle, radius: radius, left: left, right: right, score: score)
    }

    var angleStep = quarter / 20
    var ratio: Float = 1.16
    var r = minRadius
    while r <= maxRadius {
      if Task.isCancelled { return nil }
      for i in -20...20 { consider(Float(i) * angleStep, r, samples: 36) }
      r *= ratio
    }
    for _ in 0..<3 {
      guard let seed = best, !Task.isCancelled else { return nil }
      angleStep /= 4
      ratio = sqrt(sqrt(ratio))
      best = nil
      for i in -4...4 {
        let radius = seed.radius * pow(ratio, Float(i))
        for j in -4...4 { consider(seed.angle + Float(j) * angleStep, radius, samples: 96) }
      }
    }
    guard let fit = best else { return nil }
    let half = (fit.right - fit.left) / 2
    let mid = (fit.left + fit.right) / 2
    let rise = fit.radius * (1 - max(0, cos(half)))
    let origin = anchor - SIMD2(sin(fit.angle), cos(fit.angle)) * fit.radius
    let center = origin + SIMD2(sin(mid), cos(mid)) * (fit.radius - rise / 2)
    let shape = TF2DPrimitive(shape: .arc, center: center / Self.limit,
                              size: SIMD2(2 * fit.radius * sin(half), rise) / Self.limit,
                              rotation: -mid, thickness: thickness, color: SIMD3(0, 0.9, 1))
    return shape.valid ? shape : nil
  }

  @inline(__always)
  private func sample(_ px: Float, _ py: Float) -> Float {
    let x = min(Int(px), Self.n - 2), y = min(Int(py), Self.n - 2)
    let u = px - Float(x), v = py - Float(y)
    let i = y * Self.n + x
    let low = density[i] * (1 - u) + density[i + 1] * u
    let high = density[i + Self.n] * (1 - u) + density[i + Self.n + 1] * u
    return low * (1 - v) + high * v
  }

  /// Compare the band with its two flanks along the local normal. Clipping
  /// contrast and rewarding continuity keeps isolated peaks from winning.
  private func support(origin: SIMD2<Float>, radius: Float, brush: Float, left: Float,
                       right: Float, anchorAngle: Float, samples: Int) -> Float {
    let step = (right - left) / Float(samples)
    let c = cos(step), s = sin(step)
    var nx = sin(left + step / 2), ny = cos(left + step / 2)
    var sum: Float = 0
    var valid = 0, supported = 0
    var nearAnchor = false
    for i in 0..<samples {
      let x = origin.x + radius * nx, y = origin.y + radius * ny
      let dx = nx * brush, dy = ny * brush
      (nx, ny) = (c * nx + s * ny, c * ny - s * nx)
      // Never use the black area beyond the histogram as evidence of a ridge.
      let mx = abs(dx) * 1.6, my = abs(dy) * 1.6
      guard x >= mx, y >= my, x + mx <= Self.limit, y + my <= Self.limit else { continue }
      let middle = (2 * sample(x, y) + sample(x + dx * 0.5, y + dy * 0.5)
                    + sample(x - dx * 0.5, y - dy * 0.5)) * 0.25
      let outside = (sample(x + dx * 1.6, y + dy * 1.6) + sample(x - dx * 1.6, y - dy * 1.6)) * 0.5
      let contrast = middle - outside
      sum += simd_clamp(contrast, -0.10, 0.20)
      valid += 1
      if contrast > 0.025 {
        supported += 1
        let distance = abs(left + (Float(i) + 0.5) * step - anchorAngle)
        if distance <= max(2 * step, 2 * brush / radius) { nearAnchor = true }
      }
    }
    guard nearAnchor, valid >= samples / 3, supported * 4 >= valid else { return 0 }
    let length = (right - left) * radius
    return (sum + Float(supported) * 0.045) / Float(valid) * min(1, length / max(30, 8 * brush))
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
