import Foundation
import XCTest
@testable import BorgVRTF2D

final class TF2DFillTests: XCTestCase {
  private let ramp: [SIMD4<UInt8>] = [[0, 255, 0, 255], [255, 0, 0, 255]]

  func testGlobalCopyIsIndependentOfGradientAndResampled() throws {
    let shape = TF2DPrimitive.fullRange(samples: ramp)
    let tf = try TransferFunction2D(validating: [shape])
    XCTAssertEqual(shape.curve?.samples.count, 256)
    for y in [0, 85, 255] {
      XCTAssertEqual(tf.pixels[y * 256], ramp.first)
      XCTAssertEqual(tf.pixels[y * 256 + 170], [170, 85, 0, 255])
      XCTAssertEqual(tf.pixels[y * 256 + 255], ramp.last)
    }
    let one = TF2DPrimitive.fullRange(samples: [[100, 50, 25, 128]])
    XCTAssertEqual(one.curve?.samples.last, [100, 50, 25, 128])
    XCTAssertThrowsError(try TransferFunction2D(validating: [.fullRange(samples: [])]))
  }

  func testLocalDirectionAndRegionHistogramUseTheSameCoordinate() throws {
    var shape = TF2DPrimitive.fullRange(samples: ramp)
    shape.size = [0.5, 0.5]
    var counts = Array(repeating: UInt64(0), count: 2 * 65536)
    counts[0] = 100
    counts[65536 + 10] = 200
    let index = 170 * 256 + 85
    counts[65536 + index] = 42
    func check(_ position: Int) throws {
      let bins = try XCTUnwrap(TransferFunction2D.fillHistogram(counts, channel: 1, shape: shape))
      XCTAssertEqual(bins.reduce(0, +), 42)
      XCTAssertEqual(bins[position], 42)
      let tf = try TransferFunction2D(validating: [shape])
      XCTAssertEqual(tf.pixels[index].x, UInt8(position))
      XCTAssertEqual(tf.pixels[10], .zero)
    }
    try check(85)
    shape.curve?.mapping = .local
    try check(43)
    shape.gradientAngle = .pi / 2
    try check(213)
    shape.rotation = -.pi / 2
    try check(43)
    XCTAssertNil(TransferFunction2D.fillHistogram(nil, channel: 0, shape: shape))
    XCTAssertNil(TransferFunction2D.fillHistogram(counts, channel: 2, shape: shape))
  }

  func testCurveAlphaMultipliesOpacityAndWorksWithCutouts() throws {
    var shape = TF2DPrimitive.fullRange(samples: [[255, 0, 0, 0], [255, 0, 0, 128]])
    shape.opacity = 0.5
    var tf = try TransferFunction2D(validating: [shape])
    XCTAssertEqual(tf.pixels[0].w, 0)
    XCTAssertEqual(tf.pixels[255], [255, 0, 0, 64])
    XCTAssertEqual(tf.projection.last?.w, 64)
    shape.subtract = true
    tf = try TransferFunction2D(validating: [.fullRange(samples: ramp), shape])
    XCTAssertEqual(tf.pixels[0], ramp[0])
    XCTAssertEqual(tf.pixels[255].w, 191)
  }

  func testChangingFillModePreservesTheCurrentRamp() throws {
    var shape = TF2DPrimitive(shape: .rectangle, size: [1, 1], color: [0, 1, 0],
                              endColor: [1, 0, 0], gradient: true, opacity: 0.4, softness: 0)
    let before = TransferFunction2D([shape])
    shape.fillMode = .curve
    XCTAssertEqual(shape.curve?.mapping, .local)
    XCTAssertEqual(TransferFunction2D([shape]).pixels, before.pixels)
    shape.fillMode = .solid
    XCTAssertNil(shape.curve)
    shape.fillMode = .curve
    XCTAssertEqual(shape.curve?.samples.last, ramp.first)
  }

  func testFileAndCommandRoundTrips() throws {
    let tf = try TransferFunction2D(validating: [.fullRange(samples: ramp)])
    let data = try tf.encoded()
    let record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(record["version"] as? Int, 2)
    XCTAssertEqual(try TransferFunction2D(data: data), tf)
    let list = try XCTUnwrap(record["primitives"] as? [[String: Any]])
    XCTAssertEqual(try TransferFunction2D.initial.replacingPrimitives(with: list), tf)
    let old = try XCTUnwrap(JSONSerialization.jsonObject(with: TransferFunction2D.initial.encoded()) as? [String: Any])
    XCTAssertEqual(old["version"] as? Int, 1)
    var row = list[0]
    row["gradient"] = true
    XCTAssertThrowsError(try tf.replacingPrimitives(with: [row]))
    row["gradient"] = false
    row["curve"] = ["mapping": "local", "samples": [[0, 1, 2, 3]]]
    XCTAssertThrowsError(try tf.replacingPrimitives(with: [row]))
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
