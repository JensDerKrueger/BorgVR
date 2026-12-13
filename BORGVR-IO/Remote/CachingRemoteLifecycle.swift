import Foundation

enum CachingRemoteWaitResult {
  case available
  case stopped(lastError: Error?)
  case timedOut(lastError: Error?)
}

/** Coordinates mutable caching state and wakes synchronous first-brick waiters. */
final class CachingRemoteLifecycle {
  private enum FinalizationState {
    case pending
    case inProgress
    case complete
  }

  private let condition = NSCondition()
  private var terminated = false
  private var cachingComplete = false
  private var finalizationState = FinalizationState.pending
  private var lastFetchError: Error?

  var isTerminated: Bool {
    condition.lock()
    defer { condition.unlock() }
    return terminated
  }

  var isCachingComplete: Bool {
    condition.lock()
    defer { condition.unlock() }
    return cachingComplete
  }

  var isLocalCopyFinalized: Bool {
    condition.lock()
    defer { condition.unlock() }
    return finalizationState == .complete
  }

  @discardableResult
  func requestStop() -> Bool {
    condition.lock()
    defer { condition.unlock() }
    guard !terminated else { return false }
    terminated = true
    condition.broadcast()
    return true
  }

  func recordFetchFailure(_ error: Error) {
    condition.lock()
    lastFetchError = error
    condition.broadcast()
    condition.unlock()
  }

  func recordBrickAvailable() {
    condition.lock()
    lastFetchError = nil
    condition.broadcast()
    condition.unlock()
  }

  func markCachingComplete() {
    condition.lock()
    cachingComplete = true
    lastFetchError = nil
    condition.broadcast()
    condition.unlock()
  }

  func waitUntilAvailable(
    deadline: Date,
    isAvailable: () -> Bool
  ) -> CachingRemoteWaitResult {
    condition.lock()
    defer { condition.unlock() }

    while true {
      if isAvailable() { return .available }
      if terminated { return .stopped(lastError: lastFetchError) }
      if !condition.wait(until: deadline) {
        if isAvailable() { return .available }
        if terminated { return .stopped(lastError: lastFetchError) }
        return .timedOut(lastError: lastFetchError)
      }
    }
  }

  func beginFinalization() -> Bool {
    condition.lock()
    defer { condition.unlock() }
    guard cachingComplete, finalizationState == .pending else { return false }
    finalizationState = .inProgress
    return true
  }

  func finishFinalization(success: Bool) {
    condition.lock()
    finalizationState = success ? .complete : .pending
    condition.broadcast()
    condition.unlock()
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
