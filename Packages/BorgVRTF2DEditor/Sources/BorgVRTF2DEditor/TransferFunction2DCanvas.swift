import BorgVRTF2D
import SwiftUI
import simd

/// Both the Metal lookup texture and the histogram use a bottom-left origin.
enum TF2DPreview {
  static func histogram(_ counts: [UInt64]?, channel: Int) -> CGImage? {
    let n = TransferFunction2D.resolution
    guard let counts, (0..<(counts.count / (n * n))).contains(channel) else { return nil }
    let base = channel * n * n
    guard let peak = counts[base..<(base + n*n)].max(), peak > 0 else { return nil }
    let scale = 255 / log1p(Double(peak))
    var bytes = Data(count: n*n)
    for x in 0..<n {
      for y in 0..<n {
        bytes[(n-1-y)*n+x] = UInt8(clamping: Int((log1p(Double(counts[base + y*n + x])) * scale).rounded()))
      }
    }
    guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
    return CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: n,
                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }

  static func colors(_ tf: TransferFunction2D) -> CGImage? {
    let n = TransferFunction2D.resolution
    let bytes = tf.pixels.withUnsafeBytes { source in
      var data = Data(capacity: source.count)
      for y in (0..<n).reversed() {
        data.append(contentsOf: source[(4*n*y)..<(4*n*(y+1))])
      }
      return data
    }
    guard let provider = CGDataProvider(data: bytes as CFData),
          let space = CGColorSpace(name: CGColorSpace.linearSRGB) else { return nil }
    return CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4*n,
                   space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }
}

struct TF2DViewport {
  var zoom: Float = 1
  var center = SIMD2<Float>(repeating: 0.5)

  mutating func setZoom(_ factor: Float) {
    zoom = simd_clamp(factor, 1, 16)
    pan(to: center)
  }

  mutating func pan(to point: SIMD2<Float>) {
    let radius = SIMD2<Float>(repeating: 0.5 / zoom)
    center = simd_clamp(point, radius, 1 - radius)
  }

  func plot(in size: CGSize) -> CGRect {
    let w = size.width * CGFloat(zoom), h = size.height * CGFloat(zoom)
    return CGRect(x: size.width / 2 - CGFloat(center.x) * w,
                  y: size.height / 2 - CGFloat(1 - center.y) * h, width: w, height: h)
  }
}

private extension CGRect {
  func screen(_ p: SIMD2<Float>) -> CGPoint {
    CGPoint(x: minX + CGFloat(p.x) * width, y: maxY - CGFloat(p.y) * height)
  }

  func value(_ p: CGPoint) -> SIMD2<Float> {
    SIMD2(Float((p.x - minX) / max(width, 1)), Float((maxY - p.y) / max(height, 1)))
  }
}

struct TransferFunction2DCanvas: View {
  // The outline and fill must come from the same revision, never a draft
  // paired with the previous lookup table.
  let function: TransferFunction2D
  private var shapes: [TF2DPrimitive] { function.primitives }
  let histogram: CGImage?
  let intensity: Double
  @Binding var viewport: TF2DViewport
  @Binding var selection: UUID?
  @Binding var polygon: [SIMD2<Float>]?
  let panning: Bool
  let probeMode: TF2DProbe.Mode
  let probeRegion: TF2DPrimitive?
  let probeArc: TF2DPrimitive?
  let preview: (SIMD2<Float>?, Bool) -> Void
  let acceptArc: () -> Void
  let adjustThickness: (Float) -> Void
  let editingChanged: (Bool) -> Void
  let change: (TF2DPrimitive) -> Void

  private enum Drag {
    case move(TF2DPrimitive)
    case resize(TF2DPrimitive, SIMD2<Float>)
    case vertex(TF2DPrimitive, Int)
    case pan(TF2DViewport)
    case draw
    case idle
  }

  @State private var drag: Drag?
  @GestureState private var dragging = false
  private let corners: [SIMD2<Float>] = [[0,0], [1,0], [1,1], [0,1]]

  var body: some View {
    GeometryReader { geo in
      let plot = viewport.plot(in: geo.size)
      Canvas { context, size in
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.065)))
        if let histogram, intensity > 0 {
          context.opacity = intensity
          context.draw(Image(decorative: histogram, scale: 1), in: plot)
          context.opacity = 1
        }
        if let colors = TF2DPreview.colors(function) {
          context.opacity = 0.84
          context.draw(Image(decorative: colors, scale: 1), in: plot)
          context.opacity = 1
        }
        for i in 1..<8 {
          let t = Float(i) / 8
          var grid = Path()
          grid.move(to: plot.screen([0,t])); grid.addLine(to: plot.screen([1,t]))
          grid.move(to: plot.screen([t,0])); grid.addLine(to: plot.screen([t,1]))
          context.stroke(grid, with: .color(.white.opacity(0.13)), lineWidth: 0.6)
        }
        for shape in shapes where shape.visible && (shape.id != selection || probeMode != .off) {
          outline(shape, in: plot, selected: false, context: &context)
        }
        if probeMode == .off, let selected = shapes.first(where: { $0.visible && $0.id == selection }) {
          outline(selected, in: plot, selected: true, context: &context)
        }
        if let shape = probeArc, let arc = shape.arc {
          var path = Path()
          path.addLines(arc.outline().map { plot.screen(shape.world($0)) })
          path.closeSubpath()
          context.fill(path, with: .color(.cyan.opacity(0.35)))
          context.stroke(path, with: .color(.cyan), lineWidth: 1.3)
        }
        if let probeRegion {
          let p = plot.screen(probeRegion.center)
          let radiusX = CGFloat(probeRegion.size.x) * plot.width / 2
          let radiusY = CGFloat(probeRegion.size.y) * plot.height / 2
          var target = Path(ellipseIn: CGRect(x: p.x - radiusX, y: p.y - radiusY,
                                             width: 2 * radiusX, height: 2 * radiusY))
          target.move(to: CGPoint(x: p.x - 10, y: p.y))
          target.addLine(to: CGPoint(x: p.x + 10, y: p.y))
          target.move(to: CGPoint(x: p.x, y: p.y - 10))
          target.addLine(to: CGPoint(x: p.x, y: p.y + 10))
          context.stroke(target, with: .color(.black), lineWidth: 3.5)
          context.stroke(target, with: .color(probeMode == .arc ? .yellow : .cyan), lineWidth: 1.8)
        }
        if let polygon {
          var line = Path()
          line.addLines(polygon.map(plot.screen))
          context.stroke(line, with: .color(.cyan), lineWidth: 2)
          for p in polygon { handle(plot.screen(p), context: &context) }
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: 6))
      .contentShape(Rectangle())
#if os(macOS)
      .overlay {
        if probeMode == .arc && !panning {
          TF2DThicknessWheel(adjust: adjustThickness)
        }
      }
      .onContinuousHover { phase in
        guard probeMode == .preview || probeMode == .arc, !panning else { return }
        switch phase {
          case .active(let location): preview(plot.value(location), false)
          case .ended: preview(nil, false)
        }
      }
#endif
      .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
        .updating($dragging) { _, active, _ in active = true }
        .onChanged { value in
          if (probeMode == .preview || probeMode == .arc) && !panning {
            preview(plot.value(value.location), true)
            return
          }
          if drag == nil {
            drag = begin(value.startLocation, plot: plot)
            switch drag {
            case .move, .resize, .vertex: editingChanged(true)
            default: break
            }
          }
          update(value, plot: plot)
        }
        .onEnded { value in
#if os(macOS)
          if probeMode == .arc && !panning {
            preview(plot.value(value.location), true)
            acceptArc()
          }
#endif
          if case .draw = drag, (polygon?.count ?? 0) < TF2DPrimitive.vertexCount.upperBound {
            polygon?.append(simd_clamp(plot.value(value.location), .zero, SIMD2(repeating: 1)))
          }
          endDrag()
        })
      .onChange(of: dragging) {
        // SwiftUI resets the gesture state even when a drag is interrupted.
        if !dragging { endDrag() }
      }
    }
  }

  private func endDrag() {
    switch drag {
    case .move, .resize, .vertex: editingChanged(false)
    default: break
    }
    drag = nil
  }

  private func handle(_ p: CGPoint, context: inout GraphicsContext) {
    let path = Path(ellipseIn: CGRect(x: p.x-5, y: p.y-5, width: 10, height: 10))
    context.fill(path, with: .color(.white))
    context.stroke(path, with: .color(.black.opacity(0.85)), lineWidth: 1.5)
  }

  private func outline(_ shape: TF2DPrimitive, in plot: CGRect, selected: Bool, context: inout GraphicsContext) {
    let points: [SIMD2<Float>]
    switch shape.shape {
    case .ellipse:
      points = (0..<96).map { i in
        let angle = Float(i) * .pi / 48
        return SIMD2(cos(angle), sin(angle)) * 0.5 + 0.5
      }
    case .rectangle: points = corners
    case .polygon: points = shape.vertices
    case .arc: points = handles(for: shape)
    }
    func contour(_ scale: Float) -> Path {
      var path = Path()
      let contour = shape.arc?.outline(scale: scale) ?? points.map { ($0 - 0.5) * scale + 0.5 }
      path.addLines(contour.map { plot.screen(shape.world($0)) })
      path.closeSubpath()
      return path
    }
    let color: Color = shape.subtract ? .orange : .white
    let outer = contour(1)
    context.stroke(outer, with: .color(.black.opacity(0.6)), lineWidth: selected ? 3.5 : 2)
    context.stroke(outer, with: .color(color.opacity(selected ? 1 : 0.6)),
                   style: StrokeStyle(lineWidth: selected ? 2 : 1, dash: shape.subtract ? [5,3] : []))
    if selected {
      if shape.softness > 0 && shape.shape != .polygon {
        context.stroke(contour(1 - shape.softness), with: .color(color.opacity(0.8)),
                       style: StrokeStyle(lineWidth: 1, dash: [3,3]))
      }
      for p in handles(for: shape) {
        handle(plot.screen(shape.world(p)), context: &context)
      }
    }
  }

  private func handles(for shape: TF2DPrimitive) -> [SIMD2<Float>] {
    switch shape.shape {
    case .arc: return [[0, 0], [0.5, 1], [1, 0]]
    case .polygon: return shape.vertices
    case .rectangle, .ellipse: return corners
    }
  }

  private func begin(_ location: CGPoint, plot: CGRect) -> Drag {
    if polygon != nil { return .draw }
    if panning { return .pan(viewport) }
    if probeMode != .off { return viewport.zoom > 1 ? .pan(viewport) : .idle }
    let point = plot.value(location)
    if let shape = shapes.first(where: { $0.id == selection && $0.visible }) {
      let vertex = shape.shape == .polygon
      for (i,p) in handles(for: shape).enumerated() {
        let handle = plot.screen(shape.world(p))
        if hypot(handle.x-location.x, handle.y-location.y) < 14 {
          return vertex ? .vertex(shape, i) : .resize(shape, p)
        }
      }
      if shape.inset(shape.local(point)) >= 0 { return .move(shape) }
    }
    let hit = shapes.last { $0.visible && $0.inset($0.local(point)) >= 0 }
    selection = hit?.id
    if let hit { return .move(hit) }
    return viewport.zoom > 1 ? .pan(viewport) : .idle
  }

  private func update(_ dragValue: DragGesture.Value, plot: CGRect) {
    let delta = plot.value(dragValue.location) - plot.value(dragValue.startLocation)
    if delta == .zero {
      switch drag {
      case .move(let shape), .resize(let shape, _), .vertex(let shape, _): change(shape)
      case .pan(let initial): viewport = initial
      default: break
      }
      return
    }
    switch drag {
    case .pan(let initial):
      viewport.pan(to: initial.center - delta)
    case .move(var shape):
      shape.center = simd_clamp(shape.center + delta, .zero, SIMD2(repeating: 1))
      change(shape)
    case .resize(var shape, let corner):
      var direction = corner * 2 - 1
      if shape.shape == .arc && corner.y == 0 { direction.y = 0 }
      var size = simd_clamp(shape.size + direction * (shape.axes.transpose * delta),
                            SIMD2(repeating: 0.004), SIMD2(repeating: 2))
      if shape.shape == .arc {
        if corner.y == 0 { size.x = max(2 * shape.size.y, size.x) }
        else { size.y = min(shape.size.x / 2, size.y) }
      }
      shape.center += shape.axes * (direction * (size - shape.size) / 2)
      shape.size = size
      change(shape)
    case .vertex(var shape, let index):
      var vertices = shape.vertices.map { ($0 - 0.5) * shape.size }
      vertices[index] += shape.axes.transpose * delta
      guard let revised = TF2DPrimitive.polygon(vertices), revised.size.max() <= 2 else { return }
      shape.center += shape.axes * revised.center
      shape.size = revised.size
      shape.vertices = revised.vertices
      change(shape)
    case .draw, .idle, nil: break
    }
  }
}

#if os(macOS)
/// Handle the wheel only over the plot. Leave hover, clicks and drags to SwiftUI.
private struct TF2DThicknessWheel: NSViewRepresentable {
  let adjust: (Float) -> Void

  final class Wheel: NSView {
    var adjust: ((Float) -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
      NSApp.currentEvent?.type == .scrollWheel ? super.hitTest(point) : nil
    }

    override func scrollWheel(with event: NSEvent) {
      let delta = event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 10 : 1)
      adjust?(Float(delta) / 255)
    }
  }

  func makeNSView(context: Context) -> Wheel { Wheel() }
  func updateNSView(_ view: Wheel, context: Context) { view.adjust = adjust }
}
#endif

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
