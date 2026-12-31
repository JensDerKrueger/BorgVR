import Foundation

struct TF1DBand: Identifiable, Equatable, Codable, Sendable {
  enum Shape: String, Codable, Sendable { case pulse, smooth, gaussian }

  var id = UUID()
  var shape: Shape = .smooth
  var center: Float = 0.5
  /// Full width at half maximum in normalized data coordinates.
  var width: Float = 0.1
  var opacity: Float = 1
  var color = SIMD3<Float>(repeating: 1)
  var enabled = true

  static func newBand() -> Self {
    // Random hue, keeping one channel bright and another low for contrast.
    let rgb: [Float] = [1, 0.25, .random(in: 0.25...1)].shuffled()
    return Self(color: SIMD3(rgb))
  }

  func positioned(at x: CGFloat, width: CGFloat) -> Self {
    var result = self
    result.center = min(1, max(0, Float(x / max(1, width))))
    return result
  }

  func moved(centerBy dx: Float = 0, opacityBy dy: Float = 0) -> Self {
    var result = self
    result.center = min(1, max(0, center + dx))
    result.opacity = min(1, max(0, opacity + dy))
    return result
  }

  func weight(at x: Float) -> Float {
    let d = abs(x - center) / width
    switch shape {
      case .pulse: return d <= 0.5 ? opacity : 0
      case .smooth:
        let t = min(1, max(0, (0.625 - d) * 4))
        return opacity * t * t * (3 - 2 * t)
      case .gaussian: return opacity * exp2(-4 * d * d)
    }
  }
}

public struct TF1DMix: Sendable, Equatable {
  let original: [SIMD4<UInt8>]
  var bands: [TF1DBand] = []
  var includeOriginal = false

  var bandsByCenter: [TF1DBand] {
    bands.sorted { $0.center < $1.center }
  }

  public func samples() -> [SIMD4<UInt8>] {
    guard !bands.isEmpty else { return original }
    let active = bands.filter { $0.enabled && $0.opacity > 0 }
    let intervals = Float(max(1, original.count - 1))
    return original.indices.map { index in
      let x = Float(index) / intervals
      let base = includeOriginal ? SIMD4<Float>(original[index]) / 255 : .zero
      var peak = base.w
      var total = base.w
      var rgb = SIMD3(base.x, base.y, base.z) * total
      for band in active {
        let w = band.weight(at: x)
        peak = max(peak, w)
        total += w
        rgb += band.color * w
      }
      guard peak * 255 >= 0.5 else { return .zero }
      // Straight RGBA: opacity weights the colors, but overlapping bands do not stack.
      let rgba = SIMD4<Float>(rgb / total, peak)
      return SIMD4<UInt8>((rgba * 255).rounded(.toNearestOrAwayFromZero))
    }
  }
}

extension TF1DMix {
  /// GSC and model tools exchange parameters, never the base LUT or UI identities.
  public struct Settings: Codable, Equatable, Sendable {
    public static let limit = 64
    struct Band: Codable, Equatable, Sendable {
      let shape: TF1DBand.Shape
      let center, width, opacity: Float
      let color: SIMD3<Float>
      let enabled: Bool?
    }
    let bands: [Band]
    let includeOriginal: Bool?
    enum CodingKeys: String, CodingKey {
      case bands
      case includeOriginal = "include_original"
    }
    public static let empty = Self(bands: [], includeOriginal: false)
    public var count: Int { bands.count }

    public func applying(to base: [SIMD4<UInt8>], previous: TF1DMix?) throws -> TF1DMix {
      guard !base.isEmpty, bands.count <= Self.limit else { throw CocoaError(.coderInvalidValue) }
      let original = previous?.original ?? base
      let values = try bands.map { b in
        guard (0...1).contains(b.center), b.width > 0, b.width <= 1,
              (0...1).contains(b.opacity), (0..<3).allSatisfy({ (0...1).contains(b.color[$0]) })
        else { throw CocoaError(.coderInvalidValue) }
        return TF1DBand(shape: b.shape, center: b.center, width: b.width, opacity: b.opacity,
                         color: b.color, enabled: b.enabled ?? true)
      }
      return TF1DMix(original: original, bands: values, includeOriginal: includeOriginal ?? false)
    }
  }

  public var baseSamples: [SIMD4<UInt8>] { original }

  public func replacingBase(_ samples: [SIMD4<UInt8>]) -> TF1DMix {
    TF1DMix(original: samples, bands: bands, includeOriginal: includeOriginal)
  }

  public var settings: Settings {
    Settings(bands: bands.map { .init(shape: $0.shape, center: $0.center, width: $0.width,
                                       opacity: $0.opacity, color: $0.color, enabled: $0.enabled) },
             includeOriginal: includeOriginal)
  }

  // Keep the original curve even when muted: removing the last band must restore it.
  private struct Document: Codable {
    let version: Int
    let rgbaID: String
    let originalRGBA: Data
    let bands: [TF1DBand]
    let includeOriginal: Bool
  }

  public static let maximumFileBytes = 4 * 1024 * 1024

  public func encoded(rgbaID: String) throws -> Data {
    let document = Document(version: 1, rgbaID: rgbaID,
                            originalRGBA: original.withUnsafeBytes { Data($0) },
                            bands: bands, includeOriginal: includeOriginal)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
    let data = try encoder.encode(document)
    guard data.count <= Self.maximumFileBytes else { throw CocoaError(.fileWriteOutOfSpace) }
    return data
  }

  public static func decode(_ data: Data, rgbaID: String, count: Int) -> TF1DMix? {
    guard data.count <= maximumFileBytes,
          let doc = try? JSONDecoder().decode(Document.self, from: data),
          doc.version == 1, doc.rgbaID == rgbaID,
          doc.originalRGBA.count == count * MemoryLayout<SIMD4<UInt8>>.stride,
          !doc.bands.isEmpty, Set(doc.bands.map(\.id)).count == doc.bands.count,
          doc.bands.allSatisfy({ band in
            (0...1).contains(band.center) && band.width > 0 && band.width <= 1 &&
            (0...1).contains(band.opacity) &&
            (0..<3).allSatisfy { (0...1).contains(band.color[$0]) }
          }) else { return nil }
    var original = [SIMD4<UInt8>](repeating: .zero, count: count)
    _ = original.withUnsafeMutableBytes { doc.originalRGBA.copyBytes(to: $0) }
    return TF1DMix(original: original, bands: doc.bands, includeOriginal: doc.includeOriginal)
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
