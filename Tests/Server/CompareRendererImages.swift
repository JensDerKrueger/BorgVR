import Foundation
import CoreGraphics
import ImageIO

// Compare the same GSC captures after decoding to premultiplied sRGB, not PNG file bytes.
func pixels(_ url: URL) throws -> (width: Int, height: Int, bytes: [UInt8]) {
  guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
  }
  let w = image.width, h = image.height
  var bytes = [UInt8](repeating: 0, count: w * h * 4)
  try bytes.withUnsafeMutableBytes { p in
    let flags = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8,
                              bytesPerRow: 4 * w, space: space, bitmapInfo: flags) else {
      throw CocoaError(.fileReadUnknown)
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
  }
  return (w, h, bytes)
}

guard CommandLine.arguments.count == 4 else {
  print("Usage: compare renderer-comparison.gsc metal-directory vulkan-directory")
  exit(2)
}
let script = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
let dirs = CommandLine.arguments.suffix(2).map { URL(fileURLWithPath: $0, isDirectory: true) }
let names = script.split(whereSeparator: \.isNewline).compactMap { line -> String? in
  let fields = line.split(whereSeparator: \.isWhitespace)
  guard fields.count >= 2 else { return nil }
  let path: Substring
  if fields[0] == "screenshot" { path = fields[1] }
  else if fields[0] == "savecapture", fields.count == 3 { path = fields[2] }
  else { return nil }
  return String(path).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
}
guard !names.isEmpty else { print("No screenshots in GSC"); exit(2) }
print("file,metal_pixels,vulkan_pixels,mask_iou,foreground_rgb_mae")
var failed = false
for name in names {
  let a = try pixels(dirs[0].appendingPathComponent(name))
  let b = try pixels(dirs[1].appendingPathComponent(name))
  guard a.width == b.width && a.height == b.height else {
    print("Different dimensions: \(name)"); exit(1)
  }
  var left = 0, right = 0, both = 0, error = 0
  for i in stride(from: 0, to: a.bytes.count, by: 4) {
    let x = a.bytes[i+3] >= 128, y = b.bytes[i+3] >= 128
    if x { left += 1 }
    if y { right += 1 }
    if x && y { both += 1 }
    if x || y {
      for c in i..<(i+3) { error += abs(Int(a.bytes[c]) - Int(b.bytes[c])) }
    }
  }
  guard min(left, right) > 0 else { print("Empty foreground: \(name)"); exit(1) }
  let union = Double(left + right - both)
  let iou = Double(both) / union, mae = Double(error) / (3 * union)
  print(name, left, right, iou, mae, separator: ",")
  if iou < 0.97 || mae > 5 { failed = true }
}
if failed { exit(1) }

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
