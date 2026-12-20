import SwiftUI
#if os(macOS)
import AppKit
#endif

struct GraphLayout {
  static let nodeSize = CGSize(width: 182, height: 62)
  private static let siblingGap: CGFloat = 32
  private static let branchGap: CGFloat = 108
  private static let levelGap: CGFloat = 108
  private static let padding: CGFloat = 28
  static let headerWidth: CGFloat = 118

  private(set) var centers: [String: CGPoint]
  private(set) var headers: [(String, CGPoint)]
  struct ReturnEdge {
    let sequence: String
    let from: String
    let to: String
    let lane: Int
    let priority: Int?
  }
  private(set) var returns: [ReturnEdge] = []
  private(set) var size: CGSize
  private(set) var tileSize = nodeSize

  // Wide graphs have room above and below the fitted rows. Expand the layout, not the glyphs.
  func expanded(toHeight height: CGFloat) -> Self {
    let factor = min(2.8, max(1, height / size.height))
    guard factor > 1 else { return self }
    var result = self
    result.size.height *= factor
    result.tileSize.height *= factor
    result.centers = centers.mapValues { CGPoint(x: $0.x, y: $0.y * factor) }
    result.headers = headers.map { ($0, CGPoint(x: $1.x, y: $1.y * factor)) }
    return result
  }

  func portX(at point: CGPoint, toward target: CGPoint, neighbours: [String]) -> CGFloat {
    let xs = neighbours.compactMap { centers[$0]?.x }.sorted()
    guard xs.count > 1, let index = xs.firstIndex(of: target.x) else { return point.x }
    return point.x + (CGFloat(index) / CGFloat(xs.count - 1) - 0.5) * tileSize.width * 0.64
  }

  init(document: KnowledgeDocument) {
    var order: [KnowledgeNode] = [], seen: Set<String> = []
    func visit(_ id: String) {
      guard seen.insert(id).inserted, let node = document.node(id) else { return }
      order.append(node)
      node.children.forEach(visit)
    }
    if let root = document.rootID { visit(root) }
    document.nodes.forEach { visit($0.id) }
    let titles = ["Root", "Workspace", "Goal", "Method", "Steps"]
    let parents = Dictionary(uniqueKeysWithValues: order.map { ($0.id, Set(document.parents(of: $0.id).map(\.id))) })
    var rows: [(String, [KnowledgeNode])] = []
    var rank: [String: CGFloat] = [:]
    for (level, title) in titles.enumerated() {
      let nodes = order.filter { $0.kind.level == level }
      if level == NodeKind.noDataset.level && nodes.isEmpty { continue }
      // Shared goals and steps belong between their parents. Stable ties keep the editor's child order.
      func parentRank(_ node: KnowledgeNode) -> CGFloat {
        let ranks = parents[node.id, default: []].compactMap { rank[$0] }
        return ranks.isEmpty ? .greatestFiniteMagnitude : ranks.reduce(0, +) / CGFloat(ranks.count)
      }
      let sorted = nodes.sorted { parentRank($0) < parentRank($1) }
      rows.append((title, sorted))
      for (index, node) in sorted.enumerated() { rank[node.id] = CGFloat(index) }
    }

    // Work up from the leaves. Reserve the minimum gaps first, then distribute spare room
    // between parents anchored to their children, including methods with no steps of their own.
    var centers: [String: CGPoint] = [:]
    let pitch = Self.nodeSize.height + Self.levelGap
    func rowY(_ index: Int) -> CGFloat { Self.padding + Self.nodeSize.height / 2 + CGFloat(index) * pitch }
    for (level, (_, row)) in rows.enumerated().reversed() where !row.isEmpty {
      // Reorder only siblings with placed children. A link to a shared step need not cross
      // the entire fan of steps belonging to the next method.
      var nodes = row
      let families = Dictionary(grouping: row.indices, by: { parents[row[$0].id, default: []] })
      for indices in families.values where indices.count > 1 {
        let linked = indices.compactMap { i -> (index: Int, x: CGFloat)? in
          let xs = row[i].children.compactMap { centers[$0]?.x }
          return xs.isEmpty ? nil : (i, xs.reduce(0, +) / CGFloat(xs.count))
        }
        for (slot, source) in zip(linked, linked.sorted(by: { $0.x < $1.x })) {
          nodes[slot.index] = row[source.index]
        }
      }
      var offsets: [CGFloat] = [0]
      for (left, right) in zip(nodes, nodes.dropFirst()) {
        let family = parents[left.id, default: []]
        let siblings = !family.isEmpty && family == parents[right.id]
        offsets.append(offsets.last! + Self.nodeSize.width + (siblings ? Self.siblingGap : Self.branchGap))
      }
      var anchors: [(index: Int, shift: CGFloat)] = []
      for (index, node) in nodes.enumerated() {
        let children = node.children.compactMap { id -> CGFloat? in
          // Don't pull several branches onto a single shared verification step.
          guard parents[id]?.count == 1 || node.kind.isWorkspace else { return nil }
          return centers[id]?.x
        }
        if let left = children.min(), let right = children.max() {
          anchors.append((index, (left + right) / 2 - offsets[index]))
        }
      }
      if anchors.isEmpty { anchors.append((0, -offsets.last! / 2)) }
      let shifts = anchors.map(\.shift)
      // Clamp from both sides so a tight span pushes its neighbours apart symmetrically.
      for i in anchors.indices.dropFirst() { anchors[i].shift = max(anchors[i].shift, anchors[i - 1].shift) }
      var upper = CGFloat.greatestFiniteMagnitude
      for i in anchors.indices.reversed() {
        upper = min(upper, shifts[i])
        anchors[i].shift = (anchors[i].shift + upper) / 2
      }
      var next = 0
      for (i, node) in nodes.enumerated() {
        while next < anchors.count - 1 && anchors[next].index < i { next += 1 }
        let a = anchors[max(0, next - 1)], b = anchors[next]
        let t = min(1, max(0, CGFloat(i - a.index) / CGFloat(max(1, b.index - a.index))))
        centers[node.id] = CGPoint(x: offsets[i] + a.shift + t * (b.shift - a.shift), y: rowY(level))
      }
    }
    let minX = centers.values.map(\.x).min() ?? 0, maxX = centers.values.map(\.x).max() ?? 0
    let origin = Self.padding + Self.headerWidth + Self.nodeSize.width / 2 - minX
    self.centers = centers.mapValues { CGPoint(x: $0.x + origin, y: $0.y) }
    headers = rows.enumerated().map { ($1.0, CGPoint(x: Self.headerWidth / 2, y: rowY($0))) }
    // Keep back edges outside the hierarchy. Disjoint loops can share the same lane.
    var lanes: [[ClosedRange<CGFloat>]] = []
    var edges: [(String, String, String, Int?)] = []
    for method in order where method.kind.isMethod {
      if let from = method.children.last, let to = method.returnTo { edges.append((method.id, from, to, nil)) }
      for step in method.children.compactMap(document.node) {
        for (index, edge) in step.transitions.enumerated() {
          edges.append((method.id, step.id, edge.target, index + 1))
        }
      }
    }
    for (owner, from, to, priority) in edges {
      guard from != to, let a = centers[from], let b = centers[to] else { continue }
      let span = min(a.x, b.x)...max(a.x, b.x)
      let lane = lanes.firstIndex { !$0.contains(where: span.overlaps) } ?? lanes.count
      if lane == lanes.count { lanes.append([]) }
      lanes[lane].append(span)
      returns.append(ReturnEdge(sequence: owner, from: from, to: to, lane: lane, priority: priority))
    }
    size = CGSize(width: Self.headerWidth + 2 * Self.padding + Self.nodeSize.width + maxX - minX,
                  height: 2 * Self.padding + Self.nodeSize.height + CGFloat(rows.count - 1) * pitch + CGFloat(lanes.count) * 38)
  }
}

extension NodeKind {
  var tint: Color {
    switch self {
      case .root, .goal, .method: .secondary
      case .noDataset, .datasetOpen: .indigo
      case .sequence: .purple
      case .automatic, .observe: .blue
      case .apply: .orange
      case .verify: .green
    }
  }

  var icon: String {
    switch self {
      case .root: "point.3.connected.trianglepath.dotted"
      case .noDataset: "square.grid.2x2"
      case .datasetOpen: "cube"
      case .goal: "scope"
      case .method: "arrow.triangle.branch"
      case .sequence: "list.number"
      case .automatic: "bolt.circle"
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
  let workspaceKind: NodeKind?
  let matching: Set<String>?
  let zoom: CGFloat?
  let scaleChanged: (CGFloat) -> Void
  let select: (String) -> Void

  var body: some View {
    let natural = GraphLayout(document: document)
    GeometryReader { geometry in
      let zoom = self.zoom ?? max(0.26, min(1, min(geometry.size.width / natural.size.width, geometry.size.height / natural.size.height)))
      let layout = natural.expanded(toHeight: geometry.size.height / zoom)
      let tileSize = layout.tileSize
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
              for edge in layout.returns {
                drawReturn(edge, layout: layout, zoom: zoom, in: &context)
              }
              for parent in document.nodes {
                for (index, child) in parent.children.enumerated() {
                  if parent.kind == .method && document.node(child)?.kind == .automatic && !(parent.onRender && index == 0) { continue }
                  guard let begin = layout.centers[parent.id], let end = layout.centers[child] else { continue }
                  let y1 = begin.y + tileSize.height / 2, y2 = end.y - tileSize.height / 2
                  let x1 = layout.portX(at: begin, toward: end, neighbours: parent.children)
                  let x2 = layout.portX(at: end, toward: begin, neighbours: document.parents(of: child).map(\.id))
                  let arrow = 4 / min(1, zoom * 1.5)
                  let active = followsRoute(from: parent.id, to: child)
                  let picked = selected == parent.id || selected == child
                  let color = active ? Color.teal : (picked ? .accentColor : parent.kind == .sequence ? parent.kind.tint : .secondary)
                  var path = Path()
                  path.move(to: CGPoint(x: x1, y: y1))
                  let mid = (y1 + y2) / 2
                  path.addCurve(to: CGPoint(x: x2, y: y2 - 3 * arrow), control1: CGPoint(x: x1, y: mid),
                                control2: CGPoint(x: x2, y: mid))
                  path.addLine(to: CGPoint(x: x2, y: y2 - 3))
                  path.move(to: CGPoint(x: x2 - arrow, y: y2 - 3 - 1.5 * arrow))
                  path.addLine(to: CGPoint(x: x2, y: y2 - 3))
                  path.addLine(to: CGPoint(x: x2 + arrow, y: y2 - 3 - 1.5 * arrow))
                  context.stroke(path, with: .color(color.opacity(active || picked ? 0.9 : 0.47)),
                                 style: StrokeStyle(lineWidth: max(1, 0.65 / zoom) * (active ? 2.7 : 1.2), lineCap: .round, lineJoin: .round))
                  if parent.kind == .sequence {
                    let center = CGPoint(x: x2, y: y2 - 3 * arrow - 12)
                    let radius = min(16, 10 / zoom)
                    let badge = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                    context.fill(Path(ellipseIn: badge), with: .color(color))
                    context.draw(Text("\(index + 1)").font(.system(size: radius * 1.2, weight: .bold)).foregroundColor(.white), at: center)
                  }
                }
              }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)

            #if os(macOS)
            GraphPanSurface(nodeFrames: layout.centers.values.map { point in
              CGRect(x: point.x - tileSize.width / 2, y: point.y - tileSize.height / 2,
                     width: tileSize.width, height: tileSize.height)
            }).accessibilityHidden(true)
            #endif

            ForEach(Array(layout.headers.enumerated()), id: \.offset) { _, entry in
              Text(ke(entry.0))
                .font(.system(size: min(21, 12 / zoom), weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.65)
                .foregroundStyle(.secondary)
                .frame(width: GraphLayout.headerWidth - 12, alignment: .leading)
                .position(entry.1)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
            ForEach(document.nodes) { node in
              if let point = layout.centers[node.id] {
                tile(node, size: tileSize, zoom: zoom).id(node.id).position(point)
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

  private func drawReturn(_ edge: GraphLayout.ReturnEdge, layout: GraphLayout, zoom: CGFloat, in context: inout GraphicsContext) {
    guard let a = layout.centers[edge.from], let b = layout.centers[edge.to] else { return }
    let active = edge.priority == nil && followsRoute(from: edge.sequence, to: edge.to)
    let picked = selected == edge.sequence || selected == edge.to || selected == edge.from
    let color = active ? Color.teal : picked ? .accentColor : edge.priority == nil ? NodeKind.sequence.tint : .orange
    let bottom = a.y + layout.tileSize.height / 2
    let y = bottom + 32 + CGFloat(edge.lane) * 38
    let arrow = min(10, 5 / zoom)
    var path = Path()
    let from = a.x + (edge.priority == nil ? 0 : 26)
    let to = b.x - (edge.priority == nil ? 0 : 26)
    path.move(to: CGPoint(x: from, y: bottom + 3))
    path.addArc(tangent1End: CGPoint(x: from, y: y), tangent2End: CGPoint(x: to, y: y), radius: 12)
    path.addArc(tangent1End: CGPoint(x: to, y: y), tangent2End: CGPoint(x: to, y: bottom), radius: 12)
    path.addLine(to: CGPoint(x: to, y: bottom + 3))
    path.move(to: CGPoint(x: to - arrow, y: bottom + 3 + arrow * 1.5))
    path.addLine(to: CGPoint(x: to, y: bottom + 3))
    path.addLine(to: CGPoint(x: to + arrow, y: bottom + 3 + arrow * 1.5))
    context.stroke(path, with: .color(color.opacity(active || picked ? 1 : 0.75)),
                   style: StrokeStyle(lineWidth: max(1.5, (active ? 2.5 : 1.3) / zoom), lineCap: .round, lineJoin: .round))
    if let priority = edge.priority {
      let point = CGPoint(x: from + 26 * (from < to ? 1 : -1), y: y)
      context.fill(Path(ellipseIn: CGRect(x: point.x - 11, y: point.y - 11, width: 22, height: 22)), with: .color(color))
      context.draw(Text("\(priority)").font(.system(size: 13, weight: .bold)).foregroundColor(.white), at: point)
    }
  }

  private func followsRoute(from start: String, to end: String) -> Bool {
    guard let activity else { return false }
    if activity.path.last == start && activity.stepIDs.contains(end) { return true }
    return zip(activity.path, activity.path.dropFirst()).contains { $0 == start && $1 == end }
  }

  private func tile(_ node: KnowledgeNode, size: CGSize, zoom: CGFloat) -> some View {
    let active = activity?.contains(node.id) == true || workspaceKind == node.kind
    let current = activity?.location.last == node.id
    let focused = selected == node.id
    let border: Color = current ? .teal : focused ? .accentColor : active ? .teal : .secondary.opacity(0.33)
    let icon = Image(systemName: current ? "record.circle.fill" : node.runOnSelection ? NodeKind.automatic.icon : node.kind.icon)
      .foregroundStyle(active ? Color.teal : node.kind.tint)
    return Button { select(node.id) } label: {
      Group {
        if zoom < 0.72 {
          VStack(spacing: 5) {
            if size.height > 100 { icon.font(.system(size: min(34, 13 / zoom))) }
            Text(verbatim: title(for: node))
              .font(.system(size: min(32, 12 / zoom, size.height * 0.28), weight: .semibold))
              .lineLimit(2).minimumScaleFactor(0.68).multilineTextAlignment(.center)
          }
        } else {
          HStack(spacing: 9) {
            icon.frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
              Text(verbatim: title(for: node)).font(.callout.weight(.semibold))
                .lineLimit(1).minimumScaleFactor(0.84)
              Text(verbatim: node.runOnSelection ? ke("Run on selection") : node.isGoalAssessment ? ke("Goal check") : node.onRender ? ke("On new render") :
                (node.kind.isMethod || node.kind == .automatic || node.description.isEmpty ? node.kind.title : node.description))
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
          }
        }
      }
      .padding(.horizontal, zoom < 0.72 ? 6 : 11)
      .frame(width: size.width, height: size.height)
      .background(.teal.opacity(current ? 0.2 : 0), in: RoundedRectangle(cornerRadius: 7))
      .background(.background, in: RoundedRectangle(cornerRadius: 7))
      .background {
        if active { RoundedRectangle(cornerRadius: 7).fill(.teal.opacity(0.15)).padding(-3) }
      }
      .overlay {
        RoundedRectangle(cornerRadius: 7).strokeBorder(border, lineWidth: max(1, 0.75 / zoom) * (current ? 3 : focused || active ? 2 : 1))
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
