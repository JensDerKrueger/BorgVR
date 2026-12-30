import BorgVRRenderTiming
import Foundation

struct AssistantPreviewDescription {
  let id: String
  let description: String
  var historical = false
}

// Archive only the caption and the setting that actually produced the frame.
// Neither the transient handle nor the picture belongs to dataset knowledge.
struct AssistantPreviewRecord: Codable, Equatable {
  let description: String
  let mode: String
  var channel: Int?
  var shape: String?
  var palette: String?
  var start: Double?
  var end: Double?
  var isovalue: Float?

  init?(_ candidate: AssistantPreviewTools.Candidate, description: String) {
    guard let mode = candidate.mode else { return nil }
    self.mode = mode.rawValue
    self.description = description.split(whereSeparator: \.isNewline).joined(separator: " ")
    switch candidate.setting {
      case .transfer(let channel, let ramp, let palette):
        self.channel = channel
        self.shape = ramp.shape.rawValue
        self.palette = palette
        start = ramp.low
        end = ramp.high
      case .isovalue(let value): isovalue = value
    }
  }

  var settings: String? {
    if let isovalue { return "ISO \(isovalue)" }
    guard let channel, let shape, let palette, let start, let end else { return nil }
    let light = mode == VoiceAgentFeatures.Mode.lit.rawValue ? "lit" : "unlit"
    return "\(shape) \(palette) ch\(channel) \(Float(start)) to \(Float(end)); \(light)"
  }

  var line: String { settings.map { "\($0); \(description)" } ?? description }

  func candidate(id: String, channel requested: Int, modes: Set<VoiceAgentFeatures.Mode>,
                 usesIsovalue: Bool) -> AssistantPreviewTools.Candidate? {
    guard let mode = VoiceAgentFeatures.Mode(rawValue: mode), modes.contains(mode) else { return nil }
    let setting: AssistantPreviewTools.Setting
    if usesIsovalue {
      guard mode == .iso, let isovalue, (0...1).contains(isovalue) else { return nil }
      setting = .isovalue(isovalue)
    } else {
      guard mode == .lit || mode == .unlit, channel == requested, let palette,
            let shape = shape.flatMap(GSCRamp.Shape.init(rawValue:)), let start, let end,
            let ramp = GSCRamp(shape, low: start, high: end) else { return nil }
      setting = .transfer(channel: requested, ramp: ramp, palette: palette)
    }
    return .init(id: id, setting: setting, png: nil, mode: mode)
  }
}

struct AssistantPreviewDescriptionContext {
  let previewCount: Int
  let firstPreviewIndex: Int
  let instructions: String
  var target: String? = nil
}

struct AssistantPreviewSelection: Decodable {
  let previewID: String?
  let rgb: [Double]?
  var allowFallback: Bool = false

  private enum CodingKeys: String, CodingKey {
    case previewID = "preview_id"
    case rgb
    case allowFallback = "allow_fallback"
  }
}

enum AssistantPreviewInput {
  case descriptions([AssistantPreviewDescription])
  case images([AssistantPreviewTools.Candidate])

  var ids: [String] {
    switch self {
    case .descriptions(let rows): return rows.map(\.id)
    case .images(let frames): return frames.map(\.id)
    }
  }
}

@MainActor
protocol AssistantPreviewModel: AssistantDecisionModel {
  func selectPreview(request: String, instructions: String, previews: AssistantPreviewInput) async throws -> AssistantPreviewSelection
}

@MainActor
public protocol AssistantPreviewFrame {
  var width: Int { get }
  var height: Int { get }
  var coverage: Int { get }
  var isRaw: Bool { get }
  func png() throws -> Data
  func compare(to next: any AssistantPreviewFrame, color: Bool, useGPU: Bool, verify: Bool) async throws -> AssistantPreviewDelta
}

public struct AssistantPreviewDelta {
  public let fraction: Double
  public let usedGPU: Bool
  public let matchedReference: Bool?

  public init(fraction: Double, usedGPU: Bool, matchedReference: Bool?) {
    self.fraction = fraction
    self.usedGPU = usedGPU
    self.matchedReference = matchedReference
  }
}

@MainActor
protocol AssistantImagingWorkspace: AnyObject {
  func capturePreviewFrame(maxWidth: Int, previous: (any AssistantPreviewFrame)?, at version: AssistantEvidenceVersion) async throws
    -> (any AssistantPreviewFrame)?
  func decodePreviewFrame(_ png: Data) -> (any AssistantPreviewFrame)?
}

extension AssistantImagingWorkspace {
  func capturePreviewFrame(maxWidth: Int, previous: (any AssistantPreviewFrame)?, at version: AssistantEvidenceVersion) async throws
    -> (any AssistantPreviewFrame)? { nil }
}

@MainActor
final class AssistantScriptTiming {
  enum Phase { case historyAppend, historySave, rawCapture, previewSelection }

  private enum ComparisonMode: String { case metal, cpu, verify }
  static let local = TaskLocal<AssistantScriptTiming?>(wrappedValue: nil)
  static var current: AssistantScriptTiming? { local.get() }
  let render = RenderOperationTiming()
  private let started = ContinuousClock.now
  private var modelTime: Duration = .zero
  private var durations: [Phase: Duration] = [:]
  private var historySaves = 0
  private var metalPairs = 0
  private var cpuPairs = 0
  private var verifiedPairs = 0
  private var mismatches = 0
  private let comparisonMode: ComparisonMode = {
    #if DEBUG
    if let override = UserDefaults.standard.string(forKey: "assistant.scriptComparison"),
       let mode = ComparisonMode(rawValue: override) { return mode }
    #endif
    return .metal
  }()
  var prefersRawCapture: Bool {
    #if DEBUG
    if UserDefaults.standard.string(forKey: "assistant.scriptCapture") == "png" { return false }
    #endif
    return comparisonMode != .cpu
  }
  var captures = 0
  var rawFrames = 0
  var encodedPreviews = 0

  func recordModelTime(since start: ContinuousClock.Instant) {
    modelTime += start.duration(to: .now)
  }

  func record(_ phase: Phase, duration: Duration) {
    durations[phase, default: .zero] += duration
    if phase == .historySave { historySaves += 1 }
  }

  static func measure<T>(_ phase: Phase, _ body: () throws -> T) rethrows -> T {
    guard let timing = current else { return try body() }
    let start = ContinuousClock.now
    defer { timing.record(phase, duration: start.duration(to: .now)) }
    return try body()
  }

  static func difference(_ before: any AssistantPreviewFrame, _ after: any AssistantPreviewFrame, color: Bool) async throws -> Double {
    try Task.checkCancellation()
    guard before.width == after.width, before.height == after.height else { return 0 }
    let timing = current
    let mode = timing?.comparisonMode ?? .metal
    let delta = try await before.compare(to: after, color: color, useGPU: mode != .cpu, verify: mode == .verify)
    try Task.checkCancellation()
    if delta.usedGPU { timing?.metalPairs += 1 } else { timing?.cpuPairs += 1 }
    if let matched = delta.matchedReference {
      timing?.verifiedPairs += 1
      if !matched { timing?.mismatches += 1 }
    }
    return delta.fraction
  }

  func summary(channel: Int, completed: Bool) -> String {
    let total = started.duration(to: .now) - modelTime
    let measured = durations.values.reduce(.zero, +) + render.totalMeasured
    func milliseconds(_ duration: Duration) -> Int {
      let (seconds, attoseconds) = duration.components
      return Int((Double(seconds) * 1_000 + Double(attoseconds) / 1e15).rounded())
    }
    func ms(_ phase: Phase) -> Int { milliseconds(durations[phase, default: .zero]) }
    func renderMS(_ phase: RenderOperationTiming.Phase) -> Int { milliseconds(render[phase]) }
    let history = durations[.historyAppend, default: .zero] + durations[.historySave, default: .zero]
    let imagePhases: [RenderOperationTiming.Phase] = [.pngEncode, .pngWrite, .positions, .pngRead, .pngDecode, .previewCompare]
    let image = imagePhases.reduce(durations[.previewSelection, default: .zero]) { $0 + render[$1] }
    return "channel=\(channel) completed=\(completed) captures=\(captures) screenshot_waits=\(render.completedScreenshotWaits) total_ms=\(milliseconds(total)) " +
      "frame_wait_ms=\(renderMS(.frameWait)) paging_ms=\(renderMS(.paging)) image_processing_ms=\(milliseconds(image)) " +
      "history_ms=\(milliseconds(history)) history_save_ms=\(ms(.historySave)) history_saves=\(historySaves) " +
      "other_ms=\(milliseconds(total - measured)) " +
      "png_encode_ms=\(renderMS(.pngEncode)) png_write_ms=\(renderMS(.pngWrite)) position_copy_ms=\(renderMS(.positions)) " +
      "png_read_ms=\(renderMS(.pngRead)) preview_decode_ms=\(renderMS(.pngDecode)) preview_compare_ms=\(renderMS(.previewCompare)) " +
      "preview_selection_ms=\(ms(.previewSelection)) comparison_mode=\(comparisonMode.rawValue) " +
      "metal_pairs=\(metalPairs) cpu_pairs=\(cpuPairs) verified_pairs=\(verifiedPairs) mismatches=\(mismatches) " +
      "verification_ms=\(renderMS(.referenceCompare)) raw_capture_ms=\(ms(.rawCapture)) raw_frames=\(rawFrames) preview_pngs=\(encodedPreviews)"
  }
}

extension AssistantKnowledge {
  static let coloredPreviewTool = "apply_colored_preview"
  static let previewWriteTools: Set<String> = ["apply_preview", coloredPreviewTool]

}

@MainActor
final class AssistantPreviewTools {
  enum Setting {
    case transfer(channel: Int, ramp: GSCRamp, palette: String)
    case isovalue(Float)

    var supportsTint: Bool {
      if case .transfer = self { return true }
      return false
    }
  }

  struct Candidate {
    let id: String
    let setting: Setting
    let png: Data?
    let mode: VoiceAgentFeatures.Mode?
  }

  // A handle refers only to the current script's published output.
  private(set) var candidates: [Candidate] = []
  private var previewVersion: AssistantEvidenceVersion?
  private var deliveredPreviews: Set<String> = []
  private var descriptions: [AssistantPreviewDescription] = []

  func publish(_ items: [Candidate], at version: AssistantEvidenceVersion, direct: Bool)
    -> [(id: String, png: Data)] {
    candidates = items
    previewVersion = version
    deliveredPreviews.removeAll()
    descriptions.removeAll()
    return direct ? items.prefix(Self.previewPageSize).compactMap { item in item.png.map { (item.id, $0) } } : []
  }

  func described(_ inspected: [AssistantPreviewDescription]) {
    descriptions = inspected
    deliveredPreviews.formUnion(inspected.map(\.id))
  }
  func provided(_ offer: Offer) { deliveredPreviews.formUnion(offer.attached) }

  struct Offer {
    var tools: [[String: Any]] = []
    var unavailable: Set<String> = []
    var evidence: [String: Any]?
    var descriptions: [[String: String]] = []
    var attached: Set<String> = []
  }

  func offer(at version: AssistantEvidenceVersion, attached: Set<String>, direct: Bool) -> Offer {
    let eligible = previewVersion == version ? Set(candidates.map(\.id)) : []
    let delivered = deliveredPreviews.intersection(eligible)
    let visible = eligible.intersection(attached)
    // A report alone is not evidence. Accept images seen directly or by the description pass.
    let writable = delivered.union(visible).sorted()
    let tintable = candidates.filter { $0.setting.supportsTint && writable.contains($0.id) }.map(\.id)
    var offer = Offer(tools: Self.applyPreviewTools(ids: writable, tintable: tintable), attached: visible)
    offer.descriptions = descriptions.filter { delivered.contains($0.id) }.map {
      ["id": $0.id, "description": $0.description]
    }
    if tintable.isEmpty { offer.unavailable.insert(AssistantKnowledge.coloredPreviewTool) }
    if direct {
      let unseen = remainingPreviews(at: version, excluding: attached)
      offer.tools.append(Self.nextPreviewsTool)
      if unseen.isEmpty { offer.unavailable.insert("inspect.previews") }
      if !eligible.isEmpty {
        offer.evidence = ["previously_provided_ids": delivered.sorted(), "unseen_ids": unseen,
                          "status": unseen.isEmpty ? "no_unseen_previews_remain" : "more_previews_available"]
      }
    }
    if writable.isEmpty {
      offer.unavailable.formUnion(AssistantKnowledge.previewWriteTools)
    }
    return offer
  }

  func clear() {
    candidates.removeAll()
    deliveredPreviews.removeAll()
    descriptions.removeAll()
    previewVersion = nil
  }

  private func remainingPreviews(at version: AssistantEvidenceVersion, excluding attached: Set<String> = []) -> [String] {
    guard previewVersion == version else { return [] }
    return candidates.filter { $0.png != nil && !deliveredPreviews.contains($0.id) && !attached.contains($0.id) }.map(\.id)
  }

  // Only for inspect.previews; the script sets the batch size for describe.
  static let previewPageSize = 5

  func page(preferred: [String] = [], at version: AssistantEvidenceVersion) throws -> [(id: String, png: Data)] {
    let remaining = remainingPreviews(at: version)
    guard !remaining.isEmpty else { return [] }
    let unseen = Set(remaining)
    var chosen: [String] = []
    for id in preferred + remaining where unseen.contains(id) && !chosen.contains(id) {
      chosen.append(id)
      if chosen.count == Self.previewPageSize { break }
    }
    return try images(chosen, at: version)
  }

  private func images(_ ids: [String], at version: AssistantEvidenceVersion) throws -> [(id: String, png: Data)] {
    guard previewVersion == version else {
      throw VoiceAgentError.contextMismatch("preview.version",
        "expected=\(previewVersion?.diagnostic ?? "none") actual=\(version.diagnostic)", since: previewVersion?.revision)
    }
    return try ids.map { id in
      guard let png = candidates.first(where: { $0.id == id })?.png else {
        throw VoiceAgentError.contextMismatch("preview.candidate", "requested preview missing; available=\(candidates.count)")
      }
      return (id, png)
    }
  }

  struct Match: Equatable {
    let id: String
    let alreadyActive: Bool
  }

  struct Write {
    let id: String
    let modelArguments: [String: Any]
    let colored: Bool
    let mode: VoiceAgentFeatures.Mode?
    let commandArguments: [String: Any]
    let operation: String
    var saved = false
    var historical = false
    var receiptOperation: String {
      if saved { return AssistantFact.applyTF }
      return colored ? AssistantKnowledge.coloredPreviewTool : operation
    }

    func receipt(unchanged: Bool) -> String {
      if historical {
        return (unchanged ? "The historical settings were already active." : "Applied historical settings.") +
          " Verify the live render. The stored description is not current evidence."
      }
      if saved {
        return (unchanged ? "The saved RGBA curve was already active." : "Applied the saved RGBA curve.") +
          " Camera and clipping were not restored. Verify the current image."
      }
      if operation == "set_iso_value" {
        return unchanged ? "The selected isovalue for \(id) was already active." :
          "Applied the isovalue from \(id). The render mode is still ISO. Judge the result from the live render."
      }
      if colored {
        return unchanged
          ? "The selected alpha ramp and RGB tint are already active. No TF change. Verify the live render if it has not been checked."
          : "Applied the alpha ramp from \(id) and ramped to the requested RGB. The source image did not show this new color; verify the live render before claiming success."
      }
      return unchanged
        ? "The current RGB and alpha already match the selected preview \(id). No TF change."
        : "Applied the intensity settings represented by \(id) exactly, including RGB and alpha. This receipt confirms the settings, not that the whole request was met."
    }
  }

  func prepareWrite(_ name: String, arguments: [String: Any], at version: AssistantEvidenceVersion,
                    workspace: any AssistantWorkspace) async throws -> Write {
    guard let id = arguments["id"] as? String, let candidate = candidates.first(where: { $0.id == id }),
          previewVersion == version, deliveredPreviews.contains(id) else { throw VoiceAgentError.protocolViolation }
    let colored = name == AssistantKnowledge.coloredPreviewTool
    switch candidate.setting {
    case .isovalue(let value):
      guard !colored, workspace.features.modes.contains(.iso),
            workspace.operations().contains(where: { $0["name"] as? String == "set_iso_value" }) else {
        throw AssistantCommandRejection(detail: "This preview requires isovalue mode and cannot be tinted.")
      }
      return Write(id: id, modelArguments: arguments, colored: false, mode: .iso,
                   commandArguments: ["value": value], operation: "set_iso_value", historical: candidate.png == nil)
    case .transfer(let channel, let ramp, let palette):
      return try await transferWrite(candidate, channel: channel, ramp: ramp, palette: palette, colored: colored,
                                     arguments: arguments, at: version, workspace: workspace)
    }
  }

  private func transferWrite(_ candidate: Candidate, channel: Int, ramp: GSCRamp, palette: String, colored: Bool,
                             arguments: [String: Any], at version: AssistantEvidenceVersion,
                             workspace: any AssistantWorkspace) async throws -> Write {
    let tint: SIMD3<UInt8>?
    if colored {
      guard let rgb = arguments["rgb"] as? [Double], rgb.count == 3, rgb.allSatisfy({ (0...1).contains($0) }) else { throw VoiceAgentError.protocolViolation }
      let bytes = rgb.map { UInt8(($0 * 255).rounded()) }
      tint = SIMD3(bytes[0], bytes[1], bytes[2])
    } else { tint = nil }
    let table = try await workspace.execute("get_transfer_function", arguments: ["channel": channel], at: version)
    let tf = table["structuredContent"] as? [String: Any] ?? [:]
    guard let count = tf["originalSampleCount"] as? Int ?? (tf["samples"] as? [[Int]])?.count,
          (2...65536).contains(count) else { throw VoiceAgentError.commandFailed }
    let samples = ramp.samples(count: count, rainbow: palette == "rainbow", tint: tint)
      .map { [Int($0.x), Int($0.y), Int($0.z), Int($0.w)] }
    return Write(id: candidate.id, modelArguments: arguments, colored: colored, mode: candidate.mode,
                 commandArguments: ["channel": channel, "samples": samples], operation: "set_transfer_function",
                 historical: candidate.png == nil)
  }

  static func addContext(to context: inout [String: Any], match matchingPreview: Match?, verifiesVisually: Bool) {
    if let matchingPreview {
      context[verifiesVisually ? "applied_preview" : "matching_preview"] = matchingPreview.id
      if matchingPreview.alreadyActive { context["matching_preview_already_active"] = true }
    }
  }

  static func instructions(for names: Set<String>, match matchingPreview: Match?, verifiesVisually: Bool) -> [String] {
    var notes: [String] = []
    let matchingPreviewAlreadyActive = !verifiesVisually && matchingPreview?.alreadyActive == true
    if names.contains(AssistantKnowledge.coloredPreviewTool) { notes.append(Self.previewApplicationInstructions) }
    if matchingPreviewAlreadyActive {
      notes.append("The selected preview already matched the active settings. Finish or advance and say the matching view was already active; do not claim a change or run another check for this outcome.")
    } else if matchingPreview != nil && !verifiesVisually {
      notes.append("The current settings match the preview selected for this goal. That image already establishes the preview's appearance. Finish or advance without another screenshot or adjustment for the same outcome.")
    }
    return notes
  }

  private static let nextPreviewsTool: [String: Any] = [
    "name": "inspect.previews", "description": "Attach the next up to \(previewPageSize) unseen internal previews. Call with {} to advance; optional ids prioritize specific unseen previews. Old or unknown IDs do not change which previews are eligible. The user cannot see these images.",
    "inputSchema": ["type": "object", "additionalProperties": false,
                    "properties": ["ids": ["type": "array", "minItems": 1, "maxItems": previewPageSize, "items": ["type": "string"]]]],
  ]

  private static func applyPreviewTools(ids: [String], tintable: [String]) -> [[String: Any]] {
    let id: [String: Any] = ["type": "string", "enum": ids]
    let rgb: [String: Any] = ["type": "array", "minItems": 3, "maxItems": 3,
                              "items": ["type": "number", "minimum": 0, "maximum": 1]]
    return [
      ["name": "apply_preview", "description": "Apply the inspected preview's exact settings and render mode.",
       "inputSchema": ["type": "object", "additionalProperties": false, "required": ["id"],
                       "properties": ["id": id]]],
      ["name": AssistantKnowledge.coloredPreviewTool,
       "description": "Keep the preview's render mode and alpha ramp and ramp RGB from zero to the supplied color. Replaces all four components.",
       "inputSchema": ["type": "object", "additionalProperties": false, "required": ["id", "rgb"],
                       "properties": ["id": ["type": "string", "enum": tintable], "rgb": rgb]]],
    ]
  }

  private static let previewApplicationInstructions = """
  A colored preview keeps the selected alpha ramp and ramps RGB to the chosen color. Verify the tint on the live render, not on the source image.
  """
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
