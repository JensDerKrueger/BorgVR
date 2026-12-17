import SwiftUI
import XCTest
@testable import BorgVRTF2DEditor

final class TF2DSpatialHandleTests: XCTestCase {
  private func targets(_ points: [CGPoint]) -> [Path] {
    let d = TF2DSpatialHandleTarget.diameter
    return points.map { p in
      TF2DSpatialHandleTarget(center: p, centers: points)
        .path(in: CGRect(x: p.x - d/2, y: p.y - d/2, width: d, height: d))
    }
  }

  func testSeparatedHandlesHaveFullRoundTargets() {
    let paths = targets([.zero, CGPoint(x: 120, y: 0)])
    XCTAssertTrue(paths[0].contains(CGPoint(x: 29, y: 0)))
    XCTAssertFalse(paths[0].contains(CGPoint(x: 25, y: 25)))
    XCTAssertFalse(paths[0].contains(CGPoint(x: 31, y: 0)))
  }

  func testSmallWidgetKeepsOuterTargetsAndMoveZone() {
    let corners = [CGPoint(x: 50, y: 50), CGPoint(x: 70, y: 50),
                   CGPoint(x: 70, y: 70), CGPoint(x: 50, y: 70)]
    let paths = targets(corners)
    for (i, path) in paths.enumerated() {
      XCTAssertTrue(path.contains(corners[i]))
      XCTAssertFalse(path.contains(CGPoint(x: 60, y: 60)))
      XCTAssertFalse(path.contains(corners[(i + 1) % corners.count]))
    }
    XCTAssertTrue(paths[0].contains(CGPoint(x: 30, y: 30)))
    XCTAssertTrue(paths[2].contains(CGPoint(x: 90, y: 90)))
  }

  func testDiagonalNeighborsKeepDistinctTargets() {
    let paths = targets([.zero, CGPoint(x: 16, y: -16)])
    XCTAssertTrue(paths[0].contains(CGPoint(x: 18, y: 18)))
    XCTAssertFalse(paths[0].contains(CGPoint(x: 12, y: -12)))
    XCTAssertTrue(paths[1].contains(CGPoint(x: 12, y: -12)))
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
