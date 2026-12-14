import Foundation
import XCTest
@testable import BorgVRTF2D

final class TF2DCommandsTests: XCTestCase {
  func testSchemaMatchesEditableFields() throws {
    let schema = TransferFunction2D.primitiveListSchema
    XCTAssertTrue(JSONSerialization.isValidJSONObject(schema))
    XCTAssertEqual(schema["maxItems"] as? Int, TransferFunction2D.maximumPrimitives)
    let item = try XCTUnwrap(schema["items"] as? [String: Any])
    XCTAssertEqual(item["required"] as? [String], ["shape"])
    XCTAssertEqual(item["additionalProperties"] as? Bool, false)
    let fields = try XCTUnwrap(item["properties"] as? [String: [String: Any]])
    var shape = TF2DPrimitive(shape: .arc, size: [0.5, 0.1], thickness: 0.02)
    shape.fillMode = .curve
    let data = try JSONEncoder().encode(shape)
    let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(Set(fields.keys), Set(encoded.keys))
    XCTAssertEqual(fields["shape"]?["enum"] as? [String], TF2DPrimitive.Shape.allCases.map(\.rawValue))
    XCTAssertEqual(fields["vertices"]?["maxItems"] as? Int, TF2DPrimitive.vertexCount.upperBound)
  }

  func testDefaultsAndStableIDs() throws {
    let rows = [["shape": "ellipse"]]
    let tf = try TransferFunction2D.initial.replacingPrimitives(with: rows)
    let first = try XCTUnwrap(tf.primitives.first)
    XCTAssertEqual(first, TF2DPrimitive(id: first.id, shape: .ellipse))
    XCTAssertEqual(try tf.replacingPrimitives(with: rows), tf)
    let moved = try tf.replacingPrimitives(with: [
      ["shape": "rectangle"], ["shape": "ellipse", "id": first.id.uuidString]
    ])
    XCTAssertNotEqual(moved.primitives.first?.id, first.id)
    XCTAssertEqual(moved.primitives.last, first)
    XCTAssertTrue(try moved.replacingPrimitives(with: []).primitives.isEmpty)
  }

  func testCommandDefaultsDoNotRelaxFileFormat() throws {
    let row: [String: Any] = ["shape": "polygon", "vertices": [[0, 0], [1, 0], [0, 1]]]
    let tf = try TransferFunction2D.initial.replacingPrimitives(with: [row])
    XCTAssertEqual(try TransferFunction2D(data: tf.encoded()), tf)
    let compact = try JSONSerialization.data(withJSONObject: [row])
    XCTAssertEqual(try TransferFunction2D.initial.applyingCommandJSON(compact), tf)
    XCTAssertEqual(try TransferFunction2D.initial.applyingCommandJSON(tf.encoded()), tf)
    let incomplete = try JSONSerialization.data(withJSONObject: ["version": 1, "primitives": [row]])
    XCTAssertThrowsError(try TransferFunction2D(data: incomplete))
    XCTAssertThrowsError(try tf.applyingCommandJSON(incomplete))
  }

  func testRejectsInvalidRows() {
    let tf = TransferFunction2D.initial
    let badRows: [[String: Any]] = [
      [:], ["shape": "unknown"], ["shape": "ellipse", "unknown": 1],
      ["shape": "rectangle", "opacity": -1], ["shape": "ellipse", "size": [0, 1]],
      ["shape": "polygon", "vertices": [[0, 0], [0, 1]]], ["shape": "ellipse", "gradient": 1]
    ]
    for row in badRows {
      XCTAssertThrowsError(try tf.replacingPrimitives(with: [row]))
    }
    let row = ["shape": "ellipse", "id": UUID().uuidString]
    XCTAssertThrowsError(try tf.replacingPrimitives(with: [row, row]))
    XCTAssertThrowsError(try tf.replacingPrimitives(with:
      Array(repeating: ["shape": "ellipse"], count: TransferFunction2D.maximumPrimitives + 1)))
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
