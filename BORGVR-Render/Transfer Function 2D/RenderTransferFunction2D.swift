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
