import Metal
import simd

extension VolumeMeasurementKind {
  var surfaceCoverage: Float {
    switch self {
    case .length: 0
    case .area: 22.0 / 64
    case .volume: 15.0 / 64
    }
  }
}

struct MeasurementSurfaceGPUMesh {
  let positionBuffer: MTLBuffer
  let normalBuffer: MTLBuffer
  let vertexCount: Int
}

final class BlueNoiseTexture {
  private var noise: MTLTexture?

  func texture(device: MTLDevice) -> MTLTexture? {
    if noise == nil {
      let size = 128
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .r8Unorm, width: size, height: size, mipmapped: false
      )
      descriptor.usage = .shaderRead
      descriptor.storageMode = .shared
      guard let url = Bundle.main.url(forResource: "BlueNoise128", withExtension: "raw"),
            let data = try? Data(contentsOf: url), data.count == size * size,
            let texture = device.makeTexture(descriptor: descriptor) else {
        assertionFailure("Unable to load the blue-noise texture.")
        return nil
      }
      texture.label = "Blue Noise"
      data.withUnsafeBytes { bytes in
        texture.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0,
                        withBytes: bytes.baseAddress!, bytesPerRow: size)
      }
      noise = texture
    }
    return noise
  }
}

final class MeasurementSurfaceMeshCache {
  private struct Entry {
    let revision: UUID
    let coordinateScale: SIMD3<Float>
    let mesh: MeasurementSurfaceGPUMesh
  }

  private var entries: [UUID: Entry] = [:]

  func mesh(
    for measurement: VolumeMeasurement,
    coordinateScale: SIMD3<Float>,
    device: MTLDevice
  ) -> MeasurementSurfaceGPUMesh? {
    guard Self.isFinite(coordinateScale) else {
      entries.removeValue(forKey: measurement.id)
      return nil
    }
    if let entry = entries[measurement.id],
       entry.revision == measurement.geometryRevision,
       entry.coordinateScale == coordinateScale {
      return entry.mesh
    }

    let triangleVertices = measurement.geometry.triangleVertices
    guard triangleVertices.count >= 3 else {
      entries.removeValue(forKey: measurement.id)
      return nil
    }

    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    positions.reserveCapacity(triangleVertices.count)
    normals.reserveCapacity(triangleVertices.count)
    for offset in stride(from: 0, to: triangleVertices.count - 2, by: 3) {
      guard Self.isFinite(triangleVertices[offset]),
            Self.isFinite(triangleVertices[offset + 1]),
            Self.isFinite(triangleVertices[offset + 2]) else { continue }
      let a = (triangleVertices[offset] - SIMD3<Float>(repeating: 0.5)) * coordinateScale
      let b = (triangleVertices[offset + 1] - SIMD3<Float>(repeating: 0.5)) * coordinateScale
      let c = (triangleVertices[offset + 2] - SIMD3<Float>(repeating: 0.5)) * coordinateScale
      guard Self.isFinite(a), Self.isFinite(b), Self.isFinite(c) else { continue }
      let cross = simd_cross(b - a, c - a)
      let lengthSquared = simd_length_squared(cross)
      guard lengthSquared.isFinite, lengthSquared > 1e-16 else { continue }
      let normal = cross / sqrt(lengthSquared)
      guard Self.isFinite(normal) else { continue }
      positions += [a, b, c]
      normals += [normal, normal, normal]
    }
    guard !positions.isEmpty,
          let positionBuffer = device.makeBuffer(
            bytes: positions,
            length: MemoryLayout<SIMD3<Float>>.stride * positions.count,
            options: .storageModeShared
          ),
          let normalBuffer = device.makeBuffer(
            bytes: normals,
            length: MemoryLayout<SIMD3<Float>>.stride * normals.count,
            options: .storageModeShared
          ) else { return nil }
    positionBuffer.label = "Measurement Surface Positions"
    normalBuffer.label = "Measurement Surface Normals"
    let mesh = MeasurementSurfaceGPUMesh(
      positionBuffer: positionBuffer,
      normalBuffer: normalBuffer,
      vertexCount: positions.count
    )
    entries[measurement.id] = Entry(
      revision: measurement.geometryRevision,
      coordinateScale: coordinateScale,
      mesh: mesh
    )
    return mesh
  }

  func retainOnly(measurementIDs: Set<UUID>) {
    entries = entries.filter { measurementIDs.contains($0.key) }
  }

  private static func isFinite(_ value: SIMD3<Float>) -> Bool {
    value.x.isFinite && value.y.isFinite && value.z.isFinite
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
