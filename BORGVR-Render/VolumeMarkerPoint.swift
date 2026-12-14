import simd

struct VolumeMarkerPoint: Equatable, Codable, Sendable {
  var position: SIMD3<Float>
  var radius: Float
}

enum VolumeMarkerGeometry: Equatable, Sendable {
  case sphere(VolumeMarkerPoint)
  case stroke([VolumeMarkerPoint])
}

enum VolumeMarkerKind: UInt8, Sendable {
  case sphere = 1
  case stroke = 2
}

enum VolumeMarkerRadius {
  static let sphereDefault: Float = 0.01
  static let sphereMinimum: Float = 0.005
  static let sphereMaximum: Float = 1

  static let strokeDefault: Float = 0.002
  static let strokeMinimum: Float = 0.0002
  static let strokeMaximum: Float = 0.25

  static let sphereRange = sphereMinimum...sphereMaximum
  static let strokeRange = strokeMinimum...strokeMaximum

  static func defaultValue(for kind: VolumeMarkerKind) -> Float {
    kind == .sphere ? sphereDefault : strokeDefault
  }

  static func range(for kind: VolumeMarkerKind) -> ClosedRange<Float> {
    kind == .sphere ? sphereRange : strokeRange
  }

  static func clamp(_ value: Float, for kind: VolumeMarkerKind) -> Float {
    let limits = range(for: kind)
    return min(limits.upperBound, max(limits.lowerBound, value))
  }

  static func pressureAdjustedStrokeRadius(
    maximumRadius: Float,
    pressure: Float
  ) -> Float {
    let maximumRadius = clamp(maximumRadius, for: .stroke)
    let pressure = min(1, max(0, pressure))
    return clamp(maximumRadius * (0.5 + 0.5 * pressure), for: .stroke)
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
