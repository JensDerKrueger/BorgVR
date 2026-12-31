import Foundation

@main
enum VisionRenderQualityProbeTests {
  static func main() {
    var probe = VisionRenderQualityProbe()
    probe.deviceDefault = 0.6
    probe.begin(seconds: 1)
    func frame(_ time: Double, width: Int = 100, samples: UInt64 = 20, valid: Bool = true) {
      probe.record(time: time, quality: probe.target!,
                   eyes: [.init(width: width, height: 50), .init(width: 105, height: 50)],
                   volumeSamples: samples, gpuMS: 12, valid: valid, settings: "baseline")
    }
    for (index, level) in [Float(0), 0.25, 0.5, 0.75, 1].enumerated() {
      precondition(probe.target == level)
      let t = Double(index * 5)
      frame(t, width: 90)
      frame(t + 1, width: 90, samples: 999)
      frame(t + 1.25, samples: 999) // Still transitioning despite matching requested quality.
      frame(t + 1.75, samples: 10)
      frame(t + 2, samples: 999, valid: false)
      frame(t + 2.5)
      precondition(probe.target == level)
      frame(t + 2.75, samples: 30)
    }
    precondition(probe.target == nil && probe.deviceDefault == 0.6)
    let rows = probe.report!.split(separator: "\n")
    precondition(rows.count == 6 && rows.first == "baseline")
    for row in rows.dropFirst() {
      precondition(row.contains("10250 px, volume=20 samples/frame"))
      precondition(row.contains("n=3, skipped=1"))
    }
    probe.begin(seconds: 1)
    frame(0)
    frame(12, valid: false)
    precondition(probe.target == nil && probe.report!.contains("timeout"))
    probe.begin(seconds: 1)
    probe.stop()
    precondition(probe.target == nil && probe.report == nil)
    print("Vision render quality: all stages, raster transitions, skipped frames, timeout and cancellation passed")
  }
}
