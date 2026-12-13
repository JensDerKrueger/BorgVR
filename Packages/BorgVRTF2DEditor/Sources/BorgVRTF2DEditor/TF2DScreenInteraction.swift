#if os(macOS) || os(iOS)
import BorgVRTF2D
import SwiftUI

/// Intercept just the render surface, not the editor or other overlaid controls.
/// The platform supplies its existing depth picker in normalized, y-up coordinates.
public struct TF2DScreenInteraction: ViewModifier {
  let probe: TF2DProbe
  let project: (SIMD2<Float>) -> SIMD3<Float>?
  @State private var picking = false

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
          TF2DPickSurface { screen in probe.pick(at: project(screen)) }
#else
          GeometryReader { geo in
            Color.clear.contentShape(Rectangle())
              .onTapGesture { location in
                guard geo.size.width > 0, geo.size.height > 0 else { return }
                let screen = SIMD2(Float(location.x / geo.size.width), 1 - Float(location.y / geo.size.height))
                probe.pick(at: project(screen))
              }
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
  let pick: (SIMD2<Float>) -> Void

  final class Surface: NSView {
    var pick: ((SIMD2<Float>) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func mouseDown(with event: NSEvent) {
      guard bounds.width > 0, bounds.height > 0 else { return }
      let p = convert(event.locationInWindow, from: nil)
      pick?(SIMD2(Float(p.x / bounds.width), Float(p.y / bounds.height)))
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
