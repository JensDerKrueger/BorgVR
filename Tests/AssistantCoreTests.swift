import CoreGraphics
import Foundation
import ImageIO

private enum Failure: Error { case unexpected(String) }

private func check(_ condition: Bool, _ message: String) throws {
  if !condition { throw Failure.unexpected(message) }
}

private final class ModelAPIFixture: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else { return }
    let status: Int
    let body: String
    let token = request.value(forHTTPHeaderField: "Authorization")
    switch (url.host, request.httpMethod, url.path, token) {
      case ("api.openai.com", "GET", "/v1/models", "Bearer draft-key"):
        status = 200
        body = """
        {"data":[{"id":"gpt-6.2-sol"},{"id":"gpt-5.4-mini-2026-03-17"},{"id":"gpt-6.2-sol"},
                 {"id":"gpt-image-2.6-flare"},{"id":"text-embedding-3-small"},{"id":"gpt-realtime-2"},
                 {"id":"gpt-4-turbo"},{"id":"gpt-5.4-pro"},{"id":"gpt-6.2-sol-preview"},
                 {"id":"gpt-5.4-mini-2099-01-01"},{"id":"ft:gpt-5.4-mini:custom"}]}
        """
      case ("api.openai.com", "GET", "/v1/models", "Bearer incompatible-key"):
        status = 200
        body = #"{"data":[{"id":"gpt-4-turbo"},{"id":"whisper-1"}]}"#
      case ("api.openai.com", "GET", "/v1/models", "Bearer forbidden-key"):
        status = 403
        body = #"{"error":{"message":"Missing models permission"}}"#
      case ("vllm.example", "GET", "/v1/models", "Bearer local-key"):
        status = 200
        body = #"{"data":[{"id":"Qwen/local"},{"id":"adapter"}]}"#
      case ("vllm.example", "POST", "/v1/chat/completions", "Bearer context-key"):
        status = 400
        body = #"{"error":{"message":"This model's maximum context length is 16384 tokens. Got 17892 tokens. private prompt","type":"BadRequestError","code":400}}"#
      case ("vllm.example", "POST", "/v1/chat/completions", "Bearer invalid-key"):
        status = 400
        body = #"{"error":{"message":"Invalid image: private prompt","type":"BadRequestError","code":400}}"#
      case ("vllm.example", "POST", "/v1/chat/completions", "Bearer rejected-key"),
           ("api.openai.com", "POST", "/v1/responses", "Bearer rejected-key"):
        status = 502
        body = "private gateway details"
      case ("vllm.example", "POST", "/v1/chat/completions", "Bearer local-key"),
           ("api.openai.com", "POST", "/v1/responses", "Bearer phase-key"):
        let payload = requestBody().flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let cloud = url.host == "api.openai.com"
        let format = (payload?["text"] as? [String: Any])?["format"] as? [String: Any]
        let grammar = (payload?["structured_outputs"] as? [String: String])?["grammar"]
        let intake = format?["name"] as? String == "borgvr_intake" || grammar?.contains("item ::=") == true
        let stateUpdate = format?["name"] as? String == "borgvr_state_update" || grammar?.contains(#"\"notes\""#) == true
        guard intake || stateUpdate else {
          client?.urlProtocol(self, didFailWithError: Failure.unexpected("Missing auxiliary schema"))
          return
        }
        let result = intake ? #"{"items":[{"kind":"information","text":"Das ist unten.","visual":false}]}"# : #"{"notes":["A model note."]}"#
        let response: [String: Any] = cloud
          ? ["status": "completed", "output": [["type": "message", "content": [["type": "output_text", "text": result]]]]]
          : ["choices": [["finish_reason": "stop", "message": ["content": result]]]]
        status = 200
        body = (try? VoiceAgentPolicy.encoded(response)) ?? ""
      case ("api.openai.com", "GET", "/v1/models/gpt-manual", "Bearer vision-key"),
           ("api.openai.com", "GET", "/v1/models/gpt-manual", "Bearer wrong-color"):
        status = 200
        body = #"{"id":"gpt-manual"}"#
      case ("api.openai.com", "POST", "/v1/responses", "Bearer vision-key"),
           ("api.openai.com", "POST", "/v1/responses", "Bearer wrong-color"):
        guard testImageAndSchemaPresent else {
          client?.urlProtocol(self, didFailWithError: Failure.unexpected("OpenAI compatibility test must use a valid PNG and a strict schema"))
          return
        }
        status = 200
        let color = token == "Bearer vision-key" ? "Red" : "Blue"
        body = #"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"{\"kind\":\"finish\",\"text\":\"\#(color)\"}"}]}]}"#
      default:
        client?.urlProtocol(self, didFailWithError: Failure.unexpected("incorrect model API request"))
        return
    }
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  private var testImageAndSchemaPresent: Bool {
    guard let data = requestBody(),
          let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          payload["model"] as? String == "gpt-manual",
          payload["store"] as? Bool == false,
          let text = payload["text"] as? [String: Any],
          let format = text["format"] as? [String: Any],
          format["type"] as? String == "json_schema", format["strict"] as? Bool == true,
          let input = payload["input"] as? [[String: Any]], input.count == 1,
          let content = input.first?["content"] as? [[String: Any]],
          let imageURL = content.last?["image_url"] as? String,
          content.last?["type"] as? String == "input_image", imageURL.hasPrefix("data:image/png;base64,"),
          let png = Data(base64Encoded: String(imageURL.dropFirst("data:image/png;base64,".count))),
          let source = CGImageSourceCreateWithData(png as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
    return image.width == 32 && image.height == 32
  }

  private func requestBody() -> Data? {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = stream.read(&buffer, maxLength: buffer.count)
      if count < 0 { return nil }
      if count == 0 { return result }
      result.append(contentsOf: buffer.prefix(count))
    }
  }
}

@MainActor
private final class Workspace: AssistantWorkspace {
  var revision: UInt64 = 0
  let opening = UUID()
  var supportsDatasetChanges = false
  var hasDataset = true
  var rendererReady = true
  var manualRotation = 0.0
  var manualDomains: [String: UInt64] = [:]
  static let sweepTransitionWidth = 0.06
  static let originalTF = (0...256).map { index in [index % 256, 120, 230, (index * 7) % 256] }
  var transferFunction = originalTF
  var scans: [[[Int]]] = []
  var cancelSweep = false
  var failSweep = false
  private var renderedTF: [[Int]]?
  var sparsePreviewSize: Int?
  var sweepImage: ((Int) throws -> Data)?
  var changes: [[[Int]]] = []
  var comparesTransferFunctionWrites = false
  var componentChanges: [[String: Any]] = []
  var comparesComponentWrites = false
  var rotations: [[String: Any]] = []
  var screenshots: [[String: Any]] = []
  var screenshotTFs: [[[Int]]] = []
  var datasetDescription: String?
  var datasetMetadata: [String: Any]?
  var boundingBoxes: [Bool] = []
  var supportsLitRenderMode = false
  var features = VoiceAgentFeatures()
  var transfer2DPage: [String: Any]?
  var initialRenderMode = "transfer_function"
  var renderModes: [String] = []
  var scanModes: [String] = []
  var screenshotModes: [String] = []
  var onScreenshot: ((Int) throws -> Void)?
  var measurementReads = 0
  var failNextMeasurementRead = false
  var reverseCatalog = false
  var clips = 0
  var focusImageID: String?
  var focusCalls = 0
  var acceptsRotation = true
  var timeoutAfterRotation = false
  var evidenceVersion: AssistantEvidenceVersion { .init(opening: hasDataset ? opening : nil, revision: revision) }
  func manualChangeDomains(since revision: UInt64) -> [String] {
    manualDomains.compactMap { $0.value > revision ? $0.key : nil }.sorted()
  }
  func waitForUser() async throws { try Task.checkCancellation() }
  func snapshot() throws -> [String: Any] {
    if !hasDataset { return ["rendererReady": false] }
    var state: [String: Any] = ["renderMode": renderModes.last ?? initialRenderMode, "rendererReady": rendererReady]
    state["renderingOptions"] = ["datasetBoundingBoxVisible": boundingBoxes.last ?? false]
    let halfAngle = rotations.compactMap { ($0["degrees"] as? NSNumber)?.doubleValue }.reduce(manualRotation, +) * .pi / 360
    state["transform"] = ["rotation": [0, sin(halfAngle), 0, cos(halfAngle)], "translation": [0, 0, 0], "scale": [1, 1, 1]]
    if let datasetMetadata { state["dataset"] = datasetMetadata }
    else if let datasetDescription { state["dataset"] = ["description": datasetDescription, "dimensions": [512, 512, 512]] }
    return state
  }
  func decodePreviewFrame(_ png: Data) -> (any AssistantPreviewFrame)? {
    RenderPreviewImage.decodePNG(png).map { BorgVRVoicePreview(image: $0) }
  }

  func operations() -> [[String: Any]] {
    var catalog: [[String: Any]] = [["name": "get_transfer_function",
      "inputSchema": ["type": "object", "properties": ["channel": ["type": "integer"]]]],
     ["name": "set_transfer_function", "inputSchema": ["type": "object", "required": ["samples"], "properties": [
       "channel": ["type": "integer", "minimum": 0, "maximum": 3],
       "samples": ["type": "array", "minItems": 1, "maxItems": 65536, "items": ["type": "array", "minItems": 4,
         "maxItems": 4, "items": ["type": "integer", "minimum": 0, "maximum": 255]]]]]],
     ["name": "wait_until_rendered", "inputSchema": ["type": "object"]],
     ["name": "capture_screenshot", "inputSchema": ["type": "object", "properties": [
       "max_width": ["type": "integer"], "include_alpha": ["type": "boolean", "default": true]]]],
     ["name": "set_transfer_function_component", "inputSchema": ["type": "object", "required": ["channel", "component", "points"],
       "properties": ["channel": ["type": "integer"], "component": ["type": "integer"],
                      "points": ["type": "array", "items": ["type": "array", "items": ["type": "number"]]]]]],
     ["name": "set_clipping", "inputSchema": ["type": "object", "properties": [:]]],
     ["name": "list_measurements", "description": "List the measurements in the current dataset.",
      "inputSchema": ["type": "object", "additionalProperties": false, "properties": [:]]],
     ["name": "set_bounding_box", "description": "Show or hide the bounding box around the current volume.",
      "inputSchema": ["type": "object", "additionalProperties": false, "required": ["visible"],
                      "properties": ["visible": ["type": "boolean"]]]],
     ["name": "rotate_view", "inputSchema": ["type": "object", "additionalProperties": false, "required": ["axis", "degrees"],
       "properties": ["axis": ["type": "array", "minItems": 3, "maxItems": 3, "items": ["type": "number"]],
                      "degrees": ["type": "number"]]]]]
    if focusImageID != nil {
      catalog.append(["name": "focus_at", "inputSchema": ["type": "object",
        "required": ["screenshot_id", "x", "y"], "properties": [
          "screenshot_id": ["type": "string"], "x": ["type": "number"], "y": ["type": "number"]]]])
    }
    if supportsLitRenderMode {
      catalog.append(["name": "set_render_mode", "inputSchema": ["type": "object", "required": ["mode"],
        "properties": ["mode": ["type": "string", "enum": ["transfer_function", "transfer_function_lighting",
          "transfer_function_2d", "transfer_function_2d_lighting"]]]]])
    }
    if transfer2DPage != nil {
      for name in ["get_transfer_function_2d", "set_transfer_function_2d"] {
        catalog.append(["name": name, "inputSchema": ["type": "object", "properties": [:]]])
      }
      return VoiceAgentPolicy.catalog(catalog, vision: false, transferFunctions: true, images: true, features: features)
    }
    if supportsDatasetChanges {
      if !hasDataset { catalog = [] }
      catalog.append(["name": "open_dataset", "inputSchema": ["type": "object", "required": ["id"],
        "properties": ["id": ["type": "string"]]]])
      let names = ["search_datasets", hasDataset ? "close_dataset" : "import_volume"]
      catalog += names.map { ["name": $0, "inputSchema": ["type": "object", "properties": [:]]] }
    }
    return reverseCatalog ? Array(catalog.reversed()) : catalog
  }

  func execute(_ operation: String, arguments: [String: Any], at version: AssistantEvidenceVersion) async throws -> [String: Any] {
    try Task.checkCancellation()
    try check(version == evidenceVersion, "stale workspace access")
    switch operation {
      case "search_datasets":
        let matches = (1...145).map { ["id": UUID().uuidString, "description": "Catalog entry \($0)"] }
        return ["structuredContent": ["matches": matches, "totalMatches": matches.count]]
      case "open_dataset", "close_dataset":
        hasDataset = operation == "open_dataset"
        return ["structuredContent": ["ok": true]]
      case "get_transfer_function": return ["structuredContent": ["channel": arguments["channel"] as? Int ?? 0, "samples": transferFunction]]
      case "get_transfer_function_2d": return ["structuredContent": transfer2DPage!]
      case "wait_until_rendered":
        renderedTF = transferFunction
        return ["structuredContent": ["ok": true]]
      case "capture_screenshot":
        let png: Data
        if let renderedTF {
          try check(renderedTF == transferFunction && transferFunction != Self.originalTF,
                    "The sweep captured a frame without its live transfer function")
          self.renderedTF = nil
          scans.append(renderedTF)
          scanModes.append(renderModes.last ?? initialRenderMode)
          if cancelSweep { withUnsafeCurrentTask { $0?.cancel() } }
          if failSweep { throw VoiceAgentError.commandFailed }
          let midpoint = renderedTF.firstIndex { $0[3] >= 128 } ?? renderedTF.count
          let low = Double(midpoint) / Double(renderedTF.count - 1) - Self.sweepTransitionWidth / 2
          if let sweepImage {
            png = try sweepImage(scans.count - 1)
          } else if let size = sparsePreviewSize {
            png = try Self.image(visible: low < 0.73, canvas: 64, extent: size)
          } else {
            png = try Self.image(visible: low < 0.73, gray: low < 0.23 ? 0.35 : 0.75)
          }
        } else {
          screenshots.append(arguments)
          screenshotTFs.append(transferFunction)
          let mode = renderModes.last ?? initialRenderMode
          screenshotModes.append(mode)
          try onScreenshot?(screenshots.count)
          png = try Self.image(visible: transferFunction != Self.originalTF || !componentChanges.isEmpty || supportsLitRenderMode,
                               gray: mode.hasSuffix("_lighting") ? 0.55 : 1)
        }
        var image: [String: Any] = ["content": [["type": "image", "data": png.base64EncodedString()]]]
        if let focusImageID { image["structuredContent"] = ["screenshotId": focusImageID] }
        return image
      case "focus_at":
        try check(arguments["screenshot_id"] as? String == focusImageID, "Focus used the wrong screenshot")
        focusCalls += 1
        if focusCalls == 1 { return ["structuredContent": ["not_applied": true, "reason": "Background hit"]] }
        return ["structuredContent": ["ok": true]]
      case "set_transfer_function":
        let samples = arguments["samples"] as! [[Int]]
        if comparesTransferFunctionWrites && samples == transferFunction {
          return ["structuredContent": ["ok": true, "changed": false]]
        }
        transferFunction = samples
        changes.append(transferFunction)
        return ["structuredContent": ["ok": true]]
      case "set_transfer_function_component":
        if comparesComponentWrites, let previous = componentChanges.last,
           NSDictionary(dictionary: previous).isEqual(to: arguments) {
          return ["structuredContent": ["ok": true, "changed": false]]
        }
        componentChanges.append(arguments)
        return ["structuredContent": ["ok": true]]
      case "set_clipping":
        clips += 1
        return ["structuredContent": ["ok": true]]
      case "set_bounding_box":
        boundingBoxes.append(arguments["visible"] as! Bool)
        return ["structuredContent": ["ok": true]]
      case "set_render_mode":
        renderModes.append(arguments["mode"] as! String)
        return ["structuredContent": ["ok": true]]
      case "list_measurements":
        measurementReads += 1
        if failNextMeasurementRead {
          failNextMeasurementRead = false
          throw VoiceAgentError.timedOut
        }
        return ["structuredContent": ["measurements": []]]
      case "rotate_view":
        if arguments["axis"] as? [Int] == [0, 0, 0] {
          return ["structuredContent": ["ok": false, "not_applied": true, "error": "Rotation must not be zero."]]
        }
        guard acceptsRotation else { return ["structuredContent": ["ok": true, "not_applied": true]] }
        rotations.append(arguments)
        if timeoutAfterRotation { throw VoiceAgentError.timedOut }
        var receipt = try snapshot()
        receipt["completedFrame"] = 123
        receipt["changed"] = true
        return ["structuredContent": receipt]
      default: throw Failure.unexpected(operation)
    }
  }

  static func image(visible: Bool, gray: CGFloat = 0.75, canvas: Int = 12, extent: Int = 12,
                    stripes: [CGFloat]? = nil) throws -> Data {
    let context = CGContext(data: nil, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: 4 * canvas,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    if let stripes {
      let width = CGFloat(canvas) / CGFloat(stripes.count)
      for (index, value) in stripes.enumerated() {
        context.setFillColor(red: value, green: value, blue: value, alpha: 1)
        context.fill(CGRect(x: CGFloat(index) * width, y: 0, width: width, height: CGFloat(canvas)))
      }
    } else if visible {
      context.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
      context.fill(CGRect(x: 0, y: 0, width: extent, height: extent))
    }
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    try check(CGImageDestinationFinalize(destination), "PNG encoding")
    return data as Data
  }
}

@MainActor
private class Model: AssistantDecisionModel {
  var step = 0
  var parsedMessages: [String] = []
  var stateInputs: [AssistantStateInput] = []
  var reviewed = 0
  var reviewedObservations: [[AssistantReplyObservation]] = []
  var reviewedVisualEvidence: [Bool] = []
  var reviewedExistingPreviewMatches: [Bool] = []
  let next: (Int, AssistantModelInput) throws -> AssistantDecision
  let review: (String, AssistantDecision.Kind, String) throws -> AssistantReplyVerdict
  let intake: (String) throws -> [AssistantIntake.Item]
  let update: (Int, AssistantStateInput) throws -> [String]
  let fillsGoalCheck: Bool
  init(intake: @escaping (String) throws -> [AssistantIntake.Item] = { [.init(kind: .task, text: $0)] },
       update: @escaping (Int, AssistantStateInput) throws -> [String] = { _, input in input.notes },
       review: @escaping (String, AssistantDecision.Kind, String) throws -> AssistantReplyVerdict = { _, _, _ in .accept },
       fillsGoalCheck: Bool = true,
       _ next: @escaping (Int, AssistantModelInput) throws -> AssistantDecision) {
    self.intake = intake
    self.update = update
    self.review = review
    self.fillsGoalCheck = fillsGoalCheck
    self.next = next
  }
  func parseInput(_ message: String) async throws -> AssistantIntake {
    parsedMessages.append(message)
    return try .init(items: intake(message))
  }
  func updateState(_ input: AssistantStateInput) async throws -> [String] {
    stateInputs.append(input)
    return try update(stateInputs.count - 1, input)
  }
  func decide(_ input: AssistantModelInput) async throws -> AssistantDecision {
    defer { step += 1 }
    var decision = try next(step, input)
    if fillsGoalCheck, input.requiresGoalCheck, decision.goalCheck == nil {
      decision.goalCheck = .init(status: .notApplicable, finding: "This fixture does not assess the render.")
    }
    return decision
  }
  func reviewUnconfirmedReply(request: String, kind: AssistantDecision.Kind, draft: String,
                              observations: [AssistantReplyObservation], visualEvidenceShown: Bool,
                              matchingPreviewAlreadyActive: Bool) async throws -> AssistantReplyVerdict {
    reviewed += 1
    reviewedObservations.append(observations)
    reviewedVisualEvidence.append(visualEvidenceShown)
    reviewedExistingPreviewMatches.append(matchingPreviewAlreadyActive)
    return try review(request, kind, draft)
  }
  static func decision(_ kind: AssistantDecision.Kind, _ operation: String? = nil, _ args: [String: Any] = [:],
                       text: String? = nil, route: AssistantDecision.Route? = nil,
                       status: AssistantDecision.SubgoalStatus? = nil, assessment: AssistantDecision.Assessment? = nil,
                       goalCheck: AssistantDecision.GoalCheck? = nil,
                       orientationCheck: AssistantDecision.OrientationCheck? = nil) throws -> AssistantDecision {
    .init(kind: kind, operation: operation, arguments: try VoiceAgentPolicy.encoded(args),
          focus: "intensity evidence", text: text, route: route, subgoalStatus: status, assessment: assessment,
          goalCheck: goalCheck, orientationCheck: orientationCheck)
  }
}

@MainActor
private final class SweepModel: Model, AssistantPreviewModel {
  var omitFirstDescription = false
  var batches: [[String]] = []
  var descriptionContexts: [AssistantPreviewDescriptionContext] = []
  var selectionRequests: [String] = []
  var selectionInstructions: [String] = []
  let select: (String, [AssistantPreviewDescription]) throws -> AssistantPreviewSelection

  init(visual: Bool, select: @escaping (String, [AssistantPreviewDescription]) throws -> AssistantPreviewSelection,
       next: @escaping (Int, AssistantModelInput) throws -> AssistantDecision) {
    self.select = select
    super.init(intake: { [.init(kind: .task, text: $0, visual: visual)] }, fillsGoalCheck: false, next)
  }

  func describePreviews(_ images: [(id: String, png: Data)], context: AssistantPreviewDescriptionContext) async throws -> [String] {
    try check((1...5).contains(images.count) && images.allSatisfy { !$0.png.isEmpty }, "Invalid sweep description batch")
    batches.append(images.map(\.id))
    descriptionContexts.append(context)
    let start = omitFirstDescription && batches.count == 1 ? 1 : 0
    return images.dropFirst(start).map { "Rendered evidence for \($0.id)" }
  }

  func selectPreview(request: String, instructions: String, descriptions: [AssistantPreviewDescription]) async throws -> AssistantPreviewSelection {
    selectionInstructions.append(instructions)
    selectionRequests.append(request)
    return try select(request, descriptions)
  }
}

@main
@MainActor
struct AssistantCoreTests {
  static func main() async throws {
    let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    let knowledge = try AssistantKnowledge.load(data)
    try await testGSCImaging()
    try await testEditedSweep(data)
    try await testTextOnlyScript()
    try await testCustomPreviewReport()
    if let folder = ProcessInfo.processInfo.environment["BORGVR_SWEEP_REPLAY"] {
      try await replaySweep(knowledge, folder: URL(fileURLWithPath: folder))
    }
    try await testDatasetGraph(knowledge)
    try await testVisualOpenContext(knowledge)
    try await testVisibilityGraph(knowledge, data: data)
    try await testFeatureChanges(knowledge)
    try await testPoseBoxGuidance(knowledge)
    try await testOrientationWorkflow(knowledge)
    try await testOrientationWorkflowInterruption(knowledge)
    try await testLanguageIndependentGuidance(knowledge, data: data)
    try await testGuidanceBeforeDirectChange(knowledge)
    try await testMethodGuidanceDuringReview(knowledge)
    try await testTransferFunctionAlreadyVisible(knowledge)
    try await testUnchangedTransferFunctionReceipt(knowledge)
    try await testAlreadyActiveSweepPreview(knowledge)
    try await testColoredSweepPreview(knowledge)
    try await testDescribedSweepSelection(knowledge)
    try await testToolReceiptLifetime(knowledge)
    try await testSparseThresholdTransitions(knowledge)
    try await testSweepUsesLastSelectedReference(knowledge)
    let available: Set<String> = ["inspect.intensity_bands", "set_transfer_function_component"]
    let sweepRules = knowledge.guidancePlan(for: "inspect.intensity_bands")
    let sweepGuidance = knowledge.guidance(sweepRules.after, for: available)
    let component = "set_transfer_function_component"
    let changeRules = knowledge.guidance(knowledge.guidancePlan(for: component).before, for: [component])
    let readRules = knowledge.guidance(knowledge.guidancePlan(for: "get_transfer_function").after, for: ["get_transfer_function", component])
    try check(Set(sweepGuidance.map(\.id)) == ["intensity.component", "view.alpha_threshold"] &&
              sweepGuidance.map(\.text) == changeRules.map(\.text) && changeRules.map(\.text) == readRules.map(\.text),
              "Sweep, curve reading and component edits did not share the 1D rules")
    let rgbaRule = sweepGuidance.first { $0.id == "intensity.component" }?.text ?? ""
    try check(rgbaRule.contains("start with the intensity sweep when available") &&
              rgbaRule.contains("most informative preview") &&
              rgbaRule.contains("use it with the requested color") &&
              rgbaRule.contains("Only edit components directly if no preview fits or the sweep is unavailable") &&
              rgbaRule.contains("Honor explicit requests for partial edits"), "The shared rule did not prioritize sweep selection")
    let viewTools = available.union(["rotate_view", "set_transform", "zoom_to_fit", "focus_at", "set_clipping", "set_render_mode", "set_lighting", "set_iso_value",
                                     "edit_volume", "capture_screenshot"])
    let viewIDs = knowledge.initialRuleIDs(in: knowledge.decisionGraph?.scoped(datasetOpen: true))
    let viewRules = knowledge.guidance(viewIDs, for: viewTools).map(\.text).joined(separator: " ")
    func methodRules(_ method: String) -> Set<String> {
      Set(knowledge.decisionGraph?.node(method)?.ruleIDs ?? [])
    }
    let framing = knowledge.guidance(methodRules("visibility.transform"), for: viewTools).map(\.text).joined(separator: " ")
    let clipping = knowledge.guidance(methodRules("visibility.clipping"), for: viewTools).map(\.text).joined(separator: " ")
    let rendering = methodRules("visibility.rendering")
    try check(viewIDs == ["state.before_guessing", "view.visibility", "view.focus", "view.sweep", "view.editing"] &&
              viewRules.contains("before choosing a method") && clipping.contains("reversible clipping") &&
              knowledge.guidance(rendering, for: viewTools).contains { $0.text.contains("matching _lighting variant") } &&
              viewRules.contains("Edit voxels only when the user requests a change to the volume data"),
              "the visibility goal did not prioritize choosing between the available methods")
    try check(viewRules.contains("already visible") && viewRules.contains("uncropped overview") &&
              viewRules.contains("inspect.intensity_bands") &&
              clipping.contains("perpendicular to the viewing direction") && clipping.contains("viewer-facing end") &&
              viewRules.contains("visible point on the target") && framing.contains("zoom_to_fit") &&
              viewRules.contains("before any detail zoom"),
              "Visibility planning must distinguish framing, intensity separation and depth before acting")
    let verification = knowledge.guidance(
      knowledge.guidancePlan(for: "capture_screenshot", preferredMethod: "visibility.transform").after, for: viewTools
    )
    let alpha = changeRules.first { $0.id == "view.alpha_threshold" }
    let iso = knowledge.guidance(rendering, for: ["set_iso_value"]).first { $0.id == "view.iso" }
    try check(alpha?.text.contains("shift both alpha ramp stops left") == true &&
              iso?.text.contains("first lower the isovalue") == true &&
              !knowledge.guidance(knowledge.guidancePlan(for: "set_transfer_function_2d").before, for: viewTools)
                .contains { $0.id == "view.alpha_threshold" },
              "Threshold recovery must be available before choosing a tool and scoped to the enabled controls")
    try check(iso?.text.contains("Isovalue mode already uses lighting") == true &&
              framing.contains("small change of viewing angle") &&
              verification.contains { $0.id == "render.verify" && $0.text.contains("isolation or highlighting unless requested") },
              "Structure recognition needs shading, overlap and completion guidance during framing")
    try check(!knowledge.guidance(rendering, for: ["set_lighting"]).contains { $0.id == "view.rendering" },
              "Lighting parameters alone must not advertise a render-mode switch")
    let limited = knowledge.guidance(viewIDs, for: ["set_clipping", "set_render_mode", "set_transform"])
    try check(!limited.contains { $0.text.contains("inspect.intensity_bands") || $0.text.contains("isovalue") ||
                                 $0.text.contains("focus_at") || $0.text.contains("zoom_to_fit") },
              "Visibility planning advertised unavailable tools")
    let replaced = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: #""kind": "script""#, with: #""kind": "shell""#).utf8)
    do { _ = try AssistantKnowledge.load(replaced); throw Failure.unexpected("unknown operation accepted") }
    catch is DecodingError {}

    let app = Workspace()
    var chosen: String?
    var alternative: String?
    var chosenOpacity: VoiceAgentPreviewOpacity?
    let model = Model { step, input in
      switch step {
        case 0:
          try check(input.catalog.contains { $0["name"] as? String == "inspect.intensity_bands" } &&
                    input.catalog.contains { $0["name"] as? String == "set_transfer_function_component" } &&
                    !input.catalog.contains { $0["name"] as? String == "set_transfer_function" } &&
                    !input.system.contains("start with the intensity sweep when available") && !input.context.contains("expert_guidance") &&
                    !input.context.contains("Verify the tint on the live render"),
                    "the available workflow was missing or its guidance was sent before it was selected")
          let sweep = input.catalog.first { $0["name"] as? String == "inspect.intensity_bands" }
          try check((sweep?["description"] as? String)?.contains("before editing components") == true,
                    "The initial catalog did not prioritize the sweep")
          try check(input.system.contains("Internal tool results are not a user interface"), "Missing general collaboration instruction")
          return try Model.decision(.tool, "inspect.intensity_bands")
        case 1:
          let expectedCurves = (0...100).map { step in
            let threshold = Double(step) / 100
            let curve = VoiceAgentPreviewOpacity(.smoothstep, low: threshold, high: threshold + Workspace.sweepTransitionWidth)!
            return (0...256).map { index in
              let value = Int((255 * curve.alpha(at: Float(index) / 256)).rounded())
              return [value, value, value, value]
            }
          }
          try check(app.scans == expectedCurves &&
                    app.changes == app.scans + [Workspace.originalTF] && app.transferFunction == Workspace.originalTF,
                    "Sweep did not advance in one-percent steps with identical RGBA values or restore the exact original")
          try check(!input.images.isEmpty && input.images.count <= 5, "preview image not attached")
          let context = try VoiceAgentPolicy.decode(input.context)
          let guidance = context["expert_guidance"] as? [[String: String]] ?? []
          let notes = context["decision_notes"] as? [String] ?? []
          let colorRule = guidance.first { $0["id"] == "intensity.component" }?["text"] ?? ""
          try check(Set(guidance.compactMap { $0["id"] }) == ["intensity.component", "view.transfer", "view.alpha_threshold"] &&
                    !input.system.contains("start with the intensity sweep when available"),
                    "Sweep evidence did not carry just the 1D TF guidance")
          try check(colorRule.contains("use it with the requested color") &&
                    notes.contains { $0.contains("keeps the selected alpha ramp") && $0.contains("Verify the tint on the live render") },
                    "A colored preview was not the default once an image was shown")
          let events = context["events"] as? [[String: Any]] ?? []
          let report = events.last?["result"] as? [String: Any]
          let transitions = report?["transitions"] as? [[String: Any]] ?? []
          try check(report?["mode"] as? String == "smoothstep" && transitions.count == 2,
                    "the sweep missed a color-only transition or kept unchanged frames")
          guard let first = transitions.first, let reference = first["reference_threshold"] as? Double,
                let crossed = first["crossed_threshold"] as? Double,
                let candidate = first["candidate_threshold"] as? Double else {
            throw Failure.unexpected("missing sweep reference or threshold")
          }
          try check(reference == 0 && (0.23...0.24).contains(crossed) &&
                    abs(candidate - crossed - 0.04) < 1e-9 &&
                    input.images.map(\.id) == transitions.compactMap { $0["candidate_id"] as? String },
                    "A candidate should be kept four steps after the difference crosses the cutoff")
          chosen = input.images[0].id
          alternative = input.images[1].id
          chosenOpacity = VoiceAgentPreviewOpacity(.smoothstep, low: candidate, high: candidate + Workspace.sweepTransitionWidth)
          return try Model.decision(.tool, "apply_preview", ["id": chosen!])
        case 2:
          try check(app.changes.count == app.scans.count + 2 && input.context.contains("Applied the intensity settings"), "selection not confirmed")
          let context = try VoiceAgentPolicy.decode(input.context)
          let event = (context["events"] as? [[String: Any]])?.last { $0["status"] as? String == "confirmed_change" }
          let guidance = context["expert_guidance"] as? [[String: String]] ?? []
          try check(event?["status"] as? String == "confirmed_change" && event?["arguments_omitted"] as? Bool == true &&
                    Set(guidance.compactMap { $0["id"] }) == ["intensity.component", "view.transfer", "view.alpha_threshold"] &&
                    event?["arguments"] == nil && input.images.isEmpty && !input.requiresGoalCheck &&
                    context["matching_preview"] as? String == chosen,
                    "The exact preview did not carry its existing evidence, or sent redundant verification")
          return try Model.decision(.tool, "apply_preview", ["id": alternative!])
        default:
          try check(!input.finalReplyOnly && input.images.isEmpty &&
                    app.changes.count == app.scans.count + 3 && app.screenshots.isEmpty,
                    "An already inspected alternative could not be applied without another screenshot")
          return try Model.decision(.finish, text: "Selected the observed threshold.")
      }
    }
    let outcome = try await BorgVRAssistantCore(workspace: app, model: model, knowledge: knowledge, imagesAllowed: true).run("Show the bones")
    try check(outcome.applied == 2 && app.changes.count == app.scans.count + 3, "An alternative preview could not be applied")
    try check(app.renderModes.isEmpty && Set(app.scanModes) == [app.initialRenderMode],
              "The script tried to switch modes without a render-mode tool")
    guard let chosenOpacity else { throw Failure.unexpected("No preview was selected") }
    let chosenStep = Int((chosenOpacity.low * 100).rounded())
    try check(app.changes[app.scans.count + 1] == app.scans[chosenStep], "The applied RGBA curve differed from the observed Smoothstep")

    let fresh = Workspace()
    let stale = Model { step, input in
      if step == 0 { return try Model.decision(.tool, "inspect.intensity_bands") }
      if step == 1 {
        fresh.revision += 1
        return try Model.decision(.tool, "apply_preview", ["id": input.images[0].id])
      }
      try check(input.images.isEmpty && input.context.contains("user_state_changed"), "stale evidence retained after takeover")
      return try Model.decision(.ask, text: "What should stay visible?")
    }
    let asked = try await BorgVRAssistantCore(workspace: fresh, model: stale, knowledge: knowledge, imagesAllowed: true).run("Show the structure")
    try check(asked.awaitingAnswer && fresh.changes == fresh.scans + [Workspace.originalTF], "stale change applied")

    let interrupted = Workspace()
    interrupted.supportsLitRenderMode = true
    interrupted.cancelSweep = true
    let sweepTask = Task {
      try await BorgVRAssistantCore(workspace: interrupted, model: Model { _, _ in
        try Model.decision(.tool, "inspect.intensity_bands")
      }, knowledge: knowledge, imagesAllowed: true).run("Stop during the sweep")
    }
    do { _ = try await sweepTask.value; throw Failure.unexpected("cancelled sweep returned success") }
    catch is CancellationError {}
    try check(interrupted.scans.count == 1 && interrupted.changes == interrupted.scans &&
              interrupted.transferFunction == interrupted.scans.first && interrupted.renderModes == ["transfer_function_lighting"],
              "Stop did not leave the visible curve and mode in place")

    let failedSweep = Workspace()
    failedSweep.supportsLitRenderMode = true
    failedSweep.initialRenderMode = "isovalue"
    failedSweep.failSweep = true
    _ = try await BorgVRAssistantCore(workspace: failedSweep, model: Model { step, _ in
      if step == 0 { return try Model.decision(.tool, "inspect.intensity_bands") }
      return try Model.decision(.finish, text: "Sweep unavailable.")
    }, knowledge: knowledge, imagesAllowed: true).run("Inspect the intensity bands")
    try check(failedSweep.scans.count == 1 && failedSweep.changes == failedSweep.scans + [Workspace.originalTF] &&
              failedSweep.renderModes == ["transfer_function_lighting", "isovalue"],
              "An ordinary screenshot error did not restore the TF and mode")

    let stopped = Workspace()
    let cancelling = Model { _, _ in
      withUnsafeCurrentTask { $0?.cancel() }
      return try Model.decision(.tool, "set_transfer_function")
    }
    let task = Task {
      try await BorgVRAssistantCore(workspace: stopped, model: cancelling, knowledge: knowledge, imagesAllowed: false).run("Stop")
    }
    do { _ = try await task.value; throw Failure.unexpected("cancellation returned success") }
    catch is CancellationError {}
    try check(stopped.changes.isEmpty, "a late response mutated the app after cancellation")

    let textOnly = Workspace()
    let noImages = Model { _, input in
      try check(input.images.isEmpty && !input.catalog.contains { $0["name"] as? String == "inspect.intensity_bands" } &&
                !input.catalog.contains { $0["name"] as? String == "set_transfer_function" } &&
                !input.system.contains("An image difference is not a structure label"), "image workflow or full TF writes exposed")
      return try Model.decision(.finish, text: "Text only")
    }
    _ = try await BorgVRAssistantCore(workspace: textOnly, model: noImages, knowledge: knowledge, imagesAllowed: false).run("Do not share images")
    let request = AssistantModelInput(system: "rules", context: "work", images: [("demo", Data([1, 2, 3]))],
                                      catalog: [["name": "rotate_view"], ["name": "list_measurements"]])
    let vllm = String(decoding: try VoiceAgentModelClient.body(request, model: "local"), as: UTF8.self)
    try check(vllm.contains("structured_outputs") && vllm.contains("image_url") && !vllm.contains("input_image"), "bad vLLM payload")
    let local = try JSONSerialization.jsonObject(with: Data(vllm.utf8)) as! [String: Any]
    try check(local["max_tokens"] == nil && local["max_completion_tokens"] == nil,
              "normal vLLM decisions must leave the output token budget to the server")
    let localFormat = local["structured_outputs"] as? [String: String]
    let grammar = try AssistantDecision.vllmGrammar(operations: ["list_measurements", "rotate_view"])
    try check(localFormat == ["grammar": grammar] &&
              grammar.contains(#"ws ::= " "?"#) && grammar.contains(#""\"arguments\"" colon object"#) &&
              grammar.contains(#"terminal ::= "{" ws "\"kind\"" colon"#) &&
              grammar.contains(#"action ::= "{" ws "\"kind\"" colon "\"tool\"" comma "\"operation\"""#) &&
              grammar.contains(#"operation ::= "\"list_measurements\"" | "\"rotate_view\"""#) &&
              (local["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"] == false,
              "vLLM must distinguish replies from actions and constrain tool names")
    let reviewInput = AssistantModelInput(system: "review", context: "draft", images: [])
    let review = try JSONSerialization.jsonObject(with: VoiceAgentModelClient.body(reviewInput, model: "local",
                                                                                   reviewingReply: true)) as! [String: Any]
    let reviewFormat = review["structured_outputs"] as? [String: String]
    let reviewGrammar = reviewFormat?["grammar"] ?? ""
    try check(reviewFormat?["json"] == nil && reviewGrammar.contains("verdict") &&
              reviewGrammar.contains("action_in_text") && reviewGrammar.contains("unsupported_content_claim") &&
              reviewGrammar.contains(#"ws ::= " "?"#) && review["max_tokens"] as? Int == 128,
              "reply reviews must use a separate bounded grammar and budget")
    let cloud = try JSONSerialization.jsonObject(with: VoiceAgentModelClient.body(request, model: "cloud", provider: .openAI)) as! [String: Any]
    try check(cloud["max_output_tokens"] as? Int == 4096, "the vLLM experiment changed the OpenAI budget")
    let format = (cloud["text"] as? [String: Any])?["format"] as? [String: Any]
    let schema = format?["schema"] as? [String: Any]
    let operations = (schema?["properties"] as? [String: [String: Any]])?["operation"]?["enum"] as? [Any] ?? []
    try check(operations.compactMap { $0 as? String } == ["list_measurements", "rotate_view"] && operations.last is NSNull,
              "OpenAI must allow only supported tools or a reply without one")
    let content = ((cloud["input"] as! [[String: Any]])[0]["content"] as! [[String: Any]])
    try check(cloud["store"] as? Bool == false && content.last?["type"] as? String == "input_image", "bad OpenAI payload or persistence enabled")
    for (provider, output) in [(VoiceAgentModelProvider.vllm, #"{"choices":[{"finish_reason":"stop","message":{"content":"{\"kind\":\"finish\",\"text\":\"ok\"}"}}]}"#),
                               (.openAI, #"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"{\"kind\":\"finish\",\"operation\":null,\"arguments\":null,\"focus\":null,\"text\":\"ok\"}"}]}]}"#)] {
      let decision = try VoiceAgentModelClient.decision(from: Data(output.utf8), provider: provider)
      try check(decision.kind == .finish && decision.text == "ok", "provider output did not decode to the shared decision")
    }
    try await testToolClassification(knowledge)
    try await testConfirmedChanges(knowledge)
    try await testTrialFindings(knowledge)
    try await testCommandRejection(knowledge)
    try await testGoalVerification(knowledge)
    try await testAutomaticVisualVerification(knowledge)
    try await testImageFocus(knowledge)
    try await testControlImageCompletion(knowledge)
    try await testTaskPlan(knowledge)
    try await testSeparateStateUpdates(knowledge)
    try await testStateUpdateRepair(knowledge)
    try await testAuxiliaryRequestScopes()
    try await testFreshSweepFollowup(knowledge)
    try await testFreshSweepDescriptions(knowledge)
    try await testUnconfirmedReply(knowledge)
    try await testReadEvidenceHandoff(knowledge)
    try await testTransferReadHandoff(knowledge)
    try await testReplyRepairAfterObservation(knowledge)
    try await testReplyReviewKnowsAvailableObservations(knowledge)
    try await testUnsupportedClaimAndActionAnnouncement(knowledge)
    try await testStepText(knowledge)
    try await testNoProgress(knowledge)
    try await testDecisionFailures(knowledge)
    try await testTransferFunctionArgumentRepair(knowledge)
    try await testModelList()
    print("Swift assistant: sweep, exact application, stale evidence, cancellation, permissions, rules, and both provider contracts passed.")
  }

  private static func testLanguageIndependentGuidance(_ knowledge: AssistantKnowledge, data: Data) async throws {
    let bundled = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    let rules = bundled["rules"] as! [[String: Any]]
    try check(rules.allSatisfy { $0["topics"] == nil }, "The bundled guidance still has keyword lists")
    var legacy = bundled
    legacy["rules"] = rules.map { rule in
      var copy = rule
      copy["topics"] = ["knochen", "fixture_keyword"]
      return copy
    }
    let imported = try AssistantKnowledge.load(JSONSerialization.data(withJSONObject: legacy))
    var prefix: String?
    for (index, request) in ["Zeig mir die Knochen", "Fais ressortir la couche externe", "Can we see what's beneath that?"].enumerated() {
      let workspace = Workspace()
      let model = Model { _, input in
        let context = try VoiceAgentPolicy.decode(input.context)
        try check(context["request"] as? String == request && context["expert_guidance"] == nil &&
                  input.system.contains("For a visibility goal in a loaded volume") &&
                  !input.system.contains("start with the intensity sweep when available") &&
                  !input.system.contains("Red increases along local +X"),
                  "A request preloaded leaf rules or missed general guidance")
        if let prefix { try check(input.system == prefix, "Language or legacy topics changed the guidance prefix") }
        prefix = input.system
        return try Model.decision(.finish, text: "Done.")
      }
      _ = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: index == 0 ? knowledge : imported,
                                       imagesAllowed: true).run(request)
    }
    var oversized = bundled
    oversized["rules"] = (0..<8).map { ["id": "fixture.rule\($0)", "operations": [String](),
                                       "text": String(repeating: "a", count: 1600)] as [String: Any] }
    do {
      _ = try AssistantKnowledge.load(JSONSerialization.data(withJSONObject: oversized))
      throw Failure.unexpected("An oversized guidance prefix was accepted")
    } catch VoiceAgentError.protocolViolation {}

    var distributed = legacy
    distributed.removeValue(forKey: "decisionGraph")
    let operations = ["rotate_view", "set_clipping", "edit_volume", "set_render_mode", "set_lighting",
                      "set_transfer_function", "set_transform", "set_bounding_box"]
    distributed["rules"] = (0..<operations.count).map { ["id": "fixture.rule\($0)", "operations": [operations[$0]],
                               "topics": ["irrelevant"], "text": String(repeating: "a", count: 1600)] as [String: Any] }
    let large = try AssistantKnowledge.load(JSONSerialization.data(withJSONObject: distributed))
    try check(large.initialRuleIDs(in: nil).isEmpty && large.guidancePlan(for: "rotate_view").before == ["fixture.rule0"],
              "A larger legacy pack must select unlinked rules by operation, without keywords")

    var dangling = bundled
    var graph = dangling["decisionGraph"] as! [String: Any]
    var nodes = graph["nodes"] as! [[String: Any]]
    let index = nodes.firstIndex { $0["id"] as? String == "tf.adjust" }!
    nodes[index]["ruleIDs"] = ["missing.rule"]
    graph["nodes"] = nodes
    dangling["decisionGraph"] = graph
    do {
      _ = try AssistantKnowledge.load(JSONSerialization.data(withJSONObject: dangling))
      throw Failure.unexpected("An unknown rule reference was accepted")
    } catch VoiceAgentError.protocolViolation {}
  }

  private static func testGuidanceBeforeDirectChange(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    let operation = "set_transfer_function_component"
    let args: [String: Any] = ["channel": 0, "component": 3, "points": [[0, 0], [0.4, 1], [1, 1]]]
    var announced: [String] = []
    var prefix: String?
    let model = Model { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      let guidance = (context["expert_guidance"] as? [[String: String]] ?? []).compactMap { $0["id"] }
      let expected: Set<String> = ["intensity.component", "view.transfer", "view.alpha_threshold"]
      try check(Set(guidance).isSubset(of: expected), "Direct change got rules from an unrelated leaf")
      switch step {
        case 0:
          try check(guidance.isEmpty, "Leaf guidance was included before the initial decision")
          prefix = input.system
          return try Model.decision(.tool, operation, args, text: "First proposal.",
                                    route: .init(method: "visibility.transform", directive: nil))
        case 1:
          try check(input.system == prefix && Set(guidance) == expected && workspace.componentChanges.isEmpty &&
                    announced.isEmpty && input.context.contains("proposed change has not run"),
                    "The off-path tool did not receive its rule before execution, or its proposal was reported as work")
          return try Model.decision(.tool, operation, args, text: "Updating alpha.")
        default:
          try check(workspace.componentChanges.count == 1, "The reviewed proposal did not execute exactly once")
          return try Model.decision(.finish, text: "Updated alpha.")
      }
    }
    let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                               imagesAllowed: false).run("Ramp opacity upwards from forty percent.", progress: { _, text in
      if let text { announced.append(text) }
    })
    try check(result.applied == 1 && model.step == 3 && announced == ["Updating alpha."],
              "A direct change required more than one decision with loaded guidance")
  }

  private static func testMethodGuidanceDuringReview(_ knowledge: AssistantKnowledge) async throws {
    let app = Workspace()
    app.supportsLitRenderMode = true
    var activity: AssistantKnowledgeActivity?
    var clippingActivity: AssistantKnowledgeActivity?
    let model = Model(intake: { [.init(kind: .task, text: $0, visual: true)] }) { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      let graph = context["decision_graph"] as? [String: Any]
      let path = graph?["path"] as? [String]
      let rules = Set((context["expert_guidance"] as? [[String: String]] ?? []).compactMap { $0["id"] })
      let prefix = Set(knowledge.rules.filter { input.system.contains($0.text) }.map(\.id))
      try check(activity?.path == path && activity?.ruleIDs == prefix.union(rules),
                "Viewer and prompt disagree at decision \(step)")
      var expected: Set<String> = []
      if input.requiresGoalCheck { expected.insert("render.verify") }
      if (1...5).contains(step) {
        expected.formUnion(["view.transfer", "view.alpha_threshold", "intensity.component"])
        try check(path?.last == "visibility.tf", "A screenshot lost the inferred TF method")
      } else if step >= 6 {
        expected.insert("view.clipping")
        try check(path?.last == "visibility.clipping", "Method switch kept TF guidance")
      }
      try check(rules == expected, "Unexpected guidance at decision \(step): \(rules)")
      if [3, 5, 7].contains(step) {
        try check(input.requiresGoalCheck && activity?.stepIDs == ["visibility.verify"],
                  "Explicit and automatic screenshots must review the active method")
      }
      switch step {
        case 0, 1, 3:
          return try Model.decision(.tool, "set_transfer_function_component",
            ["channel": 0, "component": 3, "points": [[0, 0], [step == 3 ? 0.3 : 0.4, 1], [1, 1]]],
            goalCheck: .init(status: .unmet, finding: "Gaps in the surface."))
        case 2: return try Model.decision(.tool, "capture_screenshot")
        case 4, 6: return try Model.decision(.finish, text: "Ready.")
        case 5: return try Model.decision(.tool, "set_clipping",
          goalCheck: .init(status: .unmet, finding: "Foreground overlaps the intact surface."))
        case 7: return try Model.decision(.finish, text: "Ready.",
          goalCheck: .init(status: .met, finding: "Visible."))
        default: throw Failure.unexpected("Unexpected extra guidance round")
      }
    }
    _ = try await BorgVRAssistantCore(workspace: app, model: model, knowledge: knowledge, imagesAllowed: true)
      .run("Show the inner surface.", onKnowledgeActivity: {
        activity = $0
        if $0.operation == "set_clipping" { clippingActivity = $0 }
      })
    try check(clippingActivity?.path.last == "visibility.clipping" &&
              clippingActivity?.ruleIDs.contains("intensity.component") == false, "Viewer kept the previous branch's rules")
    try check(model.step == 8 && app.componentChanges.count == 2 && app.clips == 1 && app.screenshots.count == 4,
              "Review reloaded the same TF rule or repeated a change")
  }

  private static func testTransferFunctionAlreadyVisible(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    workspace.supportsLitRenderMode = true
    let reply = "Die Knochen sind bereits sichtbar. Ich habe die Transferfunktion unverändert gelassen."
    let model = Model { step, input in
      if step == 0 {
        try check(input.system.contains("prefer inspecting the current render before an investigation or edit"),
                  "An already satisfied visibility task did not advertise the cheap check first")
        return try Model.decision(.tool, "capture_screenshot")
      }
      try check(step == 1 && input.requiresGoalCheck && input.images.map(\.id) == ["current_render"],
                "The initial visual check did not get a live image")
      return try Model.decision(.finish, text: reply, goalCheck: .init(status: .met, finding: "Knochen bereits sichtbar."))
    }
    let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
      imagesAllowed: true).run("Ändere die TF so dass die Knochen sichtbar werden.")
    try check(result.text == reply && result.applied == 0 && workspace.componentChanges.isEmpty &&
              workspace.changes.isEmpty && workspace.screenshots.count == 1 && model.step == 2,
              "The already visible result did not finish without writing or sweeping")
  }

  private static func testUnchangedTransferFunctionReceipt(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    workspace.comparesComponentWrites = true
    let operation = "set_transfer_function_component"
    let arguments: [String: Any] = ["channel": 0, "component": 3, "points": [[0, 0], [0.3, 0], [0.35, 1], [1, 1]]]
    let unmet = AssistantDecision.GoalCheck(status: .unmet, finding: "The visible contrast is weak.")
    let model = Model { step, input in
      switch step {
        case 0, 1: return try Model.decision(.tool, operation, arguments)
        case 2: return try Model.decision(.tool, "capture_screenshot")
        case 3, 4:
          try check(input.images.map(\.id) == ["current_render"], "The model lost the screenshot during the retry")
          return try Model.decision(.tool, operation, arguments, goalCheck: unmet)
        case 5:
          let context = try VoiceAgentPolicy.decode(input.context)
          let event = (context["events"] as? [[String: Any]])?.last { $0["operation"] as? String == operation }
          try check(event?["execution"] as? String == "unchanged" && event?["status"] == nil &&
                    (event?["result"] as? String)?.contains("left the current values unchanged") == true &&
                    context["confirmed_changes"] as? Int == 1 && input.images.map(\.id) == ["current_render"],
                    "The no-op was counted as a new change or discarded valid evidence")
          return try Model.decision(.finish, text: "Die Knochen sind sichtbar.", goalCheck: .init(status: .met, finding: "The bones are visible."))
        default: throw Failure.unexpected("The unchanged write prevented completion")
      }
    }
    let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
      imagesAllowed: true).run("Make the bones visible.")
    try check(result.applied == 1 && workspace.componentChanges.count == 1 && workspace.screenshots.count == 1,
              "The identical opacity curve changed the view or created a second receipt")
  }

  private static func testTextOnlyScript() async throws {
    let package = Data("""
    {"version":1,"rules":[],"scripts":{"note.gsc":"emit note known_fact"},
     "workflows":[{"id":"inspect.fact","description":"Report a finding",
                   "steps":[{"kind":"script","script":"note.gsc"}]}]}
    """.utf8)
    let knowledge = try AssistantKnowledge.load(package)
    let workflow = knowledge.workflows[0]
    try check(workflow.available(native: [], mode: .lit2D, imagesAllowed: false),
              "A text script required renderer tools or image permission")
    let app = Workspace()
    let model = Model { step, input in
      let names = input.catalog.compactMap { $0["name"] as? String }
      try check(names.contains("inspect.fact") && !names.contains("inspect.previews") &&
                !names.contains("apply_preview") && !names.contains("apply_colored_preview"),
                "Text-only workflow exposed preview operations")
      if step == 0 { return try Model.decision(.tool, "inspect.fact") }
      try check(input.context.contains("known_fact") && input.images.isEmpty, "Missing script finding")
      return try Model.decision(.finish, text: "Done.")
    }
    let result = try await BorgVRAssistantCore(workspace: app, model: model, knowledge: knowledge,
                                                 imagesAllowed: false).run("Report a finding.")
    try check(result.applied == 0 && app.scans.isEmpty && app.screenshots.isEmpty && app.changes.isEmpty,
              "Text script accessed the renderer")
  }

  private static func testCustomPreviewReport() async throws {
    let source = """
    storetf
    smoothstep $channel 0.3 0.12 rainbow
    set frame capture 128
    emit preview $frame palette rainbow
    emit row comparisons image $frame score 0.75
    emit field complete true
    emit finding scores 0.75
    restoretf
    publish "Palette comparison"
    """
    let package: [String: Any] = [
      "version": 1, "rules": [], "scripts": ["palette.gsc": source],
      "workflows": [["id": "inspect.palette", "description": "Compare palettes",
                     "steps": [["kind": "script", "script": "palette.gsc"]]]],
    ]
    let knowledge = try AssistantKnowledge.load(JSONSerialization.data(withJSONObject: package))
    let app = Workspace()
    var receivedScores = false
    let model = Model(update: { _, input in
      if let observation = input.updates.first(where: { $0["operation"] as? String == "inspect.palette" }) {
        receivedScores = observation["result"] as? [String: [Double]] == ["scores": [0.75]]
      }
      return input.notes
    }) { step, input in
      let names = input.catalog.compactMap { $0["name"] as? String }
      try check(names.contains("inspect.palette") && !names.contains("inspect.intensity_bands"),
                "A script not in the knowledge package was offered")
      if step == 0 { return try Model.decision(.tool, "inspect.palette") }
      let events = try VoiceAgentPolicy.decode(input.context)["events"] as? [[String: Any]]
      let report = events?.last?["result"] as? [String: Any]
      let previews = report?["previews"] as? [[String: Any]]
      let comparisons = report?["comparisons"] as? [[String: Any]]
      try check(input.images.count == 1 && previews?.first?["id"] as? String == input.images.first?.id &&
                previews?.first?["palette"] as? String == "rainbow" && previews?.first?["threshold"] == nil &&
                comparisons?.first?["image"] as? String == input.images.first?.id &&
                report?["complete"] as? Bool == true && report?["transitions"] == nil,
                "The script did not control its report and preview metadata")
      return try Model.decision(.finish, text: "Done.")
    }
    _ = try await BorgVRAssistantCore(workspace: app, model: model, knowledge: knowledge,
                                      imagesAllowed: true).run("Compare palettes")
    try check(receivedScores && app.scans.count == 1 && app.transferFunction == Workspace.originalTF,
              "The custom script lost its findings or left the temporary TF active")
  }

  private static func testEditedSweep(_ data: Data) async throws {
    func package(_ source: String) throws -> AssistantKnowledge {
      var root = try JSONSerialization.jsonObject(with: data) as! [String: Any]
      root["scripts"] = ["intensity-sweep.gsc": source]
      return try AssistantKnowledge.load(JSONSerialization.data(withJSONObject: root))
    }
    for bad in ["repeat 1\nemit preview $image", "quit\nemit preview $image", "set x 1"] {
      do {
        _ = try package(bad)
        throw Failure.unexpected("Invalid script accepted")
      } catch is AssistantKnowledge.Script.ScriptError {}
    }
    let app = Workspace()
    for (index, action) in ["", "", "apply_preview"].enumerated() {
      let source = """
      storetf
      smoothstep $channel 0.25 0.06
      set image capture 512
      emit preview $image
      smoothstep $channel 0.50 0.06
      set image capture 512
      emit preview $image
      restoretf
      publish "Custom script"
      describe 1 "Compare outlines"
      set choice select "Choose the first outline"
      \(action)
      """
      let model = SweepModel(visual: false, select: { _, descriptions in
        try check(descriptions.count == 2 && app.transferFunction == Workspace.originalTF,
                  "The edited program was ignored or the TF was not restored before selection")
        return .init(previewID: descriptions[0].id, rgb: nil)
      }) { step, _ in
        if step == 0 { return try Model.decision(.tool, "inspect.intensity_bands") }
        return try Model.decision(.finish, text: "Done.")
      }
      let core = BorgVRAssistantCore(workspace: app, model: model, knowledge: try package(source),
                                     imagesAllowed: true)
      var lines: [Int?] = []
      core.onScriptLine = { lines.append($0) }
      let result = try await core.run("Inspect the scan")
      try check(lines.contains(11) && lines.last == .some(nil) && lines.contains(3) &&
                app.scans.count == (index + 1) * 2, "Script did not run from the start on every call")
      try check(model.descriptionContexts.map(\.instructions) == ["Compare outlines", "Compare outlines"] &&
                model.selectionInstructions == ["Choose the first outline"], "The script did not control the model calls")
      try check(result.applied == (action.isEmpty ? 0 : 1) &&
                app.transferFunction == (action.isEmpty ? Workspace.originalTF : app.scans[0]),
                "Only an explicit script command may apply the selected preview")
    }
  }

  private static func testGSCImaging() async throws {
    let script = CommandInterpreter()
    let imaging = GSCImaging<Double>()
    var low = 0.0
    var references: [Double?] = []
    var completed: [Int] = []
    imaging.register(in: script, smoothstep: { channel, ramp, palette in
      try check(channel == 0 && palette == "grayscale", "Unexpected ramp arguments")
      low = ramp.low
    }, capture: { width, reference in
      try check(width == 512, "Unexpected capture width")
      references.append(reference)
      return low
    }, difference: { abs($1 - $0) }, progress: { completed.append($0 * 100 / $1) })
    let source = """
    set half 5 / 2
    set initial capture 512
    set ref $initial
    unset initial
    repeat 2 as i
      repeat 3 as i
        break
      endrepeat
      set low $i / 4.0 + 0.25
      smoothstep 0 $low 0.06
      set image capture 512 $ref
      set change difference $ref $image
      if $change >= 0.25
        set ref $image
      endif
      set done $i + 1
      progress $done 2
    endrepeat
    """
    try check(script.loadFromString(source) == .success, "Could not load ordinary GSC")
    var status = CommandResultCode.success
    while status == .success { status = try await script.runAsyncBatch() }
    try check(status == .finished && script.getVariable("half") == "2" &&
              references == [nil, 0, 0.25] && completed == [50, 100] &&
              imaging.frame(script.getVariable("ref") ?? "") == 0.5,
              "GSC lost a frame reference, resumed twice or failed to restore the outer counter")
    try check(script.loadFromString("emit preview $ref") == .success && script.runBatch() == .unknownCommand,
              "Ordinary GSC must not publish agent evidence")
  }

  private static func replaySweep(_ knowledge: AssistantKnowledge, folder: URL) async throws {
    let frames = try (0...100).map {
      try Data(contentsOf: folder.appendingPathComponent(String(format: "sweep-%03d.png", $0)))
    }
    for pass in 0..<4 {
      let workspace = Workspace()
      workspace.sweepImage = { index in
        try check(frames.indices.contains(index), "Unexpected sweep capture beyond 100%")
        return frames[index]
      }
      var selected: [Int] = []
      let model = SweepModel(visual: false, select: { _, previews in
        selected = previews.compactMap { $0.id.split(separator: "-").last.flatMap { Int($0) } }.map { $0 - 1 }
        return .init(previewID: nil, rgb: nil)
      }) { step, input in
        if step == 0 { return try Model.decision(.tool, "inspect.intensity_bands") }
        return try Model.decision(.finish, text: "Done.")
      }
      let start = ContinuousClock.now
      _ = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                      imagesAllowed: true).run("Compare intensity bands.")
      let elapsed = start.duration(to: .now)
      try check(!selected.isEmpty && workspace.transferFunction == Workspace.originalTF, "Replay failed")
      for (step, samples) in workspace.scans.enumerated() {
        let low = Double(step) / 100
        let ramp = VoiceAgentPreviewOpacity(.smoothstep, low: low, high: low + 0.06)!
        try check(samples == ramp.samples(count: samples.count, rainbow: false).map { [Int($0.x), Int($0.y), Int($0.z), Int($0.w)] },
                  "Unexpected replay TF at step \(step)")
      }
      print("Sweep replay \(pass): \(workspace.scans.count) frames, steps \(selected), \(elapsed)")
    }
  }

  private static func testDescribedSweepSelection(_ knowledge: AssistantKnowledge) async throws {
    let request = "Show the bones in yellow."
    let workspace = Workspace()
    workspace.supportsLitRenderMode = true
    let datasetLabel = "CT volume for the description fixture"
    let metadata: [String: Any] = ["description": datasetLabel, "dimensions": [512, 512, 256],
                                   "physicalExtentMeters": [0.5, 0.5, 0.25]]
    workspace.datasetMetadata = metadata
    workspace.datasetMetadata?["id"] = "internal-dataset-id"
    workspace.sweepImage = { step in try Workspace.image(visible: true, gray: (step / 8).isMultiple(of: 2) ? 0.2 : 0.7) }
    var describedIDs: [String] = []
    var selectedID: String?
    let ordered = SweepModel(visual: true, select: { selectionRequest, descriptions in
      try check(selectionRequest == request && descriptions.count == 10 &&
                descriptions.allSatisfy { $0.description == "Rendered evidence for \($0.id)" },
                "Selection did not receive all the descriptions and the original request")
      if describedIDs.isEmpty {
        describedIDs = descriptions.map(\.id)
        return .init(previewID: "unseen-id", rgb: [1, 1, 0])
      }
      try check(describedIDs == descriptions.map(\.id), "A retry changed the described candidates")
      selectedID = describedIDs.last
      return .init(previewID: selectedID, rgb: [1, 1, 0])
    }) { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      let guidance = context["expert_guidance"] as? [[String: String]] ?? []
      let lighting = guidance.filter { $0["text"]?.contains("smoothstep ramp, prefer lighting") == true }
      try check(lighting.compactMap { $0["id"] } == (step == 0 ? [] : ["intensity.component"]),
                "Smoothstep lighting guidance should appear once after preview selection and during review")
      switch step {
        case 0: return try Model.decision(.tool, "inspect.intensity_bands",
                                           goalCheck: .init(status: .unmet, finding: "The target is not yet yellow."))
        case 1:
          let events = context["events"] as? [[String: Any]] ?? []
          let receipt = events.last { $0["operation"] as? String == "apply_colored_preview" }
          let args = receipt?["arguments"] as? [String: Any]
          let report = events.first { $0["operation"] as? String == "inspect.intensity_bands" }?["result"] as? [String: Any]
          let previewRows = report?["previews"] as? [[String: Any]] ?? []
          let thresholds = previewRows.compactMap { row -> (id: String, threshold: Double)? in
            guard let id = row["id"] as? String, let threshold = row["threshold"] as? Double else { return nil }
            return (id, threshold)
          }
          try check(describedIDs == thresholds.map(\.id) &&
                    thresholds.map(\.threshold) == (1...10).map { Double($0 * 8 + 4) / 100 } &&
                    report?["previews_rendered"] as? Int == 85 && workspace.scans.count == 85,
                    "The sweep did not stop at ten candidates in increasing intensity order")
          try check(input.images.isEmpty && args?["id"] as? String == selectedID && args?["rgb"] as? [Int] == [1, 1, 0] &&
                    workspace.changes.count == workspace.scans.count + 2 && !input.catalog.contains { $0["name"] as? String == "inspect.previews" },
                    "The dedicated choice was not applied once, or raw previews leaked into the normal decision")
          return try Model.decision(.finish, text: "Before checking")
        case 2:
          try check(input.images.map(\.id) == ["current_render"] && input.requiresGoalCheck,
                    "The applied selection was not visually verified")
          return try Model.decision(.finish, text: "The bones are yellow.",
                                    goalCheck: .init(status: .met, finding: "The target appears in yellow."))
        default: throw Failure.unexpected("Unexpected model decision in dedicated sweep workflow")
      }
    }
    var activity: [AssistantKnowledgeActivity] = []
    var carried: AssistantConversationState?
    let result = try await BorgVRAssistantCore(workspace: workspace, model: ordered, knowledge: knowledge,
      imagesAllowed: true).run(request, onConversationStateChange: { carried = $0 },
                               onKnowledgeActivity: { activity.append($0) })
    try check(ordered.stateInputs.count == 1 && activity.filter { $0.phase == .updatingState }.count == 1,
              "An extra state call delayed the selected preview or the verified reply")
    let restored = try JSONDecoder().decode(AssistantConversationState.self, from: JSONEncoder().encode(carried))
    try check(restored.notes.isEmpty && restored.deferred?.visual?.status == "met" &&
              restored.deferred?.measurements?.first?.values["candidate_thresholds"]?.count == 10, "The deferred image check or sweep measurements were lost")
    let followUp = Model(intake: { [.init(kind: .information, text: "New fact"), .init(kind: .task, text: $0)] },
                         update: { step, input in
      if step == 0 {
        try check(input.updates.count == 3 && (input.updates[0]["result"] as? [String: [Double]])?["candidate_thresholds"] == restored.deferred?.measurements?.first?.values["candidate_thresholds"] &&
                  input.updates[1]["finding"] as? String == "The target appears in yellow." &&
                  input.updates[2]["text"] as? String == "New fact",
                  "Deferred findings were not combined with newer user input")
      } else {
        try check(input.updates.count == 1 && input.updates[0]["text"] as? String == "New fact",
                  "A previously consumed check was replayed")
      }
      return ["Measured intensity transitions."]
    }) { _, input in
      try check(input.context.contains("Measured intensity transitions.") && !input.context.contains("The target appears in yellow."),
                "The executor received historical evidence instead of merged notes")
      return try Model.decision(.finish, text: "Done.")
    }
    let next = BorgVRAssistantCore(workspace: workspace, model: followUp, knowledge: knowledge,
                                   imagesAllowed: true, conversationState: restored)
    _ = try await next.run("First follow-up", onConversationStateChange: { carried = $0 })
    _ = try await next.run("Second follow-up")
    try check(followUp.stateInputs.count == 2 && carried?.deferred == nil, "The pending findings were not consumed once")
    let other = Workspace()
    other.datasetMetadata = ["id": "different"]
    let unrelated = Model { _, _ in try Model.decision(.finish, text: "Done.") }
    _ = try await BorgVRAssistantCore(workspace: other, model: unrelated, knowledge: knowledge, imagesAllowed: true,
                                     conversationState: restored).run("Another dataset")
    try check(unrelated.stateInputs.first?.updates.isEmpty == true, "Pending evidence leaked to another dataset")
    let batches = activity.filter { $0.phase == .describingPreviews }
    try check(batches.compactMap(\.progress) == ["5 / 10", "10 / 10"] &&
              batches.allSatisfy { $0.path.last == "visibility.tf" && $0.stepIDs == ["tf.observe_bands"] } &&
              activity.contains { $0.phase == .selectingPreview } &&
              activity.contains { $0.phase == .capturingStart && $0.path == ["assistant", "dataset_open"] && $0.stepIDs.isEmpty } &&
              activity.contains { $0.phase == .capturingResult && $0.stepIDs == ["visibility.verify"] },
              "Viewer lost the dedicated sweep phases or inferred an ambiguous start-image branch")
    try check(ordered.batches.map(\.count) == [5, 5] && Set(describedIDs).count == 10 &&
              ordered.batches.flatMap { $0 } == describedIDs && ordered.selectionRequests == [request, request] &&
              ordered.selectionInstructions.last?.contains("Unknown preview_id") == true &&
              describedIDs.allSatisfy { ordered.selectionInstructions.last?.contains($0) == true } &&
              result.applied == 2 && result.text == "The bones are yellow." && workspace.screenshots.count == 2,
              "Candidates were not described exactly once in batches before the text-only selection")
    let lit = "transfer_function_lighting"
    try check(Set(workspace.scanModes) == [lit] && workspace.renderModes == [lit, "transfer_function", lit] &&
              workspace.screenshotModes == ["transfer_function", lit],
              "The series and the applied preview must use the same lit mode, with restoration before selection")
    try check(ordered.descriptionContexts.count == ordered.batches.count, "Missing a description batch context")
    for (index, context) in ordered.descriptionContexts.enumerated() {
      let expectedPrevious = index == 0 ? nil : ordered.batches[index - 1].last
      try check(NSDictionary(dictionary: context.dataset).isEqual(to: metadata) &&
                context.previewCount == describedIDs.count && context.firstPreviewIndex == index * 5 + 1 &&
                context.previousDescription == expectedPrevious.map { "Rendered evidence for \($0)" },
                "A description batch lost the dataset, series position, or prior preview context")
    }

    let noMatch = Workspace()
    noMatch.supportsLitRenderMode = true
    let rejected = SweepModel(visual: false, select: { _, _ in .init(previewID: nil, rgb: nil) }) { step, input in
      if step == 0 { return try Model.decision(.tool, "inspect.intensity_bands") }
      try check(input.images.isEmpty && input.context.contains("No sweep preview was selected") &&
                !input.context.contains("edit the required components directly") &&
                noMatch.transferFunction == Workspace.originalTF, "A no-match selection changed the volume or resent the images")
      return try Model.decision(.finish, text: "No matching preview.")
    }
    rejected.omitFirstDescription = true
    let unmatched = try await BorgVRAssistantCore(workspace: noMatch, model: rejected, knowledge: knowledge,
                                                 imagesAllowed: true).run(request)
    try check(rejected.batches.count >= 2 && rejected.batches[0] == rejected.batches[1],
              "An incomplete description list must retry the same images before selection")
    try check(unmatched.applied == 0 && rejected.selectionRequests.count == 1 &&
              Set(noMatch.scanModes) == [lit] && noMatch.renderModes == [lit, noMatch.initialRenderMode],
              "No-match selection did not restore the original mode")

    let picture = [(id: "candidate", png: Data([1, 2, 3]))]
    let earlierFinding = "Previous preview shows the jaw together with the skull."
    let observation = try VoiceAgentModelClient.previewDescriptionInput(picture, context: .init(
      dataset: metadata, previewCount: 3, firstPreviewIndex: 3,
      previousDescription: earlierFinding, instructions: ordered.descriptionContexts[0].instructions))
    let choice = try VoiceAgentModelClient.previewSelectionInput(request: request, instructions: ordered.selectionInstructions[0],
      descriptions: [.init(id: "candidate", description: "Bone shape visible.")])
    let general = try VoiceAgentModelClient.previewSelectionInput(request: "Improve visibility with the transfer function.",
      instructions: ordered.selectionInstructions[0],
      descriptions: [.init(id: "a", description: "A uniform mass."),
                     .init(id: "b", description: "Distinct layers and fine internal detail.")])
    try check(general.system.contains("without a specific target") && general.system.contains("most informative preview") &&
              general.system.contains("internal detail") && choice.system.contains("most clearly reveals that target"),
              "The selector must distinguish general visibility from a named target")
    let selectionContext = try VoiceAgentPolicy.decode(choice.context)
    let seriesContext = try VoiceAgentPolicy.decode(observation.context)
    try check(seriesContext["preview_count"] as? Int == 3 && seriesContext["first_preview_index"] as? Int == 3 &&
              seriesContext["previous_preview"] as? String == earlierFinding &&
              observation.system.contains("the same pose, framing, and scale. Only the transfer function varies"),
              "The vision phase did not explain the fixed view or provide the preceding preview")
    try check(Set(selectionContext.keys) == ["request", "previews"] && selectionContext["request"] as? String == request &&
              !observation.context.contains(request), "The observation and selection phases share unintended context")
    for provider in VoiceAgentModelProvider.allCases {
      for count in [1, 4, 5] {
        let images = (0..<count).map { (id: "preview-\($0)", png: Data([UInt8($0)])) }
        let batch = try VoiceAgentModelClient.previewDescriptionInput(images, context: .init(
          dataset: metadata, previewCount: 5 + count, firstPreviewIndex: 6, previousDescription: nil,
          instructions: ordered.descriptionContexts[0].instructions))
        let data = try VoiceAgentModelClient.body(batch, model: "fixture", provider: provider, phase: .previewDescription)
        let payload = try VoiceAgentPolicy.decode(String(decoding: data, as: UTF8.self))
        let messages = payload[provider == .openAI ? "input" : "messages"] as? [[String: Any]]
        let content = messages?.last?["content"] as? [[String: Any]]
        let imageType = provider == .openAI ? "input_image" : "image_url"
        try check(content?.count == count + 1 && content?.filter { $0["type"] as? String == imageType }.count == count &&
                  (content?.first?["text"] as? String)?.contains(datasetLabel) == true &&
                  (payload[provider == .openAI ? "max_output_tokens" : "max_tokens"] as? Int ?? 0) >= count * 256,
                  "Provider lost sweep images, metadata or output capacity")
        if provider == .vllm {
          let grammar = (payload["structured_outputs"] as? [String: String])?["grammar"] ?? ""
          let expected = Array(repeating: "string", count: count).joined(separator: " comma ")
          try check(grammar.hasPrefix(#"root ::= "{" ws "\"descriptions\"" colon "[" ws \#(expected) ws "]""#),
                    "Description grammar did not match the batch size")
        } else {
          let text = payload["text"] as? [String: Any]
          let format = text?["format"] as? [String: Any]
          let schema = format?["schema"] as? [String: Any]
          let properties = schema?["properties"] as? [String: [String: Any]]
          let items = properties?["descriptions"]?["items"] as? [String: String]
          try check(schema?["required"] as? [String] == ["descriptions"] && items?["type"] == "string",
                    "Description schema must require a list of strings without IDs")
        }
      }
      let saw = try VoiceAgentModelClient.body(observation, model: "fixture", provider: provider, phase: .previewDescription)
      let picked = try VoiceAgentModelClient.body(choice, model: "fixture", provider: provider, phase: .previewSelection)
      let visionPayload = String(decoding: saw, as: UTF8.self), choicePayload = String(decoding: picked, as: UTF8.self)
      let messagesKey = provider == .openAI ? "input" : "messages"
      let sawMessages = try VoiceAgentPolicy.decode(visionPayload)[messagesKey] as? [[String: Any]]
      let pickedMessages = try VoiceAgentPolicy.decode(choicePayload)[messagesKey] as? [[String: Any]]
      let visionContent = sawMessages?.last?["content"] as? [[String: Any]]
      let choiceContent = pickedMessages?.last?["content"] as? [[String: Any]]
      try check(visionContent?.last?["type"] as? String == (provider == .openAI ? "input_image" : "image_url") &&
                visionPayload.contains(datasetLabel) && !visionPayload.contains(request) && !choicePayload.contains(datasetLabel) &&
                visionPayload.contains(earlierFinding) && !choicePayload.contains(earlierFinding) &&
                choiceContent?.count == 1 && choiceContent?.first?["text"] as? String == choice.context &&
                !choicePayload.contains("Operation catalog") && choicePayload.contains("preview_id"),
                "A provider leaked images into selection or the task into image description")
    }
  }

  private static func testColoredSweepPreview(_ knowledge: AssistantKnowledge) async throws {
    let tool = "apply_colored_preview"
    let rgb = [0.8, 0.25, 0.4]
    let workspace = Workspace()
    var previewID: String?
    var sweepAlpha: [Int] = []
    let model = Model(intake: { [.init(kind: .task, text: $0, visual: true)] }, fillsGoalCheck: false) { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      let unavailable = context["unavailable_operations"] as? [String] ?? []
      let events = context["events"] as? [[String: Any]] ?? []
      switch step {
        case 0:
          try check(input.requiresGoalCheck && unavailable.contains(tool), "A colored preview was selectable before any sweep evidence")
          return try Model.decision(.tool, "inspect.intensity_bands",
                                    goalCheck: .init(status: .unmet, finding: "The target is not shown with the requested color."))
        case 1:
          guard let id = input.images.first?.id,
                let report = events.last?["result"] as? [String: Any],
                let candidates = report["previews"] as? [[String: Any]],
                let threshold = candidates.first(where: { $0["id"] as? String == id })?["threshold"] as? Double else {
            throw Failure.unexpected("No inspected preview with a measured threshold")
          }
          previewID = id
          sweepAlpha = workspace.scans[Int((threshold * 100).rounded())].map { $0[3] }
          try check(!unavailable.contains(tool) && input.context.contains("If a sweep preview shows the requested structure"),
                    "The model was not offered the colored sweep shortcut")
          return try Model.decision(.tool, tool, ["id": "not-a-delivered-preview", "rgb": rgb])
        case 2:
          try check(workspace.changes == workspace.scans + [Workspace.originalTF], "An unknown preview changed the TF")
          return try Model.decision(.tool, tool, ["id": previewID!, "rgb": [255, 0, 0]])
        case 3:
          try check(workspace.changes == workspace.scans + [Workspace.originalTF] && input.context.contains("arguments.rgb[0]"),
                    "An invalid RGB value reached the live TF or could not be repaired")
          return try Model.decision(.tool, tool, ["id": previewID!, "rgb": rgb])
        case 4:
          let receipt = events.last { $0["operation"] as? String == tool }
          let args = receipt?["arguments"] as? [String: Any]
          let expected = sweepAlpha.map { a in [204, 64, 102].map { ($0 * a + 127) / 255 } + [a] }
          try check(workspace.transferFunction == expected && workspace.changes.count == workspace.scans.count + 2 &&
                    receipt?["status"] as? String == "confirmed_change" && args?["id"] as? String == previewID &&
                    args?["rgb"] as? [Double] == rgb && args?["samples"] == nil,
                    "The command did not write the exact tinted ramp or returned generated samples to the model")
          try check(input.images.isEmpty && context["matching_preview"] == nil &&
                    input.context.contains("did not show this new color"), "The grayscale preview was treated as evidence of the applied tint")
          return try Model.decision(.finish, text: "Unverified tint")
        case 5:
          try check(input.requiresGoalCheck && input.images.map(\.id) == ["current_render"] &&
                    workspace.screenshotTFs.last == workspace.transferFunction,
                    "Finishing did not require observing the actual colored result")
          return try Model.decision(.finish, text: "Verified the color.",
                                    goalCheck: .init(status: .met, finding: "The target has the requested color."))
        default:
          throw Failure.unexpected("A verified colored preview did not finish")
      }
    }
    let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                              imagesAllowed: true).run("Show the target in orange.")
    try check(result.applied == 1 && result.text == "Verified the color." && workspace.componentChanges.isEmpty &&
              workspace.screenshots.count == 2, "The colored preview did not complete in one TF write and one result check")
  }

  private static func testAlreadyActiveSweepPreview(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    workspace.comparesTransferFunctionWrites = true
    let request = "zeig mir haut"
    var previewID: String?
    let first = Model { step, input in
      switch step {
        case 0: return try Model.decision(.tool, "inspect.intensity_bands")
        case 1:
          guard let id = input.images.first?.id else { throw Failure.unexpected("Missing skin preview") }
          previewID = id
          return try Model.decision(.tool, "apply_preview", ["id": id])
        default: return try Model.decision(.finish, text: "Die Ansicht wurde angepasst.")
      }
    }
    let firstResult = try await BorgVRAssistantCore(workspace: workspace, model: first, knowledge: knowledge,
      imagesAllowed: true).run(request)
    try check(firstResult.applied == 1 && first.reviewed == 0 && workspace.transferFunction != Workspace.originalTF,
              "The first request did not apply its selected preview")
    let samples = workspace.transferFunction
    let existing = "Die passende Ansicht war bereits aktiv."
    let falseChange = "Ich habe die Transferfunktion angepasst."

    for canRepair in [true, false] {
      let writes = workspace.changes.count
      let renders = workspace.scans.count
      let repeatRequest = Model(review: { goal, kind, draft in
        try check(goal == request && kind == .finish, "The existing match was not reviewed as a finished request")
        return draft == existing ? .accept : .actionInText
      }) { step, input in
        switch step {
          case 0: return try Model.decision(.tool, "inspect.intensity_bands")
          case 1:
            guard let id = input.images.first?.id, id != previewID else { throw Failure.unexpected("Expected fresh preview IDs") }
            previewID = id
            return try Model.decision(.tool, "apply_preview", ["id": id])
          case 2, 3:
            let context = try VoiceAgentPolicy.decode(input.context)
            let events = context["events"] as? [[String: Any]] ?? []
            let receipt = events.last { $0["operation"] as? String == "set_transfer_function" }
            try check(context["matching_preview"] as? String == previewID &&
                      context["matching_preview_already_active"] as? Bool == true && context["confirmed_changes"] as? Int == 0 &&
                      receipt?["execution"] as? String == "unchanged" && receipt?["status"] == nil &&
                      input.allowsFinish && !input.requiresGoalCheck && input.images.isEmpty,
                      "A confirmed existing preview was not finishable without a new mutation or check")
            let notes = context["decision_notes"] as? [String] ?? []
            try check(notes.contains { $0.contains("preview goal as met") && $0.contains("already active") } &&
                      (step != 3 || !notes.contains { $0.contains("send its actual arguments") }),
                      "The model was asked to apply another operation instead of reporting the existing match")
            return try Model.decision(.finish, text: step == 3 && canRepair ? existing : falseChange)
          default: throw Failure.unexpected("An already active preview triggered another attempt")
        }
      }
      let outcome = try await BorgVRAssistantCore(workspace: workspace, model: repeatRequest, knowledge: knowledge,
        imagesAllowed: true).run(request)
      let fallback = "The matching view was already active. I left the transfer function unchanged."
      try check(outcome.text == (canRepair ? existing : fallback) && outcome.applied == 0 && !outcome.awaitingAnswer &&
                repeatRequest.reviewedExistingPreviewMatches == [true, true] && repeatRequest.reviewedVisualEvidence == [true, true] &&
                workspace.changes.count == writes + 102 && workspace.scans.count == renders + 101 && workspace.screenshots.isEmpty &&
                workspace.transferFunction == samples, "The repeated skin request did not finish without changes")
    }
    let input = try VoiceAgentModelClient.replyReviewInput(request: request, kind: .finish, draft: existing,
      observations: [], visualEvidenceShown: true, matchingPreviewAlreadyActive: true)
    let review = try VoiceAgentPolicy.decode(input.context)
    try check(review["matching_preview_already_active"] as? Bool == true && input.system.contains("with an exact RGBA match and no write"),
              "The provider's review did not receive the exact no-change match as evidence")
  }

  private static func testToolReceiptLifetime(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    let retained = ["Intensity band sweep found significant transitions at 0.11 and 0.61.",
                    "The user prefers considering sweep previews before set_transfer_function.",
                    "Tool search_datasets returned two CT volumes with isotropic voxels."]
    let oldNotes = retained + ["Tool result: set_transfer_function applied (source: assistant).",
                              "Tool set_transfer_function applied by assistant; visual result not yet verified.",
                              "Tool set_transfer_function applied successfully.",
                              "Tool result: `rotate_view` executed successfully.",
                              "Tool open_dataset succeeded."]
    let writeRequest = "Apply this opacity curve."
    let operation = "set_transfer_function_component"
    let arguments: [String: Any] = ["channel": 0, "component": 3, "points": [[0, 0], [1, 1]]]
    var persisted: [[String]] = []
    let model = Model(update: { _, input in
      try check(input.notes == retained, "The updater received expired tool receipts or lost findings")
      try check(!input.updates.contains { $0["operation"] as? String == operation },
                "A new TF receipt was sent to the working-note updater")
      return input.notes + ["Tool close_dataset completed successfully."]
    }) { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      let events = context["events"] as? [[String: Any]] ?? []
      try check(context["conversation_state"] as? [String] == retained,
                "Execution received an expired tool receipt or lost findings")
      if context["request"] as? String == writeRequest {
        if workspace.componentChanges.isEmpty {
          try check(step < 2, "The fixture never applied the proposed TF")
          return try Model.decision(.tool, operation, arguments)
        }
        try check(events.contains { $0["operation"] as? String == operation &&
          $0["status"] as? String == "confirmed_change" }, "The active task lost its TF receipt")
        return try Model.decision(.finish, text: "Updated the transfer function.")
      }
      try check(events.isEmpty, "The previous task's receipt leaked into the follow-up")
      return try Model.decision(.finish, text: "The sweep found transitions at 0.11 and 0.61.")
    }
    let core = BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
      imagesAllowed: false, conversationState: AssistantConversationState(oldNotes))
    let update = try await core.run(writeRequest, onConversationStateChange: {
      persisted.append($0?.notes ?? [])
    })
    let followUp = try await core.run("Which intensity transitions were observed?")
    try check(update.applied == 1 && followUp.applied == 0 && workspace.componentChanges.count == 1 &&
              NSDictionary(dictionary: workspace.componentChanges[0]).isEqual(to: arguments) &&
              model.stateInputs.count >= 2 && persisted == [retained], "Receipt cleanup changed the task or was not persisted")
  }

  private static func testFeatureChanges(_ knowledge: AssistantKnowledge) async throws {
    let app = Workspace()
    app.supportsLitRenderMode = true
    app.features.modes = [.unlit, .iso]
    let rows = Array(repeating: [255, 255, 255, 255], count: 256)
    let shape: [String: Any] = ["shape": "ellipse", "curve": ["mapping": "local", "samples": rows]]
    app.transfer2DPage = try VoiceAgentPolicy.observationPage(["primitives": [shape]], tool: "get_transfer_function_2d", offset: 0)
    let model = Model { step, input in
      let names = Set(input.catalog.compactMap { $0["name"] as? String })
      if step == 0 {
        let body = String(decoding: try VoiceAgentModelClient.body(input, model: "fixture"), as: UTF8.self)
        try check(!body.contains("transfer_function_2d") && !body.contains("2D TF") &&
                  !body.contains("2D primitives") && !body.contains("inspect.orientation"),
                  "Disabled 2D or paired lighting was offered")
        app.features.modes = [.unlit, .unlit2D]
        return try Model.decision(.tool, "set_render_mode", ["mode": "isovalue"])
      }
      if step == 1 {
        try check(names.contains("get_transfer_function_2d") && !names.contains("inspect.orientation"),
                  "Failed to refresh the catalog after a UI change")
        return try Model.decision(.tool, "get_transfer_function_2d",
                                  route: .init(method: "visibility.tf", directive: nil))
      }
      let context = try VoiceAgentPolicy.decode(input.context)
      let event = (context["events"] as? [[String: Any]])?.last
      let payload = event?["result"] as? [String: Any]
      let first = (payload?["primitives"] as? [[String: Any]])?.first
      let curve = first?["curve"] as? [String: Any]
      try check(curve?["samples"] as? [[Int]] == rows && event?["result_truncated"] == nil &&
                input.context.contains("intensity.distribution_2d"), "2D guidance or full RGBA curve missing")
      return try Model.decision(.finish, text: "Read the current transfer function.")
    }
    let outcome = try await BorgVRAssistantCore(workspace: app, model: model, knowledge: knowledge,
                                               imagesAllowed: true).run("Read the transfer function.")
    try check(outcome.applied == 0 && app.renderModes.isEmpty, "A stale decision changed the render mode")
  }

  private static func testDatasetGraph(_ knowledge: AssistantKnowledge) async throws {
    let app = Workspace()
    app.supportsDatasetChanges = true
    app.hasDataset = false
    let menu = ["assistant", "no_dataset"]
    let opened = ["assistant", "dataset_open"]
    let selection = menu + ["catalog", "catalog.select"]
    let model = Model { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      let graph = context["decision_graph"] as? [String: Any]
      let goals = (graph?["goals"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
      let expected = step == 2 ? opened : step == 1 ? selection : menu
      try check(graph?["path"] as? [String] == expected &&
                Set(goals) == (step == 2 ? ["visibility", "catalog", "close"] : ["import", "catalog"]),
                "The graph did not follow the workspace while opening or closing a dataset")
      switch step {
        case 0: return try Model.decision(.tool, "search_datasets", route: .init(method: "catalog.select", directive: nil))
        case 1: return try Model.decision(.tool, "open_dataset", ["id": "example"])
        case 2: return try Model.decision(.tool, "close_dataset")
        default: return try Model.decision(.finish, text: "Closed the dataset.")
      }
    }
    var activity: [AssistantKnowledgeActivity] = []
    let result = try await BorgVRAssistantCore(workspace: app, model: model, knowledge: knowledge,
      imagesAllowed: false).run("Search, open and close the dataset.", onKnowledgeActivity: { activity.append($0) })
    try check(result.applied == 2 && activity.first?.path == menu && activity.last?.path == menu &&
              activity.contains { $0.path == selection && $0.stepIDs == ["catalog.search"] } &&
              activity.contains { $0.path == selection && $0.stepIDs == ["catalog.open"] } &&
              activity.contains { $0.path == opened && $0.stepIDs.isEmpty && $0.previousOperation == "open_dataset" } &&
              activity.contains { $0.path == opened + ["close", "close.dataset"] && $0.operation == "close_dataset" },
              "Viewer activity did not follow dataset transitions")
  }

  private static func testVisualOpenContext(_ knowledge: AssistantKnowledge) async throws {
    let app = Workspace()
    app.supportsDatasetChanges = true
    app.hasDataset = false
    let model = Model(intake: { [.init(kind: .task, text: $0, visual: true)] }) { step, input in
      if step == 0 { return try Model.decision(.tool, "search_datasets") }
      let context = try VoiceAgentPolicy.decode(input.context)
      let events = context["events"] as? [[String: Any]] ?? []
      let search = events.first { $0["operation"] as? String == "search_datasets" }?["result"] as? [String: Any]
      if step == 1 {
        let matches = search?["matches"] as? [[String: String]]
        try check(matches?.count == 145, "Catalog rows were dropped before the choice")
        return try Model.decision(.tool, "open_dataset", ["id": matches?.first?["id"] ?? ""])
      }
      try check(step == 2 && input.images.map(\.id) == ["current_render"] && input.requiresGoalCheck &&
                search?["totalMatches"] as? Int == 145 && !input.context.contains("Catalog entry") &&
                events.contains { $0["operation"] as? String == "open_dataset" && $0["status"] as? String == "confirmed_change" },
                "The visual check lost the opening receipt or carried the full search result")
      return try Model.decision(.finish, text: "Opened.", goalCheck: .init(status: .met, finding: "Visible."))
    }
    let result = try await BorgVRAssistantCore(workspace: app, model: model, knowledge: knowledge,
      imagesAllowed: true).run("Show the first dataset.")
    try check(result.applied == 1 && model.step == 3, "Visual opening was repeated or not verified")
  }

  private static func testVisibilityGraph(_ knowledge: AssistantKnowledge, data: Data) async throws {
    guard let root = knowledge.decisionGraph?.root else { throw Failure.unexpected("missing visibility graph") }
    let rootPath = [root, "dataset_open"]
    let tfPath = rootPath + ["visibility", "visibility.tf"]
    let target = ["axis": [0, 1, 0], "degrees": 15] as [String: Any]

    func checkRoot(_ context: [String: Any]) throws {
      let graph = context["decision_graph"] as? [String: Any]
      let goal = (graph?["goals"] as? [[String: Any]])?.first
      let methods = goal?["methods"] as? [[String: Any]] ?? []
      let options = methods.compactMap { $0["id"] as? String }
      let tf = methods.first { $0["id"] as? String == "visibility.tf" }?["operations"] as? [String] ?? []
      try check(tf.contains("inspect.intensity_bands") && tf.contains("set_transfer_function_component") &&
                !tf.contains("set_transfer_function_2d") && !tf.contains("apply_colored_preview") &&
                tf.count == Set(tf).count, "Root methods must expose only available tools from their steps")
      try check(graph?["path"] as? [String] == rootPath && graph?["method_origin"] as? String == "open" &&
                options == ["visibility.transform", "visibility.clipping", "visibility.tf"],
                "visibility planning did not start at the root with the available methods")
    }

    let open = Workspace()
    let openModel = Model { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      if step == 0 {
        try checkRoot(context)
        return try Model.decision(.tool, "rotate_view", target,
                                  route: .init(method: "visibility.transform", directive: "not a user quote"))
      }
      let graph = context["decision_graph"] as? [String: Any]
      if step == 1 {
        try check(graph?["method_origin"] as? String == "assistant" &&
                  graph?["path"] as? [String] == rootPath + ["visibility", "visibility.transform"],
                  "the open prompt did not record a provisional choice from the root")
        return try Model.decision(.tool, "set_clipping", route: .init(method: "visibility.clipping", directive: nil))
      }
      try check(graph?["path"] as? [String] == rootPath + ["visibility", "visibility.clipping"], "the assistant could not reconsider its own choice")
      return try Model.decision(.finish, text: "Ansicht angepasst.")
    }
    let openResult = try await BorgVRAssistantCore(workspace: open, model: openModel, knowledge: knowledge,
                                                 imagesAllowed: true).run("Zeig mir die Haut")
    try check(openResult.applied == 2 && open.rotations.count == 1 && open.clips == 1 && open.scans.isEmpty,
              "the open visibility request was forced into a sweep or dispatched an invalid choice")

    let fixed = Workspace()
    var band: [String: Any]?
    var systemPrefix: String?
    var scopedPrefix: String?
    let fixedModel = Model { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      let body = try VoiceAgentPolicy.decode(String(decoding: VoiceAgentModelClient.body(input, model: "fixture"), as: UTF8.self))
      let messages = body["messages"] as? [[String: Any]]
      let system = messages?.first?["content"] as? String
      let cloud = try VoiceAgentPolicy.decode(String(decoding: VoiceAgentModelClient.body(input, model: "fixture", provider: .openAI), as: UTF8.self))
      try check(system != nil && system == cloud["instructions"] as? String && context["operations"] == nil &&
                !input.catalog.isEmpty && system?.contains("\"name\":\"set_bounding_box\"") == true,
                "the providers did not place the tool schemas in the system prefix")
      if step == 0 {
        try checkRoot(context)
        systemPrefix = system
        let catalogSection = system?.split(separator: "\n").last ?? ""
        let native = fixed.operations().filter { $0["name"] as? String != "set_transfer_function" }
        let expected = native + knowledge.workflows.map(\.definition) + input.catalog.filter {
          ["inspect.previews", "apply_preview", "apply_colored_preview"].contains($0["name"] as? String ?? "")
        }
        let sorted = expected.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
        let expectedCatalog = try VoiceAgentPolicy.encoded(["operations": sorted])
        try check(catalogSection == expectedCatalog, "the stable prefix omitted or changed a tool schema")
        fixed.reverseCatalog = true
        let grammar = (body["structured_outputs"] as? [String: String])?["grammar"] ?? ""
        let format = (cloud["text"] as? [String: Any])?["format"] as? [String: Any]
        let schema = format?["schema"] as? [String: Any]
        let route = (schema?["properties"] as? [String: Any])?["route"] as? [String: Any]
        let operation = (schema?["properties"] as? [String: Any])?["operation"] as? [String: Any]
        let cloudOperations = (operation?["enum"] as? [Any] ?? []).compactMap { $0 as? String }
        try check(!grammar.contains(#"\"set_transfer_function\""#) && !cloudOperations.contains("set_transfer_function") &&
                  cloudOperations.contains("set_transfer_function_component"), "The providers did not get the restricted TF operations")
        try check(grammar.contains("(comma route)?") && route?["type"] as? [String] == ["object", "null"] &&
                  Set(context["unavailable_operations"] as? [String] ?? []) == ["apply_colored_preview", "apply_preview", "inspect.previews"],
                  "routing metadata must be optional and preview availability must be explicit")
        return try Model.decision(.tool, "inspect.intensity_bands",
                                  route: .init(method: "visibility.tf", directive: "Ändere die TF"))
      }
      let tool = input.catalog.first { $0["name"] as? String == "set_bounding_box" }
      if step == 1 {
        scopedPrefix = system
        try check((system?.utf8.count ?? 0) < (systemPrefix?.utf8.count ?? 0), "The selected route did not reduce the catalog")
      }
      if step < 5 {
        try check(system == scopedPrefix && tool?["inputSchema"] == nil, "Off-route schemas or transient evidence enlarged the route prefix")
      } else {
        try check(tool?["inputSchema"] != nil, "Argument repair did not restore the off-route schema")
      }
      let graph = context["decision_graph"] as? [String: Any]
      let previews = context["preview_evidence"] as? [String: Any]
      let steps = (graph?["steps"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
      try check(graph?["path"] as? [String] == tfPath && graph?["method_origin"] as? String == "user" &&
                steps == ["tf.observe_bands", "tf.read_curve", "tf.adjust", "visibility.verify"],
                "the user-specified TF route was not retained as guidance")
      switch step {
        case 1:
          let id = input.images.first?.id
          let events = context["events"] as? [[String: Any]] ?? []
          let report = events.first(where: { $0["operation"] as? String == "inspect.intensity_bands" })?["result"] as? [String: Any]
          let points = report?["previews"] as? [[String: Any]] ?? []
          band = points.first(where: { $0["id"] as? String == id })
          try check(id != nil && band?["channel"] as? Int == 0 &&
                    (previews?["previously_provided_ids"] as? [String])?.isEmpty == true,
                    "rendered candidates were not distinguished from previews already provided")
          return try Model.decision(.tool, "list_measurements", route: .init(method: "unknown", directive: nil))
        case 2:
          try check((previews?["previously_provided_ids"] as? [String])?.contains(band?["id"] as? String ?? "") == true,
                    "shown preview was missing from evidence state")
          return try Model.decision(.tool, "get_transfer_function")
        case 3:
          guard let low = band?["threshold"] as? Double, let high = band?["opaque_from"] as? Double else {
            throw Failure.unexpected("preview missing typed intensity interval")
          }
          return try Model.decision(.tool, "set_transfer_function_component",
                                    ["channel": 0, "component": 3, "points": [[0, 0], [low, 1], [high, 1], [1, 0]]])
        case 4: return try Model.decision(.tool, "set_bounding_box", ["visible": "yes"])
        case 5:
          try check(fixed.boundingBoxes.isEmpty && input.context.contains("arguments do not match"),
                    "an off-path action bypassed schema validation")
          return try Model.decision(.tool, "set_bounding_box", ["visible": true])
        case 6: return try Model.decision(.tool, "capture_screenshot")
        default:
          try check(input.images.map(\.id) == ["current_render"], "the TF route did not verify the live render")
          return try Model.decision(.finish, text: "Opazität angepasst.")
      }
    }
    let fixedResult = try await BorgVRAssistantCore(workspace: fixed, model: fixedModel, knowledge: knowledge,
                                                  imagesAllowed: true).run("Ändere die TF, zeig den Begrenzungsrahmen und prüfe die Messungen")
    try check(fixedResult.applied == 2 && fixed.componentChanges.first?["component"] as? Int == 3 &&
              fixed.boundingBoxes == [true] && fixed.measurementReads == 1 && !fixed.scans.isEmpty,
              "the TF recommendation blocked an independent observation or mutation")

    var legacy = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    legacy.removeValue(forKey: "decisionGraph")
    let old = try AssistantKnowledge.load(JSONSerialization.data(withJSONObject: legacy))
    try check(old.decisionGraph == nil, "older knowledge packages must still load")
    let dangling = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"children\": [\"visibility\", \"catalog\", \"close\"]",
                                                                                                with: "\"children\": [\"missing\"]").utf8)
    do {
      _ = try AssistantKnowledge.load(dangling)
      throw Failure.unexpected("a dangling graph edge was accepted")
    } catch VoiceAgentError.protocolViolation {}
  }

  private static func testPoseBoxGuidance(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    workspace.supportsLitRenderMode = true
    let method = AssistantDecision.Route(method: "visibility.transform", directive: nil)
    let model = Model { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      let graph = context["decision_graph"] as? [String: Any]
      let rendering = (context["state"] as? [String: Any])?["renderingOptions"] as? [String: Any]
      switch step {
        case 0:
          let methods = (graph?["goals"] as? [[String: Any]])?.flatMap { $0["methods"] as? [[String: Any]] ?? [] }
          let pose = methods?.first { $0["id"] as? String == method.method }
          let description = pose?["description"] as? String ?? ""
          let orientation = input.catalog.first { $0["name"] as? String == "inspect.orientation" }
          try check(description.contains("show the XYZ bounding box if hidden") &&
                    (orientation?["description"] as? String)?.contains("Use inspect.orientation") == true &&
                    rendering?["datasetBoundingBoxVisible"] as? Bool == false,
                    "A named pose did not expose its lighting and bounding-box aids")
          return try Model.decision(.tool, "set_bounding_box", ["visible": true], route: method)
        case 1:
          let steps = graph?["steps"] as? [[String: Any]]
          try check(steps?.contains { $0["id"] as? String == "transform.reference_box" &&
                                      $0["operations"] as? [String] == ["set_bounding_box"] } == true &&
                    steps?.contains { $0["id"] as? String == "transform.verify_pose" &&
                                      ($0["operations"] as? [String])?.contains("inspect.orientation") == true } == true &&
                    rendering?["datasetBoundingBoxVisible"] as? Bool == true,
                    "The caption or live state did not make the box available for the pose screenshot")
          let workflow = input.catalog.first { $0["name"] as? String == "inspect.orientation" }
          try check(workflow?["inputSchema"] != nil, "The pose route omitted its workflow schema")
          return try Model.decision(.tool, "inspect.orientation")
        case 2:
          let guidance = context["expert_guidance"] as? [[String: String]] ?? []
          let rule = guidance.first { $0["id"] == "geometry.pose" }?["text"] ?? ""
          let comparison = guidance.first { $0["id"] == "geometry.pose_lighting" }?["text"] ?? ""
          try check(input.images.map(\.id) == ["orientation_unlit", "orientation_lit"] &&
                    rule.contains("Red increases along local +X") && rule.contains("green along +Y") &&
                    rule.contains("blue along +Z") && rule.contains("do not identify anatomical front") &&
                    rule.contains("fit the whole volume") && rule.contains("retaining the desired rotation") &&
                    comparison.contains("Do not assemble the comparison yourself"),
                    "Live pose evidence lacked the color legend, lighting, zoom fallback or restoration guidance")
          return try Model.decision(.tool, "set_bounding_box", ["visible": false], orientationCheck: .init(images: [
            "orientation_unlit": .init(status: .met, finding: "Die unbeleuchtete Aufnahme zeigt die Vorderseite klar."),
            "orientation_lit": .init(status: .unmet, finding: "Mit Licht sieht es wie eine andere Seite aus."),
          ], blockedReason: nil))
        case 3:
          let confirmation = context["confirmed_orientation"] as? [String: Any]
          try check(input.images.isEmpty && confirmation?["status"] as? String == "met" &&
                    rendering?["datasetBoundingBoxVisible"] as? Bool == false,
                    "Restoring the bounding box lost the confirmed pose")
          return try Model.decision(.tool, "rotate_view", ["axis": [1, 0, 0], "degrees": 180])
        default: throw Failure.unexpected("The confirmed pose did not close the goal")
      }
    }
    var activity: [AssistantKnowledgeActivity] = []
    _ = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
      imagesAllowed: true).run("Drehe den Datensatz so, dass ich von vorne auf ihn schaue.", onKnowledgeActivity: { activity.append($0) })
    try check(Array(activity.prefix(3).map(\.phase)) == [.intake, .updatingState, .deciding] &&
              activity.first?.path == ["assistant", "dataset_open"] &&
              activity.filter { $0.phase != .executing }.allSatisfy { $0.operation == nil } &&
              activity.contains(where: { $0.phase == .reviewing && $0.stepIDs == ["transform.verify_pose"] }) &&
              activity.contains(where: {
      $0.path == ["assistant", "dataset_open", "visibility", "visibility.transform"] && $0.operation == "set_bounding_box" &&
        $0.stepIDs == ["transform.reference_box"]
    }) && activity.contains(where: {
      $0.operation == "inspect.orientation" && $0.stepIDs == ["transform.observe_pose"] &&
        $0.ruleIDs.isSuperset(of: ["geometry.pose", "geometry.pose_lighting"])
    }), "Viewer activity did not reflect the route, actual operation and rules sent to the model")
    try check(workspace.boundingBoxes == [true, false] && workspace.screenshots.count == 2 && workspace.rotations.isEmpty &&
                workspace.renderModes == ["transfer_function_lighting", "transfer_function"] &&
                workspace.transferFunction == Workspace.originalTF,
              "A conflicting lighting result changed the pose or the workflow lost the original rendering settings")
  }

  private static func testOrientationWorkflow(_ knowledge: AssistantKnowledge) async throws {
    for mode in ["transfer_function_lighting", "transfer_function_2d_lighting", "isovalue"] {
      let iso = mode == "isovalue"
      let unlit = mode.replacingOccurrences(of: "_lighting", with: "")
      let workspace = Workspace()
      workspace.initialRenderMode = mode
      workspace.supportsLitRenderMode = !iso
      let imageIDs = iso ? ["orientation_iso"] : ["orientation_lit", "orientation_unlit"]
      let model = Model { step, input in
        if step == 0 {
          try check(input.catalog.contains { $0["name"] as? String == "inspect.orientation" }, "Orientation workflow is unavailable")
          if mode == "transfer_function_2d_lighting" {
            try check(!input.catalog.contains { $0["name"] as? String == "inspect.intensity_bands" },
                      "A 1D sweep was offered while rendering a 2D TF")
          }
          return try Model.decision(.tool, "inspect.orientation")
        }
        let context = try VoiceAgentPolicy.decode(input.context)
        try check(step == 1 && input.images.map(\.id) == imageIDs && input.orientationImageIDs == imageIDs && !input.requiresGoalCheck &&
                    (context["state"] as? [String: Any])?["renderMode"] as? String == workspace.initialRenderMode,
                  "The images were split across requests or sent before restoration")
        if !iso {
          try check(input.images[0].png != input.images[1].png, "The two modes gave the model duplicate images")
        }
        let vllm = try VoiceAgentModelClient.body(input, model: "fixture")
        let vllmBody = try VoiceAgentPolicy.decode(String(decoding: vllm, as: UTF8.self))
        let grammar = (vllmBody["structured_outputs"] as? [String: String])?["grammar"] ?? ""
        let cloud = try VoiceAgentModelClient.body(input, model: "fixture", provider: .openAI)
        let cloudBody = try VoiceAgentPolicy.decode(String(decoding: cloud, as: UTF8.self))
        let format = (cloudBody["text"] as? [String: Any])?["format"] as? [String: Any]
        let schema = format?["schema"] as? [String: Any]
        let field = (schema?["properties"] as? [String: [String: Any]])?["orientation_check"]
        let imageSchema = (field?["properties"] as? [String: [String: Any]])?["images"]
        try check(grammar.contains("ws orientation_check comma") && imageIDs.allSatisfy(grammar.contains) &&
                  (schema?["required"] as? [String])?.contains("orientation_check") == true &&
                  imageSchema?["required"] as? [String] == imageIDs, "Providers did not require each attached image's result")
        let findings = Dictionary(uniqueKeysWithValues: imageIDs.map {
          ($0, AssistantDecision.OrientationCheck.Image(status: $0 == imageIDs.last ? .met : .inconclusive,
                                                        finding: $0 == imageIDs.last ? "Draufsicht bestaetigt." : "Unklar."))
        })
        return try Model.decision(.tool, "set_transform", ["rotation": [1, 0, 0, 0]],
                                  orientationCheck: .init(images: findings, blockedReason: nil))
      }
      let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge, imagesAllowed: true)
        .run("Zeig den Datensatz von oben.")
      try check(result.text == "Draufsicht bestaetigt." && result.applied == 0 && model.step == 2 &&
                workspace.renderModes == (iso ? [] : [unlit, mode]) &&
                workspace.screenshotModes == (iso ? ["isovalue"] : [mode, unlit]),
                "An ISO capture switched modes, or a single matching image did not keep the pose")
    }

    let workspace = Workspace()
    workspace.supportsLitRenderMode = true
    let correction = Model { step, input in
      switch step {
        case 0, 2: return try Model.decision(.tool, "inspect.orientation")
        case 1:
          let mismatch = AssistantDecision.OrientationCheck.Image(status: .unmet, finding: "Keine Draufsicht.")
          return try Model.decision(.tool, "rotate_view", ["axis": [1, 0, 0], "degrees": 90],
                                    orientationCheck: .init(images: ["orientation_unlit": mismatch, "orientation_lit": mismatch],
                                                            blockedReason: nil))
        default:
          try check(input.orientationImageIDs.count == 2 && workspace.rotations.count == 1, "An unmatched pose was not corrected and recaptured")
          let match = AssistantDecision.OrientationCheck.Image(status: .met, finding: "Draufsicht.")
          return try Model.decision(.finish, text: "Draufsicht eingestellt.",
                                    orientationCheck: .init(images: ["orientation_unlit": match, "orientation_lit": match],
                                                            blockedReason: nil))
      }
    }
    let corrected = try await BorgVRAssistantCore(workspace: workspace, model: correction, knowledge: knowledge, imagesAllowed: true)
      .run("Zeig den Datensatz von oben.")
    try check(corrected.applied == 1 && correction.step == 4 && workspace.screenshots.count == 4,
              "A mismatch did not allow a normal corrective action")
  }

  private static func testOrientationWorkflowInterruption(_ knowledge: AssistantKnowledge) async throws {
    for reason in ["failure", "stop", "takeover"] {
      let workspace = Workspace()
      workspace.supportsLitRenderMode = true
      workspace.onScreenshot = { count in
        guard count == 2 else { return }
        switch reason {
          case "failure": throw VoiceAgentError.timedOut
          case "stop": withUnsafeCurrentTask { $0?.cancel() }
          default:
            workspace.renderModes.append("isovalue")
            workspace.revision += 1
        }
      }
      let model = Model { step, input in
        if step == 0 { return try Model.decision(.tool, "inspect.orientation") }
        try check(input.images.isEmpty && input.orientationImageIDs.isEmpty, "A partial or stale pair reached the model")
        return try Model.decision(.finish, text: "Keine Orientierung bestaetigt.")
      }
      let core = BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge, imagesAllowed: true)
      do {
        _ = try await Task { try await core.run("Zeig den Datensatz von oben.") }.value
        try check(reason != "stop", "Stopped workflow returned success")
      } catch is CancellationError {
        try check(reason == "stop" && model.step == 1, "Cancellation was not confined to Stop")
      }
      let finalMode = reason == "takeover" ? "isovalue" : "transfer_function"
      try check(workspace.renderModes == ["transfer_function_lighting", finalMode] && !core.effectInFlight,
                "Render-mode cleanup failed or overwrote the user's manual mode")
    }
  }

  private static func testFreshSweepDescriptions(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    workspace.datasetDescription = "CT volume"
    workspace.sweepImage = { step in try Workspace.image(visible: true, gray: (step / 8).isMultiple(of: 2) ? 0.2 : 0.7) }
    var originalIDs: [String] = []

    func run(_ prompt: String) async throws {
      let captures = workspace.scans.count
      let model = SweepModel(visual: false, select: { request, descriptions in
        let ids = descriptions.map(\.id)
        try check(request == prompt && ids.count == 10 &&
                  descriptions.allSatisfy { $0.description == "Rendered evidence for \($0.id)" },
                  "Selection lost the current task or received incomplete descriptions")
        try check(Set(originalIDs).isDisjoint(with: ids), "Reused preview IDs across script calls")
        originalIDs = ids
        return .init(previewID: prompt == "Bones" ? ids.last : ids.first, rgb: nil)
      }) { step, _ in
        if step == 0 { return try Model.decision(.tool, "inspect.intensity_bands") }
        return try Model.decision(.finish, text: "Done.")
      }
      let core = BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                     imagesAllowed: true)
      var diagnostics: [String] = []
      core.onDiagnostic = { title, _ in diagnostics.append(title) }
      var phases: [AssistantKnowledgeActivity.Phase] = []
      _ = try await core.run(prompt, onKnowledgeActivity: { phases.append($0.phase) })
      try check(model.batches.count == 2 && model.selectionRequests == [prompt] &&
                phases.contains(.describingPreviews) && phases.contains(.selectingPreview) &&
                diagnostics.contains("preview descriptions") && diagnostics.contains("script report"),
                "Expected fresh descriptions and selection")
      try check(workspace.scans.count > captures, "The script reused its previous images")
    }

    try await run("Bones")
    let boneCurve = workspace.transferFunction
    try await run("Skin")
    try check(workspace.transferFunction != boneCurve, "The previous selection survived a new invocation")
  }

  private static func testFreshSweepFollowup(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    let sweep = "inspect.intensity_bands"
    var previewIDs: [String] = []
    var retainedState: AssistantConversationState?
    var transitionNote: String?
    let bones = Model(update: { _, input in
      guard let sweepUpdate = input.updates.first(where: { $0["operation"] as? String == sweep }) else { return input.notes }
      let result = sweepUpdate["result"] as? [String: Any]
      let thresholds = result?["candidate_thresholds"] as? [Double] ?? []
      try check(sweepUpdate["type"] as? String == "observation" && sweepUpdate["execution"] == nil && !thresholds.isEmpty,
                "The updater lost the measured sweep transitions or got a receipt instead")
      let note = "Sweep transition candidates: \(thresholds)."
      transitionNote = note
      return [note]
    }) { step, input in
      switch step {
        case 0: return try Model.decision(.tool, sweep)
        case 1:
          previewIDs = input.images.map(\.id)
          return try Model.decision(.tool, "apply_preview", ["id": previewIDs[1]])
        default:
          try check(input.images.isEmpty && !input.requiresGoalCheck && input.context.contains("matching_preview"),
                    "The chosen preview did not serve as evidence without a new live image")
          return try Model.decision(.finish, text: "Knochen sichtbar.")
      }
    }
    _ = try await BorgVRAssistantCore(workspace: workspace, model: bones, knowledge: knowledge,
                                     imagesAllowed: true).run("Zeig die Knochen", onConversationStateChange: {
      retainedState = $0
    })
    guard let transitionNote else { throw Failure.unexpected("No sweep findings were retained across tasks") }
    let boneCurve = workspace.transferFunction
    let skin = Model { step, input in
      switch step {
        case 0:
          let context = try VoiceAgentPolicy.decode(input.context)
          try check(context["conversation_state"] as? [String] == [transitionNote],
                    "The follow-up did not get the sweep findings")
          return try Model.decision(.tool, sweep, ["channel": 0])
        case 1:
          guard let id = input.images.first?.id else { throw Failure.unexpected("No fresh preview") }
          try check(Set(input.images.map(\.id)).isDisjoint(with: previewIDs) &&
                    workspace.transferFunction == boneCurve && workspace.scans.count == 202,
                    "The second call did not acquire new images or restore the active curve")
          return try Model.decision(.tool, "apply_preview", ["id": id])
        default:
          try check(input.images.isEmpty && input.context.contains("matching_preview") &&
                    workspace.transferFunction != boneCurve, "The follow-up did not apply the new selection")
          return try Model.decision(.finish, text: "Haut sichtbar.")
      }
    }
    _ = try await BorgVRAssistantCore(workspace: workspace, model: skin, knowledge: knowledge,
      imagesAllowed: true, conversationState: retainedState).run("Und jetzt die Haut")
  }

  private static func testSparseThresholdTransitions(_ knowledge: AssistantKnowledge) async throws {
    for extent in [1, 4] {
      let workspace = Workspace()
      workspace.sparsePreviewSize = extent
      let model = Model { step, input in
        if step == 0 { return try Model.decision(.tool, "inspect.intensity_bands") }
        let context = try VoiceAgentPolicy.decode(input.context)
        let event = (context["events"] as? [[String: Any]])?.last
        let result = event?["result"] as? [String: Any]
        try check(result?["significant_change"] as? Bool == (extent == 4) && workspace.scans.count == 101,
                  "A small surviving region should be detected without treating a one-pixel change as significant")
        return try Model.decision(.finish, text: "Reviewed the previews.")
      }
      _ = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                       imagesAllowed: true).run("Inspect how the volume changes")
    }
  }

  private static func testSweepUsesLastSelectedReference(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    func frame(_ step: Int) throws -> Data {
      let lit: Int = switch step {
        case 0..<20: 0
        case 20: 12 // Transient, gone before it can be selected.
        case 21...23: step - 20
        case 24..<50: 4
        case 50...52: step - 45
        case 53..<99: 8
        case 99: 9
        default: 12
      }
      return try Workspace.image(visible: true, stripes: (0..<12).map { $0 < lit ? 0.4 : 0 })
    }
    workspace.sweepImage = frame
    let model = Model { step, input in
      if step == 0 { return try Model.decision(.tool, "inspect.intensity_bands") }
      let context = try VoiceAgentPolicy.decode(input.context)
      let events = context["events"] as? [[String: Any]] ?? []
      let report = events.first { $0["operation"] as? String == "inspect.intensity_bands" }?["result"] as? [String: Any]
      let transitions = report?["transitions"] as? [[String: Any]] ?? []
      try check(transitions.count == 3 &&
                transitions.compactMap { $0["reference_threshold"] as? Double } == [0, 0.27, 0.56] &&
                transitions.compactMap { $0["crossed_threshold"] as? Double } == [0.23, 0.52, 1] &&
                transitions.compactMap { $0["candidate_threshold"] as? Double } == [0.27, 0.56, 1] &&
                transitions.compactMap { $0["delay_steps"] as? Int } == [4, 4, 0] &&
                transitions.compactMap { $0["changed_fraction"] as? Double } == Array(repeating: 1.0 / 3, count: 3),
                "The reference did not accumulate small changes, reset at selected frames, or handle the sweep endpoint")
      try check(input.images.map(\.png) == [try frame(27), try frame(56), try frame(100)],
                "The three accepted candidates must be delivered together in sweep order")
      return try Model.decision(.finish, text: "Reviewed the settled frames.")
    }
    let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                              imagesAllowed: true).run("Inspect how the volume changes")
    try check(result.applied == 0 && model.step == 2, "reading candidate images should not change the restored TF")
  }

  private static func testNoProgress(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    workspace.sweepImage = { step in try Workspace.image(visible: true, gray: (step / 15).isMultiple(of: 2) ? 0.2 : 0.7) }
    var seen: Set<String> = []
    var requested: [String] = []
    var expectedCount = 0
    let revisits = Model { step, input in
      try check(step <= 10, "already seen previews kept the task running")
      if step == 0 { return try Model.decision(.tool, "inspect.intensity_bands") }
      let context = try VoiceAgentPolicy.decode(input.context)
      let evidence = context["preview_evidence"] as? [String: Any]
      let previous = Set(evidence?["previously_provided_ids"] as? [String] ?? [])
      let unseen = evidence?["unseen_ids"] as? [String] ?? []
      let attached = input.images.map(\.id)
      try check(previous == seen && !attached.isEmpty && attached.count <= 5 && seen.isDisjoint(with: attached) &&
                Set(unseen).isDisjoint(with: seen.union(attached)), "the preview cursor resent an image or lost its delivery state")
      seen.formUnion(attached)
      if step == 1 {
        guard let first = attached.first, let preferred = unseen.last else { throw Failure.unexpected("missing fixture previews") }
        requested = [first, preferred]
        expectedCount = seen.count + unseen.count
      }
      if step == 2 { try check(attached.first == requested.last, "a still-unseen preferred preview was not prioritized") }
      let unavailable = context["unavailable_operations"] as? [String] ?? []
      try check(unavailable.contains("inspect.previews") == unseen.isEmpty, "exhausted preview tool stayed available")
      if unseen.isEmpty {
        try check(evidence?["status"] as? String == "no_unseen_previews_remain", "preview exhaustion was not signaled")
        return try Model.decision(.finish, text: "No candidate could be confirmed.")
      }
      // Repeat the same old IDs to mirror the real model trace. The workspace advances regardless.
      return try Model.decision(.tool, "inspect.previews", ["ids": requested])
    }
    let result = try await BorgVRAssistantCore(workspace: workspace, model: revisits, knowledge: knowledge,
                                               imagesAllowed: true).run("Inspect the intensity bands")
    try check(result.applied == 0 && expectedCount == 6 && seen.count == expectedCount && workspace.transferFunction == Workspace.originalTF,
              "repeated requests must consume all evidence at most once without inventing a change")

    let noOpWorkspace = Workspace()
    noOpWorkspace.acceptsRotation = false
    let repeatedNoOp = Model { step, _ in
      try check(step < 3, "non-applied commands kept the task running")
      return try Model.decision(.tool, "rotate_view", ["axis": [0, 1, 0], "degrees": (step + 1) * 10])
    }
    do {
      _ = try await BorgVRAssistantCore(workspace: noOpWorkspace, model: repeatedNoOp, knowledge: knowledge,
                                       imagesAllowed: false).run("Apply a view change")
      throw Failure.unexpected("non-applied commands counted as progress")
    } catch AssistantRunFailure.modelStalled {}
    try check(repeatedNoOp.step == 3 && noOpWorkspace.rotations.isEmpty, "a no-op reset the stall count")
  }

  private static func testTaskPlan(_ knowledge: AssistantKnowledge) async throws {
    let request = "Ändere die TF so dass die Knochen sichtbar werden und drehe den Datensatz so dass ich vorne auf ihn schaue."
    let goals = ["Knochen sichtbar machen", "Vorderansicht einstellen"]
    let rotation: [String: Any] = ["axis": [0, 1, 0], "degrees": -45]
    let workspace = Workspace()
    let model = Model(intake: { message in
      try check(message == request, "The intake did not receive the raw message")
      return goals.map { .init(kind: .task, text: $0) }
    }) { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      let vllm = try VoiceAgentPolicy.decode(String(decoding: VoiceAgentModelClient.body(input, model: "fixture"), as: UTF8.self))
      let grammar = (vllm["structured_outputs"] as? [String: String])?["grammar"] ?? ""
      let cloud = try VoiceAgentPolicy.decode(String(decoding: VoiceAgentModelClient.body(input, model: "fixture", provider: .openAI), as: UTF8.self))
      let format = (cloud["text"] as? [String: Any])?["format"] as? [String: Any]
      let schema = (format?["schema"] as? [String: Any])?["properties"] as? [String: [String: Any]]
      let kinds = schema?["kind"]?["enum"] as? [String] ?? []
      try check(!input.finalReplyOnly && context["request"] as? String == goals[step < 4 ? 0 : 1] &&
                  context["task_plan"] == nil && context["recent_conversation"] == nil &&
                  !grammar.contains("subgoals ::=") && schema?["subgoals"] == nil && schema?["conversation_state"] == nil,
                "Execution did not stay separate from intake and state updates")
      if step < 4 {
        try check(input.allowsAdvance && !input.allowsFinish && !input.context.contains(goals[1]) &&
                    grammar.contains("advance ::=") && kinds.contains("advance") &&
                    !kinds.contains("finish") && schema?["subgoal_status"] != nil && workspace.rotations.isEmpty,
                  "The first goal could be skipped or the second lost")
      } else {
        let completed = context["completed_outcomes"] as? [[String: String]]
        try check(input.allowsFinish && !input.allowsAdvance &&
                    completed?.first?["goal"] == goals[0] && kinds.contains("finish") && !kinds.contains("advance"),
                  "The rotation goal was not activated with the earlier result")
      }
      switch step {
        case 0: return try Model.decision(.tool, "inspect.intensity_bands")
        case 1: return try Model.decision(.tool, "apply_preview", ["id": input.images[0].id])
        case 2:
          try check(input.images.isEmpty && !input.requiresGoalCheck && input.context.contains("matching_preview"),
                    "The selected curve should carry preview evidence without a second render")
          return try Model.decision(.finish, text: "Knochen sichtbar.")
        case 3: return try Model.decision(.advance, text: "Knochen in der Live-Ansicht sichtbar.", status: .complete)
        case 4: return try Model.decision(.tool, "rotate_view", rotation)
        case 5: return try Model.decision(.tool, "capture_screenshot")
        default: return try Model.decision(.finish, text: "Knochen sichtbar und Vorderansicht eingestellt.")
      }
    }
    // Once intake is done, a single request can choose an action on its first execution decision.
    let simple = Workspace()
    let single = Model { step, input in
      try check(!input.allowsAdvance && input.allowsFinish, "A simple request acquired multiple tasks")
      return step == 0 ? try Model.decision(.tool, "rotate_view", rotation) : try Model.decision(.finish, text: "Gedreht.")
    }
    _ = try await BorgVRAssistantCore(workspace: simple, model: single, knowledge: knowledge,
                                     imagesAllowed: false).run("Drehe um 45 Grad nach links.")
    try check(single.parsedMessages.count == 1 && single.stateInputs.count == 2 && single.step == 2 &&
                simple.rotations.count == 1, "A direct task did not use intake, state and execution independently")

    var activities: [AssistantKnowledgeActivity] = []
    let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
      imagesAllowed: true).run(request, onKnowledgeActivity: { activities.append($0) })
    let sweep = activities.filter { $0.operation == "inspect.intensity_bands" && $0.phase == .executing && $0.progress != nil }
    try check(sweep.first?.progress == "1 / 101" && sweep.last?.progress == "101 / 101" &&
              sweep.allSatisfy { $0.path == ["assistant", "dataset_open", "visibility", "visibility.tf"] &&
                $0.stepIDs == ["tf.observe_bands"] && $0.goal == "1/2  " + goals[0] } &&
              activities.contains { $0.phase == .updatingState && $0.stepIDs == ["tf.observe_bands"] &&
                $0.operation == nil && $0.previousOperation == "inspect.intensity_bands" } &&
              activities.contains { $0.phase == .deciding && $0.stepIDs == ["tf.adjust"] &&
                $0.operation == nil && $0.previousOperation == "apply_preview" } &&
              activities.contains { $0.goal == "2/2  " + goals[1] && $0.path == ["assistant", "dataset_open"] && $0.stepIDs.isEmpty } &&
              activities.contains { $0.operation == "rotate_view" && $0.path.last == "visibility.transform" },
              "Route-free live trace lost the operation, progress, or goal transition")
    try check(result.applied == 2 && workspace.scans.count == 101 && workspace.screenshots.count == 1 &&
              workspace.rotations.count == 1 && workspace.changes.count == 103, "The plan did not leave both changes in place")

    let blockedWorkspace = Workspace()
    let blocked = Model(intake: { _ in
      ["Locate missing dataset", "Rotate that dataset"].map { .init(kind: .task, text: $0) }
    }) { step, _ in
      if step == 0 {
        return try Model.decision(.tool, "list_measurements")
      }
      return try Model.decision(.advance, text: "Dataset not found; it was not rotated.", status: .blocked)
    }
    let stopped = try await BorgVRAssistantCore(workspace: blockedWorkspace, model: blocked, knowledge: knowledge,
                                                imagesAllowed: false).run("Locate the dataset and rotate it.")
    try check(stopped.applied == 0 && blocked.step == 2 && blockedWorkspace.rotations.isEmpty && stopped.text.contains("not rotated"),
              "A blocked goal ran dependent operations or lost its explanation")
  }

  private static func testSeparateStateUpdates(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    let snapshotOnly = Model(update: { _, _ in ["The renderer is ready."] }) { _, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      try check(context["conversation_state"] as? [String] == [], "App-only notes leaked into execution")
      return try Model.decision(.finish, text: "Ready.")
    }
    var wroteSnapshot = false
    _ = try await BorgVRAssistantCore(workspace: workspace, model: snapshotOnly, knowledge: knowledge,
                                     imagesAllowed: false).run("Ready?", onConversationStateChange: { _ in wroteSnapshot = true })
    try check(!wroteSnapshot, "A snapshot summary became conversation memory")
    let prompt = "Das ist unten. Stelle die Vorderansicht ein."
    let request = "Stelle die Vorderansicht ein."
    let initial = "User described the initial view as bottom."
    let revised = "User's correction referred to the earlier view."
    var committed: [[String]] = []
    let model = Model(intake: { text in
      try check(text == prompt, "Intake received more than the live user message")
      return [.init(kind: .information, text: "Das ist unten."), .init(kind: .task, text: request)]
    }, update: { step, input in
      let events = input.updates
      let manual = events.first { $0["source"] as? String == "external" }
      let changes = manual?["changes"] as? [String: Any]
      switch step {
        case 0:
          try check(input.notes.isEmpty && input.application["app_phase"] as? String == "rendering_dataset" &&
                    input.application["transform"] != nil && events.count == 1 &&
                    events.first?["text"] as? String == "Das ist unten.",
                    "The initial state did not receive just the snapshot and extracted knowledge")
          return [initial]
        case 1:
          try check(input.notes == [initial] && manual?["domains"] as? [String] == ["transform"] &&
                    changes?["transform"] != nil, "The updater did not see the manual pose change")
          workspace.revision += 1
          workspace.manualDomains["transfer_function"] = workspace.revision
          return ["Stale note that must not be committed."]
        case 2:
          try check(input.notes == [initial] && manual?["domains"] as? [String] == ["transfer_function", "transform"],
                    "A stale state result was committed or a manual TF edit was lost")
          return [revised]
        case 3:
          let appChange = events.first { $0["type"] as? String == "app_change" }
          try check(input.notes == [revised] && !events.contains { $0["operation"] as? String == "rotate_view" } &&
                    appChange?["source"] as? String == "application" &&
                    (appChange?["changes"] as? [String: Any])?["transform"] != nil,
                    "The updater got a rotation receipt or missed the resulting app state")
          return input.notes
        default: throw Failure.unexpected("The updater was called without new information")
      }
    }) { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      let notes = context["conversation_state"] as? [String]
      try check(context["request"] as? String == request && !input.context.contains(prompt), "Execution received the unparsed prompt")
      if step == 0 {
        try check(notes == [initial], "Execution started before the initial state update")
        workspace.manualRotation = 35
        workspace.revision += 1
        workspace.manualDomains["transform"] = workspace.revision
        return try Model.decision(.tool, "rotate_view", ["axis": [0, 1, 0], "degrees": 90])
      }
      try check(notes == [revised] && context["state"] != nil, "Execution resumed with old notes or no state")
      if step == 1 {
        try check(input.context.contains("user_state_changed") && workspace.rotations.isEmpty, "The stale rotation ran")
        return try Model.decision(.tool, "rotate_view", ["axis": [0, 1, 0], "degrees": -35])
      }
      let events = context["events"] as? [[String: Any]] ?? []
      try check(events.contains { $0["operation"] as? String == "rotate_view" && $0["status"] as? String == "confirmed_change" },
                "The active task lost the rotation receipt")
      return try Model.decision(.finish, text: "Vorderansicht eingestellt.")
    }
    let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge, imagesAllowed: false)
      .run(prompt, onConversationStateChange: { committed.append($0?.notes ?? []) })
    try check(result.applied == 1 && workspace.rotations.first?["degrees"] as? Int == -35 &&
                committed == [[initial], [revised]] && model.parsedMessages == [prompt] && model.stateInputs.count == 4,
              "Manual changes were not reconciled before execution resumed")

    let menu = Workspace()
    menu.rendererReady = false
    let information = Model(intake: { [.init(kind: .information, text: $0)] }, update: { step, input in
      try check(input.application["app_phase"] as? String == (step == 0 ? "main_menu" : "loading_dataset") &&
                input.updates.first?["source"] as? String == "user", "The initial application phase was not reported")
      return step == 0 ? ["An initial note."] : []
    }) { _, _ in throw Failure.unexpected("An information-only message reached execution") }
    let core = BorgVRAssistantCore(workspace: menu, model: information, knowledge: knowledge, imagesAllowed: false)
    var notes: AssistantConversationState?
    _ = try await core.run("A fact.", onConversationStateChange: { notes = $0 })
    try check(notes != nil, "The app did not receive the new notes")
    menu.datasetDescription = "A dataset waiting for its first frame"
    let acknowledgement = try await core.run("That fact has been corrected.", onConversationStateChange: { notes = $0 })
    try check(notes == nil && information.step == 0 && information.reviewed == 0 && acknowledgement.applied == 0,
              "A pure correction ran a tool or failed to clear notes")
  }

  private static func testStateUpdateRepair(_ knowledge: AssistantKnowledge) async throws {
    let previous = ["A prior working note."]
    let corrected = ["A corrected working note."]
    let tooMany = (1...10).map { "Note \($0)." }
    let userFact = "The earlier orientation was wrong."
    let request = "Rotate the dataset by 15 degrees."
    for recovers in [true, false] {
      let workspace = Workspace()
      var committed: [[String]] = []
      let model = Model(intake: { _ in
        [.init(kind: .information, text: userFact), .init(kind: .task, text: request)]
      }, update: { attempt, input in
        switch attempt {
          case 0:
            try check(input.retryFeedback == nil && input.notes == previous, "The first update already contains repair feedback")
            return tooMany
          case 1:
            let retry = try VoiceAgentModelClient.stateUpdateInput(input)
            try check(retry.system.contains("You returned 10 notes; the maximum is 8") && input.notes == previous &&
                      input.updates.first?["text"] as? String == userFact,
                      "The retry did not tell the model what to correct or lost the evidence")
            return recovers ? corrected : tooMany
          case 2:
            try check(input.retryFeedback == nil && ((input.updates.first?["text"] as? String == userFact) == !recovers),
                      "The next update repeated the old error or lost unmerged user information")
            return input.notes
          default: throw Failure.unexpected("State update retried indefinitely")
        }
      }) { step, input in
        let context = try VoiceAgentPolicy.decode(input.context)
        try check(context["request"] as? String == request && context["state"] != nil &&
                  context["conversation_state"] as? [String] == (recovers ? corrected : previous),
                  "Execution did not receive the live snapshot and valid notes after state update repair")
        if step == 0 {
          let raw = context["unmerged_user_information"] as? [[String: Any]]
          try check(recovers ? raw == nil : raw?.first?["text"] as? String == userFact,
                    "Unmerged user information was lost or was sent after it had already been merged")
          return try Model.decision(.tool, "rotate_view", ["axis": [0, 1, 0], "degrees": 15])
        }
        return try Model.decision(.finish, text: "Rotated.")
      }
      let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
        imagesAllowed: false, conversationState: AssistantConversationState(previous)).run(request, onConversationStateChange: {
          committed.append($0?.notes ?? [])
        })
      try check(result.applied == 1 && result.text == "Rotated." && workspace.rotations.count == 1 &&
                committed == (recovers ? [corrected] : []) && model.stateInputs.count == 3,
                "Rejecting the working notes aborted execution or replaced valid notes")
    }

    let workspace = Workspace()
    let offline = Model(update: { _, _ in throw URLError(.notConnectedToInternet) }) { _, _ in
      throw Failure.unexpected("A lost connection did not stop execution")
    }
    do {
      _ = try await BorgVRAssistantCore(workspace: workspace, model: offline, knowledge: knowledge,
                                       imagesAllowed: false).run(request)
      throw Failure.unexpected("A connection error was suppressed")
    } catch let error as URLError {
      try check(error.code == .notConnectedToInternet && offline.stateInputs.count == 1,
                "A connection error was retried as an invalid model answer")
    }
  }

  private static func testAuxiliaryRequestScopes() async throws {
    let message = "Only the current user message."
    let intake = VoiceAgentModelClient.intakeInput(message)
    let state = try VoiceAgentModelClient.stateUpdateInput(.init(
      application: ["transform": ["rotation": [0, 0, 0, 1]]], notes: ["previous note"],
      updates: [["source": "user", "text": "new fact"]]))
    let stateContext = try VoiceAgentPolicy.decode(state.context)
    try check(Set(stateContext.keys) == ["app_state", "previous_notes", "new_information"] &&
                intake.context == message && !state.context.contains(message), "The state request received unrelated inputs")
    for (input, phase, field) in [(intake, VoiceAgentModelClient.AuxiliaryPhase.intake, "items"),
                                  (state, .stateUpdate, "notes")] {
      for provider in VoiceAgentModelProvider.allCases {
        let body = try VoiceAgentModelClient.body(input, model: "fixture", provider: provider, phase: phase)
        let request = try VoiceAgentPolicy.decode(String(decoding: body, as: UTF8.self))
        let messages = request[provider == .vllm ? "messages" : "input"] as? [[String: Any]]
        let content = messages?.last?["content"] as? [[String: Any]]
        try check(content?.count == 1 && content?.first?["text"] as? String == input.context &&
                    !String(decoding: body, as: UTF8.self).contains("Operation catalog"),
                  "An auxiliary model request received tools, images or extra input")
        if provider == .vllm {
          let grammar = (request["structured_outputs"] as? [String: String])?["grammar"] ?? ""
          try check(grammar.contains(field) && !grammar.contains("operation ::="), "vLLM auxiliary grammar could emit an operation")
          try check(grammar.contains("visual") == (field == "items"), "Visual classification must be part of intake only")
        } else {
          let format = (request["text"] as? [String: Any])?["format"] as? [String: Any]
          let schema = format?["schema"] as? [String: Any]
          try check(schema?["required"] as? [String] == [field] && format?["strict"] as? Bool == true,
                    "The auxiliary OpenAI schema was not dedicated to its phase")
          let properties = schema?["properties"] as? [String: [String: Any]]
          let item = properties?[field]?["items"] as? [String: Any]
          try check(((item?["required"] as? [String])?.contains("visual") == true) == (field == "items"),
                    "The OpenAI intake schema did not require visual classification")
        }
      }
    }
    for provider in VoiceAgentModelProvider.allCases {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [ModelAPIFixture.self]
      let endpoint = try VoiceAgentEndpoint(provider == .vllm ? "https://vllm.example" : "https://api.openai.com")
      let client = VoiceAgentModelClient(endpoint: endpoint, token: provider == .vllm ? "local-key" : "phase-key",
                                       session: URLSession(configuration: configuration), provider: provider, configuredModel: "fixture")
      var exchanges: [String] = []
      var output: [String] = []
      client.onRequest = { phase, model, bytes, instructions, input in
        let visible = model + instructions + input.context
        if bytes > 0 && !instructions.isEmpty && !visible.contains("local-key") && !visible.contains("phase-key") {
          exchanges.append(phase)
        }
        return { text, received, failed in
          if !failed && received >= text.utf8.count { output.append(text) }
        }
      }
      let items = try await client.parseInput("Das ist unten.").validated()
      let notes = try await client.updateState(.init(application: [:], notes: [], updates: []))
      try check(exchanges == ["intake", "state_update"] && output.count == 2 &&
                output[0].contains("Das ist unten.") && output[1].contains("A model note."),
                "The communication log lost or mismatched a provider exchange")
      let rejected = VoiceAgentModelClient(endpoint: endpoint, token: "rejected-key",
        session: URLSession(configuration: configuration), provider: provider, configuredModel: "fixture")
      var failures: [String] = []
      rejected.onRequest = { _, _, _, _, _ in
        { text, bytes, failed in if failed && bytes > 0 { failures.append(text) } }
      }
      do {
        _ = try await rejected.parseInput("test")
        throw Failure.unexpected("A rejected model request succeeded")
      } catch VoiceAgentError.connection {}
      try check(failures.count == 1 && failures[0].contains("HTTP 502") && !failures[0].contains("private gateway details"),
                "HTTP failure was not closed or leaked the error body")
      if provider == .vllm {
        for (key, expected) in [("context-key", AssistantRunFailure.contextLimit), ("invalid-key", .modelRequestRejected)] {
          let badRequest = VoiceAgentModelClient(endpoint: endpoint, token: key, session: URLSession(configuration: configuration),
                                                provider: provider, configuredModel: "fixture")
          badRequest.onRequest = rejected.onRequest
          failures.removeAll()
          do {
            _ = try await badRequest.parseInput("test")
            throw Failure.unexpected("A bad model request succeeded")
          } catch let error as AssistantRunFailure {
            try check(error == expected, "HTTP 400 was misclassified")
          }
          try check(failures.count == 1 && failures[0].contains("HTTP 400") && failures[0].contains(expected.rawValue) &&
                    !failures[0].contains("private prompt") &&
                    (expected != .contextLimit || failures[0].contains("16384 tokens / 17892 tokens")),
                    "Missing or unsafe HTTP 400 diagnostic")
        }
      }
      try check(items.count == 1 && items.first?.kind == .information && items.first?.text == "Das ist unten." &&
                notes == ["A model note."], "The provider's auxiliary response did not decode")
    }
  }

  private static func testControlImageCompletion(_ knowledge: AssistantKnowledge) async throws {
    let rotation: [String: Any] = ["axis": [0, 1, 0], "degrees": 90]
    let width = ["max_width": 1024]
    let reply = "Ich habe die Ansicht gedreht und das Ergebnis geprüft."
    for mode in ["finish_as_tool", "equivalent_screenshot", "invalid_completion"] {
      let workspace = Workspace()
      let model = Model { step, input in
        switch step {
          case 0: return try Model.decision(.tool, "rotate_view", rotation)
          case 1: return try Model.decision(.tool, "capture_screenshot", width)
          case 2:
            try check(!input.finalReplyOnly && input.requiresGoalCheck && input.context.contains("Assess the attached current_render"),
                      "the control image was not identified during normal planning")
            return mode == "equivalent_screenshot"
              ? try Model.decision(.tool, "capture_screenshot", ["max_width": 1024, "include_alpha": true])
              : try Model.decision(.tool, "finish")
          case 3:
            if mode == "equivalent_screenshot" {
              try check(!input.finalReplyOnly && workspace.screenshots.count == 2, "A repeat read forced an early completion")
              return try Model.decision(.finish, text: reply)
            }
            let context = try VoiceAgentPolicy.decode(input.context)
            let receipts = context["receipts"] as? [[String: Any]] ?? []
            let local = try JSONSerialization.jsonObject(with: VoiceAgentModelClient.body(input, model: "test")) as? [String: Any]
            let grammar = (local?["structured_outputs"] as? [String: String])?["grammar"] ?? ""
            let cloud = try JSONSerialization.jsonObject(with: VoiceAgentModelClient.body(input, model: "test", provider: .openAI)) as? [String: Any]
            let format = (cloud?["text"] as? [String: Any])?["format"] as? [String: Any]
            let schema = format?["schema"] as? [String: Any]
            let properties = schema?["properties"] as? [String: Any] ?? [:]
            try check(input.finalReplyOnly && input.catalog.isEmpty && input.images.map(\.id) == ["current_render"] &&
                      receipts.first?["operation"] as? String == "rotate_view" &&
                      context["response_length"] as? String == VoiceAgentResponseLength.detailed.guidance &&
                      grammar.hasPrefix(#"root ::= "{" ws "\"text\"""#) && !grammar.contains("action ::=") &&
                      Set(properties.keys) == ["kind", "text"], "the constrained final reply did not get just the receipt and existing evidence")
            if mode == "invalid_completion" { return try Model.decision(.tool, "rotate_view", rotation) }
            return try Model.decision(.finish, text: reply)
          default: throw Failure.unexpected("completion got stuck or dispatched another action")
        }
      }
      let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                                 imagesAllowed: true).run("Drehe die Ansicht und prüfe das Ergebnis.", responseLength: .detailed)
      try check(result.applied == 1 && workspace.screenshots.count == (mode == "equivalent_screenshot" ? 2 : 1) && workspace.rotations.count == 1 &&
                model.step == 4 && !result.awaitingAnswer, "parallel completion or a repeated screenshot escaped the harness")
      try check(result.text == (mode == "invalid_completion" ? "Changes were applied. I could not reliably assess the final view." : reply),
                "an invalid final reply hid the confirmed change or passed through")
    }

    let workspace = Workspace()
    let followup = Model { step, input in
      try check(!input.finalReplyOnly, "a new change was blocked after inspection")
      switch step {
        case 0: return try Model.decision(.tool, "rotate_view", rotation)
        case 1, 3: return try Model.decision(.tool, "capture_screenshot", width)
        case 2: return try Model.decision(.tool, "set_clipping")
        default: return try Model.decision(.finish, text: "Ich habe die Ansicht gedreht und geclippt.")
      }
    }
    let result = try await BorgVRAssistantCore(workspace: workspace, model: followup, knowledge: knowledge,
                                               imagesAllowed: true).run("Drehe die Ansicht, prüfe sie und clippe sie bei Bedarf.")
    try check(result.applied == 2 && workspace.screenshots.count == 2 && workspace.clips == 1,
              "the assistant could not verify a new state after a justified follow-up")
  }

  private static func testUnconfirmedReply(_ knowledge: AssistantKnowledge) async throws {
    let goal = "Dreh um 90 Grad."
    let promise = "Ich drehe den Datensatz um 90 Grad."
    let question = "Um welche Achse?"
    let workspace = Workspace()
    let wantsChange = Model(review: { request, kind, draft in
      try check(request == goal, "the review received the wrong objective")
      if draft == promise { return .revise }
      try check(kind == .ask && draft == question, "the revised reply did not ask for the missing input")
      return .accept
    }) { step, input in
      if step == 0 { return try Model.decision(.finish, text: promise) }
      try check(input.context.contains("Your last reply draft was rejected"), "the rejected reply did not trigger a correction")
      return try Model.decision(.ask, text: question)
    }
    let asked = try await BorgVRAssistantCore(workspace: workspace, model: wantsChange, knowledge: knowledge,
                                              imagesAllowed: false).run(goal)
    try check(asked.text == question && asked.awaitingAnswer && workspace.rotations.isEmpty && wantsChange.reviewed == 2,
              "the ungrounded announcement was returned or executed instead of asking")

    let explicitWorkspace = Workspace()
    let explicitAction = Model(review: { _, _, _ in .revise }) { step, _ in
      switch step {
        case 0: return try Model.decision(.finish, text: promise)
        case 1: return try Model.decision(.tool, "rotate_view", ["axis": [0, 1, 0], "degrees": 90])
        default: return try Model.decision(.finish, text: "Der Datensatz wurde um 90 Grad gedreht.")
      }
    }
    let applied = try await BorgVRAssistantCore(workspace: explicitWorkspace, model: explicitAction, knowledge: knowledge,
                                                imagesAllowed: false).run("Drehe um 90 Grad um die Y-Achse.")
    try check(applied.applied == 1 && explicitWorkspace.rotations.count == 1 && explicitAction.reviewed == 1,
              "an ungrounded answer to an explicit action was not corrected and confirmed")

    let plainText = Model { _, _ in try Model.decision(.finish, text: "bereit") }
    let reply = try await BorgVRAssistantCore(workspace: workspace, model: plainText, knowledge: knowledge,
                                             imagesAllowed: false).run("Antworte nur mit bereit.")
    try check(reply.text == "bereit" && reply.applied == 0 && plainText.step == 1 && plainText.reviewed == 1,
              "an informational reply without changes was not accepted")

    let stillMisleading = Model(review: { _, _, _ in .revise }) { _, _ in try Model.decision(.ask, text: promise) }
    let fallback = try await BorgVRAssistantCore(workspace: workspace, model: stillMisleading, knowledge: knowledge,
                                                 imagesAllowed: false).run(goal)
    try check(fallback.applied == 0 && !fallback.awaitingAnswer && fallback.text != promise && stillMisleading.reviewed == 2,
              "the false announcement escaped review or was retried without a limit")
  }

  private static func testReadEvidenceHandoff(_ knowledge: AssistantKnowledge) async throws {
    for readTwice in [false, true] {
      let workspace = Workspace()
      let reply = "No measurements were saved."
      let model = Model(review: { _, _, draft in draft == reply ? .accept : .revise }) { step, input in
        let context = try VoiceAgentPolicy.decode(input.context)
        let events = context["events"] as? [[String: Any]] ?? []
        let notes = context["decision_notes"] as? [String] ?? []
        switch step {
          case 0: return try Model.decision(.finish, text: "I will list the measurements.")
          case 1:
            try check(notes.contains { $0.contains("draft was rejected") }, "missing active repair instruction")
            return try Model.decision(.tool, "list_measurements")
          default:
            let observation = events.first { $0["operation"] as? String == "list_measurements" }
            let result = observation?["result"] as? [String: Any]
            try check(observation?["status"] as? String == "observation_returned" &&
                      (result?["measurements"] as? [Any])?.isEmpty == true &&
                      events.allSatisfy { $0["operation"] as? String != "unconfirmed_reply" } &&
                      notes.contains { $0.contains("An empty result can be the answer") } &&
                      !notes.contains { $0.contains("draft was rejected") } && !input.finalReplyOnly,
                      "the read did not retire repair context, preserve evidence or allow another investigation")
            if step == 2 && readTwice { return try Model.decision(.tool, "get_transfer_function") }
            if readTwice {
              try check(events.last?["operation"] as? String == "get_transfer_function",
                        "the second investigation did not reach the decision loop")
            }
            return try Model.decision(.finish, text: reply)
        }
      }
      let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                                imagesAllowed: false).run("Which measurements are saved?")
      try check(result.text == reply && result.applied == 0 && !result.awaitingAnswer && workspace.measurementReads == 1,
                "the read-only task failed to finish or made a change")
    }
  }

  private static func testTransferReadHandoff(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    let original = (0..<4096).map { [100 + $0 % 156, 200, 210, 255] }
    workspace.transferFunction = original
    let model = Model { step, input in
      if step == 0 { return try Model.decision(.tool, "get_transfer_function", ["channel": 0]) }
      let context = try VoiceAgentPolicy.decode(input.context)
      let events = context["events"] as? [[String: Any]] ?? []
      let observation = events.last
      let result = observation?["result"] as? [String: Any]
      let samples = result?["samples"] as? [[Int]] ?? []
      try check(observation?["operation"] as? String == "get_transfer_function" &&
                observation?["result_truncated"] == nil && result?["samplesArePreview"] as? Bool == true &&
                result?["originalSampleCount"] as? Int == original.count &&
                samples.count == VoiceAgentPolicy.maximumTransferPreviewSamples &&
                samples.first == original.first && samples.last == original.last,
                "A TF read with long RGBA rows was not passed back as a complete structured preview")
      return try Model.decision(.finish, text: "The curve was read.")
    }
    let outcome = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                               imagesAllowed: false).run("Read the current transfer function.")
    try check(outcome.applied == 0 && workspace.transferFunction == original, "Reading the TF changed it")
  }

  private static func testReplyRepairAfterObservation(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    workspace.sweepImage = { step in try Workspace.image(visible: true, gray: (step / 15).isMultiple(of: 2) ? 0.2 : 0.7) }
    let firstAnnouncement = "Ich suche zuerst das Intensitätsband."
    let secondAnnouncement = "Ich prüfe noch die übrigen Vorschauen."
    let report = "Ich konnte die Zielstruktur nicht sicher erkennen und habe nichts verändert."
    var initialPreviewIDs: Set<String> = []
    let model = Model(review: { _, kind, draft in
      if kind == .ask && [firstAnnouncement, secondAnnouncement].contains(draft) { return .revise }
      try check(kind == .finish && draft == report, "unexpected draft reached the reviewer")
      return .accept
    }) { step, input in
      let repairing = input.context.contains("Your last reply draft was rejected")
      try check(repairing == [1, 3].contains(step), "the correction was not scoped to the current progress state")
      switch step {
        case 0:
          return try Model.decision(.ask, text: firstAnnouncement,
                                    route: .init(method: "visibility.tf", directive: "ändere die TF"))
        case 1: return try Model.decision(.tool, "inspect.intensity_bands")
        case 2:
          initialPreviewIDs = Set(input.images.map(\.id))
          try check(!initialPreviewIDs.isEmpty && !workspace.scans.isEmpty, "the first correction did not perform the investigation")
          return try Model.decision(.ask, text: secondAnnouncement)
        case 3: return try Model.decision(.tool, "inspect.previews")
        case 4:
          try check(!input.images.isEmpty && initialPreviewIDs.isDisjoint(with: input.images.map(\.id)),
                    "the second correction did not receive new evidence")
          return try Model.decision(.finish, text: report)
        default: throw Failure.unexpected("the reply repair retried without a bound")
      }
    }
    let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                               imagesAllowed: true).run("ändere die TF so dass die Haut undurchsichtig ist")
    try check(result.text == report && !result.awaitingAnswer && result.applied == 0 &&
              workspace.componentChanges.isEmpty && model.reviewed == 3,
              "a rejected draft from before the sweep ended a later investigation")
  }

  private static func testReplyReviewKnowsAvailableObservations(_ knowledge: AssistantKnowledge) async throws {
    let goal = "ändere die TF so dass nur die knochen sichtbar sind"
    let confirmation = "Soll ich die Intensitätsbänder untersuchen?"
    let userQuestion = "Kannst du die gewünschte Struktur in der aktuellen Ansicht beschreiben?"
    let report = "Ich habe die Vorschauen geprüft, konnte das Ziel aber nicht sicher erkennen. Ich habe nichts verändert."
    for imagesAllowed in [true, false] {
      let workspace = Workspace()
      let model = Model(review: { _, kind, draft in
        if draft == confirmation { return .revise }
        try check((imagesAllowed && kind == .finish && draft == report) ||
                  (!imagesAllowed && kind == .ask && draft == userQuestion), "the reply fabricated a result or unnecessary approval")
        return .accept
      }) { step, input in
        switch step {
          case 0: return try Model.decision(.ask, text: confirmation,
                                             route: .init(method: "visibility.tf", directive: "ändere die TF"))
          case 1:
            try check(input.context.contains("Do not ask for extra confirmation"),
                      "the corrected decision did not distinguish observation from approval")
            return imagesAllowed ? try Model.decision(.tool, "inspect.intensity_bands") :
                                   try Model.decision(.ask, text: userQuestion)
          default: return try Model.decision(.finish, text: report)
        }
      }
      let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                                 imagesAllowed: imagesAllowed).run(goal)
      let firstReview = model.reviewedObservations.first ?? []
      try check(firstReview.contains { $0.operation == "list_measurements" } &&
                !firstReview.contains { $0.operation == "rotate_view" || $0.operation == "set_transfer_function_component" },
                "the reviewer must see off-path observations but not mutations")
      if imagesAllowed {
        let initial = firstReview.first { $0.operation == "inspect.intensity_bands" }
        let later = model.reviewedObservations.last?.first { $0.operation == "inspect.intensity_bands" }
        try check(initial?.attempted == false && !(initial?.description.isEmpty ?? true) && later?.attempted == true &&
                  result.text == report && !result.awaitingAnswer && result.applied == 0 && !workspace.scans.isEmpty,
                  "the reviewer could not distinguish an available observation from one already attempted")
        let input = try VoiceAgentModelClient.replyReviewInput(request: goal, kind: .ask, draft: confirmation,
                                                               observations: firstReview, visualEvidenceShown: false)
        let context = try VoiceAgentPolicy.decode(input.context)
        let raw = context["available_read_only_observations"] as? [[String: Any]] ?? []
        try check(input.images.isEmpty && context["visual_evidence_shown"] as? Bool == false &&
                  raw.contains { $0["operation"] as? String == "inspect.intensity_bands" && $0["attempted"] as? Bool == false },
                  "the review request did not transmit availability and attempt state")
      } else {
        try check(!firstReview.contains { $0.operation == "inspect.intensity_bands" || $0.operation == "capture_screenshot" } &&
                  result.awaitingAnswer && result.text == userQuestion && workspace.scans.isEmpty,
                  "reply review treated disabled image sharing as permission to investigate")
      }
    }
  }

  private static func testUnsupportedClaimAndActionAnnouncement(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    let catalogLabel = "Rotor only"
    workspace.datasetDescription = catalogLabel
    let unsupported = "The catalog says rotor only, so the mounting bracket is not in the volume."
    let announcement = "The preview shows the bracket. I will adjust its opacity."
    let reported = "I adjusted the transfer function and checked the view."
    let model = Model(review: { _, _, draft in
      if draft == unsupported { return .unsupportedContentClaim }
      if draft == announcement { return .actionInText }
      throw Failure.unexpected("Unexpected draft sent to the reviewer")
    }) { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      switch step {
        case 0:
          let state = context["state"] as? [String: Any]
          let dataset = state?["dataset"] as? [String: Any]
          try check(dataset?["description"] as? String == catalogLabel && input.images.isEmpty &&
                    input.system.contains("do not establish what structures the loaded samples contain"),
                    "catalog provenance was not distinguished from render evidence")
          return try Model.decision(.finish, text: unsupported)
        case 1:
          try check(context["reply_review"] as? String == "unsupported_content_claim" && !input.allowsFinish,
                    "a catalog-only content claim did not trigger a bounded repair decision")
          return try Model.decision(.tool, "inspect.intensity_bands")
        case 2:
          try check(input.allowsFinish && !input.images.isEmpty && context["reply_review"] == nil,
                    "new observation should retire the previous correction")
          return try Model.decision(.finish, text: announcement)
        case 3:
          try check(context["reply_review"] as? String == "action_in_text" && !input.allowsFinish && !input.images.isEmpty,
                    "the action correction lost the sweep evidence or left the finish branch open")
          let local = try VoiceAgentPolicy.decode(String(decoding: VoiceAgentModelClient.body(input, model: "local"), as: UTF8.self))
          let grammar = (local["structured_outputs"] as? [String: String])?["grammar"] ?? ""
          try check(grammar.contains(#"colon "\"ask\"" comma"#) && !grammar.contains(#""\"finish\"""#),
                    "vLLM still allows finish during an action correction")
          let cloud = try VoiceAgentPolicy.decode(String(decoding: VoiceAgentModelClient.body(input, model: "cloud", provider: .openAI), as: UTF8.self))
          let format = (cloud["text"] as? [String: Any])?["format"] as? [String: Any]
          let schema = format?["schema"] as? [String: Any]
          let kind = (schema?["properties"] as? [String: [String: Any]])?["kind"]
          try check(kind?["enum"] as? [String] == ["tool", "ask"],
                    "OpenAI still allows finish during an action correction")
          return try Model.decision(.tool, "set_transfer_function_component",
                                    ["channel": 0, "component": 3, "points": [[0, 0], [0.24, 1], [1, 1]]])
        case 4: return try Model.decision(.tool, "capture_screenshot")
        case 5:
          try check(input.allowsFinish && input.images.map(\.id) == ["current_render"], "finish was not restored after real progress")
          return try Model.decision(.finish, text: reported)
        default: throw Failure.unexpected("Unexpected extra decision")
      }
    }
    let goal = "Change the transfer function so the mounting bracket is visible."
    let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                              imagesAllowed: true).run(goal)
    try check(result.text == reported && result.applied == 1 && workspace.componentChanges.count == 1 &&
              model.reviewedVisualEvidence == [false, true], "the draft drove execution without a separate validated action")

    let noImageWorkspace = Workspace()
    let noImageModel = Model(review: { _, _, draft in draft == unsupported ? .unsupportedContentClaim : .accept }) { step, input in
      if step == 0 { return try Model.decision(.finish, text: unsupported) }
      try check(input.allowsFinish && input.images.isEmpty, "a content correction should not require an unavailable image")
      return try Model.decision(.finish, text: "I cannot verify that from the catalog alone.")
    }
    let noImageResult = try await BorgVRAssistantCore(workspace: noImageWorkspace, model: noImageModel,
                                                     knowledge: knowledge, imagesAllowed: false).run(goal)
    try check(noImageResult.applied == 0 && noImageResult.text.contains("cannot verify"),
              "an honest limitation was not allowed without image access")
  }

  private static func testStepText(_ knowledge: AssistantKnowledge) async throws {
    let wire = #"{"choices":[{"finish_reason":"stop","message":{"content":"{\"kind\":\"tool\",\"operation\":\"list_measurements\",\"arguments\":{},\"text\":\"I will read the saved measurements.\"}"}}]}"#
    let parsed = try VoiceAgentModelClient.decision(from: Data(wire.utf8), provider: .vllm)
    let actionGrammar = try AssistantDecision.vllmGrammar(operations: ["list_measurements"]).split(separator: "\n")
      .first { $0.hasPrefix("action ::=") } ?? ""
    try check(parsed.text == "I will read the saved measurements." && actionGrammar.contains(#"(comma "\"text\"" colon string)?"#),
              "VLLM does not accept optional action text")

    for length in VoiceAgentResponseLength.allCases {
      let workspace = Workspace()
      let model = Model(review: { _, _, _ in .actionInText }) { step, input in
        let context = try VoiceAgentPolicy.decode(input.context)
        try check(context["response_length"] as? String == length.guidance &&
                  input.system.contains("Do not add or suppress progress updates"),
                  "response length was not sent as a text-only preference")
        switch step {
          case 0: return try Model.decision(.finish, text: "Not a completed answer.")
          case 1: return try Model.decision(.tool, "set_bounding_box", ["visible": "yes"], text: "Rejected arguments.")
          case 2: return try Model.decision(.tool, "list_measurements", text: "  I will read\n the measurements. ")
          case 3: return try Model.decision(.tool, "list_measurements", text: "Repeated observation.")
          case 4: return try Model.decision(.tool, "set_bounding_box", ["visible": true], text: String(repeating: "x", count: 300))
          default: return try Model.decision(.finish, text: "Finished.")
        }
      }
      var steps: [String] = [], messages: [String] = []
      let core = BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge, imagesAllowed: false)
      let result = try await core.run("Read the saved measurements and show the bounding box.",
                                      responseLength: length, progress: { operation, text in
        steps.append(operation)
        if let text { messages.append(text) }
      })
      try check(result.text == "Finished." && result.applied == 1 && steps == ["list_measurements", "list_measurements", "set_bounding_box"] &&
                messages == ["I will read the measurements.", "Repeated observation.", String(repeating: "x", count: length == .concise ? 140 : 280)],
                "Only dispatched steps should publish progress, independent of response length")
    }
  }

  private static func testToolClassification(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    // Replay the reversed labels from the failed run. Neither should cost a repair turn.
    let model = Model { step, input in
      switch step {
        case 0:
          let wire = #"{"choices":[{"finish_reason":"stop","message":{"content":"{\"kind\":\"investigate\",\"operation\":\"set_bounding_box\",\"arguments\":{\"visible\":true}}"}}]}"#
          return try VoiceAgentModelClient.decision(from: Data(wire.utf8), provider: .vllm)
        case 1:
          try check(input.context.contains("confirmed_change"), "A mislabeled mutation bypassed write tracking")
          let wire = #"{"choices":[{"finish_reason":"stop","message":{"content":"{\"kind\":\"apply\",\"operation\":\"capture_screenshot\",\"arguments\":{\"max_width\":1024}}"}}]}"#
          return try VoiceAgentModelClient.decision(from: Data(wire.utf8), provider: .vllm)
        case 2:
          try check(input.context.contains("observation_returned") && input.images.map(\.id) == ["current_render"],
                    "A mislabeled screenshot did not return visual evidence")
          return try Model.decision(.finish, text: "Done.", goalCheck: .init(status: .met, finding: "Box visible."))
        default: throw Failure.unexpected("A tool label triggered an extra decision")
      }
    }
    let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                               imagesAllowed: true).run("Enable the bounding box and check the result.")
    try check(result.applied == 1 && workspace.boundingBoxes == [true] && workspace.screenshots.count == 1 &&
              model.step == 3, "BorgVR did not classify the operations itself")
  }

  private static func testConfirmedChanges(_ knowledge: AssistantKnowledge) async throws {
    let args: [String: Any] = ["axis": [0, 1, 0], "degrees": 90]
    let goal = "Drehe den Datensatz um 90 Grad."
    for accepted in [true, false] {
      let workspace = Workspace()
      workspace.acceptsRotation = accepted
      let model = Model(intake: { [.init(kind: $0 == goal ? .task : .answer, text: $0)] }) { step, input in
        switch step {
          case 0: return try Model.decision(.ask, text: "Um welche Achse?")
          case 1:
            try check(!input.context.contains("what you just changed"), "receipt instructions leaked into action planning")
            return try Model.decision(.tool, "rotate_view", args)
          default:
            let context = try VoiceAgentPolicy.decode(input.context)
            let events = context["events"] as? [[String: Any]] ?? []
            let receipts = events.filter { $0["status"] as? String == "confirmed_change" }
            if accepted {
              try check(input.context.contains("what you just changed"), "receipt instructions did not describe a fresh change")
              let recorded = receipts.first?["arguments"] as? [String: Any]
              try check(receipts.count == step - 1 && receipts.first?["operation"] as? String == "rotate_view" &&
                        recorded?["degrees"] as? Int == 90 && recorded?["axis"] as? [Int] == [0, 1, 0],
                        "the final decision did not receive the confirmed arguments")
              if step == 2 { return try Model.decision(.tool, "rotate_view", args) }
            } else {
              try check(receipts.isEmpty, "a rejected action received a confirmation")
            }
            return try Model.decision(.finish, text: accepted ? "Um die Y-Achse gedreht." : "Keine Drehung ausgeführt.")
        }
      }
      let core = BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge, imagesAllowed: false)
      let asked = try await core.run(goal)
      try check(asked.awaitingAnswer && workspace.rotations.isEmpty, "the clarification caused a mutation")
      let result = try await core.run("Um die Y-Achse.", answering: asked.text)
      let expected = accepted ? 2 : 0
      try check(!result.awaitingAnswer && result.applied == expected && workspace.rotations.count == expected &&
                model.reviewed == (accepted ? 1 : 2),
                "the clarified action was replayed or falsely confirmed")
    }
  }

  private static func testTrialFindings(_ knowledge: AssistantKnowledge) async throws {
    let workspace = Workspace()
    var firstID: Int?
    let model = Model { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      let events = context["events"] as? [[String: Any]] ?? []
      let findings = context["trial_findings"] as? [[String: Any]] ?? []
      let rotate: (Int) -> [String: Any] = { ["axis": [0, 1, 0], "degrees": $0] }
      switch step {
        case 0:
          try check(!input.allowsAssessment, "No attempt existed to assess")
          return try Model.decision(.tool, "rotate_view", rotate(1))
        case 1:
          let trial = events.last
          let view = trial?["view_change"] as? [String: Any]
          let receipt = try VoiceAgentPolicy.decode(trial?["result"] as? String ?? "{}")
          let current = context["state"] as? [String: Any]
          try check(receipt.count == 1 && receipt["changed"] as? Bool == true &&
                    current?["transform"] != nil && (trial?["arguments"] as? [String: Any])?["degrees"] as? Int == 1,
                    "A setter duplicated the application snapshot or lost the command-specific receipt")
          firstID = trial?["attempt_id"] as? Int
          try check(trial?["execution"] as? String == "applied" && firstID != nil && view?["before"] != nil &&
                    view?["after"] != nil && findings.isEmpty && input.allowsAssessment,
                    "Execution was not kept separate from the as-yet-unknown finding")
          let body = try VoiceAgentPolicy.decode(String(decoding: VoiceAgentModelClient.body(input, model: "fixture"), as: UTF8.self))
          let grammar = (body["structured_outputs"] as? [String: String])?["grammar"] ?? ""
          let cloud = try VoiceAgentPolicy.decode(String(decoding: VoiceAgentModelClient.body(input, model: "fixture", provider: .openAI), as: UTF8.self))
          let format = (cloud["text"] as? [String: Any])?["format"] as? [String: Any]
          let schema = (format?["schema"] as? [String: Any])?["properties"] as? [String: [String: Any]]
          try check(grammar.contains("assessment ::=") && schema?["assessment"] != nil,
                    "The finding is not accepted in the same model decision on both providers")
          return try Model.decision(.tool, "capture_screenshot")
        case 2:
          try check(events.last?["execution"] as? String == "observed" &&
                    events.last?["image_ids"] as? [String] == ["current_render"] && findings.isEmpty,
                    "A result was mislabeled as a visual judgment")
          return try Model.decision(.tool, "rotate_view", rotate(-1),
                                    assessment: .init(attemptID: firstID!, outcome: .notHelpful, finding: "The control image is still oblique."))
        case 3...12:
          try check(findings.count == 1 && findings.first?["attempt_id"] as? Int == firstID &&
                    findings.first?["outcome"] as? String == "not_helpful" &&
                    findings.first?["view_change"] != nil,
                    "The finding vanished or was recorded as a failure")
          let invalid = step == 3
            ? AssistantDecision.Assessment(attemptID: 9999, outcome: .helpful, finding: "No such attempt.") : nil
          return try Model.decision(.tool, "rotate_view", rotate(1), assessment: invalid)
        default:
          try check(findings.count == 1 && events.allSatisfy { $0["attempt_id"] as? Int != firstID },
                    "The finding did not outlive the rolling event window")
          return try Model.decision(.finish, text: "Views compared.")
      }
    }
    let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                               imagesAllowed: true).run("Try a different view, then compare ten one-degree steps.")
    try check(result.applied == 12 && workspace.rotations.count == 12 && workspace.screenshots.count == 1 && model.step == 14,
              "The return or an intentional repeat was blocked, or assessment added a call")

    let reads = Workspace()
    reads.failNextMeasurementRead = true
    let reader = Model { step, input in
      if step > 0 {
        let context = try VoiceAgentPolicy.decode(input.context)
        let events = context["events"] as? [[String: Any]] ?? []
        try check(events.last?["execution"] as? String == (step == 1 ? "failed" : "observed"),
                  "The read failure and its successful retry were not distinguished")
        if step == 1 {
          try check(input.context.contains("timed out without a usable result"), "The model did not see the recoverable error")
          try check(!input.context.contains("VoiceAgentError.timedOut"), "The diagnostic leaked into the model context")
        }
      }
      return step < 2 ? try Model.decision(.tool, "list_measurements") : try Model.decision(.finish, text: "No measurements saved.")
    }
    let readCore = BorgVRAssistantCore(workspace: reads, model: reader, knowledge: knowledge, imagesAllowed: false)
    var failures: [VoiceAgentError] = []
    readCore.onStep = { name, outcome, error in
      if name == "list_measurements", outcome == "operation_failed", let failure = error as? VoiceAgentError {
        failures.append(failure)
      }
    }
    _ = try await readCore.run("Read saved measurements.")
    try check(failures == [.timedOut], "The step diagnostic did not retain the original error")
    try check(reads.measurementReads == 2 && reader.step == 3, "A failed read could not be retried")
  }

  private static func testCommandRejection(_ knowledge: AssistantKnowledge) async throws {
    let app = Workspace()
    let model = Model { step, input in
      switch step {
        case 0: return try Model.decision(.tool, "rotate_view", ["axis": [0, 0, 0], "degrees": 30])
        case 1:
          let context = try VoiceAgentPolicy.decode(input.context)
          let last = (context["events"] as? [[String: Any]])?.last
          try check(last?["execution"] as? String == "not_applied" && last?["status"] == nil &&
                    input.context.contains("Rotation must not be zero.") && app.rotations.isEmpty,
                    "The model did not receive the specific rejection as an unconfirmed attempt")
          return try Model.decision(.tool, "rotate_view", ["axis": [0, 1, 0], "degrees": 30])
        default: return try Model.decision(.finish, text: "Rotated.")
      }
    }
    let core = BorgVRAssistantCore(workspace: app, model: model, knowledge: knowledge, imagesAllowed: false)
    let result = try await core.run("Rotate by 30 degrees around Y.")
    try check(!core.effectInFlight && result.applied == 1 && app.rotations.count == 1,
              "Correction did not produce exactly one confirmed change")

    app.timeoutAfterRotation = true
    let timeout = Model { _, _ in try Model.decision(.tool, "rotate_view", ["axis": [0, 1, 0], "degrees": 5]) }
    let uncertain = BorgVRAssistantCore(workspace: app, model: timeout, knowledge: knowledge, imagesAllowed: false)
    do {
      _ = try await uncertain.run("Rotate another five degrees.")
      throw Failure.unexpected("A write with unknown outcome was treated as safe to repeat")
    } catch VoiceAgentError.timedOut {
      try check(uncertain.effectInFlight && timeout.step == 1 && app.rotations.count == 2,
                "The model retried a possibly committed write")
    }
  }

  private static func testImageFocus(_ knowledge: AssistantKnowledge) async throws {
    let app = Workspace()
    app.focusImageID = UUID().uuidString
    let model = Model(intake: { [.init(kind: .task, text: $0, visual: true)] }) { step, input in
      switch step {
      case 0:
        try check(input.context.contains(app.focusImageID!) && input.system.contains("focus_at"),
                  "Missing screenshot ID or focus rule")
        return try Model.decision(.tool, "focus_at", ["x": 0.1, "y": 0.1],
                                  goalCheck: .init(status: .unmet, finding: "The target is too small."))
      case 1:
        try check(input.context.contains("Background hit") && app.screenshots.count == 1,
                  "The model did not receive the recoverable miss")
        return try Model.decision(.tool, "focus_at", ["x": 0.45, "y": 0.5])
      case 2:
        return try Model.decision(.finish, text: "Focused.")
      default:
        try check(step == 3 && input.requiresGoalCheck, "Focus was not checked on a fresh render")
        return try Model.decision(.finish, text: "Focused.",
                                  goalCheck: .init(status: .met, finding: "Target centered."))
      }
    }
    let result = try await BorgVRAssistantCore(workspace: app, model: model, knowledge: knowledge,
                                               imagesAllowed: true).run("Show the detail in the center.")
    try check(result.applied == 1 && app.screenshots.count == 2 && app.focusCalls == 2,
              "A focus miss counted as a change or prevented recovery")
  }

  private static func testAutomaticVisualVerification(_ knowledge: AssistantKnowledge) async throws {
    let request = "Show the bones in red."
    let white = AssistantDecision.GoalCheck(status: .unmet, finding: "The visible bones are white, not red.")
    let red = AssistantDecision.GoalCheck(status: .met, finding: "The bones are visible and red.")
    let workspace = Workspace()
    var previewID: String?
    let model = Model(intake: { [.init(kind: .task, text: $0, visual: true)] }, fillsGoalCheck: false) { step, input in
      let context = try VoiceAgentPolicy.decode(input.context)
      try check(context["request"] as? String == request && !input.finalReplyOnly, "Verification lost the full visual request")
      switch step {
        case 0:
          try check(input.requiresGoalCheck && input.images.map(\.id) == ["current_render"] && workspace.screenshots.count == 1,
                    "The first visual decision did not receive a live start image")
          return try Model.decision(.tool, "inspect.intensity_bands", goalCheck: white)
        case 1:
          guard let id = input.images.first?.id else { throw Failure.unexpected("No sweep preview") }
          previewID = id
          return try Model.decision(.tool, "apply_preview", ["id": id])
        case 2:
          try check(input.images.isEmpty && context["applied_preview"] as? String == previewID &&
                    context["matching_preview"] == nil && workspace.screenshots.count == 1,
                    "The applied preview was presented as meeting the request or verified prematurely")
          return try Model.decision(.finish, text: "Unverified preview claim")
        case 3...5:
          try check(workspace.screenshots.count == 2 && workspace.componentChanges.count == step - 3 &&
                    input.requiresGoalCheck == (step == 3) && input.images.map(\.id) == (step == 3 ? ["current_render"] : []),
                    "A premature finish was accepted or an extra image was captured between RGB edits")
          let points = step == 3 ? [[0.0, 0.0], [0.30, 0.5], [1.0, 1.0]] : [[0, 0], [1, 0]]
          return try Model.decision(.tool, "set_transfer_function_component",
                                    ["channel": 0, "component": step - 3, "points": points],
                                    goalCheck: step == 3 ? white : nil)
        case 6:
          let earlier = context["last_goal_check"] as? [String: Any]
          try check(input.images.isEmpty && earlier?["image_is_current"] as? Bool == false && workspace.screenshots.count == 2,
                    "Old visual evidence was considered current after the RGB edits")
          return try Model.decision(.finish, text: "Unverified RGB claim")
        case 7:
          try check(input.requiresGoalCheck && input.images.map(\.id) == ["current_render"] && workspace.screenshots.count == 3,
                    "The final image was missing after three batched component edits")
          return try Model.decision(.finish, text: red.finding, goalCheck: red)
        default:
          throw Failure.unexpected("The verified result did not finish")
      }
    }
    let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge, imagesAllowed: true).run(request)
    try check(result.text == red.finding && result.applied == 4 && model.step == 8,
              "Verification did not complete the full corrected request")

    for allowsImages in [true, false] {
      let existing = Workspace()
      let alreadyShown = Model(intake: { [.init(kind: .task, text: $0, visual: true)] }, fillsGoalCheck: false) { _, input in
        try check(input.images.count == (allowsImages ? 1 : 0) && input.requiresGoalCheck == allowsImages,
                  "A visual start image violated sharing preferences")
        return try Model.decision(.finish, text: allowsImages ? red.finding : "No visual confirmation.",
                                  goalCheck: allowsImages ? red : nil)
      }
      _ = try await BorgVRAssistantCore(workspace: existing, model: alreadyShown, knowledge: knowledge,
                                       imagesAllowed: allowsImages).run(request)
      try check(alreadyShown.step == 1 && existing.screenshots.count == (allowsImages ? 1 : 0),
                "The unchanged start view was recaptured or a disabled capture was attempted")
    }

    let readOnly = Workspace()
    let answer = "The bones are visible but not red."
    let reader = Model(intake: { [.init(kind: .task, text: $0, visual: true)] }, fillsGoalCheck: false) { _, input in
      try check(input.requiresGoalCheck && input.context.contains("image clearly answers a question about the view"),
                "A question about the render did not have a way to complete a visual check")
      return try Model.decision(.finish, text: answer, goalCheck: .init(status: .met, finding: answer))
    }
    let observed = try await BorgVRAssistantCore(workspace: readOnly, model: reader, knowledge: knowledge,
                                                imagesAllowed: true).run("Are the bones red?")
    try check(observed.text == answer && observed.applied == 0 && readOnly.screenshots.count == 1,
              "Answering a visual question changed the view or recaptured the start image")
  }

  private static func testGoalVerification(_ knowledge: AssistantKnowledge) async throws {
    let request = "Stelle die Vorderansicht ein."
    let rotate: (Int) -> [String: Any] = { ["axis": [1, 0, 0], "degrees": $0] }
    let wrong = AssistantDecision.GoalCheck(status: .unmet, finding: "Die sichtbaren Konturen zeigen eine Unteransicht.")
    let right = AssistantDecision.GoalCheck(status: .met, finding: "Die vorderen Merkmale sind frontal zu sehen.")
    for prematureFinish in [false, true] {
      let workspace = Workspace()
      let model = Model(fillsGoalCheck: false) { step, input in
        let context = try VoiceAgentPolicy.decode(input.context)
        try check(context["request"] as? String == request && !input.finalReplyOnly, "Verification lost the active goal")
        switch step {
          case 0:
            try check(!input.requiresGoalCheck, "A visual check was required before any image was available")
            return try Model.decision(.tool, "rotate_view", rotate(90))
          case 1:
            return try Model.decision(.tool, "capture_screenshot")
          case 2:
            try check(input.requiresGoalCheck && input.images.map(\.id) == ["current_render"] &&
                        (context["events"] as? [[String: Any]])?.last?["execution"] as? String == "observed" &&
                        context["last_goal_check"] == nil, "Capturing an image was treated as confirming the goal")
            let local = try VoiceAgentPolicy.decode(String(decoding: VoiceAgentModelClient.body(input, model: "fixture"), as: UTF8.self))
            let cloud = try VoiceAgentPolicy.decode(String(decoding: VoiceAgentModelClient.body(input, model: "fixture", provider: .openAI), as: UTF8.self))
            let grammar = (local["structured_outputs"] as? [String: String])?["grammar"] ?? ""
            let format = (cloud["text"] as? [String: Any])?["format"] as? [String: Any]
            let schema = format?["schema"] as? [String: Any]
            try check(grammar.contains("ws goal_check comma") && grammar.contains("goal_check ::=") &&
                        (schema?["required"] as? [String])?.contains("goal_check") == true,
                      "Both providers must require a goal check with a live image")
            if prematureFinish {
              return try Model.decision(.finish, text: "Ich habe die Ansicht geprüft.", goalCheck: wrong)
            }
            return try Model.decision(.tool, "rotate_view", rotate(-90), goalCheck: wrong)
          case 3 where prematureFinish:
            let verification = context["last_goal_check"] as? [String: Any]
            try check(verification?["status"] as? String == "unmet" && verification?["finding"] as? String == wrong.finding &&
                        workspace.rotations.count == 1 && input.context.contains("choose a justified correction"),
                      "An explicit mismatch did not return to the executor")
            return try Model.decision(.tool, "rotate_view", rotate(-90), goalCheck: wrong)
          case let captureStep where captureStep == (prematureFinish ? 4 : 3):
            let verification = context["last_goal_check"] as? [String: Any]
            try check(!input.requiresGoalCheck && verification?["status"] as? String == "unmet" &&
                        workspace.rotations.count == 2 && input.context.contains("A subsequent command receipt is not a recheck"),
                      "The failed view blocked the correction or was misrepresented as evidence of the new view")
            return try Model.decision(.tool, "capture_screenshot")
          default:
            try check(input.requiresGoalCheck && workspace.screenshots.count == 2, "The corrected view was not checked")
            return try Model.decision(.finish, text: "Vorderansicht eingestellt.", goalCheck: right)
        }
      }
      var finalState: AssistantConversationState?
      let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge, imagesAllowed: true)
        .run(request, onConversationStateChange: { finalState = $0 })
      let checks = model.stateInputs.flatMap(\.updates).filter { $0["type"] as? String == "goal_check" }
      try check(result.text == "Vorderansicht eingestellt." && result.applied == 2 && model.step == (prematureFinish ? 6 : 5) &&
                  workspace.rotations.compactMap { $0["degrees"] as? Int } == [90, -90] &&
                  checks.compactMap { $0["status"] as? String } == ["unmet"] &&
                  finalState?.deferred?.visual?.status == "met" && finalState?.deferred?.visual?.finding == right.finding &&
                  checks[0]["render_attempt_id"] as? Int != finalState?.deferred?.visual?.attempt,
                "The mismatch or confirmation was lost, or the ordinary path added an execution call")
    }

    for explicitBlock in [false, true] {
      let workspace = Workspace()
      var verification = wrong
      if explicitBlock { verification.blockedReason = "Mir fehlt ein erkennbares Merkmal, das die Korrekturrichtung vorgibt." }
      let model = Model(fillsGoalCheck: false) { step, _ in
        if step == 0 { return try Model.decision(.tool, "rotate_view", rotate(90)) }
        if step == 1 { return try Model.decision(.tool, "capture_screenshot") }
        return try Model.decision(.finish, text: "Vorderansicht eingestellt.", goalCheck: verification)
      }
      let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge, imagesAllowed: true).run(request)
      try check(result.text.contains(wrong.finding) && !result.text.contains("Vorderansicht eingestellt.") &&
                  model.step == (explicitBlock ? 3 : 4) && workspace.rotations.count == 1,
                "An unresolved view claimed success, retried indefinitely, or provoked an unjustified action")
    }

    let workspace = Workspace()
    let information = Model(fillsGoalCheck: false) { step, _ in
      step == 0 ? try Model.decision(.tool, "capture_screenshot") :
        try Model.decision(.finish, text: "Du siehst den Datensatz von unten.",
                           goalCheck: .init(status: .notApplicable, finding: "Die Frage verlangt keine Änderung."))
    }
    let answer = try await BorgVRAssistantCore(workspace: workspace, model: information, knowledge: knowledge,
                                               imagesAllowed: true).run("Von wo sehe ich den Datensatz?")
    try check(answer.applied == 0 && workspace.rotations.isEmpty && information.step == 2,
              "The verification required a mutation for a read-only question")
  }

  private static func testDecisionFailures(_ knowledge: AssistantKnowledge) async throws {
    let cases: [(String, AssistantRunFailure)] = [
      (#"{"choices":[{"finish_reason":"length","message":{"content":"{\"operation\":\"synthetic_partial","reasoning":"synthetic_hidden"}}]}"#, .modelOutputLimit),
      (#"{"choices":[{"finish_reason":"stop","message":{"content":" "}}]}"#, .modelDecisionMissing),
      (#"{"choices":[{"finish_reason":"stop","message":{"content":"{\"kind\":\"unknown\"}"}}]}"#, .modelDecisionInvalid),
      (#"{"choices":[{"finish_reason":"stop","message":{"content":"{\"operation\":\"get_transfer_function\",\"arguments\":\"not JSON\",\"kind\":\"tool\"}"}}]}"#, .modelDecisionInvalid),
      (#"{"choices":[{}]}"#, .modelResponseInvalid),
    ]
    for (response, failure) in cases {
      do {
        _ = try VoiceAgentModelClient.decision(from: Data(response.utf8), provider: .vllm)
        throw Failure.unexpected("invalid decision was accepted")
      } catch let error as AssistantRunFailure {
        try check(error == failure, "wrong decision failure class")
      }
    }
    let component = #"{"choices":[{"finish_reason":"stop","message":{"content":"{\"operation\":\"set_transfer_function_component\",\"arguments\":{\"channel\":0,\"component\":3,\"points\":[[0,0],[0.25,1],[1,1]]},\"kind\":\"tool\"}"}}]}"#
    let action = try VoiceAgentModelClient.decision(from: Data(component.utf8), provider: .vllm)
    let arguments = try VoiceAgentPolicy.decode(action.arguments ?? "{}")
    try check(action.kind == .tool && arguments["channel"] as? Int == 0 &&
              arguments["component"] as? Int == 3 && arguments["points"] as? [[Double]] == [[0,0],[0.25,1],[1,1]],
              "vLLM object arguments did not round-trip to the local argument validator")
    let withAssessment = #"{"choices":[{"finish_reason":"stop","message":{"content":"{\"kind\":\"tool\",\"operation\":\"rotate_view\",\"arguments\":{\"axis\":[0,1,0],\"degrees\":-1},\"assessment\":{\"attempt_id\":2,\"outcome\":\"not_helpful\",\"finding\":\"Still oblique.\"}}"}}]}"#
    let assessed = try VoiceAgentModelClient.decision(from: Data(withAssessment.utf8), provider: .vllm)
    try check(assessed.assessment?.attemptID == 2 && assessed.assessment?.outcome == .notHelpful &&
              assessed.operation == "rotate_view", "vLLM finding and next command did not decode together")
    for kind in [AssistantDecision.Kind.finish, .ask] {
      let model = Model { step, input in
        if step == 0 { return .init(kind: kind, operation: nil, arguments: nil, focus: nil, text: "  ") }
        try check(input.context.contains("did not contain text"), "An empty reply was not reported back to the model")
        return try Model.decision(kind, text: "Corrected answer.")
      }
      let workspace = Workspace()
      let result = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge,
                                                 imagesAllowed: false).run("Return a reply")
      try check(result.text == "Corrected answer." && workspace.changes.isEmpty && model.step == 2,
                "An empty reply reached the user or changed the dataset")
    }
    let malformed = Model { step, input in
      if step == 0 { throw AssistantRunFailure.modelDecisionInvalid }
      try check(input.context.contains("did not contain a usable structured decision"), "Parse error was not sent back for correction")
      return try Model.decision(.finish, text: "Valid reply.")
    }
    let repairWorkspace = Workspace()
    let repaired = try await BorgVRAssistantCore(workspace: repairWorkspace, model: malformed, knowledge: knowledge,
                                                 imagesAllowed: false).run("Return a reply")
    try check(repaired.text == "Valid reply.", "A parse error reached the user before correction")
    let offline = Model { _, _ in throw VoiceAgentError.connection }
    let offlineWorkspace = Workspace()
    do {
      _ = try await BorgVRAssistantCore(workspace: offlineWorkspace, model: offline, knowledge: knowledge,
                                       imagesAllowed: false).run("Return a reply")
      throw Failure.unexpected("a connection failure was swallowed")
    } catch VoiceAgentError.connection {}
    try check(offline.step == 1, "A connection failure was treated as a prompt correction")
    let workspace = Workspace()
    let incomplete = Model { step, input in
      if step > 0 { try check(input.context.contains("finish or ask with text"), "recovery only offered another tool") }
      return .init(kind: .tool, operation: nil, arguments: nil, focus: nil, text: nil)
    }
    do {
      _ = try await BorgVRAssistantCore(workspace: workspace, model: incomplete, knowledge: knowledge,
                                       imagesAllowed: false).run("Test repeated incomplete decision")
      throw Failure.unexpected("a stalled model unexpectedly succeeded")
    } catch AssistantRunFailure.modelStalled {}
    try check(incomplete.step == 3 && workspace.changes.isEmpty, "stalled decisions were executed or retried indefinitely")
  }

  private static func testTransferFunctionArgumentRepair(_ knowledge: AssistantKnowledge) async throws {
    let request = "Aendere die TF so, dass die Knochen sichtbar werden."
    let samples: [String: Any] = ["channel": 0, "samples": [[0, 0, 0, 0], [255, 255, 255, 255]]]
    let workspace = Workspace()
    var previewID: String?
    let model = Model { step, input in
      switch step {
        case 0:
          return try Model.decision(.tool, "inspect.intensity_bands",
                                    route: .init(method: "visibility.tf", directive: nil))
        case 1:
          previewID = input.images.first?.id
          try check(!input.catalog.contains { $0["name"] as? String == "set_transfer_function" },
                    "The selected TF route advertised full sample writes")
          return try Model.decision(.tool, "set_transfer_function", samples)
        case 2:
          let context = try VoiceAgentPolicy.decode(input.context)
          let last = (context["events"] as? [[String: Any]])?.last
          let result = last?["result"] as? String ?? ""
          guard let previewID else { throw Failure.unexpected("Sweep was not delivered") }
          try check(last?["operation"] as? String == "rejected" && result.contains("Choose an available operation") &&
                    input.catalog.contains { $0["name"] as? String == "apply_preview" } &&
                    input.images.contains { $0.id == previewID } &&
                    workspace.transferFunction == Workspace.originalTF,
                    "A full sample write ran or the model could not recover by selecting a preview")
          return try Model.decision(.tool, "apply_preview", ["id": previewID])
        default:
          return try Model.decision(.finish, text: "Die Vorschau wurde angewendet.")
      }
    }
    let outcome = try await BorgVRAssistantCore(workspace: workspace, model: model, knowledge: knowledge, imagesAllowed: true).run(request)
    try check(outcome.applied == 1 && model.step == 4 && workspace.changes.count == workspace.scans.count + 2 &&
              workspace.transferFunction != Workspace.originalTF, "The model could not recover without another sweep")

    let repeatedWorkspace = Workspace()
    let invalid: [String: Any] = ["channel": 0, "component": 3, "points": [[0, 0], ["unknown", 1]] as [[Any]]]
    let repeated = Model { step, input in
      if step > 0 {
        let context = try VoiceAgentPolicy.decode(input.context)
        let last = (context["events"] as? [[String: Any]])?.last
        let result = last?["result"] as? String ?? ""
        try check(result.contains("arguments.points[1][0]") && !result.contains("apply_preview"),
                  "The repair did not identify the error or suggested an unavailable preview")
      }
      return try Model.decision(.tool, "set_transfer_function_component", invalid)
    }
    let declined = try await BorgVRAssistantCore(workspace: repeatedWorkspace, model: repeated, knowledge: knowledge, imagesAllowed: false).run(request)
    try check(declined.applied == 0 && declined.text == "I could not find valid parameters for the requested change." &&
              repeated.step == 3 && repeatedWorkspace.componentChanges.isEmpty, "Repeated safe rejections surfaced as a thrown error or ran a change")
  }

  private static func testModelList() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ModelAPIFixture.self]
    let cloud = try VoiceAgentEndpoint("https://api.openai.com")
    func client(_ token: String, selected: String = "") -> VoiceAgentModelClient {
      .init(endpoint: cloud, token: token, session: URLSession(configuration: config),
            provider: .openAI, configuredModel: selected)
    }

    let draft = client("draft-key", selected: "gpt-manual")
    let choices = try await draft.listOpenAIModels()
    try check(choices == ["gpt-5.4-mini-2026-03-17", "gpt-6.2-sol"], "picker did not intersect available and documented compatible IDs")
    try check(draft.model == "gpt-manual", "fetch replaced the model selection")
    let empty = try await client("incompatible-key").listOpenAIModels()
    try check(empty.isEmpty, "picker offered an incompatible fallback")
    do {
      _ = try await client("forbidden-key").listOpenAIModels()
      throw Failure.unexpected("a refused list request succeeded")
    } catch VoiceAgentError.connection {}

    let verified = try await client("vision-key", selected: "gpt-manual").testConnection()
    try check(verified == "gpt-manual", "an unlisted model could not be tested")
    do {
      _ = try await client("wrong-color", selected: "gpt-manual").testConnection()
      throw Failure.unexpected("structured response without the expected image result was accepted")
    } catch VoiceAgentError.protocolViolation {}

    let local = VoiceAgentModelClient(endpoint: try VoiceAgentEndpoint("https://vllm.example"), token: "local-key",
                                      session: URLSession(configuration: config))
    let model = try await local.discover()
    try check(model == "Qwen/local", "vLLM discovery did not keep the first served ID")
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
