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
