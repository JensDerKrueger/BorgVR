import Foundation
import simd

/// Compare command parameters with the resulting state, not with a guess at visual intent.
/// A discrepancy is evidence for the next decision, never permission to replay a command.
enum AssistantEffectCheck {
  typealias Object = [String: Any]

  static func measure(_ name: String, arguments: Object, before: Object, after: Object) -> Object? {
    var report: Object = [:]
    var mismatches: [String] = []
    var checked: [String] = []
    func check(_ field: String, _ matches: Bool) {
      checked.append(field)
      if !matches { mismatches.append(field) }
    }
    func compare(_ argument: String, _ field: String, in state: Object) {
      guard let target = arguments[argument], let actual = state[field] else { return }
      if let a = target as? String, let b = actual as? String {
        check(field, a == b)
      } else if let a = target as? NSNumber, let b = actual as? NSNumber {
        check(field, abs(a.doubleValue - b.doubleValue) < 0.00001)
      } else if let a = target as? [NSNumber], let b = actual as? [NSNumber] {
        check(field, a.count == b.count && zip(a, b).allSatisfy { abs($0.doubleValue - $1.doubleValue) < 0.00001 })
      }
    }
    switch name {
    case "set_iso_value": compare("value", "normalizedIsoValue", in: after)
    case "set_render_mode": compare("mode", "renderMode", in: after)
    case "set_clipping":
      compare("minimum", "clipMinimum", in: after)
      compare("maximum", "clipMaximum", in: after)
    case "set_bounding_box", "set_screen_projection":
      guard let options = after["renderingOptions"] as? Object else { return nil }
      compare("visible", "datasetBoundingBoxVisible", in: options)
      compare("parallel", "parallelProjection", in: options)
      compare("field_of_view_degrees", "screenFieldOfViewDegrees", in: options)
    case "set_transform", "rotate_view", "rotate_around_point", "focus_at", "zoom_to_fit":
      guard let old = before["transform"] as? Object, let new = after["transform"] as? Object else { return nil }
      if name == "set_transform" {
        compare("scale", "scale", in: new)
        compare("translation", "translation", in: new)
      }
      if let a = old["scale"] as? [NSNumber], let b = new["scale"] as? [NSNumber],
         a.count == 3, b.count == 3, a.allSatisfy({ $0.doubleValue > 0 }) {
        let factors = zip(a,b).map { $1.doubleValue / $0.doubleValue }
        if factors.allSatisfy(\.isFinite) {
          report["model_scale_factors"] = factors
          if name == "focus_at", let options = after["renderingOptions"] as? Object,
             options["parallelProjection"] as? Bool == true || after["platform"] as? String == "visionOS" {
            let zoom = (arguments["zoom"] as? NSNumber)?.doubleValue ?? 2
            check("zoom", factors.allSatisfy { abs($0 - zoom) < 0.0001 })
          }
        }
      }
      if let prev = rotation(old), let current = rotation(new) {
        let delta = simd_normalize(current * prev.inverse)
        let angle = 2 * atan2(simd_length(delta.imag), abs(delta.real)) * 180 / .pi
        report["rotation_delta_degrees"] = angle
        if let target = rotation(arguments) {
          check("rotation", equivalent(current, target))
        } else if let degrees = (arguments["degrees"] as? NSNumber)?.doubleValue {
          let radians = degrees.truncatingRemainder(dividingBy: 360) * .pi / 180
          if let v = arguments["axis"] as? [NSNumber], v.count == 3 {
            let axis = SIMD3(v[0].doubleValue, v[1].doubleValue, v[2].doubleValue)
            if simd_length_squared(axis) > 0 {
              check("rotation", equivalent(delta, simd_quatd(angle: radians, axis: simd_normalize(axis))))
            }
          } else if name == "rotate_around_point" {
            // The headset view axis is not part of the application snapshot.
            check("rotation_magnitude", abs(angle - acos(cos(radians)) * 180 / .pi) < 0.01)
          }
        } else if name == "focus_at" || name == "zoom_to_fit" {
          check("rotation_preserved", equivalent(prev, current))
        }
      }
    default: return nil
    }
    if !checked.isEmpty {
      report["checked"] = checked
      report["mismatches"] = mismatches
    }
    return report.isEmpty ? nil : report
  }

  private static func rotation(_ object: Object) -> simd_quatd? {
    guard let v = object["rotation"] as? [NSNumber], v.count == 4 else { return nil }
    let q = SIMD4(v[0].doubleValue, v[1].doubleValue, v[2].doubleValue, v[3].doubleValue)
    guard simd_length_squared(q) > 0 else { return nil }
    return simd_quatd(vector: simd_normalize(q))
  }

  private static func equivalent(_ a: simd_quatd, _ b: simd_quatd) -> Bool {
    abs(simd_dot(a.vector, b.vector)) >= cos(0.005 * .pi / 180)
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
