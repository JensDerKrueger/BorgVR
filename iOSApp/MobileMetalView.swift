import MetalKit
import SwiftUI

@MainActor
final class MobileRenderSurface: ObservableObject {
  private weak var view: MTKView?
  var onThreeFingerTap: (() -> Void)?

  @objc func threeFingerTap() { onThreeFingerTap?() }

  func attach(to view: MTKView) {
    self.view = view
  }

  func localPointAndSize(forGlobalPoint point: CGPoint) -> (point: CGPoint, size: CGSize)? {
    guard let view, view.window != nil, view.bounds.width > 0, view.bounds.height > 0 else {
      return nil
    }
    let localPoint = view.convert(point, from: nil)
    return (
      CGPoint(
        x: localPoint.x - view.bounds.minX,
        y: localPoint.y - view.bounds.minY
      ),
      view.bounds.size
    )
  }

  func normalizedScreenPosition(forGlobalPoint point: CGPoint) -> SIMD2<Float>? {
    guard let local = localPointAndSize(forGlobalPoint: point) else { return nil }
    return SIMD2<Float>(
      Float(local.point.x / local.size.width),
      Float(1 - local.point.y / local.size.height)
    )
  }
}

struct MobileMetalView: UIViewRepresentable {
  @EnvironmentObject private var sharePlay: SharePlayCoordinator
  @EnvironmentObject private var session: ScreenBorgVRSession
  let renderSurface: MobileRenderSurface

  func makeCoordinator() -> MobileVolumeRenderer {
    MobileVolumeRenderer(
      session: session,
      sharePlay: sharePlay
    )
  }

  func makeUIView(context: Context) -> MTKView {
    let view = MTKView()
    view.device = MTLCreateSystemDefaultDevice()
    view.colorPixelFormat = .bgra8Unorm_srgb
    view.framebufferOnly = false
    view.depthStencilPixelFormat = .depth32Float
    view.clearDepth = 0
    view.isOpaque = false
    view.backgroundColor = .clear
    view.layer.isOpaque = false
    view.layer.backgroundColor = UIColor.clear.cgColor
    view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    view.preferredFramesPerSecond = 60
    view.delegate = context.coordinator
    let speechTap = UITapGestureRecognizer(target: renderSurface, action: #selector(MobileRenderSurface.threeFingerTap))
    speechTap.numberOfTouchesRequired = 3
    speechTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
    view.isMultipleTouchEnabled = true
    view.addGestureRecognizer(speechTap)
    context.coordinator.attach(to: view)
    renderSurface.attach(to: view)
    return view
  }

  func updateUIView(_ view: MTKView, context: Context) {
    let coordinator = context.coordinator
    Task { @MainActor in
      await coordinator.updateIfNeeded(for: view)
    }
  }

  static func dismantleUIView(_ view: MTKView, coordinator: MobileVolumeRenderer) {
    view.delegate = nil
    coordinator.detach()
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
