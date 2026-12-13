import Foundation

/// Optional timing for a caller's render operations, independent of how they are invoked.
@MainActor
public final class RenderOperationTiming {
  public init() {}

  public enum Phase {
    case frameWait, paging, pngEncode, pngWrite, positions, pngRead, pngDecode, previewCompare, referenceCompare
  }

  public static let local = TaskLocal<RenderOperationTiming?>(wrappedValue: nil)
  public static var current: RenderOperationTiming? { local.get() }

  private var durations: [Phase: Duration] = [:]
  public var completedScreenshotWaits = 0
  public var totalMeasured: Duration { durations.values.reduce(.zero, +) }

  public subscript(_ phase: Phase) -> Duration { durations[phase, default: .zero] }

  public func record(_ phase: Phase, duration: Duration) { durations[phase, default: .zero] += duration }

  public static func measure<T>(_ phase: Phase, _ body: () throws -> T) rethrows -> T {
    guard let timing = current else { return try body() }
    let start = ContinuousClock.now
    defer { timing.record(phase, duration: start.duration(to: .now)) }
    return try body()
  }
}
