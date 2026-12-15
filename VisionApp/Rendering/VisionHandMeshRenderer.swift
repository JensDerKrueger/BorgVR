import Metal
import simd

final class VisionHandMeshRenderer {
  struct Batch {
    let poses: [VisionHandPose]
    let maskOnly: Bool
    let nearby: [VisionHandPose]
    var isEmpty: Bool { poses.isEmpty }
  }

  private var handMesh = VisionHandMesh()
  private var handVertices: MTLBuffer?
  private var handIndices: MTLBuffer?
  private var nearSides: Set<VisionHandPose.Side> = []

  func prepare(_ poses: [VisionHandPose], modelMatrix: simd_float4x4,
               extent: SIMD3<Float>, mixedImmersion: Bool) -> Batch {
    var nearby: [VisionHandPose] = []
    let x = simd_make_float3(modelMatrix.columns.0)
    let y = simd_make_float3(modelMatrix.columns.1)
    let z = simd_make_float3(modelMatrix.columns.2)
    let scale = SIMD3(length(x), length(y), length(z))
    let halfSize = extent * scale * 0.5
    guard !poses.isEmpty, halfSize.min() > 0, length_squared(halfSize).isFinite else {
      nearSides.removeAll()
      return Batch(poses: [], maskOnly: mixedImmersion, nearby: [])
    }

    // Rotate into the box axes without undoing scale: distances stay in tracking-space meters.
    let boxAxes = simd_float3x3(x / scale.x, y / scale.y, z / scale.z).transpose
    let center = simd_make_float3(modelMatrix.columns.3)
    for hand in poses {
      let radius: Float = nearSides.contains(hand.side) ? 0.13 : 0.10
      func near(_ point: SIMD3<Float>) -> Bool {
        let outside = simd_max(abs(boxAxes * (point - center)) - halfSize, .zero)
        return length_squared(outside) <= radius * radius
      }
      func fingerNear(_ finger: VisionHandPose.Finger) -> Bool {
        near(finger.tip) || near(finger.distal) || near(finger.proximal) || near(finger.knuckle)
      }
      if fingerNear(hand.index) || fingerNear(hand.thumb) || fingerNear(hand.middle)
        || fingerNear(hand.ring) || fingerNear(hand.little) || near(hand.wrist)
        || near((hand.wrist + hand.middle.knuckle) * 0.5) {
        nearby.append(hand)
      }
    }
    nearSides = Set(nearby.map(\.side))
    // Passthrough uses every tracked hand. Only nearby hands are shared or drawn in full immersion.
    return Batch(poses: mixedImmersion ? poses : nearby, maskOnly: mixedImmersion, nearby: nearby)
  }

  /// Draw in tracking space, using the same view matrices and depth target as markers.
  /// The renderer waits for completion before recycling this buffer next frame.
  func draw(_ batch: Batch, encoder: MTLRenderCommandEncoder) {
    guard !batch.isEmpty else { return }
    encoder.pushDebugGroup("Tracked Hands")
    defer { encoder.popDebugGroup() }
    var identity = matrix_identity_float4x4
    encoder.setVertexBytes(&identity, length: MemoryLayout<simd_float4x4>.stride, index: 21)
    // Draw before colored geometry so zero alpha leaves the camera visible up to the hand depth.
    let device = encoder.device
    encoder.setVolumeMarkerStyle(color: batch.maskOnly ? .zero : [0.90, 0.64, 0.51, 1])
    for pose in batch.poses {
      guard handMesh.update(pose) else { continue }
      let bytes = handMesh.positions.count * MemoryLayout<SIMD3<Float>>.stride
      let stride = (bytes + 255) & ~255
      if handVertices == nil {
        handVertices = device.makeBuffer(length: stride * 4, options: .storageModeShared)
        handVertices?.label = "Hand positions and normals"
      }
      if handIndices == nil {
        handIndices = device.makeBuffer(bytes: handMesh.indices,
          length: handMesh.indices.count * MemoryLayout<UInt16>.stride, options: .storageModeShared)
        handIndices?.label = "Hand triangles"
      }
      guard let handVertices, let handIndices else { return }
      let offset = pose.side == .left ? 0 : 2 * stride
      handVertices.contents().advanced(by: offset).copyMemory(from: handMesh.positions, byteCount: bytes)
      handVertices.contents().advanced(by: offset + stride).copyMemory(from: handMesh.normals, byteCount: bytes)
      encoder.setVertexBuffer(handVertices, offset: offset, index: VertexBufferIndex.meshPositions.rawValue)
      encoder.setVertexBuffer(handVertices, offset: offset + stride, index: 24)
      encoder.drawIndexedPrimitives(type: .triangle, indexCount: handMesh.indices.count,
        indexType: .uint16, indexBuffer: handIndices, indexBufferOffset: 0)
    }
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
