import Foundation

/// Agent-facing bounds only; BorgVR's annotation types and execution stay in the bridge.
public enum VoiceAgentAnnotationPolicy {
  // One sphere per subgoal. The bridge still receives a complete, validated MCP upsert.
  struct SphereEdit {
    static let operation = "upsert_sphere_marker"
    private var id: String?
    private var last: [String: Any]?

    var subject: String? {
      guard let last else { return nil }
      let label = (last["name"] as? String ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
      return label.isEmpty ? "sphere marker" : "sphere marker: \(label.prefix(80))"
    }

    mutating func invalidateSnapshot() { last = nil }

    mutating func confirm(_ result: [String: Any]) {
      guard let marker = result["marker"] as? [String: Any], let id = marker["id"] as? String else { return }
      self.id = id
      last = marker
    }

    func definition(_ original: [String: Any], visual: Bool) -> [String: Any] {
      guard original["name"] as? String == Self.operation,
            var schema = original["inputSchema"] as? [String: Any],
            var fields = schema["properties"] as? [String: Any] else { return original }
      var tool = original
      var description = "Create one sphere or edit a listed sphere by id. Supply only changed fields. Omit radius for the default (0.01). Color is normalized RGBA."
      if let id { description += " Corrections update the same sphere \(id); never recreate it." }
      if visual {
        fields.removeValue(forKey: "position")
        fields["move_to_pick"] = ["type": "boolean"]
        description += " New spheres use the current screenshot pick. For an existing sphere set move_to_pick=true only to reposition it at a fresh pick. Do not send coordinates."
      } else {
        description += " For a new position use only explicit dataset-local XYZ in [0,1]. Never guess XYZ."
      }
      schema["properties"] = fields
      schema["required"] = [String]()
      tool["inputSchema"] = schema
      tool["description"] = description
      return tool
    }

    func resolve(_ input: [String: Any], visual: Bool, screenshot: String?, events: [[String: Any]]) throws -> [String: Any] {
      func issue(_ reason: String) -> VoiceAgentPolicy.ArgumentIssue { .init(path: "marker", reason: reason) }
      var args = input
      let requested = input["id"] as? String
      if let id, let requested, requested.lowercased() != id.lowercased() {
        throw issue("This subgoal is already editing \(id). Use that sphere for corrections.")
      }
      if let target = id ?? requested {
        let rows = events.reversed().lazy.filter { $0["operation"] as? String == "list_objects" }
          .flatMap { ($0["result"] as? [String: Any])?["objects"] as? [[String: Any]] ?? [] }
        guard let marker = last ?? rows.compactMap({ $0["marker"] as? [String: Any] }).first(where: {
          ($0["id"] as? String)?.lowercased() == target.lowercased()
        }), marker["kind"] as? String == "sphere", let point = (marker["points"] as? [[String: Any]])?.first else {
          throw issue("Read list_objects and select a current sphere ID before editing.")
        }
        args["id"] = target
        for key in ["name", "color"] where args[key] == nil { args[key] = marker[key] }
        for key in ["radius", "position"] where args[key] == nil { args[key] = point[key] }
        if args["shows_direction"] == nil { args["shows_direction"] = marker["showsDirection"] }
        if args["direction_origin"] == nil { args["direction_origin"] = marker["directionOrigin"] }
      }
      let move = args.removeValue(forKey: "move_to_pick") as? Bool == true
      if visual && (args["id"] == nil || move) {
        guard let screenshot, let pick = events.last(where: {
          $0["operation"] as? String == "pick_screenshot_positions" &&
            ($0["arguments"] as? [String: Any])?["screenshot_id"] as? String == screenshot
        }), let result = pick["result"] as? [String: Any], result["available"] as? Bool == true,
              let positions = result["positions"] as? [[NSNumber]], positions.count == 1 else {
          throw issue("No unique hit on the current render. Reveal and locate the target or ask for clarification.")
        }
        args["position"] = positions[0]
      }
      guard args["position"] != nil else { throw issue("Specify a listed sphere ID to edit or a known position to create.") }
      if let problem = VoiceAgentAnnotationPolicy.validationError(name: Self.operation, arguments: args) {
        throw issue(problem)
      }
      return args
    }
  }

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
