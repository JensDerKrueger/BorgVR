import Foundation

// Single-brick phantoms for renderer-comparison.gsc. Use the actual Swift file writer and ASTC encoder.
@main
struct RenderFixtures {
  static func main() throws {
    let n = 64
    var scalar = [UInt8](), color = [UInt8]()
    for z in 0..<n {
      for y in 0..<n {
        for x in 0..<n {
          func density(_ cx: Int, _ cy: Int) -> UInt8 {
            let dx = x - cx, dy = y - cy, dz = z - n / 2
            return UInt8(clamping: 255 - (dx*dx + dy*dy + dz*dz) / 2)
          }
          let a = density(23, 28), b = density(40, 35)
          scalar += [a, b]
          color += [a, UInt8(y * 4), b, max(a, b)]
        }
      }
    }
    for (index, format) in [BORGVRChannelInterpretation.independentChannels, .rgba, .rgbaASTC4x4, .rgbaASTC8x8].enumerated() {
      let count = index == 0 ? 2 : 4
      let info = BORGVRMetaData(width: n, height: n, depth: n, componentCount: count, bytePerComponent: 1,
        voxelSpacingX: 0.001, voxelSpacingY: 0.001, voxelSpacingZ: 0.001, brickSize: n, overlap: 0,
        minValue: 0, maxValue: 255, compression: false, datasetDescription: "Comparison \(index)", metaDescription: "")
      info.uniqueID = "0A000000-0000-4000-8000-00000000000\(index + 1)"
      try info.setChannelInterpretation(format)
      var payload = index == 0 ? scalar : color
      if format.astcBlockSize != 0 {
        payload = color.withUnsafeBufferPointer {
          BorgVRASTCCodec.encode($0.baseAddress!, brickSize: n, components: count, blockSize: format.astcBlockSize)
        }
      }
      info.append(offset: 8, size: payload.count, componentRanges: info.componentRanges)
      let path = info.uniqueID + ".data"
      var output = withUnsafeBytes(of: UInt64(8 + payload.count).littleEndian) { Data($0) }
      output.append(contentsOf: payload)
      try output.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
      try info.save(filename: path)
    }
    // BVRMESH1 v2: a colored quad with per-vertex RGB and no texture.
    let id = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    var mesh = Data("BVRMESH1".utf8)
    func put<T>(_ value: T) { withUnsafeBytes(of: value) { mesh.append(contentsOf: $0) } }
    put(UInt16(2)); put(UInt16(0)); put(id.uuid)
    put(UInt16(4)); put(UInt16(0)); mesh.append(contentsOf: "Quad".utf8)
    let r: Float = 1.5e-10
    for f: Float in [1,1,1,-r,-r,0,r,r,0] { put(f) }
    for n: UInt32 in [4,6,0,0] { put(n) }
    for y in [Float(0),1] {
      for x in [Float(0),1] {
        let vertex: [Float] = [(2*x-1)*r,(2*y-1)*r,0, 0,0,1, x,y, 1,x,y]
        for f in vertex { put(f) }
      }
    }
    for i: UInt32 in [0,1,3,3,2,0] { put(i) }
    let file = id.uuidString + ".mesh"
    try mesh.write(to: URL(fileURLWithPath: file), options: .withoutOverwriting)
    try FileManager.default.createDirectory(atPath: "Meshes", withIntermediateDirectories: true)
    try FileManager.default.copyItem(atPath: file, toPath: "Meshes/" + file)
  }
}

/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of Duisburg-Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of this
 software and associated documentation files (the "Software"), to deal in the Software
 without restriction, including without limitation the rights to use, copy, modify,
 merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
 permit persons to whom the Software is furnished to do so, subject to the following
 conditions:

 The above copyright notice and this permission notice shall be included in all copies or
 substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
 INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
 PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS
 BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
 OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
 IN THE SOFTWARE.
 */
