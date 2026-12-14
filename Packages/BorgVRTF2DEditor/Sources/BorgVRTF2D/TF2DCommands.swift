import Foundation

/// The wire format of an editable list, independent of the command transport.
/// A native .tf2d file always uses the complete, versioned Codable representation.
extension TransferFunction2D {
  public static var primitiveListDescription: String {
    let vertices = TF2DPrimitive.vertexCount
    return "Replace a channel's complete 2D TF. Use normalized [value, gradient magnitude] from bottom left, full size, linear RGB and angles in radians. A polygon needs \(vertices.lowerBound)...\(vertices.upperBound) vertices local to its unit box. For arc, size is [chord, rise] of the centerline (rise <= chord/2); specify full band thickness, less than the circle diameter. Optional curve replaces color: set gradient=false, supply \(resolution) RGBA8 samples, mapping global (scalar) or local (gradientAngle). Opacity scales its alpha. Omitted fields use editor defaults; omit id for new shapes. An empty list clears the TF."
  }

  public static var primitiveListSchema: [String: Any] {
    func number(_ range: ClosedRange<Float>) -> [String: Any] {
      ["type": "number", "minimum": range.lowerBound, "maximum": range.upperBound]
    }
    func vector(_ size: Int, _ range: ClosedRange<Float> = 0...1) -> [String: Any] {
      ["type": "array", "minItems": size, "maxItems": size, "items": number(range)]
    }
    let angle = number(TF2DPrimitive.angleRange)
    let fields: [String: Any] = [
      "id": ["type": "string", "format": "uuid", "maxLength": 36],
      "shape": ["type": "string", "enum": TF2DPrimitive.Shape.allCases.map(\.rawValue)],
      "center": vector(2, TF2DPrimitive.centerRange), "size": vector(2, TF2DPrimitive.sizeRange),
      "rotation": angle,
      "thickness": number(TF2DArc.thicknessRange),
      "vertices": ["type": "array", "maxItems": TF2DPrimitive.vertexCount.upperBound, "items": vector(2)],
      "color": vector(3), "endColor": vector(3), "gradient": ["type": "boolean"],
      "gradientAngle": angle, "opacity": number(0...1), "softness": number(0...1),
      "curve": ["type": "object", "required": ["mapping", "samples"], "additionalProperties": false,
                "properties": [
                  "mapping": ["type": "string", "enum": ["local", "global"]],
                  "samples": ["type": "array", "minItems": resolution, "maxItems": resolution,
                              "items": ["type": "array", "minItems": 4, "maxItems": 4,
                                        "items": ["type": "integer", "minimum": 0, "maximum": 255]]]
                ]],
      "subtract": ["type": "boolean"], "visible": ["type": "boolean"]
    ]
    let item: [String: Any] = ["type": "object", "properties": fields, "required": ["shape"],
                               "additionalProperties": false]
    return ["type": "array", "maxItems": maximumPrimitives, "items": item]
  }

  /// Scripts accept either a compact list or a complete, versioned .tf2d document.
  public func applyingCommandJSON(_ data: Data) throws -> Self {
    if let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
      return try replacingPrimitives(with: rows)
    }
    return try Self(data: data)
  }

  /// Complete partial command rows with the same defaults the editor uses.
  /// Reuse positional IDs for idempotent writes, but never steal an explicitly moved ID.
  public func replacingPrimitives(with rows: [[String: Any]]) throws -> Self {
    guard rows.count <= Self.maximumPrimitives else { throw CocoaError(.fileReadCorruptFile) }
    let template = try JSONEncoder().encode(TF2DPrimitive(shape: .ellipse))
    guard let defaults = try JSONSerialization.jsonObject(with: template) as? [String: Any] else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let reserved = Set(rows.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) })
    let completed = try rows.enumerated().map { index, input in
      let arc = input["shape"] as? String == "arc"
      guard input["shape"] != nil, input.keys.allSatisfy({ defaults[$0] != nil || $0 == "curve" || (arc && $0 == "thickness") }) else {
        throw CocoaError(.fileReadCorruptFile)
      }
      if let curve = input["curve"] {
        guard let fields = curve as? [String: Any], Set(fields.keys) == ["mapping", "samples"] else {
          throw CocoaError(.fileReadCorruptFile)
        }
      }
      var row = defaults.merging(input) { _, value in value }
      if input["id"] == nil {
        let reuse = primitives.indices.contains(index) && !reserved.contains(primitives[index].id)
        row["id"] = reuse ? primitives[index].id.uuidString : UUID().uuidString
      }
      return row
    }
    guard JSONSerialization.isValidJSONObject(completed) else { throw CocoaError(.fileReadCorruptFile) }
    let data = try JSONSerialization.data(withJSONObject: completed)
    guard data.count <= Self.maximumFileByteCount else { throw CocoaError(.fileReadTooLarge) }
    return try Self(validating: JSONDecoder().decode([TF2DPrimitive].self, from: data))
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
