import Foundation

public enum TF1DYScale: String {
  case linear, logarithmic

  public static let preferenceKey = "tf1d.logScaleY"

  // Four octaves keep the first byte step near 2% of the plot height.
  private static let octaves: Float = 4
  private static let gain = exp2(octaves) - 1

  func height(for value: Float) -> Float {
    self == .linear ? value : log2(1 + Self.gain * value) / Self.octaves
  }

  func value(at height: Float) -> Float {
    let h = min(1, max(0, height))
    return self == .linear ? h : (exp2(Self.octaves * h) - 1) / Self.gain
  }

  func moving(_ value: Float, by delta: Float) -> Float {
    delta == 0 ? value : self.value(at: height(for: value) + delta)
  }
}

extension TF1DBand {
  func positioned(at point: CGPoint, in plot: CGSize, yScale: TF1DYScale) -> Self {
    var band = positioned(at: point.x, width: plot.width)
    band.opacity = yScale.value(at: Float(1 - point.y / max(1, plot.height)))
    return band
  }
}

/// Editor-only RGBA selection. The data channel is selected by the host.
public protocol TF1DChannels {
  var red: Bool { get set }
  var green: Bool { get set }
  var blue: Bool { get set }
  var opacity: Bool { get set }
}

extension TF1DChannels {
  var indices: [Int] {
    let enabled = [red, green, blue, opacity]
    return enabled.indices.filter { enabled[$0] }
  }
}

public struct TF1DRamp {
  public let start: Float
  public let shift: Float
  public let channels: [Int]

  static func drag(by translation: CGSize, in size: CGSize, channels: [Int]) -> [Self] {
    let start = Float(translation.width / max(size.width, 1))
    let shift = Float(translation.height / max(size.height, 1))
    let colors = channels.filter { $0 != 3 }
    var ramps: [Self] = []
    if !colors.isEmpty {
      ramps.append(Self(start: start, shift: shift, channels: colors))
    }
    // RGB may invert. Keep opacity monotonic to avoid visibility churn.
    if channels.contains(3) {
      ramps.append(Self(start: start, shift: abs(shift), channels: [3]))
    }
    return ramps
  }
}

struct TF1DStroke {
  private var previous: SIMD2<Float>?

  /// Anchor the ramp at the two pointer positions and extend each end flat.
  static func ramp(_ samples: inout [SIMD4<UInt8>], from start: CGPoint, to end: CGPoint,
                   in size: CGSize, channels: [Int]) {
    guard samples.count > 1, size.width > 0, size.height > 0 else { return }
    let left = start.x <= end.x ? start : end
    let right = start.x <= end.x ? end : start
    let width = max(right.x - left.x, size.width / CGFloat(samples.count - 1))
    let selected = channels.isEmpty ? [3] : channels
    for i in samples.indices {
      let x = CGFloat(i) / CGFloat(samples.count - 1) * size.width
      let t = min(1, max(0, (x - left.x) / width))
      let y = left.y + t * (right.y - left.y)
      let value = UInt8(clamping: Int((255 * (1 - y / size.height)).rounded()))
      for component in selected { samples[i][component] = value }
    }
  }

  static func smooth(_ samples: inout [SIMD4<UInt8>], channels: [Int]) {
    guard samples.count > 2 else { return }
    let source = samples
    for component in channels.isEmpty ? [3] : channels {
      for i in 1..<(source.count - 1) {
        let neighbors = Int(source[i - 1][component]) + Int(source[i + 1][component])
        samples[i][component] = UInt8((neighbors + 2 * Int(source[i][component]) + 2) / 4)
      }
    }
  }

  // Commit one segment per input event, not one renderer update per sample.
  mutating func paint(_ samples: inout [SIMD4<UInt8>], at point: CGPoint, in size: CGSize,
                      channels: [Int], yScale: TF1DYScale = .linear) {
    guard !samples.isEmpty, size.width > 0, size.height > 0 else { return }
    let end = SIMD2(Float(min(1, max(0, point.x / size.width))),
                    Float(min(1, max(0, 1 - point.y / size.height))))
    let start = previous ?? end
    let selected = channels.isEmpty ? [3] : channels
    let last = samples.count - 1
    func index(_ x: Float) -> Int { Int((x * Float(last)).rounded()) }
    let steps = previous == nil ? 0 : max(abs(index(end.x) - index(start.x)), 1)
    for step in 0...steps {
      let p = start + (end - start) * (Float(step) / Float(max(1, steps)))
      let center = index(p.x)
      let value = UInt8(clamping: Int((yScale.value(at: p.y) * 255).rounded()))
      for i in max(0, center - 1)...min(last, center + 1) {
        for component in selected { samples[i][component] = value }
      }
    }
    previous = end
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
