import Foundation
import Metal
import simd

enum VisionHandMeshTests {
  private static func pose(_ side: VisionHandPose.Side, pinch: Bool = false,
                           offset: SIMD3<Float> = .zero) -> VisionHandPose {
    func p(_ x: Float, _ y: Float, _ z: Float = 0) -> SIMD3<Float> {
      SIMD3((side == .left ? -1 : 1) * (80 + x), y, z) * 0.001 + offset
    }
    return VisionHandPose(side: side, wrist: p(0, -85),
      thumb: pinch
        ? .init(p(-22, -61), p(-42, -39, -18), p(-47, -19, -36), p(-41, 3, -55))
        : .init(p(-22, -61), p(-40, -41), p(-53, -20), p(-67, 1)),
      index: pinch
        ? .init(p(-29, 0), p(-32, 33, -19), p(-36, 24, -45), p(-41, 3, -55))
        : .init(p(-29, 0), p(-35, 38), p(-39, 62), p(-42, 82)),
      middle: .init(p(-9, 3), p(-10, 48), p(-10, 75), p(-11, 94)),
      ring: .init(p(11, 0), p(14, 42), p(16, 68), p(19, 86)),
      little: .init(p(29, -9), p(37, 23), p(42, 42), p(46, 60)))
  }

  private static func checkProximity(left: VisionHandPose, right: VisionHandPose) {
    let renderer = VisionHandMeshRenderer()
    // Rotated 90 degrees about Z: world half-extents are 2, 6 and 3 cm.
    let extent = SIMD3<Float>(0.6, 0.1, 0.2)
    func nearby(_ hands: [VisionHandPose], above tip: SIMD3<Float>, gap: Float) -> [VisionHandPose.Side] {
      let center = tip + SIMD3<Float>(0, 0.06 + gap, 0)
      let model = simd_float4x4([0, 0.2, 0, 0], [-0.4, 0, 0, 0], [0, 0, 0.3, 0], SIMD4(center, 1))
      let batch = renderer.prepare(hands, modelMatrix: model, extent: extent, mixedImmersion: true)
      precondition(batch.maskOnly && batch.poses.count == hands.count)
      return batch.nearby.map(\.side)
    }
    let both = [left, right]
    let tip = left.middle.tip
    precondition(nearby(both, above: tip, gap: 0.11).isEmpty)
    precondition(nearby(both, above: tip, gap: 0.095) == [.left])
    precondition(nearby(both, above: tip, gap: 0.12) == [.left])
    precondition(nearby(both, above: tip, gap: 0.135).isEmpty)
    precondition(nearby(both, above: right.middle.tip, gap: 0.09) == [.right])
    precondition(nearby([], above: right.middle.tip, gap: 0).isEmpty)
    precondition(nearby(both, above: right.middle.tip, gap: 0.11).isEmpty)
    precondition(nearby(both, above: tip, gap: -0.02) == [.left])
    precondition(renderer.prepare(both, modelMatrix: matrix_identity_float4x4,
                                 extent: SIMD3(repeating: 1), mixedImmersion: true).nearby.count == 2)
    precondition(renderer.prepare(both, modelMatrix: matrix_identity_float4x4,
                                 extent: .zero, mixedImmersion: true).isEmpty)
  }

  private static func checkSpatialPreviews(left: VisionHandPose, right: VisionHandPose) throws {
    let both = [left, right]
    let controllers = [VolumeMarkerPoint(position: [0.1, 0.2, 0.3], radius: 0.003),
                       VolumeMarkerPoint(position: [0.4, 0.3, 0.2], radius: 0.004)]
    let pen = VolumeMarkerPoint(position: [0.5, 0.3, 0.1], radius: 0.002)
    let combined = SpatialPreviewSample(hands: both, controllers: controllers, stylus: pen,
                                        toolColor: [0.2, 0.6, 0.8, 1])
    let toolsOnly = combined.permitted(sharing: true, trackHands: false)
    precondition(toolsOnly.hands.isEmpty && toolsOnly.controllers == controllers && toolsOnly.stylus == pen)
    let disabled = combined.permitted(sharing: false, trackHands: true)
    precondition(disabled.isEmpty)
    var throttle = SpatialPreviewThrottle()
    precondition(!throttle.shouldSend(disabled, at: 1))
    precondition(throttle.shouldSend(combined, at: 1.01))
    precondition(!throttle.shouldSend(toolsOnly, at: 1.02))
    precondition(throttle.shouldSend(disabled, at: 1.03))
    precondition(!throttle.shouldSend(disabled, at: 1.04))
    precondition(throttle.shouldSend(toolsOnly, at: 1.05))
    precondition(throttle.shouldSend(combined, at: 1.11))

    let version = BorgVRSharePlayStateVersion()
    let sender = simd_float4x4([0, 0.3, 0, 0], [-0.5, 0, 0, 0], [0, 0, 0.4, 0], [0.2, 0.1, -0.5, 1])
    let receiver = simd_float4x4([0.6, 0, 0, 0], [0, 0.7, 0, 0], [0, 0, 0.8, 0], [-0.1, 0.1, 0, 1])
    let message = SpatialPreviewMessage(sample: combined, modelMatrix: sender, version: version, sequence: 10)
    let bytes = try PropertyListEncoder().encode(message)
    let decoded = try PropertyListDecoder().decode(SpatialPreviewMessage.self, from: bytes)
    precondition(decoded.version == version && decoded.left?.count == 252 && decoded.right?.count == 252)
    precondition(decoded.controllers == controllers && decoded.stylus == pen)
    let alice = UUID(), bob = UUID()
    var remote = RemoteSpatialPreviews()
    remote.receive(decoded, from: alice, now: 10)
    remote.receive(decoded, from: bob, now: 10)
    let preview = remote.participants[alice]!
    precondition(preview.hands.count == 2 && preview.expiresAt == 10.35)
    precondition(preview.tools.map(\.point) == controllers + [pen])
    precondition(preview.tools.allSatisfy { $0.color == combined.toolColor })
    precondition(remote.activeTools(now: 10.1).count == 6)
    precondition(remote.activeTools(now: 10.36).isEmpty)
    for (original, received) in zip(both, preview.hands) {
      precondition(original.side == received.side)
      let point = receiver * preview.modelFromMeters * SIMD4(received.index.tip, 1)
      let target = receiver * sender.inverse * SIMD4(original.index.tip, 1)
      precondition(distance(point, target) < 0.00001)
      var mesh = VisionHandMesh()
      precondition(mesh.update(received))
    }
    // Drop packet 11, then deliver a stale snapshot after switching to the stylus.
    let penOnly = SpatialPreviewMessage(sample: .init(stylus: pen), modelMatrix: sender,
                                        version: version, sequence: 12)
    remote.receive(penOnly, from: alice, now: 10.1)
    remote.receive(decoded, from: alice, now: 10.11)
    precondition(remote.participants[alice]?.hands.isEmpty == true && remote.participants[bob]?.hands.count == 2)
    precondition(remote.participants[alice]?.tools.map(\.point) == [pen])
    let invalid = SpatialPreviewSample(hands: both, stylus: VolumeMarkerPoint(position: .zero, radius: .nan))
    remote.receive(.init(sample: invalid, modelMatrix: sender, version: version, sequence: 13),
                   from: alice, now: 10.12)
    precondition(remote.participants[alice]?.sequence == 12)
    let stop = SpatialPreviewMessage(sample: disabled, modelMatrix: sender, version: version, sequence: 14)
    remote.receive(stop, from: alice, now: 10.15)
    remote.receive(penOnly, from: alice, now: 10.16)
    precondition(remote.participants[alice]?.tools.isEmpty == true)
    precondition(remote.activeTools(now: 10.2).count == 3)
    remote.retainParticipants([alice])
    precondition(remote.participants[bob] == nil && remote.activeTools(now: 10.2).isEmpty)
    print("SharePlay preview passed: \(bytes.count) bytes for two hands, two controllers and one stylus in a binary plist")
  }

  static func run(device: MTLDevice, queue: MTLCommandQueue, library: MTLLibrary) throws {
    let preference = HandDisplayMode.defaultMode
    precondition(preference == .mesh)
    precondition(preference.usesSystemHands(trackingActive: false))
    precondition(!preference.usesSystemHands(trackingActive: true))
    for active in [false, true] {
      precondition(HandDisplayMode.system.usesSystemHands(trackingActive: active))
      precondition(!HandDisplayMode.hidden.usesSystemHands(trackingActive: active))
    }
    let left = pose(.left)
    let right = pose(.right, pinch: true)
    try checkSpatialPreviews(left: left, right: right)
    checkProximity(left: left, right: right)
    var mesh = VisionHandMesh()
    precondition(mesh.update(left))
    let topology = mesh.indices
    precondition(!topology.isEmpty && topology.count % 3 == 0)
    for hand in [left, right, pose(.right)] {
      precondition(mesh.update(hand))
      precondition(mesh.indices == topology && topology.allSatisfy { Int($0) < mesh.positions.count })
      precondition(mesh.positions.count == mesh.normals.count)
      precondition(mesh.positions.allSatisfy { length($0).isFinite })
      precondition(mesh.normals.allSatisfy { abs(length($0) - 1) < 0.0001 })
      for finger in [hand.thumb, hand.index, hand.middle, hand.ring, hand.little] {
        precondition(mesh.positions.contains(finger.tip))
      }
    }
    let invalid = VisionHandPose(side: .left, wrist: left.wrist, thumb: left.thumb,
      index: left.index, middle: left.middle, ring: left.ring, little: left.index)
    precondition(!mesh.update(invalid) && mesh.positions.isEmpty)

    // Render both hands together through the real marker shader. A shared, overwritten
    // vertex range would leave one side blank despite two successful draw calls.
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "vertexShaderVolumeMarker")
    descriptor.fragmentFunction = library.makeFunction(name: "fragmentShaderVolumeMarker")
    descriptor.colorAttachments[0].pixelFormat = .rgba8Unorm
    descriptor.colorAttachments[0].isBlendingEnabled = true
    descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
    descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
    descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
    descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
    descriptor.depthAttachmentPixelFormat = .depth32Float
    let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    let depth = MTLDepthStencilDescriptor()
    depth.depthCompareFunction = .greater
    depth.isDepthWriteEnabled = true
    let state = device.makeDepthStencilState(descriptor: depth)!
    let w = 960, h = 660
    let texture = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm,
      width: w, height: h, mipmapped: false)
    texture.usage = .renderTarget
    texture.storageMode = .shared
    let color = device.makeTexture(descriptor: texture)!
    texture.pixelFormat = .depth32Float
    texture.storageMode = .private
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = color
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
    let depthTexture = device.makeTexture(descriptor: texture)!
    let depthRow = device.makeBuffer(length: w * 4, options: .storageModeShared)!
    pass.depthAttachment.texture = depthTexture
    pass.depthAttachment.loadAction = .clear
    pass.depthAttachment.storeAction = .store
    pass.depthAttachment.clearDepth = 0
    var mvp = simd_float4x4(diagonal: [6.25, 6000 / Float(h), 1.5, 1])
    mvp.columns.3.z = 0.5
    var eye = SIMD3<Float>(0, 0, 0.5)
    let renderer = VisionHandMeshRenderer()
    enum Appearance { case mesh, mask, hidden }
    let inFrontOfLeft = pose(.right, offset: [-0.16, 0, 0.22])
    let cases: [([VisionHandPose], SIMD3<Float>, Bool, Appearance, Appearance)] = [
      ([left, right], .zero, true, .mask, .mask),
      ([left, right], [-0.16, 0, 0], true, .mask, .mask),
      ([left, right], [0.16, 0, 0], true, .mask, .mask),
      ([left, inFrontOfLeft], [-0.08, 0, 0], true, .mask, .hidden),
      ([left, right], [0, 0, -0.5], true, .mask, .mask),
      ([left, right], [0, 0, -0.5], false, .hidden, .hidden),
      ([left, right], .zero, false, .mesh, .mesh),
      ([right], .zero, false, .hidden, .mesh),
      ([invalid], .zero, true, .hidden, .hidden),
      ([], .zero, true, .hidden, .hidden)
    ]
    for (hands, center, mixed, expectedLeft, expectedRight) in cases {
      var model = matrix_identity_float4x4
      model.columns.3 = SIMD4(center, 1)
      // Centered cases enclose both palms; the other cases put one or both hands outside.
      let extent = center == .zero ? SIMD3<Float>(repeating: 0.4) : [0.03, 0.08, 0.04]
      let batch = renderer.prepare(hands, modelMatrix: model, extent: extent, mixedImmersion: mixed)
      let command = queue.makeCommandBuffer()!
      let encoder = command.makeRenderCommandEncoder(descriptor: pass)!
      encoder.setRenderPipelineState(pipeline)
      encoder.setDepthStencilState(state)
      encoder.setCullMode(.back)
      encoder.setFrontFacing(.counterClockwise)
      encoder.setVertexBytes(&mvp, length: MemoryLayout.size(ofValue: mvp), index: 20)
      encoder.setVertexBytes(&eye, length: MemoryLayout.size(ofValue: eye), index: 22)
      renderer.draw(batch, encoder: encoder)
      encoder.endEncoding()
      let row = h / 2 + 120
      let blit = command.makeBlitCommandEncoder()!
      blit.copy(from: depthTexture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: row, z: 0),
                sourceSize: MTLSize(width: w, height: 1, depth: 1), to: depthRow,
                destinationOffset: 0, destinationBytesPerRow: w * 4, destinationBytesPerImage: w * 4)
      blit.endEncoding()
      command.commit()
      command.waitUntilCompleted()
      if let error = command.error { throw error }
      var pixels = [UInt8](repeating: 0, count: w*h*4)
      color.getBytes(&pixels, bytesPerRow: w*4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
      for (x, expected) in [(240, expectedLeft), (720, expectedRight)] {
        let offset = (row*w + x)*4
        let handDepth = depthRow.contents().load(fromByteOffset: x * 4, as: Float.self)
        precondition((handDepth > 0) == (expected != .hidden), "Unexpected depth at \(x) for \(center)")
        if expected == .mesh {
          precondition(pixels[offset + 3] == 255)
          precondition(pixels[offset] > 160, "Palm normal faces away from the viewer")
          precondition(pixels[offset] > pixels[offset + 1] && pixels[offset + 1] > pixels[offset + 2])
        } else {
          precondition(pixels[offset..<(offset + 4)].allSatisfy { $0 == 0 },
                       "Expected clear color at \(x) for \(center), got \(pixels[offset..<(offset + 4)])")
        }
      }
      // The left index is extended, the right one is folded back to touch the thumb.
      if expectedLeft == .mesh && expectedRight == .mesh {
        precondition(pixels[(150*w + 357)*4 + 3] != 0)
        precondition(pixels[(150*w + 603)*4 + 3] == 0)
      }
    }
    let peer = UUID()
    let sharedRenderer = SharedHandMeshRenderer()
    var remote = RemoteSpatialPreviews()
    let version = BorgVRSharePlayStateVersion()
    for expired in [false, true] {
      let message = SpatialPreviewMessage(sample: .init(hands: [left, right]), modelMatrix: matrix_identity_float4x4,
                                          version: version, sequence: expired ? 2 : 1)
      remote.receive(message, from: peer, now: ProcessInfo.processInfo.systemUptime - (expired ? 1 : 0))
      let command = queue.makeCommandBuffer()!
      let encoder = command.makeRenderCommandEncoder(descriptor: pass)!
      encoder.setRenderPipelineState(pipeline)
      encoder.setDepthStencilState(state)
      encoder.setCullMode(.back)
      encoder.setFrontFacing(.counterClockwise)
      encoder.setVertexBytes(&mvp, length: MemoryLayout.size(ofValue: mvp), index: 20)
      encoder.setVertexBytes(&eye, length: MemoryLayout.size(ofValue: eye), index: 22)
      sharedRenderer.draw(remote, modelMatrix: matrix_identity_float4x4, encoder: encoder)
      encoder.endEncoding()
      command.commit()
      command.waitUntilCompleted()
      if let error = command.error { throw error }
      for x in [240, 720] {
        var pixel = SIMD4<UInt8>.zero
        color.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(x, h/2 + 120, 1, 1), mipmapLevel: 0)
        precondition((pixel.w > 0) != expired)
      }
    }
    print("Hand meshes passed: passthrough inside and outside the volume, full immersion and remote previews")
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
