import AVFoundation

/// The main actor orders requests from the UI; only the worker touches AVAudioSession.
@MainActor
final class VoiceAgentAudioSession {
  enum Use: Sendable { case recording, playback }
  typealias Configure = @Sendable (Use?) async throws -> Void

  private let configure: Configure
  private var requested: Use?
  private var tail: Task<Void, Error>?

  init(configure: @escaping Configure) {
    self.configure = configure
  }

  func prepare(_ use: Use) async throws {
    guard use != .playback || requested != .recording else { throw CancellationError() }
    let operation = enqueue(use)
    let result = await operation.result
    // A stop or a newer request owns the session now. Never start stale audio
    // or let a late failure tear down the new owner's session.
    guard operation == tail else { throw CancellationError() }
    do {
      try Task.checkCancellation()
      try result.get()
    } catch {
      end(use)
      throw error
    }
  }

  func end(_ use: Use) {
    guard requested == use else { return }
    _ = enqueue(nil)
  }

  private func enqueue(_ use: Use?) -> Task<Void, Error> {
    // Drop superseded starts, but always wait for in-flight changes and never skip cleanup.
    if requested != nil { tail?.cancel() }
    let operation = Task.detached(priority: .userInitiated) { [previous = tail, configure] in
      _ = await previous?.result
      try Task.checkCancellation()
      try await configure(use)
    }
    requested = use
    tail = operation
    return operation
  }

  #if !os(macOS)
  convenience init() {
    self.init { use in
      let session = AVAudioSession.sharedInstance()
      switch use {
        case .recording:
          try session.setCategory(.record, mode: .measurement)
          try Task.checkCancellation()
        case .playback:
          // AVSpeechSynthesizer manages activation for playback.
          try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
          return
        case nil:
          break
      }
      #if compiler(>=6.4)
      if #available(iOS 27, visionOS 27, *) {
        let success: Bool
        if use == nil {
          success = try await session.deactivate(options: [.notifyOthersOnDeactivation])
        } else {
          success = try await session.activate(options: [])
        }
        guard success else { throw VoiceAgentError.speechUnavailable }
        return
      }
      #endif
      try session.setActive(use != nil, options: use == nil ? [.notifyOthersOnDeactivation] : [])
    }
  }
  #endif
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
