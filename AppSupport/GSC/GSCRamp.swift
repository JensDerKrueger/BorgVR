struct GSCRamp: Sendable {
  enum Shape: String, Sendable { case band, smoothstep }

  let shape: Shape
  let low: Double
  let high: Double
  private let lower: Float
  private let upper: Float

  init?(_ shape: Shape, low: Double, high: Double) {
    guard (0...1).contains(low), high > low, Float(high) > Float(low),
          high <= (shape == .band ? 1 : 1.25) else { return nil }
    self.shape = shape
    self.low = low
    self.high = high
    lower = Float(low)
    upper = Float(high)
  }

  func alpha(at value: Float) -> Float {
    switch shape {
      case .band: return value >= lower && (value < upper || upper == 1 && value == 1) ? 1 : 0
      case .smoothstep:
        guard value > lower else { return 0 }
        if value >= upper { return 1 }
        let t = (value - lower) / (upper - lower)
        return t * t * (3 - 2 * t)
    }
  }

  func samples(count: Int, rainbow: Bool, tint: SIMD3<UInt8>? = nil) -> [SIMD4<UInt8>] {
    guard count >= 2 else { return [] }
    return (0..<count).map { index in
      let x = Double(index) / Double(count - 1)
      let opacity = UInt8((alpha(at: Float(x)) * 255).rounded())
      func ramp(_ value: UInt8) -> UInt8 { UInt8((UInt16(value) * UInt16(opacity) + 127) / 255) }
      if let tint { return SIMD4(ramp(tint.x), ramp(tint.y), ramp(tint.z), opacity) }
      var sample = SIMD4<UInt8>(repeating: opacity)
      if rainbow {
        let hue = 4 * (1 - x), sector = Int(hue)
        let f = UInt8((255 * (hue - Double(sector))).rounded())
        switch sector {
          case 0: (sample.x, sample.y, sample.z) = (255, f, 0)
          case 1: (sample.x, sample.y, sample.z) = (255 - f, 255, 0)
          case 2: (sample.x, sample.y, sample.z) = (0, 255, f)
          case 3: (sample.x, sample.y, sample.z) = (0, 255 - f, 255)
          default: (sample.x, sample.y, sample.z) = (0, 0, 255)
        }
        if shape == .smoothstep {
          (sample.x, sample.y, sample.z) = (ramp(sample.x), ramp(sample.y), ramp(sample.z))
        }
      }
      return sample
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
