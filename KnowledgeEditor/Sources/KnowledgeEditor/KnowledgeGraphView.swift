import SwiftUI
#if os(macOS)
import AppKit
#endif

struct GraphLayout {
  static let nodeSize = CGSize(width: 182, height: 62)
  private static let columnWidth: CGFloat = 238
  private static let rowHeight: CGFloat = 84
  private static let padding: CGFloat = 24
  private static let header: CGFloat = 34

  let centers: [String: CGPoint]
  let headers: [CGPoint]
  let size: CGSize

  init(document: KnowledgeDocument) {
    var order: [KnowledgeNode] = [], seen: Set<String> = []
    func visit(_ id: String) {
      guard seen.insert(id).inserted, let node = document.node(id) else { return }
      order.append(node)
      node.children.forEach(visit)
    }
    if let root = document.rootID { visit(root) }
    document.nodes.forEach { visit($0.id) }
    let columns = (0..<4).map { column in order.filter { $0.kind.column == column } }
    let maxCount = max(3, columns.map(\.count).max() ?? 0)
    let contentTop = Self.padding + Self.header
    let contentHeight = CGFloat(maxCount) * Self.rowHeight
    var centers: [String: CGPoint] = [:]
    var headers: [CGPoint] = []
    for (column, nodes) in columns.enumerated() {
      let x = Self.padding + Self.nodeSize.width / 2 + CGFloat(column) * Self.columnWidth
      headers.append(CGPoint(x: x, y: Self.padding))
      let top = contentTop + (contentHeight - CGFloat(nodes.count) * Self.rowHeight) / 2
      for (index, node) in nodes.enumerated() {
        centers[node.id] = CGPoint(x: x, y: top + (CGFloat(index) + 0.5) * Self.rowHeight)
      }
    }
    self.centers = centers
    self.headers = headers
    size = CGSize(width: Self.padding * 2 + Self.nodeSize.width + 3 * Self.columnWidth,
                  height: contentTop + contentHeight + Self.padding)
  }
}

extension NodeKind {
  var tint: Color {
    switch self {
      case .root, .goal, .method: .secondary
      case .observe: .blue
      case .apply: .orange
      case .verify: .green
    }
  }

  var icon: String {
    switch self {
      case .root: "point.3.connected.trianglepath.dotted"
      case .goal: "scope"
      case .method: "point.topleft.down.to.point.bottomright.curvepath"
      case .observe: "eye"
      case .apply: "slider.horizontal.3"
      case .verify: "checkmark.circle"
    }
  }
}

struct KnowledgeGraphView: View {
  let document: KnowledgeDocument
  let selected: String?
  let activity: KnowledgeActivity?
  let matching: Set<String>?
  let zoom: CGFloat?
  let scaleChanged: (CGFloat) -> Void
  let select: (String) -> Void

  var body: some View {
    let layout = GraphLayout(document: document)
    GeometryReader { geometry in
      let zoom = self.zoom ?? max(0.26, min(1, min(geometry.size.width / layout.size.width, geometry.size.height / layout.size.height)))
      let width = layout.size.width * zoom, height = layout.size.height * zoom
      ScrollViewReader { reader in
        ScrollView([.horizontal, .vertical]) {
          ZStack(alignment: .topLeading) {
            Canvas { context, size in
              var grid = Path()
              for x in stride(from: CGFloat(0), to: size.width, by: 28) {
                grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: size.height))
              }
              for y in stride(from: CGFloat(0), to: size.height, by: 28) {
                grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: size.width, y: y))
              }
              context.stroke(grid, with: .color(.secondary.opacity(0.10)), lineWidth: 0.5)
              for parent in document.nodes {
                for child in parent.children {
                  guard let begin = layout.centers[parent.id], let end = layout.centers[child] else { continue }
                  let x1 = begin.x + GraphLayout.nodeSize.width / 2, x2 = end.x - GraphLayout.nodeSize.width / 2
                  let active = followsRoute(from: parent.id, to: child)
                  let picked = selected == parent.id || selected == child
                  let color = active ? Color.teal : (picked ? .accentColor : .secondary)
                  var path = Path()
                  path.move(to: CGPoint(x: x1, y: begin.y))
                  let mid = (x1 + x2) / 2
                  path.addCurve(to: CGPoint(x: x2 - 4, y: end.y), control1: CGPoint(x: mid, y: begin.y),
                                control2: CGPoint(x: mid, y: end.y))
                  path.move(to: CGPoint(x: x2 - 9, y: end.y - 4))
                  path.addLine(to: CGPoint(x: x2 - 3, y: end.y))
                  path.addLine(to: CGPoint(x: x2 - 9, y: end.y + 4))
                  context.stroke(path, with: .color(color.opacity(active || picked ? 0.9 : 0.47)),
                                 style: StrokeStyle(lineWidth: active ? 2.7 : 1.2, lineCap: .round, lineJoin: .round))
                }
              }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)

            #if os(macOS)
            GraphPanSurface(nodeFrames: layout.centers.values.map { point in
              CGRect(x: point.x - GraphLayout.nodeSize.width / 2, y: point.y - GraphLayout.nodeSize.height / 2,
                     width: GraphLayout.nodeSize.width, height: GraphLayout.nodeSize.height)
            }).accessibilityHidden(true)
            #endif

            ForEach(Array(zip(["Root", "Goal", "Method", "Steps"], layout.headers).enumerated()), id: \.offset) { _, entry in
              Text(ke(entry.0))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .position(entry.1)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
            ForEach(document.nodes) { node in
              if let point = layout.centers[node.id] {
                tile(node).id(node.id).position(point)
              }
            }
          }
          .frame(width: layout.size.width, height: layout.size.height)
          .scaleEffect(zoom, anchor: .topLeading)
          .frame(width: width, height: height, alignment: .topLeading)
          .frame(minWidth: geometry.size.width, minHeight: geometry.size.height, alignment: .center)
        }
        .accessibilityLabel(ke("Decision graph"))
        .onChange(of: zoom, initial: true) { _, value in scaleChanged(value) }
        .onChange(of: activity?.location.last, initial: true) { _, id in
          if let id, matching == nil { reader.scrollTo(id) }
        }
      }
    }
  }

  private func followsRoute(from start: String, to end: String) -> Bool {
    guard let activity else { return false }
    if activity.path.last == start && activity.stepIDs.contains(end) { return true }
    return zip(activity.path, activity.path.dropFirst()).contains { $0 == start && $1 == end }
  }

  private func tile(_ node: KnowledgeNode) -> some View {
    let active = activity?.contains(node.id) == true
    let current = activity?.location.last == node.id
    let focused = selected == node.id
    let border: Color = current ? .teal : focused ? .accentColor : active ? .teal : .secondary.opacity(0.33)
    return Button { select(node.id) } label: {
      HStack(spacing: 9) {
        Image(systemName: current ? "record.circle.fill" : node.kind.icon)
          .foregroundStyle(active ? Color.teal : node.kind.tint)
          .frame(width: 20)
        VStack(alignment: .leading, spacing: 4) {
          Text(verbatim: title(for: node)).font(.callout.weight(.semibold))
            .lineLimit(1).minimumScaleFactor(0.84)
          Text(verbatim: node.description.isEmpty ? node.kind.title : node.description)
            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 11)
      .frame(width: GraphLayout.nodeSize.width, height: GraphLayout.nodeSize.height, alignment: .leading)
      .background(.teal.opacity(current ? 0.2 : 0), in: RoundedRectangle(cornerRadius: 7))
      .background(.background, in: RoundedRectangle(cornerRadius: 7))
      .background {
        if active { RoundedRectangle(cornerRadius: 7).fill(.teal.opacity(0.15)).padding(-3) }
      }
      .overlay {
        RoundedRectangle(cornerRadius: 7).strokeBorder(border, lineWidth: current ? 3 : focused || active ? 2 : 1)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .opacity(matching?.contains(node.id) == false && !focused && !active ? 0.30 : 1)
    .accessibilityLabel(node.kind.title + ": " + node.id)
    .accessibilityHint(node.description)
    .accessibilityAddTraits(focused ? .isSelected : [])
    .help(node.id + "\n" + node.description)
  }

  private func title(for node: KnowledgeNode) -> String {
    let name = node.id.split(separator: ".").last.map(String.init) ?? node.id
    let words = name.replacingOccurrences(of: "_", with: " ")
    return words.count <= 3 ? words.uppercased() : words.prefix(1).uppercased() + words.dropFirst()
  }
}

#if os(macOS)
private struct GraphPanSurface: NSViewRepresentable {
  let nodeFrames: [CGRect]

  func makeNSView(context: Context) -> PanView { PanView() }
  func updateNSView(_ view: PanView, context: Context) { view.nodeFrames = nodeFrames }

  final class PanView: NSView {
    var nodeFrames: [CGRect] = []
    private var previousPoint: NSPoint?
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
      let local = convert(point, from: superview)
      return nodeFrames.contains(where: { $0.contains(local) }) ? nil : super.hitTest(point)
    }

    override func resetCursorRects() {
      super.resetCursorRects()
      addCursorRect(visibleRect, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
      previousPoint = event.locationInWindow
      NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
      guard let previousPoint, let scroll = enclosingScrollView else { return }
      let clip = scroll.contentView
      let before = clip.convert(previousPoint, from: nil)
      let now = clip.convert(event.locationInWindow, from: nil)
      self.previousPoint = event.locationInWindow
      let proposed = clip.bounds.offsetBy(dx: before.x - now.x, dy: before.y - now.y)
      clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
      scroll.reflectScrolledClipView(clip)
    }

    override func mouseUp(with event: NSEvent) {
      previousPoint = nil
      NSCursor.openHand.set()
    }
  }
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
