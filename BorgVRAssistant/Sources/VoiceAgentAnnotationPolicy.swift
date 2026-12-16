import Foundation

/// Agent-facing bounds only; BorgVR's annotation types and execution stay in the bridge.
public enum VoiceAgentAnnotationPolicy {
  public static let maximumPoints = 256
  static let guidance = " Read application state and list existing annotations before changes. Coordinates are dataset-local [x,y,z] in [0,1], not pixels, world positions or patient axes. Omit id when creating; use a listed UUID when editing. Upsert replaces the complete item: preserve unmodified fields and measurement point IDs. Colors are normalized RGBA in [0,1], not bytes. Lists are paginated; check totalCount and truncated. Never invent anatomical orientation or precise 3D points from an ambiguous 2D view."

  static func schema(for name: String, features: VoiceAgentFeatures = .init()) -> [String: Any]? {
    let position: [String: Any] = ["type": "array", "items": ["type": "number", "minimum": 0, "maximum": 1], "minItems": 3, "maxItems": 3]
    let color: [String: Any] = ["type": "array", "items": ["type": "number", "minimum": 0, "maximum": 1], "minItems": 4, "maxItems": 4]
    let id: [String: Any] = ["type": "string", "maxLength": 36]
    var properties: [String: Any] = ["id": id, "name": ["type": "string", "maxLength": 128]]
    var required: [String] = []
    switch name {
      case "list_objects", "list_measurements":
        properties = ["offset": ["type": "integer", "minimum": 0, "maximum": 1_000_000],
                      "limit": ["type": "integer", "minimum": 1, "maximum": 64]]
      case "set_annotation_visibility":
        properties = [:]
        if features.objects { properties["objects"] = ["type": "boolean"] }
        if features.measurements { properties["measurements"] = ["type": "boolean"] }
      case "remove_object", "remove_measurement":
        properties = ["id": id]
        required = ["id"]
      case "clear_annotations":
        let scopes = features.objects && features.measurements ? ["all", "markers", "measurements"]
          : [features.objects ? "markers" : "measurements"]
        properties = ["scope": ["type": "string", "enum": scopes],
                      "confirm": ["type": "boolean"]]
        required = scopes.contains("all") ? ["confirm"] : ["confirm", "scope"]
      case "upsert_sphere_marker":
        properties.merge(["position": position, "color": color,
          "radius": ["type": "number", "minimum": 0.005, "maximum": 1],
          "direction_origin": position, "shows_direction": ["type": "boolean"]]) { _, new in new }
        required = ["position"]
      case "upsert_stroke_marker", "upsert_measurement":
        var pointProperties: [String: Any] = ["position": position]
        var pointRequired = ["position"]
        if name == "upsert_stroke_marker" {
          properties["color"] = color
          pointProperties["radius"] = ["type": "number", "minimum": 0.0002, "maximum": 0.25]
          pointRequired.append("radius")
        } else {
          pointProperties["id"] = id
          properties["kind"] = ["type": "string", "enum": ["length", "area", "volume"]]
          required.append("kind")
        }
        properties["points"] = ["type": "array", "minItems": name == "upsert_measurement" ? 2 : 1,
          "maxItems": maximumPoints, "items": ["type": "object", "additionalProperties": false,
            "properties": pointProperties, "required": pointRequired]]
        required.append("points")
      default: return nil
    }
    return ["type": "object", "properties": properties, "additionalProperties": false, "required": required]
  }

  public static func validationError(name: String, arguments: [String: Any]) -> String? {
    guard let schema = schema(for: name) else { return nil }
    guard (try? VoiceAgentPolicy.validate(arguments, schema: schema)) != nil else {
      return "Use the advertised annotation schema and bounded dataset-local coordinates."
    }
    if name == "set_annotation_visibility", arguments.isEmpty { return "Specify objects and/or measurements visibility." }
    if name == "clear_annotations", arguments["confirm"] as? Bool != true {
      return "Explicit confirmation is required; the app will separately ask the user before deletion."
    }
    if let id = arguments["id"] as? String, UUID(uuidString: id) == nil { return "Use a listed UUID, or omit id to create an annotation." }
    if name == "upsert_sphere_marker", arguments["shows_direction"] as? Bool == true, arguments["direction_origin"] == nil {
      return "A directional marker requires direction_origin."
    }
    if name == "upsert_measurement", let points = arguments["points"] as? [[String: Any]] {
      let minimum = ["length": 2, "area": 3, "volume": 4][arguments["kind"] as? String ?? ""] ?? Int.max
      if points.count < minimum { return "Length needs 2 points, area 3, and volume 4."
      }
      let ids = points.compactMap { $0["id"] as? String }
      if ids.contains(where: { UUID(uuidString: $0) == nil }) || Set(ids.map { $0.lowercased() }).count != ids.count {
        return "Measurement point IDs must be unique UUIDs; preserve listed IDs when editing."
      }
    }
    return nil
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
