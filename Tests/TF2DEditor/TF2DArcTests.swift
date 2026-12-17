import Foundation
import XCTest
import simd
@testable import BorgVRTF2D

final class TF2DArcTests: XCTestCase {
  private let scale: Float = 255
  private let center = SIMD2<Float>(112, -30)
  private let radius: Float = 85

  private func anchor(_ x: Float) -> SIMD2<Float> {
    let dx = x - center.x
    return SIMD2(x, center.y + sqrt(radius * radius - dx * dx)) / scale
  }

  private func histogram() -> [UInt64] {
    var counts = [UInt64](repeating: 0, count: 65536)
    for y in 0..<90 {
      for x in 0..<256 {
        let d = distance(SIMD2(Float(x), Float(y)), center) - radius
        if abs(d) <= 2 { counts[y * 256 + x] = 100 }
        if abs(d + 25) < 7 { counts[y * 256 + x] = 10000 }
      }
    }
    return counts
  }

  func testFitsBothFlanksAndApexWithoutJumpingToBrighterRidge() throws {
    let finder = try XCTUnwrap(TF2DArcFinder(counts: histogram(), channel: 0))
    for x: Float in [54, 112, 163] {
      let point = anchor(x)
      let shape = try XCTUnwrap(finder.fit(through: point, thickness: 5 / scale))
      XCTAssertEqual(shape.inset(shape.local(point)), 1, accuracy: 0.001)
      XCTAssertEqual(shape.thickness, 5 / scale)
      for checkX: Float in [45, 80, 112, 150, 178] {
        XCTAssertGreaterThan(shape.inset(shape.local(anchor(checkX))), 0)
      }
      XCTAssertLessThan(shape.inset(shape.local([112 / scale, 30 / scale])), 0)
    }
  }

  private func truncatedRidge(where contains: (Int) -> Bool) -> [UInt64] {
    var counts = [UInt64](repeating: 0, count: 65536)
    for x in 0..<256 where contains(x) {
      for y in 0..<60 where abs(distance(SIMD2(Float(x), Float(y)), center) - radius) <= 2 {
        counts[y * 256 + x] = 100
      }
    }
    return counts
  }

  func testEndsFollowIndependentChangesToAnAsymmetricRidge() throws {
    let point = anchor(112)
    for range in [68...128, 68...171, 96...171] {
      let counts = truncatedRidge(where: range.contains)
      let finder = try XCTUnwrap(TF2DArcFinder(counts: counts, channel: 0))
      let shape = try XCTUnwrap(finder.fit(through: point, thickness: 5 / scale))
      XCTAssertEqual(shape.inset(shape.local(point)), 1, accuracy: 0.001)
      XCTAssertEqual(shape.world([0, 0]).x * scale, Float(range.lowerBound), accuracy: 3)
      XCTAssertEqual(shape.world([1, 0]).x * scale, Float(range.upperBound), accuracy: 3)
    }
  }

  func testGapStopsOneEndWhileOtherEndApproachesBaseline() throws {
    let counts = truncatedRidge { !(75...99).contains($0) }
    let finder = try XCTUnwrap(TF2DArcFinder(counts: counts, channel: 0))
    let shape = try XCTUnwrap(finder.fit(through: anchor(120), thickness: 5 / scale))
    XCTAssertEqual(shape.world([0, 0]).x * scale, 100, accuracy: 3)
    XCTAssertGreaterThan(shape.inset(shape.local(anchor(188))), 0)
    XCTAssertLessThan(shape.inset(shape.local(anchor(60))), 0)
  }

  func testDenseRidgeBeatsSharperSparseRidgeAtCrossing() throws {
    // Both circles pass through (128, 77). The denser one has a diffuse
    // background, so a contrast-only fit prefers the other one.
    for sign: Float in [-1, 1] {
      let dense = SIMD2<Float>(128 + 36 * sign, 0)
      let sparse = SIMD2<Float>(128 - 36 * sign, 0)
      var counts = [UInt64](repeating: 0, count: 65536)
      for y in 0..<96 {
        for x in 0..<256 {
          let p = SIMD2(Float(x), Float(y))
          let d = abs(distance(p, dense) - radius)
          if abs(distance(p, sparse) - radius) <= 2 { counts[y * 256 + x] = 100 }
          if d <= 9 { counts[y * 256 + x] = d <= 2 ? 10_000 : 1_300 }
        }
      }
      let finder = try XCTUnwrap(TF2DArcFinder(counts: counts, channel: 0))
      let shape = try XCTUnwrap(finder.fit(through: SIMD2(128, 77) / scale, thickness: 5 / scale))
      XCTAssertGreaterThan(shape.inset(shape.local(SIMD2(dense.x, radius) / scale)), 0)
      XCTAssertLessThan(shape.inset(shape.local(SIMD2(sparse.x, radius) / scale)), 0)
    }
  }

  func testMissingFlatAndOutOfBounds() throws {
    XCTAssertNil(TF2DArcFinder(counts: [], channel: 0))
    XCTAssertNil(TF2DArcFinder(counts: histogram(), channel: 1))
    let empty = [UInt64](repeating: 0, count: 65536)
    XCTAssertNil(TF2DArcFinder(counts: empty, channel: 0))
    let flat = try XCTUnwrap(TF2DArcFinder(counts: Array(repeating: 8, count: 65536), channel: 0))
    XCTAssertNil(flat.fit(through: [0.5, 0.5], thickness: 0.03))
    let finder = try XCTUnwrap(TF2DArcFinder(counts: empty + histogram(), channel: 1))
    XCTAssertNil(finder.fit(through: [0.5, 0.9], thickness: 0.03))
    XCTAssertNil(finder.fit(through: [0.5, .nan], thickness: 0.03))
    XCTAssertNil(finder.fit(through: anchor(112), thickness: 0))
  }

  func testEditableBandAndRoundTrip() throws {
    let row: [String: Any] = ["shape": "arc", "center": [0.5, 0.3], "size": [0.6, 0.2],
                              "thickness": 0.08, "opacity": 1.0, "softness": 0.0]
    let tf = try TransferFunction2D.initial.replacingPrimitives(with: [row])
    let shape = try XCTUnwrap(tf.primitives.first)
    let arc = try XCTUnwrap(shape.arc)
    for p: SIMD2<Float> in [[0, 0], [1, 0], [0.5, 1]] {
      XCTAssertEqual(arc.inset(p), 1, accuracy: 0.001)
    }
    XCTAssertGreaterThan(arc.inset([-0.04, 0]), 0)
    XCTAssertLessThan(arc.inset([0.5, 0]), 0)
    XCTAssertEqual(tf.pixels[110 * 256 + 128].w, 255)
    XCTAssertEqual(tf.pixels[128].w, 0)
    XCTAssertEqual(tf.projection[44].w, 255)
    let copy = try TransferFunction2D(data: tf.encoded())
    XCTAssertEqual(copy, tf)
    XCTAssertEqual(copy.pixels, tf.pixels)
    XCTAssertEqual(try tf.applyingCommandJSON(JSONSerialization.data(withJSONObject: [row])), tf)
    for invalid: [String: Any] in [["size": [0.1, 0.2]], ["thickness": 0], ["thickness": 0.8],
                                    ["size": [0.06, 0.03]], ["shape": "ellipse"]] {
      XCTAssertThrowsError(try tf.replacingPrimitives(with: [row.merging(invalid) { _, v in v }]))
    }
    XCTAssertThrowsError(try tf.replacingPrimitives(with: [["shape": "arc", "size": [0.6, 0.2]]]))
  }

  @MainActor
  func testPreviewIsTransientAndClickUsesLatestAnchor() async throws {
    let probe = TF2DProbe()
    let base = [TransferFunction2D.initial, TransferFunction2D([])]
    func frame() -> [TransferFunction2D] {
      var tables = base
      probe.apply(to: &tables)
      return tables
    }
    let counts = Array(repeating: UInt64(0), count: 65536) + histogram()
    probe.activate(.arc, channel: 1, histogram: counts)
    probe.isolated = true
    let first = anchor(112)
    probe.preview(at: first, in: base[1], pin: false)
    for _ in 0..<300 where probe.arc == nil { try await Task.sleep(nanoseconds: 5_000_000) }
    let overlay = frame()
    XCTAssertNotNil(probe.arc)
    XCTAssertEqual(overlay[1].pixels[55 * 256 + 112].w, 255)
    XCTAssertEqual(overlay[1].projection[112].w, 255)
    XCTAssertEqual(overlay[1].primitives, base[1].primitives)
    XCTAssertTrue(overlay[0].pixels.allSatisfy { $0.w == 0 })
    probe.preview(at: nil, in: base[1], pin: false)
    XCTAssertEqual(frame().map(\.revision), base.map(\.revision))

    let last = anchor(168)
    probe.preview(at: first, in: base[1], pin: false)
    probe.preview(at: last, in: base[1], pin: true)
    var committed: TF2DPrimitive?
    probe.acceptArc { committed = $0 }
    for _ in 0..<300 where committed == nil { try await Task.sleep(nanoseconds: 5_000_000) }
    let shape = try XCTUnwrap(committed)
    XCTAssertEqual(probe.point, last)
    XCTAssertEqual(shape.inset(shape.local(last)), 1, accuracy: 0.001)
    probe.preview(at: first, in: base[1], pin: true)
    probe.acceptArc { _ in XCTFail("Cancelled fit committed") }
    probe.activate(.preview, channel: 0)
    try await Task.sleep(nanoseconds: 100_000_000)
    XCTAssertNil(probe.arc)
    XCTAssertEqual(frame().map(\.revision), base.map(\.revision))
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
