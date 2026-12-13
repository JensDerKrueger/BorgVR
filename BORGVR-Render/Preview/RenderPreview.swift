import BorgVRRenderTiming
import CoreGraphics
import Foundation
import ImageIO
import Metal

enum RenderPreviewImage {
  case png(Data, RenderPreviewPixels)
  case raw(RenderPreviewFrame)

  var frame: RenderPreviewFrame? {
    if case .raw(let frame) = self { return frame }
    return nil
  }
  var width: Int { switch self { case .png(_, let pixels): pixels.width; case .raw(let frame): frame.width } }
  var height: Int { switch self { case .png(_, let pixels): pixels.height; case .raw(let frame): frame.height } }
  var coverage: Int { switch self { case .png(_, let pixels): pixels.coverage; case .raw(let frame): frame.coverage } }

  @MainActor static func decodePNG(_ data: Data) -> Self? {
    RenderOperationTiming.measure(.pngDecode) {
      guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
            (1...1024).contains(image.width), (1...1024).contains(image.height) else { return nil }
      var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
      let drew = bytes.withUnsafeMutableBytes { bytes -> Bool in
        guard let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
          bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return true
      }
      return drew ? .png(data, .init(width: image.width, height: image.height, rgba: bytes)) : nil
    }
  }

  @MainActor func png() throws -> Data {
    switch self {
      case .png(let data, _): return data
      case .raw(let frame): return try RenderOperationTiming.measure(.pngEncode) { try frame.png() }
    }
  }

  struct Difference {
    let fraction: Double
    let usedGPU: Bool
    let matchedReference: Bool?
  }

  @MainActor func compare(to next: Self, color: Bool, useGPU: Bool, verify: Bool) async throws -> Difference {
    try Task.checkCancellation()
    guard width == next.width, height == next.height else { return .init(fraction: 0, usedGPU: false, matchedReference: nil) }
    let start = ContinuousClock.now
    let gpu: RenderPreviewPixels.Counts?
    if !useGPU { gpu = nil }
    else if let frame, let nextFrame = next.frame {
      gpu = await RenderPreviewProcessor.shared?.counts(frame, nextFrame, color: color)
    } else {
      gpu = await RenderPreviewProcessor.shared?.counts(cpuPixels(), next.cpuPixels(), color: color)
    }
    try Task.checkCancellation()
    func cpuCounts() -> RenderPreviewPixels.Counts { cpuPixels().cpuCounts(comparedTo: next.cpuPixels(), color: color) }
    var counts = gpu ?? cpuCounts()
    RenderOperationTiming.current?.record(.previewCompare, duration: start.duration(to: .now))
    var matchedReference: Bool?
    if let gpu, verify {
      let reference = RenderOperationTiming.measure(.referenceCompare) { cpuCounts() }
      matchedReference = reference == gpu
      counts = reference
    }
    return .init(fraction: counts.fraction(area: width * height, color: color), usedGPU: gpu != nil, matchedReference: matchedReference)
  }

  private func cpuPixels() -> RenderPreviewPixels {
    switch self { case .png(_, let pixels): pixels; case .raw(let frame): frame.cpuPixels() }
  }
}

struct RenderPreviewPixels {
  struct Counts: Equatable {
    let changed: Int
    let visible: Int

    func fraction(area: Int, color: Bool) -> Double {
      Double(changed) / Double(color ? max(1, area / 100, visible) : area)
    }
  }

  let width: Int
  let height: Int
  let rgba: [UInt8]

  var area: Int { width * height }
  var coverage: Int { stride(from: 3, to: rgba.count, by: 4).count(where: { rgba[$0] > 0 }) }

  func matchesSize(of other: Self) -> Bool { width == other.width && height == other.height }

  func cpuCounts(comparedTo other: Self, color: Bool) -> Counts {
    var changed = 0, visible = 0
    for i in stride(from: 0, to: rgba.count, by: 4) {
      if color {
        if max(rgba[i + 3], other.rgba[i + 3]) >= 16 { visible += 1 }
        if (0..<4).contains(where: { abs(Int(rgba[i + $0]) - Int(other.rgba[i + $0])) >= 16 }) { changed += 1 }
      } else if (rgba[i + 3] > 0) != (other.rgba[i + 3] > 0) {
        changed += 1
      }
    }
    return .init(changed: changed, visible: visible)
  }
}

// The renderer publishes the buffers only after GPU completion; consumers do not mutate them.
struct RenderPreviewFrame: @unchecked Sendable {
  let id = UUID()
  let width: Int
  let height: Int
  fileprivate let pixels: MTLBuffer
  fileprivate let totals: MTLBuffer
  fileprivate let previousID: UUID?

  fileprivate var counts: SIMD4<UInt32> { totals.contents().load(as: SIMD4<UInt32>.self) }
  var coverage: Int { Int(counts.z) }

  func comparison(to previous: Self) -> RenderPreviewPixels.Counts? {
    guard previousID == previous.id else { return nil }
    let values = counts
    return .init(changed: Int(values.x), visible: Int(values.y))
  }

  func cpuPixels() -> RenderPreviewPixels {
    .init(width: width, height: height, rgba: Array(UnsafeBufferPointer(
      start: pixels.contents().assumingMemoryBound(to: UInt8.self), count: width * height * 4)))
  }

  func png() throws -> Data {
    let data = Data(bytes: pixels.contents(), count: width * height * 4)
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    let output = NSMutableData()
    guard let provider = CGDataProvider(data: data as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                              bytesPerRow: width * 4, space: space, bitmapInfo: bitmapInfo, provider: provider,
                              decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let encoder = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)
    else { throw RenderPreviewCapture.Failure.encoding }
    CGImageDestinationAddImage(encoder, image, nil)
    guard CGImageDestinationFinalize(encoder) else { throw RenderPreviewCapture.Failure.encoding }
    return output as Data
  }
}

final class RenderPreviewProcessor: Sendable {
  static let shared = MTLCreateSystemDefaultDevice().flatMap { try? RenderPreviewProcessor(device: $0) }

  private let device: MTLDevice
  private let queue: MTLCommandQueue
  private let pipeline: MTLComputePipelineState
  private let scalePipeline: MTLComputePipelineState
  private static let pixelsPerThread = 4

  private init?(device: MTLDevice) throws {
    let library = try device.makeLibrary(source: Self.shader, options: nil)
    guard let queue = device.makeCommandQueue(), let function = library.makeFunction(name: "compareRenderPreviews"),
          let scale = library.makeFunction(name: "scaleRenderPreview")
    else { return nil }
    self.device = device
    self.queue = queue
    pipeline = try device.makeComputePipelineState(function: function)
    scalePipeline = try device.makeComputePipelineState(function: scale)
  }

  func encodePreview(from source: MTLTexture, comparingTo previous: RenderPreviewFrame?,
                     on command: MTLCommandBuffer, maxWidth: Int) -> RenderPreviewFrame? {
    guard command.device === device, maxWidth > 0, source.width > 0, source.height > 0,
          [.bgra8Unorm, .bgra8Unorm_srgb].contains(source.pixelFormat) else { return nil }
    // Interpret stored sRGB bytes as unorm so scaling uses the same color space as the PNG path.
    guard !source.isFramebufferOnly else { return nil }
    let view = source.usage.contains(.pixelFormatView) || source.textureType == .type2DArray
      ? source.makeTextureView(pixelFormat: source.usage.contains(.pixelFormatView) ? .bgra8Unorm : source.pixelFormat,
                               textureType: .type2D, levels: 0..<1, slices: 0..<1) : nil
    let input = view ?? source
    guard input.textureType == .type2D, !input.isFramebufferOnly else { return nil }
    let width = min(source.width, maxWidth)
    let height = max(1, Int((Double(source.height) * Double(width) / Double(source.width)).rounded()))
    guard height <= 1024 else { return nil }
    let reference = previous.flatMap { $0.width == width && $0.height == height ? $0 : nil }
    guard let pixels = device.makeBuffer(length: width * height * 4, options: .storageModeShared),
          let totals = device.makeBuffer(length: MemoryLayout<SIMD4<UInt32>>.stride, options: .storageModeShared),
          let encoder = command.makeComputeCommandEncoder() else { return nil }
    totals.contents().storeBytes(of: SIMD4<UInt32>.zero, as: SIMD4<UInt32>.self)
    var parameters = SIMD4(UInt32(width), UInt32(height), reference == nil ? 0 : 1,
                           input.pixelFormat == .bgra8Unorm_srgb ? 1 : 0)
    encoder.label = "Downsample and compare render preview"
    encoder.setComputePipelineState(scalePipeline)
    encoder.setTexture(input, index: 0)
    encoder.setBuffer(pixels, offset: 0, index: 0)
    encoder.setBuffer(reference?.pixels ?? pixels, offset: 0, index: 1)
    encoder.setBuffer(totals, offset: 0, index: 2)
    encoder.setBytes(&parameters, length: MemoryLayout.size(ofValue: parameters), index: 3)
    dispatch(encoder, pipeline: scalePipeline, area: width * height, pixelsPerThread: 1)
    encoder.endEncoding()
    return .init(width: width, height: height, pixels: pixels, totals: totals, previousID: reference?.id)
  }

  func counts(_ before: RenderPreviewPixels, _ after: RenderPreviewPixels, color: Bool) async
    -> RenderPreviewPixels.Counts? {
    let area = before.area
    guard before.matchesSize(of: after), area > 0, area <= 1024 * 1024,
          before.rgba.count == area * 4, after.rgba.count == area * 4 else { return nil }
    func buffer(_ pixels: [UInt8]) -> MTLBuffer? {
      pixels.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return nil }
        return device.makeBuffer(bytes: base, length: bytes.count, options: .storageModeShared)
      }
    }
    guard let lhs = buffer(before.rgba), let rhs = buffer(after.rgba) else { return nil }
    return await counts(lhs, rhs, area: area, color: color)
  }

  func counts(_ before: RenderPreviewFrame, _ after: RenderPreviewFrame, color: Bool) async
    -> RenderPreviewPixels.Counts? {
    guard before.width == after.width && before.height == after.height else { return nil }
    if color, let comparison = after.comparison(to: before) { return comparison }
    return await counts(before.pixels, after.pixels, area: before.width * before.height, color: color)
  }

  private func counts(_ lhs: MTLBuffer, _ rhs: MTLBuffer, area: Int, color: Bool) async
    -> RenderPreviewPixels.Counts? {
    guard let result = device.makeBuffer(length: MemoryLayout<SIMD2<UInt32>>.stride, options: .storageModeShared),
          let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
    else { return nil }
    result.contents().storeBytes(of: SIMD2<UInt32>.zero, as: SIMD2<UInt32>.self)
    var parameters = SIMD2(UInt32(area), color ? UInt32(1) : UInt32(0))
    command.label = "Compare render previews"
    encoder.setComputePipelineState(pipeline)
    encoder.setBuffer(lhs, offset: 0, index: 0)
    encoder.setBuffer(rhs, offset: 0, index: 1)
    encoder.setBuffer(result, offset: 0, index: 2)
    encoder.setBytes(&parameters, length: MemoryLayout.size(ofValue: parameters), index: 3)
    dispatch(encoder, pipeline: pipeline, area: area, pixelsPerThread: Self.pixelsPerThread)
    encoder.endEncoding()

    let completed = await withCheckedContinuation { continuation in
      command.addCompletedHandler { continuation.resume(returning: $0.status == .completed) }
      command.commit()
    }
    guard completed else { return nil }
    let totals = result.contents().load(as: SIMD2<UInt32>.self)
    return .init(changed: Int(totals.x), visible: Int(totals.y))
  }

  private func dispatch(_ encoder: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState,
                        area: Int, pixelsPerThread: Int) {
    let width = pipeline.threadExecutionWidth
    let threads = width * min(4, pipeline.maxTotalThreadsPerThreadgroup / width)
    let pixelsPerGroup = threads * pixelsPerThread
    encoder.dispatchThreadgroups(.init(width: (area + pixelsPerGroup - 1) / pixelsPerGroup, height: 1, depth: 1),
                                 threadsPerThreadgroup: .init(width: threads, height: 1, depth: 1))
  }

  private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    inline uint colorChanged(uchar4 a, uchar4 b) { return any(abs(int4(a) - int4(b)) >= 16); }

    kernel void scaleRenderPreview(texture2d<float, access::read> source [[texture(0)]],
                                  device uchar4 *image [[buffer(0)]],
                                  device const uchar4 *before [[buffer(1)]],
                                  device atomic_uint *totals [[buffer(2)]],
                                  constant uint4 &p [[buffer(3)]],
                                  uint index [[thread_position_in_grid]],
                                  uint lane [[thread_index_in_simdgroup]]) {
      uint changed = 0, visible = 0, covered = 0;
      if (index < p.x * p.y) {
        const uint2 position(index % p.x, index / p.x);
        const uint2 size(source.get_width(), source.get_height());
        const float2 scale = float2(size) / float2(p.xy);
        const float2 start = float2(position) * scale;
        const float2 end = float2(position + 1) * scale;
        const uint2 lo = uint2(floor(start));
        const uint2 hi = min(size, uint2(ceil(end)));
        float4 rgba = 0;
        // Weight edge texels by the portion covered by this output pixel.
        for (uint y = lo.y; y < hi.y; ++y) {
          const float wy = min(end.y, float(y + 1)) - max(start.y, float(y));
          for (uint x = lo.x; x < hi.x; ++x) {
            const float wx = min(end.x, float(x + 1)) - max(start.x, float(x));
            float4 texel = source.read(uint2(x, y));
            if (p.w != 0) {
              texel.rgb = select(12.92f * texel.rgb, 1.055f * pow(texel.rgb, float3(1.0f / 2.4f)) - 0.055f,
                                 texel.rgb > 0.0031308f);
            }
            rgba += texel * (wx * wy);
          }
        }
        const float4 value = rgba / (scale.x * scale.y);
        // PNG stores straight color; the old decode returned premultiplied bytes.
        const uchar4 pixel = uchar4(round(saturate(float4(min(value.rgb, value.a), value.a)) * 255.0f));
        image[index] = pixel;
        covered = pixel.w != 0;
        if (p.z != 0) {
          const uchar4 previous = before[index];
          changed = colorChanged(previous, pixel);
          visible = max(previous.w, pixel.w) >= 16;
        }
      }
      changed = simd_sum(changed);
      visible = simd_sum(visible);
      covered = simd_sum(covered);
      if (lane == 0) {
        if (changed) atomic_fetch_add_explicit(totals, changed, memory_order_relaxed);
        if (visible) atomic_fetch_add_explicit(totals + 1, visible, memory_order_relaxed);
        if (covered) atomic_fetch_add_explicit(totals + 2, covered, memory_order_relaxed);
      }
    }

    kernel void compareRenderPreviews(device const uchar4 *before [[buffer(0)]],
                                     device const uchar4 *after [[buffer(1)]],
                                     device atomic_uint *totals [[buffer(2)]],
                                     constant uint2 &parameters [[buffer(3)]],
                                     uint group [[threadgroup_position_in_grid]],
                                     uint threadIndex [[thread_index_in_threadgroup]],
                                     uint groupWidth [[threads_per_threadgroup]],
                                     uint lane [[thread_index_in_simdgroup]]) {
      constexpr uint pixelsPerThread = \(pixelsPerThread);
      uint changed = 0, visible = 0;
      uint pixel = group * groupWidth * pixelsPerThread + threadIndex;
      for (uint i = 0; i < pixelsPerThread && pixel < parameters.x; ++i, pixel += groupWidth) {
        const uchar4 a = before[pixel], b = after[pixel];
        if (parameters.y != 0) {
          visible += max(a.w, b.w) >= 16;
          changed += colorChanged(a, b);
        } else {
          changed += (a.w != 0) != (b.w != 0);
        }
      }
      // Only one lane per SIMD group contributes its two sums to the counters.
      changed = simd_sum(changed);
      visible = simd_sum(visible);
      if (lane == 0) {
        atomic_fetch_add_explicit(totals, changed, memory_order_relaxed);
        atomic_fetch_add_explicit(totals + 1, visible, memory_order_relaxed);
      }
    }
    """
}

/// Preview requests share the live renderer's paging gate without using the screenshot API.
final class RenderPreviewCapture: @unchecked Sendable {
  enum Failure: Error { case busy, unavailable, timedOut, encoding }

  struct Encoded: Sendable {
    fileprivate let id: UUID
    fileprivate let frame: RenderPreviewFrame?
  }

  private struct Request {
    let id: UUID
    let maxWidth: Int
    let previous: RenderPreviewFrame?
    let reply: CheckedContinuation<RenderPreviewFrame?, Error>
  }

  private let lock = NSLock()
  private var pending: Request?

  @MainActor
  func next(maxWidth: Int, previous: RenderPreviewFrame?, wake: () -> Void) async throws -> RenderPreviewFrame? {
    guard (1...1024).contains(maxWidth), RenderPreviewProcessor.shared != nil else { return nil }
    let id = UUID()
    return try await withTaskCancellationHandler {
      let timeout = Task {
        do { try await Task.sleep(for: .seconds(10)) } catch { return }
        finish(id, result: .failure(Failure.timedOut))
      }
      defer { timeout.cancel() }
      return try await withCheckedThrowingContinuation { reply in
        let enqueued = lock.withLock {
          guard pending == nil else { return false }
          pending = .init(id: id, maxWidth: maxWidth, previous: previous, reply: reply)
          return true
        }
        if !enqueued { reply.resume(throwing: Failure.busy) }
        else if Task.isCancelled { finish(id, result: .failure(CancellationError())) }
        else { wake() }
      }
    } onCancel: {
      self.finish(id, result: .failure(CancellationError()))
    }
  }

  func encode(from color: MTLTexture, on command: MTLCommandBuffer, pagingComplete: Bool) -> Encoded? {
    guard pagingComplete, let request = lock.withLock({ pending }) else { return nil }
    let frame = RenderPreviewProcessor.shared?.encodePreview(from: color, comparingTo: request.previous,
                                                                      on: command, maxWidth: request.maxWidth)
    return .init(id: request.id, frame: frame)
  }

  func complete(_ encoded: Encoded?, succeeded: Bool, pagingComplete: Bool) {
    guard let encoded else { return }
    if !succeeded { finish(encoded.id, result: .failure(Failure.encoding)) }
    else if pagingComplete { finish(encoded.id, result: .success(encoded.frame)) }
  }

  func invalidate() {
    let request = lock.withLock {
      defer { pending = nil }
      return pending
    }
    request?.reply.resume(throwing: Failure.unavailable)
  }

  private func finish(_ id: UUID, result: Result<RenderPreviewFrame?, Error>) {
    let request = lock.withLock {
      guard pending?.id == id else { return nil as Request? }
      defer { pending = nil }
      return pending
    }
    request?.reply.resume(with: result)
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
