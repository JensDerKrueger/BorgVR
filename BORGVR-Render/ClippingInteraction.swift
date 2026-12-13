/// Keeps gesture travel through zero without applying a clipping plane there.
struct ClippingInteraction {
  static let deadZone: Float = 0.015
  private var travel = SIMD3<Float>(repeating: 0)
  private var previous = SIMD3<Float>(repeating: .nan)

  static func translation(start: Float, delta: Float, limit: Float = 0.99) -> Float {
    let travel = rawTranslation(start) + delta
    let magnitude = max(0, abs(travel) - deadZone)
    return min(limit, magnitude) * (travel < 0 ? -1 : 1)
  }

  static func translation(start: SIMD3<Float>, delta: SIMD3<Float>, limit: Float = 0.99) -> SIMD3<Float> {
    SIMD3(translation(start: start.x, delta: delta.x, limit: limit),
          translation(start: start.y, delta: delta.y, limit: limit),
          translation(start: start.z, delta: delta.z, limit: limit))
  }

  mutating func move(axis: Int, delta: Float, current: Float, limit: Float = 0.98) -> Float {
    if previous[axis] != current { travel[axis] = Self.rawTranslation(current) }
    travel[axis] = min(limit + Self.deadZone, max(-limit - Self.deadZone, travel[axis] + delta))
    previous[axis] = Self.translation(start: 0, delta: travel[axis], limit: limit)
    return previous[axis]
  }

  private static func rawTranslation(_ value: Float) -> Float {
    value == 0 ? 0 : value + (value < 0 ? -deadZone : deadZone)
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
