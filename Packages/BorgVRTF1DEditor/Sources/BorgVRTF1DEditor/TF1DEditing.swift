import Foundation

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

  // Commit one segment per input event, not one renderer update per sample.
  mutating func paint(_ samples: inout [SIMD4<UInt8>], at point: CGPoint, in size: CGSize,
                      channels: [Int]) {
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
      let value = UInt8(clamping: Int((p.y * 255).rounded()))
      for i in max(0, center - 1)...min(last, center + 1) {
        for component in selected { samples[i][component] = value }
      }
    }
    previous = end
  }
}
