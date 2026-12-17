import CoreGraphics
import BorgVRRenderTiming
import Foundation
import ImageIO
import Metal

private enum Failure: Error { case unexpected(String) }

private func check(_ condition: Bool, _ message: String) throws {
  if !condition { throw Failure.unexpected(message) }
}

@main
@MainActor
struct RenderPreviewTests {
  static func main() async throws {
    try await testMetalPreviewComparison()
    try await testRawSweepCapture()
    try await testTimingScope()
  }

  private static func testMetalPreviewComparison() async throws {
    guard let metal = RenderPreviewProcessor.shared else {
      try check(ProcessInfo.processInfo.environment["BORGVR_TEST_REQUIRE_METAL"] != "1", "Metal preview pipeline unavailable")
      print("Metal preview parity skipped (pipeline unavailable)")
      exit(77)
    }
    let before = RenderPreviewPixels(width: 5, height: 1, rgba: [
      0, 0, 0, 0,  16, 0, 0, 16,  0, 0, 0, 15,  0, 0, 0, 0,  15, 0, 0, 16
    ])
    let after = RenderPreviewPixels(width: 5, height: 1, rgba: [
      0, 0, 0, 15,  0, 0, 0, 16,  0, 0, 0, 16,  0, 0, 0, 16,  0, 0, 0, 16
    ])
    let color = await metal.counts(before, after, color: true)
    let mask = await metal.counts(before, after, color: false)
    try check(color == .init(changed: 2, visible: 4), "Metal RGBA thresholds differ")
    try check(mask == .init(changed: 2, visible: 0), "Metal alpha-mask thresholds differ")
    let differentSize = RenderPreviewPixels(width: 1, height: 5, rgba: before.rgba)
    let unmatched = await metal.counts(before, differentSize, color: true)
    try check(unmatched == nil, "Metal accepted a pair with different dimensions")

    // Exercise many SIMD groups and the partial group at the end of the image.
    let width = 513, height = 301
    let source = (0..<(width * height * 4)).map { UInt8(truncatingIfNeeded: ($0 &* 1151) ^ ($0 >> 7)) }
    let target = source.enumerated().map { $0.offset % 7 == 0 ? $0.element &+ 16 : $0.element }
    let left = RenderPreviewPixels(width: width, height: height, rgba: source)
    let right = RenderPreviewPixels(width: width, height: height, rgba: target)
    for color in [true, false] {
      let result = await metal.counts(left, right, color: color)
      try check(result == left.cpuCounts(comparedTo: right, color: color), "Metal and CPU pixel counts differ")
    }
    let identical = await metal.counts(left, left, color: true)
    try check(identical == left.cpuCounts(comparedTo: left, color: true), "Metal counters did not reset")
    print("Metal preview parity passed: integer RGBA, alpha mask, and partial threadgroup")
  }

  private static func testRawSweepCapture() async throws {
    guard let metal = RenderPreviewProcessor.shared, let device = MTLCreateSystemDefaultDevice(),
          let queue = device.makeCommandQueue() else { return }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: 6, height: 4, mipmapped: false)
    descriptor.usage = [.shaderRead]
    guard let clear = device.makeTexture(descriptor: descriptor), let red = device.makeTexture(descriptor: descriptor)
    else { throw Failure.unexpected("Could not create raw preview fixtures") }
    func fill(_ texture: MTLTexture, bytes: [UInt8]) {
      let buffer = Array(repeating: bytes, count: 24).flatMap { $0 }
      buffer.withUnsafeBytes {
        texture.replace(region: MTLRegionMake2D(0, 0, 6, 4), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 24)
      }
    }
    fill(clear, bytes: [0, 0, 0, 0])
    fill(red, bytes: [0, 0, 112, 128])

    func finish(_ command: MTLCommandBuffer) {
      command.commit()
      command.waitUntilCompleted()
    }
    func downsample(_ source: MTLTexture, previous: RenderPreviewFrame?) throws -> RenderPreviewFrame {
      guard let command = queue.makeCommandBuffer(),
            let result = metal.encodePreview(from: source, comparingTo: previous, on: command, maxWidth: 3)
      else { throw Failure.unexpected("Could not encode sweep downsampling") }
      finish(command)
      try check(command.status == .completed, "GPU downsampling failed")
      return result
    }
    let before = try downsample(clear, previous: nil)
    let after = try downsample(red, previous: before)
    try check(after.width == 3 && after.height == 2 && after.coverage == 6, "Raw preview dimensions or coverage differ")
    try check(Array(after.cpuPixels().rgba.prefix(4)) == [112, 0, 0, 128], "GPU preview altered sRGB or alpha bytes")
    let counts = await metal.counts(before, after, color: true)
    try check(counts == after.comparison(to: before) && counts == .init(changed: 6, visible: 6), "Fused GPU comparison differs")
    let png = try after.png()
    let image = CGImageSourceCreateWithData(png as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    try check(image?.width == 3 && image?.height == 2, "Selected raw preview could not be decoded as PNG")

    let capture = RenderPreviewCapture()
    let (ready, attached) = AsyncStream<Void>.makeStream()
    var signal = ready.makeAsyncIterator()
    let pending = Task { try await capture.next(maxWidth: 512, previous: nil) { attached.yield() } }
    _ = await signal.next()
    guard let command = queue.makeCommandBuffer() else { throw Failure.unexpected("Missing capture command buffer") }
    try check(capture.encode(from: clear, on: command, pagingComplete: false) == nil, "Capture used a frame before paging settled")
    let rejected = capture.encode(from: clear, on: command, pagingComplete: true)
    finish(command)
    capture.complete(rejected, succeeded: command.status == .completed, pagingComplete: false)
    guard let retry = queue.makeCommandBuffer(), let accepted = capture.encode(from: red, on: retry, pagingComplete: true)
    else { throw Failure.unexpected("Unsettled frame did not leave the request pending") }
    finish(retry)
    capture.complete(accepted, succeeded: retry.status == .completed, pagingComplete: true)
    let frame = try await pending.value
    try check(frame?.coverage == 24, "Capture returned the rejected frame rather than the settled frame")
    attached.finish()
    print("Raw sweep preview passed: GPU scaling, PNG output, and paging retry")
  }

  private static func testTimingScope() async throws {
    let timing = RenderOperationTiming()
    try check(RenderOperationTiming.current == nil, "Timing leaked outside an opt-in scope")
    let child = await RenderOperationTiming.local.withValue(timing) {
      await Task { @MainActor in
        RenderOperationTiming.current?.record(.frameWait, duration: .milliseconds(4))
        RenderOperationTiming.current?.record(.paging, duration: .milliseconds(2))
        return RenderOperationTiming.current
      }.value
    }
    try check(child === timing && timing[.frameWait] == .milliseconds(4) && timing.totalMeasured == .milliseconds(6),
              "Render measurements were not carried across the render task")
    try check(RenderOperationTiming.current == nil, "Timing was not cleared after the render scope")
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
