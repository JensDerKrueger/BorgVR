import Foundation
import Metal

/// One reusable staging bank. The renderer owns the bank except during the
/// synchronous parallel read and the subsequent scatter dispatch.
final class VolumeAtlasUpload {
  private let queue: MTLCommandQueue
  private let pipeline: MTLComputePipelineState
  private let staging: MTLBuffer
  private let destinations: MTLBuffer
  private let side: Int
  private let byteCount: Int
  private let layout: SIMD4<UInt32>
  let capacity: Int

  init?(device: MTLDevice, metadata: BORGVRMetaData, slots: Int, logger: LoggerBase?) {
    side = metadata.brickSize
    let bytes = metadata.componentCount * metadata.bytesPerComponent
    byteCount = side * side * side * bytes
    layout = SIMD4(UInt32(side), UInt32(bytes),
                   metadata.channelInterpretation.colorInterpretation == .rgb ? 255 : 0, 0)
    capacity = min(slots, 4096, (16 << 20) / byteCount)
    guard capacity >= 4, let queue = device.makeCommandQueue(),
          let staging = device.makeBuffer(length: capacity * byteCount, options: .storageModeShared),
          let destinations = device.makeBuffer(length: capacity * MemoryLayout<SIMD4<UInt32>>.stride,
                                               options: .storageModeShared) else { return nil }
    let options = MTLCompileOptions()
    // Only the texture signature changes the kernel, not the brick dimensions.
    options.preprocessorMacros = ["SPLIT": NSNumber(value: bytes > 4 ? 1 : 0)]
    do {
      let library = try device.makeLibrary(source: Self.shader, options: options)
      guard let kernel = library.makeFunction(name: "scatterBricks") else { return nil }
      pipeline = try device.makeComputePipelineState(function: kernel)
    } catch {
      logger?.warning("Metal brick upload unavailable: \(error.localizedDescription)")
      return nil
    }
    self.queue = queue
    self.staging = staging
    self.destinations = destinations
  }

  private var origins: UnsafeMutablePointer<SIMD4<UInt32>> {
    destinations.contents().assumingMemoryBound(to: SIMD4<UInt32>.self)
  }

  func bytes(at index: Int) -> UnsafeMutablePointer<UInt8> {
    staging.contents().assumingMemoryBound(to: UInt8.self) + index * byteCount
  }

  func read(_ ids: [Int], from source: BORGVRDatasetProtocol) -> [UInt64?] {
    precondition(ids.count <= capacity && source.supportsConcurrentBrickReads)
    let batch = BorgVRBrickBatch(ids: ids, bytes: bytes(at: 0), stride: byteCount)
    let results = (source as? BorgVRBatchBrickSource)?.readBricks(batch) ?? batch.read(from: source)
    let destinations = origins
    for i in ids.indices { destinations[i] = .zero }
    return results
  }

  func placed(_ index: Int) -> Bool { origins[index].w == 1 }

  func place(_ index: Int, at xyz: (Int, Int, Int)) {
    origins[index] = SIMD4(UInt32(xyz.0 * side), UInt32(xyz.1 * side), UInt32(xyz.2 * side), 1)
  }

  func scatter(count: Int, primary: MTLTexture, secondary: MTLTexture?) -> Bool {
    guard let command = queue.makeCommandBuffer(),
          let encoder = command.makeComputeCommandEncoder() else { return false }
    command.label = "Atlas brick upload"
    encoder.setComputePipelineState(pipeline)
    encoder.setBuffer(staging, offset: 0, index: 0)
    encoder.setBuffer(destinations, offset: 0, index: 1)
    var parameters = layout
    encoder.setBytes(&parameters, length: MemoryLayout.size(ofValue: parameters), index: 2)
    encoder.setTexture(primary, index: 0)
    if let secondary { encoder.setTexture(secondary, index: 1) }
    let threads = min(256, pipeline.maxTotalThreadsPerThreadgroup)
    let groups = (side * side * side + threads - 1) / threads
    encoder.dispatchThreadgroups(MTLSize(width: groups, height: count, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1))
    encoder.endEncoding()
    #if os(visionOS)
    guard BorgVRVolumeEditGPUAvailability.submit({
      command.commit()
      command.waitUntilScheduled()
    }) else { return false }
    #else
    command.commit()
    #endif
    // pageIn also runs outside a frame (initial paging, tests, and edits).
    // Do not publish the page table or reuse staging before this queue finishes.
    command.waitUntilCompleted()
    return command.status == .completed
  }

  private static let shader = """
  #include <metal_stdlib>
  using namespace metal;
  kernel void scatterBricks(device const uchar *data [[buffer(0)]],
                            device const uint4 *origins [[buffer(1)]],
                            constant uint4 &params [[buffer(2)]],
                            texture3d<float, access::write> primary [[texture(0)]],
  #if SPLIT
                            texture3d<float, access::write> secondary [[texture(1)]],
  #endif
                            uint2 gid [[thread_position_in_grid]]) {
    uint side = params.x, bytes = params.y;
    uint voxels = side * side * side;
    uint4 origin = origins[gid.y];
    if (gid.x >= voxels || origin.w != 1) return;
    uint3 xyz = origin.xyz + uint3(gid.x % side, gid.x / side % side, gid.x / (side * side));
    device const uchar *p = data + (gid.y * voxels + gid.x) * bytes;
    // Preserve the raycaster's byte packing, including split RGB16/RGBA16.
    uchar4 first = uchar4(0, 0, 0, params.z);
    for (uint c = 0; c < min(bytes, 4u); ++c) first[c] = p[c];
    primary.write(float4(first) * (1.0f / 255.0f), xyz);
  #if SPLIT
    uchar4 last = uchar4(0);
    for (uint c = 4; c < bytes; ++c) last[c-4] = p[c];
    secondary.write(float4(last) * (1.0f / 255.0f), xyz);
  #endif
  }
  """
}
