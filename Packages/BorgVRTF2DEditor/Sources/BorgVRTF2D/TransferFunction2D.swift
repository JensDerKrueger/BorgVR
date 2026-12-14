import BorgVRTF2DRaster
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
  package var curve: TF2DCurve?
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
      && (curve == nil || (!gradient && curve?.samples.count == TransferFunction2D.resolution))
      && vertices.allSatisfy { unit.contains($0.x) && unit.contains($0.y) }
  }

  private var geometry: TF2DGeometry {
    let kind: TF2DShapeKind
    switch shape {
    case .rectangle: kind = TF2DRectangle
    case .ellipse: kind = TF2DEllipse
    case .polygon: kind = TF2DPolygon
    case .arc: kind = TF2DArcBand
    }
    let direction = SIMD2(cos(gradientAngle), sin(gradientAngle))
    return TF2DGeometry(kind: kind, center: center, size: size, inverseRotation: axes.transpose,
                        thickness: thickness ?? 0, fillDirection: direction / abs(direction).sum(),
                        globalFill: curve?.mapping == .global)
  }

  /// Positive distance inside the shape, in units of half the local box.
  package func inset(_ p: SIMD2<Float>) -> Float {
    tf2dInset(geometry, p, vertices, Int32(vertices.count))
  }

  fileprivate func rasterize(into samples: UnsafeMutableBufferPointer<TF2DSample>) -> Int {
    let n = TransferFunction2D.resolution
    precondition(samples.count >= n * n)
    return Int(tf2dRasterize(geometry, vertices, Int32(vertices.count), Int32(n), samples.baseAddress))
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
    guard file.version == 2 || (file.version == 1 && !file.primitives.contains { $0.curve != nil }) else {
      throw CocoaError(.fileReadCorruptFile)
    }
    try self.init(validating: file.primitives)
  }

  public init(validating primitives: [TF2DPrimitive]) throws {
    guard primitives.count <= Self.maximumPrimitives,
          Set(primitives.map(\.id)).count == primitives.count,
          primitives.allSatisfy(\.valid) else { throw CocoaError(.fileReadCorruptFile) }
    self.init(primitives)
  }

  public func encode(to encoder: Encoder) throws {
    let version = primitives.contains { $0.curve != nil } ? 2 : 1
    try File(version: version, primitives: primitives).encode(to: encoder)
  }

  public func encoded() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    if !primitives.contains(where: { $0.curve != nil }) { encoder.outputFormatting.insert(.prettyPrinted) }
    return try encoder.encode(self)
  }

  package init(_ primitives: [TF2DPrimitive]) {
    self.primitives = primitives
    revision = UInt64.random(in: (1 << 63)...UInt64.max)
    let n = Self.resolution
    var cells = [TF2DCell](repeating: TF2DCell(), count: n * n)
    withUnsafeTemporaryAllocation(of: TF2DSample.self, capacity: n * n) { samples in
      for shape in primitives where shape.visible && shape.opacity > 0 {
        let count = shape.rasterize(into: samples)
        let paint = TF2DPaint(color: shape.color, endColor: shape.endColor, softness: shape.softness,
                              opacity: shape.opacity, gradient: shape.gradient, subtract: shape.subtract)
        let curve = shape.curve?.samples ?? []
        tf2dAccumulate(paint, curve, Int32(curve.count), samples.baseAddress, Int32(count), &cells)
      }
    }
    var lut = [SIMD4<UInt8>](repeating: .zero, count: n * n)
    var maxima = [UInt8](repeating: 0, count: n)
    tf2dResolve(cells, Int32(n), &lut, &maxima)
    pixels = lut
    // Conservative 1D visibility for brick skipping, including bilinear neighbours.
    projection = (0..<n).map { x in
      let alpha = max(maxima[max(0, x-1)], maxima[x], maxima[min(n-1, x+1)])
      return SIMD4(0, 0, 0, alpha)
    }
  }

  /// Render-only overlay. Touch only the probed region, not all the primitives.
  init(previewOf base: TransferFunction2D, region: TF2DPrimitive, preserveOpacity: Bool = false) {
    primitives = base.primitives
    revision = UInt64.random(in: (1 << 63)...UInt64.max)
    var lut = base.pixels
    var projected = base.projection
    Self.rasterize(region) { i, _ in
      // While sampling, changing opacity would change the next depth hit.
      if preserveOpacity && lut[i].w == 0 { return }
      lut[i] = SIMD4(0, 230, 255, preserveOpacity ? lut[i].w : 255)
      if preserveOpacity { return }
      let x = i % Self.resolution
      // Keep bilinear neighbours eligible for scalar and subbrick skipping.
      for j in max(0, x-1)...min(Self.resolution-1, x+1) { projected[j].w = 255 }
    }
    pixels = lut
    projection = projected
  }

  static func rasterize(_ shape: TF2DPrimitive, visit: (Int, Float) -> Void) {
    withUnsafeTemporaryAllocation(of: TF2DSample.self, capacity: resolution * resolution) { samples in
      let count = shape.rasterize(into: samples)
      for s in samples.prefix(count) { visit(Int(s.index), s.coordinate) }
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
