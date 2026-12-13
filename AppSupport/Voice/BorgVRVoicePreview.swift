#if canImport(BorgVRAssistant)
import BorgVRAssistant
#endif
import Foundation

/// Adapts renderer-owned images to the assistant workspace without exposing their storage.
struct BorgVRVoicePreview: AssistantPreviewFrame {
  let image: RenderPreviewImage

  var width: Int { image.width }
  var height: Int { image.height }
  var coverage: Int { image.coverage }
  var isRaw: Bool { image.frame != nil }

  func png() throws -> Data { try image.png() }

  func compare(to next: any AssistantPreviewFrame, color: Bool, useGPU: Bool, verify: Bool) async throws -> AssistantPreviewDelta {
    guard let next = next as? Self else { throw VoiceAgentError.commandFailed }
    let result = try await image.compare(to: next.image, color: color, useGPU: useGPU, verify: verify)
    return .init(fraction: result.fraction, usedGPU: result.usedGPU, matchedReference: result.matchedReference)
  }
}
