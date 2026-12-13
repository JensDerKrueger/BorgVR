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
