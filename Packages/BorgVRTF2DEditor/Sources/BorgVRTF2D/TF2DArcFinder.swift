import Foundation
import simd

/// Search normal and radius through the anchor, fitting each end independently
/// along the upper half of the candidate circle.
package struct TF2DArcFinder: Sendable {
  private static let n = TransferFunction2D.resolution
  private static let limit = Float(n - 1)

  private struct Bin {
    let density: Float  // Normalized log density for ridge contrast.
    let count: Float    // Linear voxel count for integration.

    @inline(__always)
    func interpolated(to other: Bin, by t: Float) -> Bin {
      Bin(density: density * (1 - t) + other.density * t, count: count * (1 - t) + other.count * t)
    }
  }

  private let bins: [Bin]
  private let logTotal: Float

  package init?(counts: [UInt64], channel: Int) {
    let area = Self.n * Self.n
    guard (0..<(counts.count / area)).contains(channel) else { return nil }
    let base = channel * area
    let plane = counts[base..<(base + area)]
    guard let peak = plane.max(), peak > 0 else { return nil }
    let logPeak = log1p(Double(peak))
    logTotal = Float(log1p(plane.reduce(0.0) { $0 + Double($1) }))
    bins = plane.map { Bin(density: Float(log1p(Double($0)) / logPeak), count: Float($0)) }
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
    let minLength = max(12, 4 * brush)
    let minRadius = max(4, brush * 1.5)
    let maxRadius = Self.limit * 4
    let quarter = Float.pi / 2
    var best: Candidate?
    func consider(_ angle: Float, _ radius: Float, samples: Int) {
      guard abs(angle) <= quarter, radius >= minRadius, radius <= maxRadius else { return }
      let normal = SIMD2(sin(angle), cos(angle))
      let origin = anchor - normal * radius
      // The baseline, vertical tangents and plot edges bound the search only.
      let extent = acos(simd_clamp(-origin.y / radius, 0, 1))
      let left = max(-extent, asin(simd_clamp(-origin.x / radius, -1, 1)))
      let right = min(extent, asin(simd_clamp((Self.limit - origin.x) / radius, -1, 1)))
      let length = (right - left) * radius
      guard length >= minLength else { return }
      let step = (right - left) / Float(min(samples, Int(length)))
      let lhs = support(origin: origin, radius: radius, brush: brush, normal: normal,
                        extent: angle - left, signedStep: -step)
      let rhs = support(origin: origin, radius: radius, brush: brush, normal: normal,
                        extent: right - angle, signedStep: step)
      let span = lhs.extent + rhs.extent
      let covered = span * radius
      let valid = lhs.valid + rhs.valid
      guard covered >= minLength, Float(valid * 3) * step >= span,
            (lhs.supported + rhs.supported) * 4 >= valid,
            radius * (1 - cos(span / 2)) >= TF2DPrimitive.sizeRange.lowerBound * Self.limit else { return }

      // Sum linear counts over the band before compressing the dynamic range.
      // Even a very dense patch can contribute at most 0.12 vs 0.245 for a ridge.
      let mass = min(1, log1p(lhs.mass + rhs.mass) / logTotal)
      // Reward continued support without letting length alone dominate.
      let score = ((lhs.evidence + rhs.evidence) / Float(valid) + 0.12 * mass)
        * covered / (covered + max(30, 8 * brush))
      guard score > (best?.score ?? 0) else { return }
      best = Candidate(angle: angle, radius: radius, left: angle - lhs.extent,
                       right: angle + rhs.extent, score: score)
    }

    var angleStep = quarter / 20
    var ratio: Float = 1.16
    var r = minRadius
    while r <= maxRadius {
      if Task.isCancelled { return nil }
      for i in -20...20 { consider(Float(i) * angleStep, r, samples: 36) }
      r *= ratio
    }
    // Resolve endpoints at bin spacing for all finalists, not just the winner.
    for samples in [96, 96, Int.max] {
      guard let seed = best, !Task.isCancelled else { return nil }
      angleStep /= 4
      ratio = sqrt(sqrt(ratio))
      best = nil
      for i in -4...4 {
        let radius = seed.radius * pow(ratio, Float(i))
        for j in -4...4 { consider(seed.angle + Float(j) * angleStep, radius, samples: samples) }
      }
    }
    guard let fit = best, !Task.isCancelled else { return nil }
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
  private func sample(_ px: Float, _ py: Float) -> Bin {
    let x = min(Int(px), Self.n - 2), y = min(Int(py), Self.n - 2)
    let u = px - Float(x), v = py - Float(y)
    let i = y * Self.n + x
    let low = bins[i].interpolated(to: bins[i + 1], by: u)
    let high = bins[i + Self.n].interpolated(to: bins[i + Self.n + 1], by: u)
    return low.interpolated(to: high, by: v)
  }

  private struct Side {
    var extent: Float = 0
    var evidence: Float = 0
    var mass: Float = 0
    var valid = 0
    var supported = 0
  }

  /// Pick the best prefix on each side of the anchor in a single pass. Charge a
  /// cost for unsupported stretches, and never bridge a long gap to another ridge.
  private func support(origin: SIMD2<Float>, radius: Float, brush: Float, normal: SIMD2<Float>,
                       extent: Float, signedStep: Float) -> Side {
    let step = abs(signedStep)
    let c = cos(signedStep / 2), s = sin(signedStep / 2)
    var current = Side(), best = Side()
    var bestScore: Float = 0
    var lastHit: Float = 0
    let anchorGap = max(2 * step, 2 * brush / radius)
    let maxGap = max(3 * step, 4 * brush / radius)
    // At least three radial strips, each at most two bins wide.
    let pairs = max(1, Int(ceil((brush - 1) / 2)))
    let stripWidth = 2 * brush / Float(2 * pairs + 1)
    var nx = normal.x * c + normal.y * s, ny = normal.y * c - normal.x * s
    let cosine = c * c - s * s, sine = 2 * c * s
    while current.extent + step * 0.5 <= extent {
      let x = origin.x + radius * nx, y = origin.y + radius * ny
      let dx = nx * stripWidth, dy = ny * stripWidth
      let fx = nx * brush * 1.6, fy = ny * brush * 1.6
      (nx, ny) = (cosine * nx + sine * ny, cosine * ny - sine * nx)
      let width = min(step, extent - current.extent)
      current.extent += width
      let gap = lastHit == 0 ? anchorGap : maxGap
      if current.extent - lastHit > gap + step * 0.5 { break }
      // Never use the black area beyond the histogram as evidence of a ridge.
      guard x >= abs(fx), y >= abs(fy), x + abs(fx) <= Self.limit, y + abs(fy) <= Self.limit else { continue }
      // Integrate counts at strip midpoints. Outer strips follow a longer arc.
      // Give the centerline extra weight only when measuring ridge contrast.
      let mid = sample(x, y)
      var density = 2 * mid.density, mass = mid.count * radius
      for i in 1...pairs {
        let t = Float(i), offset = stripWidth * t
        let outer = sample(x + dx * t, y + dy * t)
        let inner = sample(x - dx * t, y - dy * t)
        density += outer.density + inner.density
        mass += outer.count * (radius + offset) + inner.count * (radius - offset)
      }
      current.mass += mass * stripWidth * width
      let outside = (sample(x + fx, y + fy).density + sample(x - fx, y - fy).density) * 0.5
      let contrast = density / Float(2 * pairs + 2) - outside
      current.evidence += simd_clamp(contrast, -0.10, 0.20)
      current.valid += 1
      if contrast > 0.0125 {
        current.supported += 1
        current.evidence += 0.045
        lastHit = current.extent
        let score = current.evidence - 0.02 * Float(current.valid)
        if score > bestScore { best = current; bestScore = score }
      }
    }
    return best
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
