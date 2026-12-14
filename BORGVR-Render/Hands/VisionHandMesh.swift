import simd

enum HandDisplayMode {
  case mesh, system, hidden

  static let defaultMode: Self = .mesh

  /// Never suppress system hands just because the user requested meshes.
  func usesSystemHands(trackingActive: Bool) -> Bool {
    self == .system || (self == .mesh && !trackingActive)
  }
}

/// Joint positions in meters, in tracking space or relative to a shared volume.
struct VisionHandPose: Sendable {
  enum Side: Sendable { case left, right }

  struct Finger: Sendable {
    let knuckle, proximal, distal, tip: SIMD3<Float>

    init(_ knuckle: SIMD3<Float>, _ proximal: SIMD3<Float>, _ distal: SIMD3<Float>, _ tip: SIMD3<Float>) {
      self.knuckle = knuckle
      self.proximal = proximal
      self.distal = distal
      self.tip = tip
    }

    var isValid: Bool {
      let lengths = SIMD3(distance(knuckle, proximal), distance(proximal, distal), distance(distal, tip))
      return lengths.x.isFinite && lengths.y.isFinite && lengths.z.isFinite &&
        lengths.min() > 0.001 && lengths.max() < 0.15
    }
  }

  let side: Side
  let wrist: SIMD3<Float>
  let thumb, index, middle, ring, little: Finger
}

/// Six closed, overlapping surfaces. The palm follows the knuckles, and each
/// finger carries a cross section along its joints without twisting at bends.
struct VisionHandMesh {
  private(set) var positions: [SIMD3<Float>] = []
  private(set) var normals: [SIMD3<Float>] = []
  private(set) var indices: [UInt16] = []

  private static let circle: [SIMD2<Float>] = (0..<12).map { i in
    let angle = Float(i) * .pi / 6
    return SIMD2(cos(angle), sin(angle))
  }

  mutating func update(_ hand: VisionHandPose) -> Bool {
    positions.removeAll(keepingCapacity: true)
    normals.removeAll(keepingCapacity: true)
    let span = hand.little.knuckle - hand.index.knuckle
    let width = length(span)
    let center = (hand.index.knuckle + hand.middle.knuckle + hand.ring.knuckle + hand.little.knuckle) * 0.25
    let palm = center - hand.wrist
    let normal = cross(palm, span)
    guard (0.025...0.13).contains(width), (0.03...0.18).contains(length(palm)),
          length(normal) > 0.0001, hand.thumb.isValid, hand.index.isValid,
          hand.middle.isValid, hand.ring.isValid, hand.little.isValid else { return false }

    let across = span / width
    let up = normalize(normal)
    let forward = cross(across, up)
    let scale = simd_clamp(width, 0.042, 0.080)
    let buildTopology = indices.isEmpty
    vertex(hand.wrist - forward * (0.12 * scale), -forward)
    func palmCenter(_ t: Float) -> SIMD3<Float> { hand.wrist + palm * t }
    // Rounded wrist, widening palm and a domed edge between the fingers.
    for section in Self.palmSections {
      let c = palmCenter(section.x)
      for p in Self.circle {
        let side = across * p.x
        let height = up * p.y
        let position = c + (side * section.y + height * section.z) * scale
        vertex(position, normalize(side * section.z + height * section.y + forward * section.w))
      }
    }
    vertex(palmCenter(1.17), forward)
    if buildTopology { connect(from: 0) }

    finger(hand.thumb, radius: scale * 0.176, lateral: across, buildTopology: buildTopology)
    finger(hand.index, radius: scale * 0.150, lateral: across, buildTopology: buildTopology)
    finger(hand.middle, radius: scale * 0.155, lateral: across, buildTopology: buildTopology)
    finger(hand.ring, radius: scale * 0.143, lateral: across, buildTopology: buildTopology)
    finger(hand.little, radius: scale * 0.126, lateral: across, buildTopology: buildTopology)
    return true
  }

  // Distance along palm, half width, half thickness, longitudinal normal bias.
  private static let palmSections: [SIMD4<Float>] = [
    [-0.06, 0.40, 0.20, -0.5], [0, 0.49, 0.255, -0.08],
    [0.30, 0.59, 0.31, -0.04], [0.64, 0.66, 0.29, 0],
    [0.88, 0.66, 0.23, 0.04], [1, 0.59, 0.18, 0.13], [1.10, 0.40, 0.12, 0.35]
  ]

  private mutating func finger(_ finger: VisionHandPose.Finger, radius r: Float,
                               lateral: SIMD3<Float>, buildTopology: Bool) {
    let start = positions.count
    let a = normalize(finger.proximal - finger.knuckle)
    let b = normalize(finger.distal - finger.proximal)
    let c = normalize(finger.tip - finger.distal)
    var axis = lateral
    func bisector(_ u: SIMD3<Float>, _ v: SIMD3<Float>) -> SIMD3<Float> {
      length_squared(u + v) > 0.0001 ? normalize(u + v) : v
    }

    vertex(finger.knuckle - a * r, -a)
    let cap = min(0.75 * r, distance(finger.distal, finger.tip) * 0.55)
    let sections: [(SIMD3<Float>, SIMD3<Float>, Float, Float)] = [
      (finger.knuckle - a * (0.62 * r), a, 0.82, -0.75),
      (finger.knuckle, a, 1.04, -0.12),
      ((finger.knuckle + finger.proximal) * 0.5, a, 0.98, 0),
      (finger.proximal, bisector(a, b), 0.94, 0),
      ((finger.proximal + finger.distal) * 0.5, b, 0.84, 0),
      (finger.distal, bisector(b, c), 0.82, 0),
      (finger.tip - c * cap, c, 0.75, 0.12),
      (finger.tip - c * (cap * 0.3), c, 0.54, 1)
    ]
    for (center, tangent, radius, slope) in sections {
      var other = cross(tangent, axis)
      if length_squared(other) < 0.0001 {
        other = cross(tangent, abs(tangent.y) < 0.9 ? [0, 1, 0] : [1, 0, 0])
      }
      other = normalize(other)
      axis = cross(other, tangent)
      for p in Self.circle {
        let radial = axis * p.x + other * p.y
        vertex(center + radial * (r * radius), normalize(radial + tangent * slope))
      }
    }
    vertex(finger.tip, c)
    if buildTopology { connect(from: start) }
  }

  private mutating func vertex(_ point: SIMD3<Float>, _ normal: SIMD3<Float>) {
    positions.append(point)
    normals.append(normal)
  }

  private mutating func connect(from start: Int) {
    let end = positions.count - 1
    let n = Self.circle.count
    for i in 0..<n {
      let j = (i + 1) % n
      indices += [UInt16(start), UInt16(start + 1 + j), UInt16(start + 1 + i)]
      for row in stride(from: start + 1, to: end - n, by: n) {
        let a = UInt16(row + i), b = UInt16(row + j), step = UInt16(n)
        indices += [a, b, a + step, b, b + step, a + step]
      }
      indices += [UInt16(end), UInt16(end - n + i), UInt16(end - n + j)]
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
