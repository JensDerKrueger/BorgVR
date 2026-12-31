import CompositorServices

@main
enum VisionRenderLoopLifecycleTests {
  typealias State = LayerRenderer.State
  typealias Result = VisionRenderLoopLifecycle.FrameResult

  static func main() {
    // The first denial precedes the app's background notification. The second
    // arrives after a complete foreground transition between two render ticks.
    let ticks: [(State, UInt64?, Bool, Result?)] = [
      (.running, 1, true, .permissionDenied),
      (.running, 1, true, nil),
      (.running, nil, true, nil),
      (.paused, nil, false, nil),
      (.running, 2, false, nil),
      (.running, 2, true, .permissionDenied),
      (.running, 3, true, .next),
      (.running, 3, false, nil),
      (.running, 3, true, .next),
      (.paused, 3, true, nil),
      (.running, nil, true, nil),
      (.running, 4, true, .next),
      (.paused, nil, false, nil),
      (.invalidated, nil, false, nil)
    ]
    var tick = -1
    var rendered: [Int] = [], waited: [Int] = [], states: [State] = []
    VisionRenderLoopLifecycle.run(
      layerState: { tick += 1; return ticks[tick].0 },
      waitForLayer: { waited.append(tick) },
      foregroundSession: { ticks[tick].1 },
      trackingRunning: { ticks[tick].2 },
      renderFrame: { session in
        precondition(ticks[tick].1 == session)
        rendered.append(tick)
        return ticks[tick].3!
      },
      stateChanged: { states.append($0) },
      frameFailed: { fatalError("Suspension must not close the dataset") }
    )
    precondition(rendered == [0, 5, 6, 8, 11])
    precondition(waited == [3, 9, 12])
    precondition(states == [.running, .paused, .running, .paused, .running, .paused,
                            .running, .paused, .invalidated])
    print("Vision render loop: suspension, tracking recovery, stale GPU denial and invalidation passed")
  }
}
