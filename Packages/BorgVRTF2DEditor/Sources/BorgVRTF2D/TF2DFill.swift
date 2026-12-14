import Foundation
import simd

/// A snapshot at the resolution of the 2D lookup table. Never retain a link to
/// a dataset or a file: editing a fill must not edit the source transfer function.
package struct TF2DCurve: Equatable, Codable, Sendable {
  package enum Mapping: String, Codable, Sendable { case local, global }
  package var mapping: Mapping
  package var samples: [SIMD4<UInt8>]

  package init(samples: [SIMD4<UInt8>], mapping: Mapping) {
    self.mapping = mapping
    let n = TransferFunction2D.resolution
    if samples.count == n || samples.isEmpty {
      self.samples = samples
    } else {
      self.samples = (0..<n).map { i in
        let position = Double(i) * Double(samples.count - 1) / Double(n - 1)
        let low = Int(position), high = min(low + 1, samples.count - 1)
        let value = simd_mix(SIMD4<Float>(samples[low]), SIMD4<Float>(samples[high]),
                             SIMD4(repeating: Float(position - Double(low))))
        return SIMD4<UInt8>(value.rounded(.toNearestOrAwayFromZero))
      }
    }
  }
}

extension TF2DPrimitive {
  package enum FillMode { case solid, linear, curve }

  package var fillMode: FillMode {
    get { curve != nil ? .curve : (gradient ? .linear : .solid) }
    set {
      guard newValue != fillMode else { return }
      if newValue == .curve {
        let n = TransferFunction2D.resolution
        let samples = (0..<n).map { i -> SIMD4<UInt8> in
          let t = gradient ? Float(i) / Float(n - 1) : 0
          let rgb = color + (endColor - color) * t
          return SIMD4<UInt8>((SIMD4(rgb, 1) * 255).rounded(.toNearestOrAwayFromZero))
        }
        curve = TF2DCurve(samples: samples, mapping: .local)
      } else {
        curve = nil
      }
      gradient = newValue == .linear
    }
  }

  package static func fullRange(samples: [SIMD4<UInt8>]) -> Self {
    Self(shape: .rectangle, size: SIMD2(repeating: 1),
         curve: TF2DCurve(samples: samples, mapping: .global), opacity: 1, softness: 0)
  }
}

extension TransferFunction2D {
  /// Project the selected region onto the fill axis, independently of opacity.
  package static func fillHistogram(_ counts: [UInt64]?, channel: Int, shape: TF2DPrimitive) -> [UInt64]? {
    let n = resolution, area = n * n
    guard let counts, (0..<(counts.count / area)).contains(channel) else { return nil }
    let base = channel * area
    var bins = [UInt64](repeating: 0, count: n)
    rasterize(shape) { i, u in
      let index = Int((u * Float(n - 1)).rounded(.toNearestOrAwayFromZero))
      let sum = bins[index].addingReportingOverflow(counts[base + i])
      bins[index] = sum.overflow ? .max : sum.partialValue
    }
    return bins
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
