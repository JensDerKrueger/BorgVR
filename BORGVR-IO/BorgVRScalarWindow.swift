import Foundation

// Local immutable file only. Never share the live renderer's paging queue
// or a connection that has already entered GETBRICK mode.
enum BorgVRScalarWindow {
  enum ReadError: Error { case incompatible, changed, tooLarge }

  static func read(url: URL, dataset: String, dimensions: [Int], box: [Range<Int>],
                   cancelled: () throws -> Void = { try Task.checkCancellation() }) throws -> [UInt16] {
    try cancelled()
    let file = try BORGVRFileData(filename: url.path)
    let m = file.getMetadata()
    guard m.uniqueID == dataset, dimensions == [m.width, m.height, m.depth] else { throw ReadError.changed }
    guard m.componentType == .unsignedInteger, m.componentCount == 1, [1,2].contains(m.bytesPerComponent),
          m.brickSize > 2 * m.overlap, box.count == 3 else { throw ReadError.incompatible }
    var count = 1
    for d in 0..<3 {
      guard !box[d].isEmpty, box[d].lowerBound >= 0, box[d].upperBound <= dimensions[d],
            box[d].count <= 16_777_216 / count else { throw ReadError.tooLarge }
      count *= box[d].count
    }
    let stride = m.brickSize - 2 * m.overlap
    let bricks = box.map { ($0.lowerBound / stride)...(($0.upperBound - 1) / stride) }
    guard try m.fullBrickByteCount() <= 128 * 1024 * 1024,
          bricks.map(\.count).reduce(1, *) <= 8192 else { throw ReadError.tooLarge }
    var result = [UInt16](repeating: 0, count: count)
    let buffer = file.allocateBrickBuffer()
    defer { buffer.deallocate() }
    func span(_ d: Int, _ b: Int) -> Range<Int> {
      max(box[d].lowerBound, b * stride)..<min(box[d].upperBound, (b+1) * stride)
    }
    for bz in bricks[2] {
      for by in bricks[1] {
        for bx in bricks[0] {
          try cancelled()
          try file.getBrick(level: 0, x: bx, y: by, z: bz, outputBuffer: buffer)
          let xs = span(0,bx)
          for z in span(2,bz) {
            for y in span(1,by) {
              let row = (z - bz * stride + m.overlap) * m.brickSize + y - by * stride + m.overlap
              var src = (row * m.brickSize + xs.lowerBound - bx * stride + m.overlap) * m.bytesPerComponent
              let outRow = (z - box[2].lowerBound) * box[1].count + y - box[1].lowerBound
              var dst = outRow * box[0].count + xs.lowerBound - box[0].lowerBound
              for _ in xs {
                result[dst] = m.bytesPerComponent == 1 ? UInt16(buffer[src]) * 257
                  : UInt16(buffer[src]) | (UInt16(buffer[src+1]) << 8)
                src += m.bytesPerComponent
                dst += 1
              }
            }
          }
        }
      }
    }
    return result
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
