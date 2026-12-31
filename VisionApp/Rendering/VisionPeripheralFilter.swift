import Foundation
import Metal

/// Filter the two physical eye rasters directly, without a second full-size intermediate.
final class VisionPeripheralFilter {
  private let composite: MTLRenderPipelineState

  init(device: MTLDevice, library: MTLLibrary, descriptor: MTLRenderPipelineDescriptor) throws {
    descriptor.fragmentFunction = library.makeFunction(name: "fragmentPeripheralFilter")
    composite = try device.makeRenderPipelineState(descriptor: descriptor)
  }

  /// Leave the final encoder open for overlays with the original depth attachments.
  func encode(command: MTLCommandBuffer, pass: MTLRenderPassDescriptor, source: MTLTexture,
              viewports: [MTLViewport], parameters: MTLBuffer,
              configureViews: (MTLRenderCommandEncoder) -> Void) -> MTLRenderCommandEncoder? {
    guard let map = pass.rasterizationRateMap, viewports.count <= map.layerCount else { return nil }
    // The allocation can be larger than the current raster while render quality changes.
    let bounds = viewports.enumerated().map { eye, viewport in
      func physical(_ x: Double, _ y: Double) -> MTLCoordinate2D {
        map.physicalCoordinates(screenCoordinates: .init(x: Float(x), y: Float(y)), layer: eye)
      }
      let low = physical(viewport.originX, viewport.originY)
      let high = physical(viewport.originX + viewport.width, viewport.originY + viewport.height)
      return SIMD4(low.x.rounded() + 0.5, low.y.rounded() + 0.5,
                   high.x.rounded() - 0.5, high.y.rounded() - 0.5)
    }
    guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
    encoder.label = "Peripheral Gaussian and overlays"
    encoder.setRenderPipelineState(composite)
    configureViews(encoder)
    encoder.setCullMode(.none)
    encoder.setFragmentTexture(source, index: 0)
    encoder.setFragmentBytes(bounds, length: bounds.count * MemoryLayout<SIMD4<Float>>.stride, index: 0)
    encoder.setFragmentBuffer(parameters, offset: 0, index: FragmentBufferIndex.rateMap.rawValue)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    return encoder
  }
}
