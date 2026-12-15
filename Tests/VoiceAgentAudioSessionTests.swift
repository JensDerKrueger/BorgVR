import Foundation

private typealias Use = VoiceAgentAudioSession.Use
private enum Failure: Error { case activation }

private actor AudioProbe {
  struct Change {
    let use: Use?
    let completion: CheckedContinuation<Void, Error>
  }

  nonisolated let events = AsyncStream.makeStream(of: Change.self)
  private var busy = false

  func apply(_ use: Use?) async throws {
    precondition(!busy, "Audio session changes overlapped")
    busy = true
    defer { busy = false }
    try await withCheckedThrowingContinuation { completion in
      events.continuation.yield(Change(use: use, completion: completion))
    }
  }
}

@main
struct VoiceAgentAudioSessionTests {
  @MainActor
  static func main() async throws {
    let timeout = Task.detached {
      try await Task.sleep(for: .seconds(10))
      fatalError("Audio session test stalled")
    }
    defer { timeout.cancel() }
    let probe = AudioProbe()
    let audio = VoiceAgentAudioSession { use in
      dispatchPrecondition(condition: .notOnQueue(.main))
      try await probe.apply(use)
    }
    var changes = probe.events.stream.makeAsyncIterator()
    func next(_ expected: Use?) async -> CheckedContinuation<Void, Error> {
      let change = await changes.next()!
      precondition(change.use == expected, "Unexpected audio session transition")
      return change.completion
    }

    // A reply arrives while the microphone is still starting.
    let first = Task { try await audio.prepare(.recording) }
    let activation = await next(.recording)
    do {
      try await audio.prepare(.playback)
      fatalError("Playback preempted the microphone")
    } catch is CancellationError {}

    // Stop twice, then restart before the original system callback fires.
    audio.end(.recording)
    audio.end(.recording)
    let second = Task { try await audio.prepare(.recording) }
    activation.resume(throwing: Failure.activation)
    await next(nil).resume()
    await next(.recording).resume()
    do {
      try await first.value
      fatalError("Obsolete activation succeeded")
    } catch is CancellationError {}
    try await second.value
    audio.end(.playback)
    audio.end(.recording)
    let cleanup = await next(nil)

    // Hold cleanup until a queued start has been cancelled. The next change must
    // be cleanup, not a transient activation of the microphone.
    Task { @MainActor in
      audio.end(.recording)
      cleanup.resume()
    }
    do {
      try await audio.prepare(.recording)
      fatalError("A cancelled request activated the microphone")
    } catch is CancellationError {}
    await next(nil).resume()

    // A late playback preparation must not speak after the chat closes.
    let reply = Task { try await audio.prepare(.playback) }
    let playback = await next(.playback)
    audio.end(.playback)
    playback.resume()
    do {
      try await reply.value
      fatalError("Cancelled playback became ready")
    } catch is CancellationError {}
    await next(nil).resume()

    // A real error is reported to its owner and must not poison the next request.
    let failed = Task { try await audio.prepare(.recording) }
    await next(.recording).resume(throwing: Failure.activation)
    do {
      try await failed.value
      fatalError("Activation failure was swallowed")
    } catch Failure.activation {}
    await next(nil).resume()
    let recovered = Task { try await audio.prepare(.playback) }
    await next(.playback).resume()
    try await recovered.value
    audio.end(.playback)
    await next(nil).resume()
    print("Audio session tests passed: off-main changes, microphone priority, restart, cancellation and recovery")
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
