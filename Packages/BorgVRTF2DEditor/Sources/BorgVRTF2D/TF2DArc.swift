import Foundation
import simd

/// A minor circular arc, swept with a disk. Distances are isotropic in histogram
/// coordinates, independent of the canvas aspect ratio and zoom.
package struct TF2DArc: Sendable {
  package static let thicknessRange: ClosedRange<Float> = (2 / 255)...0.4
  package let size: SIMD2<Float>
  package let thickness: Float

  private var halfChord: Float { size.x * 0.5 }
  private var rise: Float { size.y }
  private var radius: Float { (halfChord * halfChord + rise * rise) / (2 * rise) }
  private var halfAngle: Float { 2 * atan2(rise, halfChord) }

  package var valid: Bool {
    rise <= halfChord && Self.thicknessRange.contains(thickness) && thickness < 2 * radius
  }

  package var maxThickness: Float { min(Self.thicknessRange.upperBound, (2 * radius).nextDown) }

  func inset(_ p: SIMD2<Float>) -> Float {
    let x = abs(p.x - 0.5) * size.x
    let y = p.y * rise
    let below = radius - rise
    let distance: Float
    if x * below <= halfChord * (y + below) {
      distance = abs(length(SIMD2(x, y + below)) - radius)
    } else {
      distance = length(SIMD2(x - halfChord, y))
    }
    return 1 - 2 * distance / thickness
  }

  /// Points relative to the centerline's bounding box, including rounded ends.
  package func outline(scale: Float = 1) -> [SIMD2<Float>] {
    let a = halfAngle, r = radius, brush = thickness * 0.5 * scale
    let origin = SIMD2(halfChord, rise - r)
    func radial(_ angle: Float) -> SIMD2<Float> { SIMD2(sin(angle), cos(angle)) }
    var points: [SIMD2<Float>] = []
    func segment(_ center: SIMD2<Float>, _ radius: Float, _ start: Float, _ end: Float, _ count: Int) {
      for i in 0...count {
        let angle = start + (end - start) * Float(i) / Float(count)
        points.append((center + radial(angle) * radius) / size)
      }
    }
    segment(origin, r + brush, -a, a, 96)
    segment(origin + r * radial(a), brush, a, a + .pi, 20)
    segment(origin, r - brush, a, -a, 96)
    segment(origin + r * radial(-a), brush, .pi - a, 2 * .pi - a, 20)
    return points
  }
}

extension TF2DPrimitive {
  package var arc: TF2DArc? {
    guard shape == .arc, let thickness else { return nil }
    return TF2DArc(size: size, thickness: thickness)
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
