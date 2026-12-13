import Foundation
import simd

/// Geometry is in normalized (scalar, gradient magnitude) space, bottom left = (0,0).
/// Polygon vertices and the color ramp are local to the rotated bounding box.
public struct TF2DPrimitive: Identifiable, Codable, Equatable, Sendable {
  package enum Shape: String, Codable, CaseIterable, Sendable { case rectangle, ellipse, polygon, arc }
  package static let vertexCount = 3...64
  static let centerRange: ClosedRange<Float> = -2...3
  static let sizeRange: ClosedRange<Float> = 0.001...4
  package static let angleRange = -Float.pi...Float.pi

  public package(set) var id = UUID()
  package var shape: Shape
  package var center = SIMD2<Float>(0.5, 0.5)
  package var size = SIMD2<Float>(0.3, 0.3)
  package var rotation: Float = 0
  package var vertices: [SIMD2<Float>] = []
  // Only for arcs. Size describes the centerline's chord and rise, not the brush.
  package var thickness: Float?
  package var color = SIMD3<Float>(0.95, 0.38, 0.1)
  package var endColor = SIMD3<Float>(1, 0.95, 0.76)
  package var gradient = false
  package var gradientAngle: Float = 0
  package var opacity: Float = 0.7
  package var softness: Float = 0.15
  package var subtract = false
  package var visible = true

  package static func polygon(_ points: [SIMD2<Float>]) -> Self? {
    guard let first = points.first, vertexCount.contains(points.count) else { return nil }
    let low = points.reduce(first, simd_min)
    let high = points.reduce(first, simd_max)
    let extent = high - low
    guard extent.min() >= 0.004 else { return nil }
    return Self(shape: .polygon, center: (low + high) / 2, size: extent,
                vertices: points.map { ($0 - low) / extent })
  }

  package var axes: simd_float2x2 {
    let c = cos(rotation), s = sin(rotation)
    return simd_float2x2(SIMD2(c,s), SIMD2(-s,c))
  }

  package func world(_ point: SIMD2<Float>) -> SIMD2<Float> {
    center + axes * ((point - 0.5) * size)
  }

  package func local(_ point: SIMD2<Float>) -> SIMD2<Float> {
    (axes.transpose * (point - center)) / size + 0.5
  }

  package var valid: Bool {
    let unit: ClosedRange<Float> = 0...1
    return Self.centerRange.contains(center.x) && Self.centerRange.contains(center.y)
      && Self.sizeRange.contains(size.x) && Self.sizeRange.contains(size.y)
      && Self.angleRange.contains(rotation) && Self.angleRange.contains(gradientAngle)
      && unit.contains(opacity) && unit.contains(softness)
      && [color, endColor].allSatisfy { unit.contains($0.x) && unit.contains($0.y) && unit.contains($0.z) }
      && (shape == .polygon ? Self.vertexCount.contains(vertices.count) : vertices.isEmpty)
      && (shape == .arc ? arc?.valid == true : thickness == nil)
      && vertices.allSatisfy { unit.contains($0.x) && unit.contains($0.y) }
  }

  /// Positive distance inside the shape, in units of half the local box.
  package func inset(_ p: SIMD2<Float>) -> Float {
    let d = abs(p * 2 - 1)
    switch shape {
    case .rectangle: return 1 - d.max()
    case .ellipse: return 1 - length(d)
    case .arc: return arc?.inset(p) ?? -1
    case .polygon:
      guard var a = vertices.last else { return -1 }
      var inside = false
      var nearest: Float = 1
      for b in vertices {
        let edge = b - a
        if (a.y > p.y) != (b.y > p.y), p.x < a.x + (p.y - a.y) * edge.x / edge.y {
          inside.toggle()
        }
        let t = simd_clamp(dot(p - a, edge) / max(length_squared(edge), 1e-12), 0, 1)
        nearest = min(nearest, distance_squared(p, a + edge * t))
        a = b
      }
      return inside ? 2 * sqrt(nearest) : -1
    }
  }
}

extension TF2DPrimitive {
  package init(creating shape: Shape, center: SIMD2<Float>, size: SIMD2<Float>) {
    self.init(shape: shape, center: center, size: size)
  }
}

/// One editable channel. Files store the primitives only, not the derived LUT or histogram.
public struct TransferFunction2D: Equatable, Sendable, Codable {
  public static let resolution = 256
  package static let maximumPrimitives = 64
  public static let maximumFileByteCount = 1_048_576
  public static let initial = TransferFunction2D([
    TF2DPrimitive(shape: .rectangle, center: SIMD2(0.56, 0.5), size: SIMD2(0.84, 1),
                  color: SIMD3(repeating: 0.12), endColor: SIMD3(repeating: 1),
                  gradient: true, opacity: 0.35, softness: 0)
  ])

  public let primitives: [TF2DPrimitive]
  public let pixels: [SIMD4<UInt8>]
  public let projection: [SIMD4<UInt8>]
  public let revision: UInt64

  public static func == (lhs: Self, rhs: Self) -> Bool { lhs.primitives == rhs.primitives }

  private struct File: Codable {
    let version: Int
    let primitives: [TF2DPrimitive]
  }

  public init(contentsOf url: URL) throws {
    if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > Self.maximumFileByteCount {
      throw CocoaError(.fileReadTooLarge)
    }
    try self.init(data: Data(contentsOf: url))
  }

  public init(data: Data) throws {
    guard data.count <= Self.maximumFileByteCount else { throw CocoaError(.fileReadTooLarge) }
    self = try JSONDecoder().decode(Self.self, from: data)
  }

  public init(from decoder: Decoder) throws {
    let file = try File(from: decoder)
    guard file.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
    try self.init(validating: file.primitives)
  }

  public init(validating primitives: [TF2DPrimitive]) throws {
    guard primitives.count <= Self.maximumPrimitives,
          Set(primitives.map(\.id)).count == primitives.count,
          primitives.allSatisfy(\.valid) else { throw CocoaError(.fileReadCorruptFile) }
    self.init(primitives)
  }

  public func encode(to encoder: Encoder) throws {
    try File(version: 1, primitives: primitives).encode(to: encoder)
  }

  public func encoded() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return try encoder.encode(self)
  }

  package init(_ primitives: [TF2DPrimitive]) {
    self.primitives = primitives
    revision = UInt64.random(in: (1 << 63)...UInt64.max)
    let n = Self.resolution
    var colors = [SIMD4<Float>](repeating: .zero, count: n * n)
    var coverage = [SIMD2<Float>](repeating: .zero, count: n * n)
    for shape in primitives where shape.visible && shape.opacity > 0 {
      Self.accumulate(shape, colors: &colors, coverage: &coverage)
    }
    var lut = [SIMD4<UInt8>](repeating: .zero, count: n * n)
    var maxima = [UInt8](repeating: 0, count: n)
    for i in lut.indices where colors[i].w > 0 {
      let a = coverage[i].x * (1 - coverage[i].y)
      let rgb = colors[i] / colors[i].w
      let pixel = simd_clamp(SIMD4(rgb.x, rgb.y, rgb.z, a) * 255 + 0.5, .zero, SIMD4(repeating: 255))
      lut[i] = SIMD4<UInt8>(pixel)
      maxima[i % n] = max(maxima[i % n], lut[i].w)
    }
    pixels = lut
    // Conservative 1D visibility for brick skipping, including bilinear neighbours.
    projection = (0..<n).map { x in
      let alpha = max(maxima[max(0, x-1)], maxima[x], maxima[min(n-1, x+1)])
      return SIMD4(0, 0, 0, alpha)
    }
  }

  /// Render-only overlay. Touch only the probed region, not all the primitives.
  init(previewOf base: TransferFunction2D, region: TF2DPrimitive) {
    primitives = base.primitives
    revision = UInt64.random(in: (1 << 63)...UInt64.max)
    var lut = base.pixels
    var projected = base.projection
    Self.rasterize(region) { i, _, _ in
      lut[i] = SIMD4(0, 230, 255, 255)
      let x = i % Self.resolution
      // Keep bilinear neighbours eligible for scalar and subbrick skipping.
      for j in max(0, x-1)...min(Self.resolution-1, x+1) { projected[j].w = 255 }
    }
    pixels = lut
    projection = projected
  }

  private static func rasterize(_ s: TF2DPrimitive, visit: (Int, SIMD2<Float>, Float) -> Void) {
    let n = resolution
    let scale = Float(n - 1)
    let axes = s.axes
    let radius = (abs(axes.columns.0 * s.size.x) + abs(axes.columns.1 * s.size.y)) * 0.5
      + (s.thickness ?? 0) * 0.5
    let low = simd_clamp((s.center - radius) * scale, .zero, SIMD2(repeating: scale))
    let high = simd_clamp((s.center + radius) * scale, .zero, SIMD2(repeating: scale))
    for y in Int(low.y)...Int(high.y.rounded(.up)) {
      for x in Int(low.x)...Int(high.x.rounded(.up)) {
        let p = (axes.transpose * (SIMD2(Float(x), Float(y)) / scale - s.center)) / s.size + 0.5
        let distance = s.inset(p)
        if distance >= 0 { visit(y * n + x, p, distance) }
      }
    }
  }

  private static func accumulate(_ s: TF2DPrimitive, colors: inout [SIMD4<Float>],
                                 coverage: inout [SIMD2<Float>]) {
    var direction = SIMD2(cos(s.gradientAngle), sin(s.gradientAngle))
    direction /= abs(direction).sum()
    rasterize(s) { i, p, distance in
      let t = s.softness > 0 ? min(1, distance / s.softness) : 1
      let weight = s.opacity * t * t * (3 - 2 * t)
      if s.subtract {
        coverage[i].y = max(coverage[i].y, weight)
      } else {
        let u = s.gradient ? simd_clamp(0.5 + dot(p - 0.5, direction), 0, 1) : 0
        let rgb = s.color + (s.endColor - s.color) * u
        colors[i] += SIMD4(rgb, 1) * weight
        coverage[i].x = max(coverage[i].x, weight)
      }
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
