import Foundation

struct AtlasPagingStatistics: Sendable, Equatable {
  let residentBricks: Int
  let capacity: Int
  let totalUploadedBricks: UInt64
  let bytesPerBrick: Int

  init(residentBricks: Int, capacity: Int, totalUploadedBricks: UInt64, bytesPerBrick: Int = 0) {
    self.residentBricks = residentBricks
    self.capacity = capacity
    self.totalUploadedBricks = totalUploadedBricks
    self.bytesPerBrick = bytesPerBrick
  }

  var residentBytes: Int64 { Int64(max(0, min(residentBricks, capacity))) * Int64(max(0, bytesPerBrick)) }
  var capacityBytes: Int64 { Int64(max(0, capacity)) * Int64(max(0, bytesPerBrick)) }

  var fillFraction: Double {
    guard capacity > 0 else { return 0 }
    return min(1, max(0, Double(residentBricks) / Double(capacity)))
  }
}

struct AtlasPagingHistory {
  struct Sample: Sendable, Equatable {
    let timestamp: TimeInterval
    let bricksPerSecond: Double
    let residentBricks: Int
    let capacity: Int
    let residentBytes: Int64
    let capacityBytes: Int64

    init(timestamp: TimeInterval, bricksPerSecond: Double, residentBricks: Int, capacity: Int,
         residentBytes: Int64 = 0, capacityBytes: Int64 = 0) {
      self.timestamp = timestamp
      self.bricksPerSecond = bricksPerSecond
      self.residentBricks = residentBricks
      self.capacity = capacity
      self.residentBytes = residentBytes
      self.capacityBytes = capacityBytes
    }

    var fillFraction: Double {
      guard capacity > 0 else { return 0 }
      return min(1, max(0, Double(residentBricks) / Double(capacity)))
    }
  }

  let duration: TimeInterval = 30
  private(set) var samples = RingBuffer<Sample>(capacity: 320)
  private var previousStatistics: AtlasPagingStatistics?

  func shouldRecord(timestamp: TimeInterval, statistics: AtlasPagingStatistics) -> Bool {
    guard timestamp.isFinite else { return false }
    guard let previous = samples.last, let previousStatistics else { return true }
    return timestamp < previous.timestamp ||
      timestamp >= previous.timestamp + 0.1 ||
      statistics.residentBricks < previous.residentBricks ||
      statistics.totalUploadedBricks < previousStatistics.totalUploadedBricks
  }

  mutating func record(timestamp: TimeInterval, statistics: AtlasPagingStatistics) {
    guard shouldRecord(timestamp: timestamp, statistics: statistics) else { return }
    var rate = 0.0
    if let previous = samples.last {
      if timestamp < previous.timestamp {
        samples.removeAll()
      } else if timestamp > previous.timestamp, let previousStatistics,
                statistics.totalUploadedBricks >= previousStatistics.totalUploadedBricks {
        let uploaded = statistics.totalUploadedBricks - previousStatistics.totalUploadedBricks
        rate = min(Double.greatestFiniteMagnitude, Double(uploaded) / (timestamp - previous.timestamp))
      }
    }

    // Purge/reset events can arrive faster than the regular sampling interval.
    while !samples.isEmpty, let first = samples.first,
          first.timestamp < timestamp - duration || samples.count >= 600 {
      samples.removeFirst()
    }
    samples.append(Sample(timestamp: timestamp, bricksPerSecond: rate,
      residentBricks: statistics.residentBricks, capacity: statistics.capacity,
      residentBytes: statistics.residentBytes, capacityBytes: statistics.capacityBytes))
    previousStatistics = statistics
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
