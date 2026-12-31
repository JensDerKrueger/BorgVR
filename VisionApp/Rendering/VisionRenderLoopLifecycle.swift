import CompositorServices
import Foundation

/// Runs on the dedicated compositor executor, never on the main thread.
enum VisionRenderLoopLifecycle {
  enum FrameResult { case next, permissionDenied, failed }

  static func run(
    layerState: () -> LayerRenderer.State,
    waitForLayer: () -> Void,
    foregroundSession: () -> UInt64?,
    trackingRunning: () -> Bool,
    renderFrame: (UInt64) -> FrameResult,
    stateChanged: (LayerRenderer.State) -> Void,
    frameFailed: () -> Void
  ) {
    var previous: LayerRenderer.State?
    var deniedSession: UInt64?
    while !Task.isCancelled {
      // The layer, application and tracking provider suspend and resume independently.
      let layer = layerState()
      let session = foregroundSession()
      let ready = layer == .running && session != nil && trackingRunning()
      if !ready { deniedSession = nil }
      let state: LayerRenderer.State = layer == .running && (!ready || deniedSession == session) ? .paused : layer
      if state != previous {
        previous = state
        stateChanged(state)
      }
      switch state {
      case .invalidated:
        return
      case .paused:
        if layer == .paused {
          // Also services compositor events and wakes on invalidation.
          waitForLayer()
        } else {
          // waitUntilRunning returns immediately while only ARKit or the app is paused.
          Thread.sleep(forTimeInterval: 0.05)
        }
      case .running:
        guard let session else { continue }
        switch renderFrame(session) {
        case .next: break
        case .permissionDenied:
          // Don't repeatedly submit while scenePhase is still catching up with Metal.
          deniedSession = session
        case .failed:
          frameFailed()
          return
        }
      @unknown default:
        return
      }
    }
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
