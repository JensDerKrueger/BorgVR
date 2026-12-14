#if os(macOS) || os(iOS)
import BorgVRTF2D
import SwiftUI

/// Intercept just the render surface, not the editor or other overlaid controls.
/// The platform supplies its existing depth picker in normalized, y-up coordinates.
public struct TF2DScreenInteraction: ViewModifier {
  let probe: TF2DProbe
  let project: (SIMD2<Float>) -> SIMD3<Float>?
  @State private var picking = false
#if os(iOS)
  @GestureState private var dragging = false
  @State private var previous: CGPoint?
#endif

  public init(probe: TF2DProbe, project: @escaping (SIMD2<Float>) -> SIMD3<Float>?) {
    self.probe = probe
    self.project = project
  }

  public func body(content: Content) -> some View {
    content
      .allowsHitTesting(!picking)
      .overlay {
        if picking {
#if os(macOS)
          TF2DPickSurface { screen, continuing in probe.pick(at: project(screen), continuing: continuing) }
#else
          GeometryReader { geo in
            Color.clear.contentShape(Rectangle())
              .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { value in
                  let p = value.location
                  guard geo.size.width > 0, geo.size.height > 0,
                        CGRect(origin: .zero, size: geo.size).contains(p) else { return }
                  if let previous, hypot(previous.x - p.x, previous.y - p.y) < 3 { return }
                  let screen = SIMD2(Float(p.x / geo.size.width), 1 - Float(p.y / geo.size.height))
                  probe.pick(at: project(screen), continuing: previous != nil)
                  previous = p
                })
              .onChange(of: dragging) { if !dragging { previous = nil } }
              .onDisappear { previous = nil }
          }
#endif
        }
      }
      .onReceive(probe.$mode) { picking = $0 == .eyedropper }
  }
}

#if os(macOS)
/// A detached editor may be the key window when the user clicks the volume.
private struct TF2DPickSurface: NSViewRepresentable {
  let pick: (SIMD2<Float>, Bool) -> Void

  final class Surface: NSView {
    var pick: ((SIMD2<Float>, Bool) -> Void)?
    private var previous: CGPoint?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func mouseDown(with event: NSEvent) {
      previous = nil
      sample(event)
    }

    override func mouseDragged(with event: NSEvent) { sample(event) }

    private func sample(_ event: NSEvent) {
      guard bounds.width > 0, bounds.height > 0 else { return }
      let p = convert(event.locationInWindow, from: nil)
      guard bounds.contains(p) else { return }
      if let previous, hypot(previous.x - p.x, previous.y - p.y) < 3 { return }
      pick?(SIMD2(Float(p.x / bounds.width), Float(p.y / bounds.height)), previous != nil)
      previous = p
    }
  }

  func makeNSView(context: Context) -> Surface { Surface() }
  func updateNSView(_ view: Surface, context: Context) { view.pick = pick }
}
#elseif os(iOS)
/// A large system sheet would obscure the volume or consume the pick. Keep the
/// same Metal view and editor alive when switching to the side-by-side layout.
public struct TF2DWorkspace<Editor: View>: ViewModifier {
  let presented: Bool
  let probe: TF2DProbe
  @ViewBuilder let editor: () -> Editor
  @State private var mode = TF2DProbe.Mode.off

  public init(presented: Bool, probe: TF2DProbe, @ViewBuilder editor: @escaping () -> Editor) {
    self.presented = presented
    self.probe = probe
    self.editor = editor
  }

  public func body(content: Content) -> some View {
    GeometryReader { proxy in
      let split = presented && mode != .off
      let wide = proxy.size.width > proxy.size.height
      let width = split && wide ? proxy.size.width * 0.5 : proxy.size.width
      let height = split && !wide ? proxy.size.height * 0.5 : proxy.size.height
      ZStack(alignment: .bottomTrailing) {
        content
          .padding(.trailing, split && wide ? width : 0)
          .padding(.bottom, split && !wide ? height : 0)
          .allowsHitTesting(!presented || mode == .eyedropper)
        if presented {
          editor()
            .padding(split ? 8 : 16)
            .frame(width: width, height: height)
            .background(.regularMaterial)
        }
      }
    }
    .onReceive(probe.$mode) { mode = $0 }
  }
}
#endif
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
