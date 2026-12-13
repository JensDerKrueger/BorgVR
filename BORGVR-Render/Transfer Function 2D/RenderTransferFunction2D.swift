import BorgVRTF2D
import Metal

/// A renderer owns its textures; replacing rather than rewriting the LUT keeps in-flight frames stable.
final class RenderTransferFunction2DSet {
  private var channels: [(revision: UInt64, texture: MTLTexture)] = []

  func bind(_ functions: [TransferFunction2D], to encoder: MTLRenderCommandEncoder) throws {
    let n = TransferFunction2D.resolution
    let indices = [TextureIndex.transferFunction, .transferFunction2, .transferFunction3, .transferFunction4]
    guard !functions.isEmpty, functions.count <= indices.count else { throw Failure.invalidChannels }
    for (channel, tf) in functions.enumerated() {
      if channels.indices.contains(channel), channels[channel].revision == tf.revision { continue }
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm, width: n, height: n, mipmapped: false
      )
      descriptor.usage = .shaderRead
      guard let texture = encoder.device.makeTexture(descriptor: descriptor) else { throw Failure.allocation }
      tf.pixels.withUnsafeBytes {
        texture.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0,
                        withBytes: $0.baseAddress!, bytesPerRow: n * 4)
      }
      if channels.indices.contains(channel) {
        channels[channel] = (tf.revision, texture)
      } else {
        channels.append((tf.revision, texture))
      }
    }
    for (channel, index) in indices.enumerated() {
      encoder.setFragmentTexture(channels[min(channel, functions.count - 1)].texture, index: index.rawValue)
    }
  }

  private enum Failure: Error { case invalidChannels, allocation }
}
