import AppKit

private struct TestFailure: Error { let message: String }

private func expect(_ condition: Bool, _ message: String) throws {
  if !condition { throw TestFailure(message: message) }
}

@main
private enum MacRenderPointerHitTestTests {
  @MainActor
  static func main() throws {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 500, height: 400),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let content = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
    window.contentView = content
    // A nonzero origin catches conversion to content-local coordinates before hitTest.
    content.frame = NSRect(x: 40, y: 50, width: 400, height: 300)
    let render = NSView(frame: NSRect(x: 20, y: 30, width: 300, height: 200))
    content.addSubview(render)

    let localPoint = NSPoint(x: 5, y: 5)
    let windowPoint = render.convert(localPoint, to: nil)
    try expect(!MacRenderPointerHitTest.isOverRenderSurface(at: windowPoint, in: NSView()),
      "Detached render surface accepted a hover")
    try expect(content.hitTest(content.convert(windowPoint, from: nil)) !== render,
      "Regression fixture did not expose the incorrect coordinate space")
    try expect(MacRenderPointerHitTest.isOverRenderSurface(at: windowPoint, in: render),
      "Hover disappeared at a render surface with a nonzero content origin")

    let child = NSView(frame: NSRect(x: 0, y: 0, width: 50, height: 50))
    render.addSubview(child)
    try expect(MacRenderPointerHitTest.isOverRenderSurface(at: windowPoint, in: render),
      "A rendering subview hid the preview")

    let overlay = NSButton(frame: NSRect(x: 20, y: 30, width: 50, height: 50))
    content.addSubview(overlay)
    try expect(!MacRenderPointerHitTest.isOverRenderSurface(at: windowPoint, in: render),
      "Brush preview appeared over an overlay control")
    overlay.removeFromSuperview()
    try expect(MacRenderPointerHitTest.isOverRenderSurface(at: windowPoint, in: render),
      "Preview did not recover after removing an overlay")
    let outside = render.convert(NSPoint(x: -5, y: 5), to: nil)
    try expect(!MacRenderPointerHitTest.isOverRenderSurface(at: outside, in: render),
      "Preview remained outside the render surface")
    print("macOS render-surface hover hit tests passed")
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
