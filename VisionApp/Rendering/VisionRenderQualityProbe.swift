import Foundation

/// Shared via RuntimeAppModel's lock. Only completed frames advance the sweep.
struct VisionRenderQualityProbe: Sendable {
  struct Eye: Equatable, Sendable {
    let width: Int
    let height: Int
  }

  static let levels: [Float] = [0, 0.25, 0.5, 0.75, 1]
  var deviceDefault: Float?
  private(set) var report: String?
  private(set) var progress = ""
  private(set) var target: Float?
  private var seconds = 0
  private var rows: [String] = []
  private var stageStart: TimeInterval?
  private var stableSince: TimeInterval = 0
  private var start: TimeInterval?
  private var raster: [Eye] = []
  private var gpuTimes: [Double] = []
  private var samples: UInt64 = 0
  private var skipped = 0

  mutating func begin(seconds: Int) {
    self = Self(deviceDefault: deviceDefault)
    self.seconds = seconds
    target = Self.levels[0]
  }

  mutating func stop(_ message: String? = nil) {
    target = nil
    report = message.map { (rows + [$0]).joined(separator: "\n") }
  }

  mutating func record(time: TimeInterval, quality: Float, eyes: [Eye],
                       volumeSamples: UInt64, gpuMS: Double, valid: Bool, settings: String) {
    guard let target else { return }
    if stageStart == nil {
      stageStart = time
      stableSince = time
      if rows.isEmpty { rows.append(settings) }
    }
    guard !eyes.isEmpty else {
      stop("Render quality: no valid rasterization rate map.")
      return
    }
    let label = String(format: "Q %.2f", target)
    // The getter may already reflect the request while the physical raster is still changing.
    if raster != eyes || abs(quality - target) > 0.001 {
      raster = eyes
      stableSince = time
      start = nil
      gpuTimes.removeAll(keepingCapacity: true)
      samples = 0
    }
    let elapsed = time - (stageStart ?? time)
    if elapsed > Double(seconds) + 10 {
      stop("\(label): timeout (quality=\(quality), skipped=\(skipped)).")
      return
    }
    guard elapsed >= 1, time - stableSince >= 0.5 else {
      progress = label + " …"
      return
    }
    guard valid, gpuMS.isFinite, gpuMS > 0 else {
      skipped += 1
      return
    }
    let first = start ?? time
    start = first
    gpuTimes.append(gpuMS)
    samples += volumeSamples
    let duration = time - first
    progress = "\(label) · \(max(0, seconds - Int(duration))) s"
    guard duration >= Double(seconds), gpuTimes.count >= 2 else { return }

    let dimensions = eyes.map { "\($0.width)x\($0.height)" }.joined(separator: "+")
    let pixels = eyes.reduce(0) { $0 + $1.width * $1.height }
    let n = gpuTimes.count
    let mean = gpuTimes.reduce(0, +) / Double(n)
    let p95 = gpuTimes.sorted()[Int(ceil(Double(n) * 0.95)) - 1]
    let timing = String(format: "GPU mean/p95=%.2f/%.2f ms", mean, p95)
    rows.append("\(label) actual=\(quality) \(dimensions) = \(pixels) px, volume=\(samples / UInt64(n)) samples/frame, \(timing), n=\(n), skipped=\(skipped)")
    let next = rows.count - 1
    if next == Self.levels.count {
      report = rows.joined(separator: "\n")
      self.target = nil
    } else {
      self.target = Self.levels[next]
      stageStart = nil
      start = nil
      gpuTimes.removeAll(keepingCapacity: true)
      skipped = 0
      samples = 0
    }
  }
}
