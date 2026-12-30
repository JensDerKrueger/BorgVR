import SwiftUI

/// Marginal distribution of the selected scalar channel, on the same value axis as the TF.
public struct TransferFunctionHistogram: Hashable {
  let heights: [Double]

  public init(counts: [UInt64]? = nil) {
    guard let counts else {
      heights = []
      return
    }
    // A large background peak should not hide less common structures.
    let peak = log1p(Double(max(1, counts.max() ?? 0)))
    heights = counts.map { log1p(Double($0)) / peak }
  }

  func draw(in context: GraphicsContext, rect: CGRect, color: Color) {
    guard heights.count > 1, rect.width > 0, rect.height > 0 else { return }
    let step = rect.width / CGFloat(heights.count - 1)
    var area = Path()
    area.move(to: CGPoint(x: rect.minX, y: rect.maxY))
    for (index, height) in heights.enumerated() {
      let center = rect.minX + CGFloat(index) * step
      let y = rect.maxY - CGFloat(height) * rect.height
      area.addLine(to: CGPoint(x: max(rect.minX, center - step / 2), y: y))
      area.addLine(to: CGPoint(x: min(rect.maxX, center + step / 2), y: y))
    }
    area.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
    area.closeSubpath()
    context.fill(area, with: .color(color.opacity(0.32)))
  }
}

struct TF1DCurves {
  let data: [SIMD4<UInt8>]
  var yScale: TF1DYScale = .linear

  /**
   Draws colored curves for each channel (red, green, blue, white) based on the
   transfer function data within the specified rectangle.

   - Parameters:
   - context: The GraphicsContext to draw in.
   - rect: The CGRect area where the curves will be drawn.
   */
  func drawCurves(in context: GraphicsContext, rect: CGRect, maxSampleCount: Int? = nil) {
    let width = rect.width
    let height = rect.height
    let count = data.count
    guard count > 1 else { return }

    let renderedSampleCount = min(count, max(maxSampleCount ?? count, 2))

    var redPath = Path()
    var greenPath = Path()
    var bluePath = Path()
    var whitePath = Path()

    let dashStyle: [CGFloat] = [3, 4]
    for renderedIndex in 0..<renderedSampleCount {
      let fraction = CGFloat(renderedIndex) / CGFloat(renderedSampleCount - 1)
      let dataIndex = min(Int((fraction * CGFloat(count - 1)).rounded()), count - 1)
      let x = fraction * width + rect.minX
      let values = data[dataIndex]

      func y(_ byte: UInt8) -> CGFloat {
        rect.maxY - CGFloat(yScale.height(for: Float(byte) / 255)) * height
      }
      let redY = y(values.x)
      let greenY = y(values.y)
      let blueY = y(values.z)
      let whiteY = y(values.w)

      let redPoint = CGPoint(x: x, y: redY)
      let greenPoint = CGPoint(x: x, y: greenY)
      let bluePoint = CGPoint(x: x, y: blueY)
      let whitePoint = CGPoint(x: x, y: whiteY)

      if renderedIndex == 0 {
        redPath.move(to: redPoint)
        greenPath.move(to: greenPoint)
        bluePath.move(to: bluePoint)
        whitePath.move(to: whitePoint)
      } else {
        redPath.addLine(to: redPoint)
        greenPath.addLine(to: greenPoint)
        bluePath.addLine(to: bluePoint)
        whitePath.addLine(to: whitePoint)
      }
    }

    context.stroke(redPath,
                   with: .color(.red),
                   style: StrokeStyle(lineWidth: 2, dash: dashStyle, dashPhase: 0))
    context.stroke(greenPath,
                   with: .color(.green),
                   style: StrokeStyle(lineWidth: 2, dash: dashStyle, dashPhase: 1))
    context.stroke(bluePath,
                   with: .color(.blue),
                   style: StrokeStyle(lineWidth: 2, dash: dashStyle, dashPhase: 2))
    context.stroke(whitePath,
                   with: .color(.white),
                   style: StrokeStyle(lineWidth: 2, dash: dashStyle, dashPhase: 3))
  }

  /**
   Draws a grid in the specified rectangle.

   Horizontal ticks follow the selected value scale.

   - Parameters:
   - context: The GraphicsContext to draw the grid.
   - rect: The rectangle in which to draw the grid.
   */
  func drawGrid(in context: GraphicsContext, rect: CGRect) {
    let gridSpacing: CGFloat = 20.0
    var gridPath = Path()

    // Draw vertical grid lines.
    for x in stride(from: rect.minX, through: rect.maxX, by: gridSpacing) {
      gridPath.move(to: CGPoint(x: x, y: rect.minY))
      gridPath.addLine(to: CGPoint(x: x, y: rect.maxY))
    }

    func horizontalLine(at y: CGFloat) {
      gridPath.move(to: CGPoint(x: rect.minX, y: y))
      gridPath.addLine(to: CGPoint(x: rect.maxX, y: y))
    }
    switch yScale {
    case .linear:
      for y in stride(from: rect.minY, through: rect.maxY, by: gridSpacing) {
        horizontalLine(at: y)
      }
    case .logarithmic:
      for level: Float in [1, 2, 5, 10, 20, 50, 100, 200] {
        horizontalLine(at: rect.maxY - CGFloat(yScale.height(for: level / 255)) * rect.height)
      }
    }

    context.stroke(gridPath,
                   with: .color(.gray),
                   style: StrokeStyle(lineWidth: 0.5, dash: [2, 2]))
  }

  /// Sample the same value axis as the curves. A sparse gradient makes moving
  /// edges jump between stops and can smear a plateau across a transparent gap.
  func drawRibbon(in context: GraphicsContext, rect: CGRect) {
    guard !data.isEmpty, rect.width > 0, rect.height > 0 else { return }
    let width = max(1, Int((rect.width * context.environment.displayScale).rounded()))
    let step = Float(data.count - 1) / Float(width)
    let row: [SIMD4<UInt8>] = (0..<width).map { column in
      let position = (Float(column) + 0.5) * step
      let lower = Int(position)
      let upper = min(lower + 1, data.count - 1)
      let fraction = position - Float(lower)
      let first = SIMD4<Float>(data[lower])
      let second = SIMD4<Float>(data[upper])
      return SIMD4<UInt8>((first + (second - first) * fraction).rounded(.toNearestOrAwayFromZero))
    }

    let bytes = row.withUnsafeBytes { Data($0) }
    guard let provider = CGDataProvider(data: bytes as CFData),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let image = CGImage(width: width, height: 1, bitsPerComponent: 8, bitsPerPixel: 32,
                              bytesPerRow: bytes.count, space: space,
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false,
                              intent: .defaultIntent) else { return }
    context.draw(Image(decorative: image, scale: 1).interpolation(.none), in: rect)
  }

  /**
   Draws a checkerboard pattern in the specified rectangle.

   The checkerboard is drawn using cells of the specified size. Alternate cells are filled
   with different shades of gray.

   - Parameters:
   - context: The GraphicsContext in which to draw.
   - rect: The CGRect area where the checkerboard will be drawn.
   - cellSize: The size of each square cell (default is 10 points).
   */
  func drawCheckerboard(in context: GraphicsContext, rect: CGRect, cellSize: CGFloat = 10) {
    guard cellSize > 0 else { return }

    let columns = Int(ceil(rect.width / cellSize))
    let rows = Int(ceil(rect.height / cellSize))

    var lightPath = Path()
    var darkPath = Path()

    for row in 0..<rows {
      for col in 0..<columns {
        let x = rect.minX + CGFloat(col) * cellSize
        let y = rect.minY + CGFloat(row) * cellSize

        let alignedX = x.rounded(.down)
        let alignedY = y.rounded(.down)

        let cellRect = CGRect(x: alignedX, y: alignedY,
                              width: cellSize, height: cellSize)
        let isLight = (row + col) % 2 == 0

        if isLight {
          lightPath.addRect(cellRect)
        } else {
          darkPath.addRect(cellRect)
        }
      }
    }

    context.fill(lightPath, with: .color(Color(white: 0.8)))
    context.fill(darkPath, with: .color(Color(white: 0.6)))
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
