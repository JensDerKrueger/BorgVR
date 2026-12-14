import Metal
import simd

/// Both screen and immersive renderers provide their marker pipeline and view uniforms.
/// Immutable buffers can outlive a pose while another frame is still using it.
final class SharedHandMeshRenderer {
  private struct Buffers {
    let vertices: MTLBuffer
    let normals: MTLBuffer
  }
  private struct Frame {
    let sequence: UInt64
    let buffers: [Buffers]
  }
  private var frames: [UUID: Frame] = [:]
  private var mesh = VisionHandMesh()
  private var indices: MTLBuffer?

  func draw(_ previews: RemoteSpatialPreviews, modelMatrix: simd_float4x4,
            encoder: MTLRenderCommandEncoder) {
    guard !previews.participants.isEmpty else {
      frames.removeAll()
      return
    }
    let now = ProcessInfo.processInfo.systemUptime
    frames = frames.filter { id, _ in
      guard let preview = previews.participants[id] else { return false }
      return preview.expiresAt > now && !preview.hands.isEmpty
    }
    for (id, preview) in previews.participants where preview.expiresAt > now && !preview.hands.isEmpty {
      if frames[id]?.sequence != preview.sequence {
        let buffers = preview.hands.compactMap { pose -> Buffers? in
          guard mesh.update(pose) else { return nil }
          let size = mesh.positions.count * MemoryLayout<SIMD3<Float>>.stride
          guard let vertices = encoder.device.makeBuffer(bytes: mesh.positions, length: size),
                let normals = encoder.device.makeBuffer(bytes: mesh.normals, length: size) else { return nil }
          return Buffers(vertices: vertices, normals: normals)
        }
        frames[id] = Frame(sequence: preview.sequence, buffers: buffers)
      }
      guard let frame = frames[id], !frame.buffers.isEmpty else { continue }
      if indices == nil {
        indices = encoder.device.makeBuffer(bytes: mesh.indices,
          length: mesh.indices.count * MemoryLayout<UInt16>.stride)
      }
      guard let indices else { return }
      var transform = modelMatrix * preview.modelFromMeters
      encoder.setVertexBytes(&transform, length: MemoryLayout<simd_float4x4>.stride, index: 21)
      encoder.setVolumeMarkerStyle(color: Self.participantColor(for: id))
      for buffers in frame.buffers {
        encoder.setVertexBuffer(buffers.vertices, offset: 0, index: VertexBufferIndex.meshPositions.rawValue)
        encoder.setVertexBuffer(buffers.normals, offset: 0, index: 24)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indices.count,
          indexType: .uint16, indexBuffer: indices, indexBufferOffset: 0)
      }
    }
  }

  static func participantColor(for participantID: UUID) -> SIMD4<Float> {
    var hash: UInt32 = 2_166_136_261
    withUnsafeBytes(of: participantID.uuid) { bytes in
      for byte in bytes {
        hash = (hash ^ UInt32(byte)) &* 16_777_619
      }
    }

    let hue = Float(hash % 360) / 360
    let sector = hue * 6
    let index = Int(floor(sector)) % 6
    let fraction = sector - floor(sector)
    let saturation: Float = 0.72
    let minimum = 1 - saturation
    let rising = minimum + saturation * fraction
    let falling = 1 - saturation * fraction
    let rgb: SIMD3<Float>
    switch index {
      case 0: rgb = SIMD3<Float>(1, rising, minimum)
      case 1: rgb = SIMD3<Float>(falling, 1, minimum)
      case 2: rgb = SIMD3<Float>(minimum, 1, rising)
      case 3: rgb = SIMD3<Float>(minimum, falling, 1)
      case 4: rgb = SIMD3<Float>(rising, minimum, 1)
      default: rgb = SIMD3<Float>(1, minimum, falling)
    }
    return SIMD4<Float>(rgb, 1)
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
