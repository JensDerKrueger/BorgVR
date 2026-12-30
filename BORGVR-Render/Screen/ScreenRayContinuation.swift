import Foundation
import Metal

/// One in-flight frame per screen renderer. Start saving only after a page miss
/// and a stable view, so moving the camera needs no full-screen state writes.
final class ScreenRayContinuation<Key: Equatable> {
  private var previous: Key?
  private var dimensions = SIMD2<Int>.zero
  private var state: MTLBuffer?
  private var empty: MTLBuffer?

  func reset() {
    previous = nil
    state = nil
  }

  @discardableResult
  func bind(to encoder: MTLRenderCommandEncoder, width: Int, height: Int, iso: Bool,
            key: Key?) -> Bool {
    let size = SIMD2(width, height)
    var layout = SIMD2<UInt32>.zero
    if let key, previous == key, dimensions == size {
      // RayProgress: one uint4 header, plus two float4s for TF color and picking.
      let bytes = width * height * (iso ? 16 : 48)
      let device = encoder.device
      let limit = min(device.maxBufferLength, 512 << 20,
                      Int(ProcessInfo.processInfo.physicalMemory / 32))
      if bytes <= limit {
        if state?.length == bytes {
          layout.y = 1
        } else {
          state = device.makeBuffer(length: bytes, options: .storageModePrivate)
          state?.label = "Volume ray checkpoints"
        }
        if state != nil { layout.x = UInt32(width) }
      }
    } else {
      state = nil
    }
    dimensions = size
    previous = key
    // Metal requires a bound buffer even when layout.x disables all accesses.
    if state == nil && empty == nil {
      empty = encoder.device.makeBuffer(length: 16, options: .storageModePrivate)
    }
    encoder.setFragmentBuffer(state ?? empty, offset: 0, index: FragmentBufferIndex.rayState.rawValue)
    encoder.setFragmentBytes(&layout, length: MemoryLayout<SIMD2<UInt32>>.stride,
                             index: FragmentBufferIndex.rayLayout.rawValue)
    return layout.y != 0
  }
}
