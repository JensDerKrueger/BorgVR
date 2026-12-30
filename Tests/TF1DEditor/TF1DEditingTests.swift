import XCTest
@testable import BorgVRTF1DEditor

final class TF1DEditingTests: XCTestCase {
  private let size = CGSize(width: 8, height: 8)

  func testYScaleRoundTripsEveryByteThroughTheBrush() {
    for scale in [TF1DYScale.linear, .logarithmic] {
      for byte in 0...255 {
        let height = scale.height(for: Float(byte) / 255)
        let point = CGPoint(x: 4, y: (1 - CGFloat(height)) * size.height)
        var samples = [SIMD4<UInt8>.zero]
        var stroke = TF1DStroke()
        stroke.paint(&samples, at: point, in: size, channels: [0, 3], yScale: scale)
        XCTAssertEqual(samples[0], [UInt8(byte), 0, 0, UInt8(byte)])
      }
    }
  }

  func testLogarithmicBandDrag() {
    let scale = TF1DYScale.logarithmic
    XCTAssertEqual(scale.height(for: 15 / 255), 0.5, accuracy: 1e-6)
    XCTAssertEqual(scale.moving(0, by: 0.5), 15 / 255, accuracy: 1e-6)
    XCTAssertEqual(scale.moving(0.007, by: 0), 0.007)
    XCTAssertEqual(scale.moving(0.01, by: -1), 0)
    XCTAssertEqual(scale.moving(0.1, by: 1), 1)
  }

  func testPaintInterpolatesInBothDirectionsAndOnlyChangesSelectedComponents() {
    for reverse in [false, true] {
      var stroke = TF1DStroke()
      var data = Array(repeating: SIMD4<UInt8>(1, 2, 3, 4), count: 9)
      let points = [CGPoint(x: 0, y: 8), CGPoint(x: 8, y: 0)]
      for p in reverse ? points.reversed() : points {
        stroke.paint(&data, at: p, in: size, channels: [0, 2])
      }
      // A radius-one brush leaves the last overlapping sample at each position.
      XCTAssertEqual(data[4], reverse ? [96, 2, 96, 4] : [159, 2, 159, 4])
      XCTAssertTrue(data.allSatisfy { $0.y == 2 && $0.w == 4 })
      XCTAssertEqual(reverse ? data.first?.x : data.last?.x, reverse ? 0 : 255)
    }
  }

  func testSingleClickClampsAndDefaultsToOpacity() {
    var stroke = TF1DStroke()
    var data = Array(repeating: SIMD4<UInt8>.zero, count: 3)
    stroke.paint(&data, at: .zero, in: .zero, channels: [])
    XCTAssertEqual(data, [.zero, .zero, .zero])
    stroke.paint(&data, at: CGPoint(x: 12, y: -3), in: size, channels: [])
    XCTAssertEqual(data, [.zero, [0,0,0,255], [0,0,0,255]])
  }

  func testSpatialDragKeepsOpacityMonotonic() {
    let drag = CGSize(width: 2, height: -4)
    let ramps = TF1DRamp.drag(by: drag, in: size, channels: [0, 2, 3])
    XCTAssertEqual(ramps.map(\.channels), [[0, 2], [3]])
    XCTAssertEqual(ramps.map(\.start), [0.25, 0.25])
    XCTAssertEqual(ramps.map(\.shift), [-0.5, 0.5])
    XCTAssertTrue(TF1DRamp.drag(by: drag, in: size, channels: []).isEmpty)
  }

  func testRampAndSmoothingOnlyAffectSelectedComponents() {
    let start = CGPoint(x: 2, y: 8), end = CGPoint(x: 6, y: 0)
    for reverse in [true, false] {
      var samples = Array(repeating: SIMD4<UInt8>(1, 2, 3, 4), count: 9)
      TF1DStroke.ramp(&samples, from: reverse ? end : start, to: reverse ? start : end,
                      in: size, channels: [0, 3])
      XCTAssertEqual(samples.map(\.x), [0, 0, 0, 64, 128, 191, 255, 255, 255])
      XCTAssertEqual(samples.map(\.x), samples.map(\.w))
      TF1DStroke.smooth(&samples, channels: [3])
      XCTAssertEqual(samples[2], [0, 2, 3, 16])
      XCTAssertEqual(samples.first, [0, 2, 3, 0])
      XCTAssertEqual(samples.last, [255, 2, 3, 255])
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
