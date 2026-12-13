import Foundation

/// Optional timing for a caller's render operations, independent of how they are invoked.
@MainActor
final class RenderOperationTiming {
  enum Phase {
    case frameWait, paging, pngEncode, pngWrite, positions, pngRead, pngDecode, previewCompare, referenceCompare
  }

  static let local = TaskLocal<RenderOperationTiming?>(wrappedValue: nil)
  static var current: RenderOperationTiming? { local.get() }

  private var durations: [Phase: Duration] = [:]
  var completedScreenshotWaits = 0
  var totalMeasured: Duration { durations.values.reduce(.zero, +) }

  subscript(_ phase: Phase) -> Duration { durations[phase, default: .zero] }

  func record(_ phase: Phase, duration: Duration) { durations[phase, default: .zero] += duration }

  static func measure<T>(_ phase: Phase, _ body: () throws -> T) rethrows -> T {
    guard let timing = current else { return try body() }
    let start = ContinuousClock.now
    defer { timing.record(phase, duration: start.duration(to: .now)) }
    return try body()
  }
}
