import XCTest
@testable import BorgVRTF1DEditor

final class TF1DEditingTests: XCTestCase {
  private let size = CGSize(width: 8, height: 8)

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
}
