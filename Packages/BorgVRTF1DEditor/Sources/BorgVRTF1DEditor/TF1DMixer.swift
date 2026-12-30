import Foundation

/// Transient, local preview only. Committed recipes belong to the 1D transfer functions.
public final class TF1DMixer: @unchecked Sendable {
  public init() {}

  // The render thread only reads this immutable snapshot. A concurrent draw, reset
  // or load invalidates the preview as soon as the committed revision changes.
  private let lock = NSLock()
  private var generation: UInt64 = 1 << 63
  @ObservationIgnored private var preview: (owner: UUID, channel: Int, source: UInt64, samples: [SIMD4<UInt8>])?

  func show(_ samples: [SIMD4<UInt8>], owner: UUID, channel: Int, source: UInt64) {
    lock.withLock {
      generation &+= 1
      preview = (owner, channel, source, samples)
    }
  }

  func clear(owner: UUID) {
    lock.withLock {
      if preview?.owner == owner { preview = nil }
    }
  }

  public func displayPreview() -> (channel: Int, source: UInt64, samples: [SIMD4<UInt8>], revision: UInt64)? {
    lock.withLock { preview.map { ($0.channel, $0.source, $0.samples, generation) } }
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
