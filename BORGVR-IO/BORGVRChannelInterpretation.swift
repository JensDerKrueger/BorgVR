/// Voxel channels are independent scalars unless the file explicitly declares color data.
/// RGB/RGBA colors are stored without premultiplication by alpha.
public enum BORGVRChannelInterpretation: UInt8, Codable, Sendable {
  case independentChannels = 0
  case rgb = 1
  case rgba = 2
  case rgbASTC4x4 = 3
  case rgbaASTC4x4 = 4
  case rgbASTC8x8 = 5
  case rgbaASTC8x8 = 6

  var colorInterpretation: Self {
    switch self {
      case .rgbASTC4x4, .rgbASTC8x8: .rgb
      case .rgbaASTC4x4, .rgbaASTC8x8: .rgba
      default: self
    }
  }

  var astcBlockSize: Int {
    switch self {
      case .rgbASTC4x4, .rgbaASTC4x4: 4
      case .rgbASTC8x8, .rgbaASTC8x8: 8
      default: 0
    }
  }

  func withASTC(blockSize: Int) -> Self {
    guard colorInterpretation != .independentChannels else { return self }
    if blockSize == 4 { return colorInterpretation == .rgb ? .rgbASTC4x4 : .rgbaASTC4x4 }
    if blockSize == 8 { return colorInterpretation == .rgb ? .rgbASTC8x8 : .rgbaASTC8x8 }
    return colorInterpretation
  }

  func rangeCount(componentCount: Int) -> Int {
    switch self {
      case .independentChannels: componentCount
      case .rgb, .rgbASTC4x4, .rgbASTC8x8: 0
      case .rgba, .rgbaASTC4x4, .rgbaASTC8x8: 1
    }
  }

  /// Stored ranges describe alpha for RGBA, not its three color components.
  func rangeChannels(componentCount: Int) -> [Int] {
    switch self {
      case .independentChannels: Array(0..<componentCount)
      case .rgb, .rgbASTC4x4, .rgbASTC8x8: []
      case .rgba, .rgbaASTC4x4, .rgbaASTC8x8: [3]
    }
  }

  var name: String {
    switch self {
      case .independentChannels: "independentChannels"
      case .rgb: "rgb"
      case .rgba: "rgba"
      case .rgbASTC4x4: "rgbASTC4x4"
      case .rgbaASTC4x4: "rgbaASTC4x4"
      case .rgbASTC8x8: "rgbASTC8x8"
      case .rgbaASTC8x8: "rgbaASTC8x8"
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
