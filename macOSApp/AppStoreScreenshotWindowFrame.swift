#if DEBUG
import AppKit
import SwiftUI

struct AppStoreScreenshotWindowFrame: NSViewRepresentable {
  final class SizingView: NSView {
    private weak var sizedWindow: NSWindow?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      guard let window, sizedWindow !== window else { return }
      sizedWindow = window
      DispatchQueue.main.async { [weak self, weak window] in
        guard let window, self?.window === window, !window.styleMask.contains(.fullScreen) else { return }
        let size = window.convertFromBacking(NSRect(x: 0, y: 0, width: 2880, height: 1800)).size
        var frame = NSRect(x: window.frame.minX, y: window.frame.maxY - size.height,
          width: size.width, height: size.height)
        if let screen = window.screen {
          frame.origin.x = max(screen.visibleFrame.minX, min(frame.minX, screen.visibleFrame.maxX - size.width))
          frame.origin.y = max(screen.visibleFrame.minY, min(frame.minY, screen.visibleFrame.maxY - size.height))
        }
        // Size the outer frame, including the title bar, rather than the content view.
        window.setFrame(frame, display: true)
      }
    }
  }

  func makeNSView(context: Context) -> SizingView { SizingView() }
  func updateNSView(_ view: SizingView, context: Context) {}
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
