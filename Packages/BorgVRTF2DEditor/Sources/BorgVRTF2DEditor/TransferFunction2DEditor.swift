import BorgVRTF2D
import SwiftUI
import UniformTypeIdentifiers
import simd

private struct TF2DDocument: FileDocument {
  static let type = UTType(exportedAs: "de.uni-due.borgvr.tf2d", conformingTo: .json)
  static let readableContentTypes = [type]
  let function: TransferFunction2D

  init(_ function: TransferFunction2D) { self.function = function }

  init(configuration: ReadConfiguration) throws {
    guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
    function = try TransferFunction2D(data: data)
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: try function.encoded())
  }
}

@MainActor
@Observable
final class TF2DBakeQueue {
  private(set) var draft: [TF2DPrimitive]?
  private var baking: Task<Void, Never>?
  private(set) var baseRevision: UInt64?

  /// Draw handles immediately. At most one LUT is in flight and one more is pending.
  func submit(_ shapes: [TF2DPrimitive], to function: Binding<TransferFunction2D>) {
    draft = shapes
    guard baking == nil else { return }
    baseRevision = function.wrappedValue.revision
    baking = Task { @MainActor [self] in
      while let pending = draft {
        let tf = await Task.detached(priority: .userInitiated) { TransferFunction2D(pending) }.value
        guard !Task.isCancelled else { return }
        guard function.wrappedValue.revision == baseRevision else { cancel(); return }
        baseRevision = tf.revision
        function.wrappedValue = tf
        if draft == pending { draft = nil }
      }
      baking = nil
    }
  }

  func cancel() {
    baking?.cancel()
    baking = nil
    draft = nil
    baseRevision = nil
  }

  func finish(_ function: Binding<TransferFunction2D>) {
    if let draft, baseRevision == function.wrappedValue.revision {
      function.wrappedValue = TransferFunction2D(draft)
    }
    cancel()
  }
}

#if os(iOS)
private struct TF2DToolbarButtonStyle: ButtonStyle {
  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .frame(minWidth: 44, minHeight: 44)
      .contentShape(Rectangle())
      .foregroundStyle(isEnabled ? Color.accentColor : Color.secondary.opacity(0.5))
      .opacity(configuration.isPressed ? 0.5 : 1)
  }
}
#endif

public struct TransferFunction2DEditor: View {
  @Binding var function: TransferFunction2D
  let histogramCounts: [UInt64]?
  let channel: Int
  @ObservedObject var probe: TF2DProbe
  let sample: TF2DProbe.Sample
  var onClose: (() -> Void)?

  @State private var queue = TF2DBakeQueue()
#if os(iOS)
  @Environment(\.verticalSizeClass) private var verticalSizeClass
#endif
  @State private var selection: UUID?
  @State private var polygon: [SIMD2<Float>]?
  @State private var viewport = TF2DViewport()
  @State private var panning = false
  @State private var intensity = 0.85
  @State private var showHistogram = false
  @State private var histogramImage: CGImage?
  @State private var colors: CGImage?
  @State private var importing = false
  @State private var exporting = false
  @State private var fileError: String?
  @Environment(\.self) private var environment

  private var primitives: [TF2DPrimitive] { queue.draft ?? function.primitives }
  private var full: Bool { primitives.count >= TransferFunction2D.maximumPrimitives }
  private var selected: TF2DPrimitive? { primitives.first { $0.id == selection } }

  /// Counts are optional, with one 256 x 256 plane per channel, scalar varying fastest.
  /// Share the probe with the display surface; the binding receives committed edits only.
  public init(function: Binding<TransferFunction2D>, histogramCounts: [UInt64]?, channel: Int,
              probe: TF2DProbe, sample: @escaping TF2DProbe.Sample, onClose: (() -> Void)? = nil) {
    _function = function
    self.histogramCounts = histogramCounts
    self.channel = channel
    self.probe = probe
    self.sample = sample
    self.onClose = onClose
  }

  public var body: some View {
    VStack(spacing: 8) {
      toolbar
      if probe.mode != .off {
        plot
        probeControls
      } else {
        editingArea
      }
    }
    .onChange(of: probe.point) {
      if probe.mode == .eyedropper, let point = probe.point, viewport.zoom > 1 {
        viewport.pan(to: point)
      }
    }
    .onChange(of: probe.radius) { probe.refresh(in: function) }
    .onChange(of: probe.thickness) { probe.refresh(in: function) }
    .onChange(of: probe.isolated) { probe.refresh(in: function) }
    .onChange(of: histogramCounts, initial: true) {
      if probe.mode == .arc { probe.stop() }
      histogramImage = TF2DPreview.histogram(histogramCounts, channel: channel)
    }
    .onChange(of: function.revision, initial: true) {
      if queue.draft != nil && queue.baseRevision != function.revision { queue.cancel() }
      colors = TF2DPreview.colors(function)
      if selected == nil { selection = function.primitives.last?.id }
      probe.refresh(in: function)
    }
    .onDisappear {
      probe.stop()
      queue.finish($function)
    }
#if os(macOS)
    .onExitCommand { probe.stop() }
#endif
    .fileImporter(isPresented: $importing, allowedContentTypes: [TF2DDocument.type, .json]) { result in
      do {
        let url = try result.get()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        replace(try TransferFunction2D(contentsOf: url))
      } catch {
        fileError = error.localizedDescription
      }
    }
    .fileExporter(isPresented: $exporting, document: TF2DDocument(function),
                  contentType: TF2DDocument.type, defaultFilename: "TransferFunction.tf2d") { result in
      if case .failure(let error) = result { fileError = error.localizedDescription }
    }
    .alert("2D transfer function", isPresented: Binding(
      get: { fileError != nil }, set: { if !$0 { fileError = nil } }
    )) { Button("OK") { fileError = nil } } message: { Text(fileError ?? "") }
  }

  @ViewBuilder private var editingArea: some View {
#if os(macOS)
      HStack(alignment: .top, spacing: 12) {
        plot
        inspector().frame(width: 225)
      }
#elseif os(iOS)
      if UIDevice.current.userInterfaceIdiom == .pad {
        GeometryReader { area in
          if area.size.width >= 760 && area.size.width > area.size.height {
            sideBySide(inspectorWidth: 284, stackedControls: true)
          } else {
            VStack(spacing: 8) {
              plot
              inspector()
            }
          }
        }
      } else if verticalSizeClass == .compact {
        sideBySide(inspectorWidth: 232, stackedControls: false)
      } else {
        plot
        inspector()
      }
#elseif os(visionOS)
      sideBySide(inspectorWidth: 340, stackedControls: true, spacing: 20)
#endif
  }

  private func sideBySide(inspectorWidth: CGFloat, stackedControls: Bool, spacing: CGFloat = 12) -> some View {
    HStack(alignment: .top, spacing: spacing) {
      plot
      ScrollView { inspector(stacked: stackedControls) }.frame(width: inspectorWidth)
    }
  }

  private var plot: some View {
    VStack(spacing: 3) {
      HStack(spacing: 4) {
        Text("Gradient magnitude").font(.caption).fixedSize()
          .rotationEffect(.degrees(-90)).frame(width: 16)
        TransferFunction2DCanvas(shapes: primitives, colors: colors,
          histogram: histogramImage, intensity: intensity, viewport: $viewport,
          selection: $selection, polygon: $polygon, panning: panning,
          probeMode: probe.mode, probeRegion: probe.ellipse, probeArc: probe.arc,
          preview: { probe.preview(at: $0, in: function, pin: $1) }, acceptArc: acceptArc,
          adjustThickness: { delta in
            let range = TF2DArc.thicknessRange
            probe.thickness = simd_clamp(probe.thickness + delta, range.lowerBound, range.upperBound)
          }, change: update)
      }
      HStack {
        Text((viewport.center.x - 0.5 / viewport.zoom).formatted(.percent.precision(.fractionLength(1))))
        Spacer()
        Text("Scalar value")
        Spacer()
        Text((viewport.center.x + 0.5 / viewport.zoom).formatted(.percent.precision(.fractionLength(1))))
      }
      .font(.caption).foregroundStyle(.secondary).monospacedDigit().padding(.leading, 20)
    }
    .frame(minHeight: probe.mode == .off ? 208 : 96, maxHeight: .infinity)
  }

  private var probeControls: some View {
    HStack(spacing: 8) {
      Group {
        if probe.mode == .arc && probe.arc == nil {
          if probe.point == nil { Text("Automatic arc") }
          else { Text("No arc found") }
        } else if let point = probe.point {
          let format = FloatingPointFormatStyle<Float>.Percent.percent.precision(.fractionLength(1))
          Text(verbatim: "\(point.x.formatted(format)) · \(point.y.formatted(format))")
            .monospacedDigit()
        } else {
          switch probe.status {
            case .loading: ProgressView().controlSize(.small)
            case .background: Text("No volume hit")
            case .unavailable: Text("Sample unavailable")
            case .idle:
              if probe.mode == .preview { Text("Volume preview") }
              else { Text("Volume eyedropper") }
          }
        }
      }
      .font(.caption).lineLimit(1).minimumScaleFactor(0.75)
      Spacer(minLength: 0)
      if probe.mode == .arc {
        Label("Thickness", systemImage: "arrow.up.and.down").labelStyle(.iconOnly).help("Thickness")
        Slider(value: $probe.thickness, in: TF2DArc.thicknessRange) { Text("Thickness") }
          .labelsHidden().frame(minWidth: 60, maxWidth: 180)
        Text(probe.thickness.formatted(.percent.precision(.fractionLength(1))))
          .font(.caption).monospacedDigit()
      } else {
        Image(systemName: "circle.dotted").foregroundStyle(.secondary)
        Slider(value: $probe.radius, in: (1 / 255)...0.2) { Text("Radius") }
          .frame(minWidth: 60, maxWidth: 180)
      }
      if probe.mode == .preview || probe.mode == .arc {
        Toggle(isOn: $probe.isolated) { Image(systemName: "circle.lefthalf.filled") }
          .toggleStyle(.button).accessibilityLabel("Isolate selection").help("Isolate selection")
      }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private func toggleProbe(_ mode: TF2DProbe.Mode) {
    panning = false
    if probe.mode == mode { probe.stop(); return }
    let point = probe.point
    probe.activate(mode, channel: channel, histogram: histogramCounts, sample: sample)
    if let point { probe.preview(at: point, in: function, pin: true) }
  }

  private func acceptArc() {
    let revision = function.revision
    probe.acceptArc { shape in
      probe.stop()
      if function.revision == revision { append(shape) }
    }
  }

  private func tool(_ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).frame(minWidth: 18, minHeight: 20)
    }
    .accessibilityLabel(Text(title))
    .help(Text(title))
  }

  private var toolbar: some View {
    HStack(spacing: 6) {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          if let points = polygon {
            tool("Finish polygon", "checkmark") {
              if let shape = TF2DPrimitive.polygon(points) { append(shape) }
            }.disabled(TF2DPrimitive.polygon(points) == nil)
            tool("Undo point", "arrow.uturn.backward") { _ = polygon?.popLast() }.disabled(points.isEmpty)
            tool("Cancel", "xmark") { polygon = nil }
            Text("Polygon: \(points.count)").font(.caption)
          } else {
            tool("Volume preview", probe.mode == .preview ? "viewfinder.circle.fill" : "viewfinder.circle") {
              toggleProbe(.preview)
            }
            tool("Volume eyedropper", probe.mode == .eyedropper ? "eyedropper.full" : "eyedropper") {
              toggleProbe(.eyedropper)
            }
            if histogramImage != nil {
              tool("Automatic arc", "rainbow") { toggleProbe(.arc) }
                .disabled(full && probe.mode != .arc)
            }
            Divider()
            if probe.mode == .off {
              Group {
                tool("Add ellipse", "oval") { add(.ellipse) }
                tool("Add rectangle", "rectangle") { add(.rectangle) }
                tool("Draw polygon", "pentagon") { polygon = []; selection = nil; panning = false }
              }.disabled(full)
            } else if probe.mode == .arc {
              tool("Add arc", "checkmark", action: acceptArc)
                .disabled(full || probe.arc == nil)
              tool("Clear preview", "pin.slash") { probe.preview(at: nil, in: function, pin: true) }
              tool("Cancel", "xmark") { probe.stop() }
            } else {
              tool("Add ellipse", "plus.circle") {
                guard let ellipse = probe.ellipse else { return }
                probe.stop()
                append(ellipse)
              }.disabled(full || probe.point == nil)
              if probe.mode == .preview {
                tool("Clear preview", "pin.slash") { probe.activate(.preview, channel: channel) }
              }
            }
          }
          Divider()
          tool("Zoom out", "minus.magnifyingglass") { viewport.setZoom(viewport.zoom / 2) }
            .disabled(viewport.zoom == 1)
          tool("Zoom in", "plus.magnifyingglass") { viewport.setZoom(viewport.zoom * 2) }
            .disabled(viewport.zoom == 16)
          tool("Pan", panning ? "hand.raised.fill" : "hand.raised") { panning.toggle() }
            .disabled(viewport.zoom == 1 || polygon != nil)
          tool("Fit", "arrow.up.left.and.down.right.magnifyingglass") {
            viewport = TF2DViewport(); panning = false
          }
          if histogramImage != nil {
            tool("Histogram", "chart.bar.xaxis") { showHistogram.toggle() }
              .popover(isPresented: $showHistogram) {
                VStack {
                  Text("Histogram")
                  Slider(value: $intensity, in: 0...1) { Text("Histogram") }
                }.frame(width: 180).padding()
              }
          }
        }
#if !os(iOS)
        .padding(.vertical, 2)
#endif
      }
      Menu {
        Button("Load .tf2d", systemImage: "folder") { importing = true }
        Button("Save .tf2d", systemImage: "square.and.arrow.down") { queue.finish($function); exporting = true }
        Divider()
        Button("Reset", systemImage: "arrow.counterclockwise") { replace(.initial) }
      } label: { Image(systemName: "ellipsis.circle") }
      .fixedSize().accessibilityLabel("2D transfer function")
      if let onClose { tool("Close", "xmark", action: onClose) }
    }
#if os(iOS)
    .buttonStyle(TF2DToolbarButtonStyle())
    .frame(minHeight: 44)
#endif
    .fixedSize(horizontal: false, vertical: true)
    .onChange(of: viewport.zoom) { if viewport.zoom == 1 { panning = false } }
  }

  private func inspector(stacked: Bool = false) -> some View {
    VStack(alignment: .leading, spacing: stacked ? 18 : 8) {
      ScrollViewReader { reader in
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 5) {
            ForEach(Array(primitives.enumerated()), id: \.element.id) { index, shape in
              Button {
                selection = shape.id; polygon = nil; panning = false
              } label: {
                HStack(spacing: 4) {
                  Image(systemName: shape.visible ? shape.icon : "eye.slash")
                    .foregroundStyle(shape.subtract ? Color.orange : Color(linear: shape.color))
                  Text("\(index+1)").monospacedDigit()
                }
                .padding(.horizontal, 7).frame(minHeight: 29)
                .background(selection == shape.id ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.1),
                            in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5)
                  .stroke(selection == shape.id ? Color.accentColor : .clear))
              }.buttonStyle(.plain).id(shape.id)
            }
          }.padding(1)
        }
        .onChange(of: selection) { if let selection { reader.scrollTo(selection) } }
      }
      .fixedSize(horizontal: false, vertical: true)
      if let shape = selected {
        HStack(spacing: 6) {
          tool("Visibility", shape.visible ? "eye" : "eye.slash") {
            modify(shape) { $0.visible.toggle() }
          }
          tool("Cut out", shape.subtract ? "minus.circle.fill" : "minus.circle") {
            modify(shape) { $0.subtract.toggle() }
          }.tint(shape.subtract ? .orange : .accentColor)
          Spacer(minLength: 0)
          tool("Duplicate", "plus.square.on.square") {
            var copy = shape
            copy.id = UUID()
            copy.center = simd_clamp(copy.center + 0.035 / viewport.zoom, .zero, SIMD2(repeating: 1))
            append(copy)
          }.disabled(full)
          tool("Delete", "trash") {
            let remaining = primitives.filter { $0.id != shape.id }
            selection = remaining.last?.id
            queue.submit(remaining, to: $function)
          }
        }
        if !shape.subtract {
          HStack {
            colorPicker(shape, \.color, "Color")
            tool("Color gradient", shape.gradient ? "circle.lefthalf.filled" : "circle") {
              modify(shape) { $0.gradient.toggle() }
            }
            if shape.gradient {
              colorPicker(shape, \.endColor, "End color")
              tool("Swap colors", "arrow.left.arrow.right") {
                modify(shape) { ($0.color, $0.endColor) = ($0.endColor, $0.color) }
              }
            }
          }
        }
        slider("Opacity", shape, \.opacity, stacked: stacked)
        if let arc = shape.arc {
          let range = TF2DArc.thicknessRange.lowerBound...arc.maxThickness
          let value = Binding(get: { arc.thickness }, set: { v in modify(shape) { $0.thickness = v } })
          slider("Thickness", value: value, range: range, stacked: stacked)
        }
        slider("Soft edge", shape, \.softness, stacked: stacked)
        slider("Rotation", shape, \.rotation, stacked: stacked, angle: true)
        if shape.gradient && !shape.subtract {
          slider("Direction", shape, \.gradientAngle, stacked: stacked, angle: true)
        }
      } else {
        Text("No shape selected").font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  @ViewBuilder
  private func slider(_ label: LocalizedStringKey, _ shape: TF2DPrimitive,
                      _ key: WritableKeyPath<TF2DPrimitive, Float>, stacked: Bool, angle: Bool = false) -> some View {
    let value = Binding(get: { shape[keyPath: key] }, set: { newValue in
      modify(shape) { $0[keyPath: key] = newValue }
    })
    slider(label, value: value, range: angle ? TF2DPrimitive.angleRange : 0...1, stacked: stacked, angle: angle)
  }

  @ViewBuilder
  private func slider(_ label: LocalizedStringKey, value: Binding<Float>, range: ClosedRange<Float>,
                      stacked: Bool, angle: Bool = false) -> some View {
    let v = value.wrappedValue
    let control = Slider(value: value, in: range) { Text(label) }.labelsHidden()
    let digits = range.upperBound < 1 ? 1 : 0
    let readout = Text(angle ? "\(Int((v * 180 / .pi).rounded()))°" : v.formatted(.percent.precision(.fractionLength(digits))))
      .monospacedDigit()
    if stacked {
      VStack(spacing: 4) {
        HStack {
          Text(label)
          Spacer()
          readout.foregroundStyle(.secondary)
        }.font(.callout)
        control
      }
    } else {
#if os(iOS)
      let labelWidth: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 104 : 78
#else
      let labelWidth: CGFloat = 78
#endif
      HStack(spacing: 6) {
        Text(label).font(.caption).fixedSize(horizontal: false, vertical: true).frame(width: labelWidth, alignment: .leading)
        control
        readout.font(.caption).frame(width: 44, alignment: .trailing)
      }
    }
  }

  private func colorPicker(_ shape: TF2DPrimitive, _ key: WritableKeyPath<TF2DPrimitive, SIMD3<Float>>,
                           _ label: LocalizedStringKey) -> some View {
    ColorPicker(label, selection: Binding(
      get: { Color(linear: shape[keyPath: key]) },
      set: { value in
        let rgb = value.resolve(in: environment)
        modify(shape) {
          $0[keyPath: key] = simd_clamp(SIMD3(rgb.linearRed, rgb.linearGreen, rgb.linearBlue),
                                       .zero, SIMD3(repeating: 1))
        }
      }
    ), supportsOpacity: false).labelsHidden().help(Text(label))
  }

  private func modify(_ shape: TF2DPrimitive, _ edit: (inout TF2DPrimitive) -> Void) {
    guard var active = selected, active.id == shape.id else { return }
    edit(&active)
    update(active)
  }

  private func update(_ shape: TF2DPrimitive) {
    var shapes = primitives
    guard shape.valid, let i = shapes.firstIndex(where: { $0.id == shape.id }), shapes[i] != shape else { return }
    shapes[i] = shape
    queue.submit(shapes, to: $function)
  }

  private func add(_ shape: TF2DPrimitive.Shape) {
    append(TF2DPrimitive(creating: shape, center: viewport.center,
                         size: SIMD2(repeating: 0.32 / viewport.zoom)))
  }

  private func append(_ shape: TF2DPrimitive) {
    guard !full else { return }
    queue.submit(primitives + [shape], to: $function)
    selection = shape.id
    polygon = nil
    panning = false
  }

  private func replace(_ tf: TransferFunction2D) {
    probe.stop()
    queue.cancel()
    viewport = TF2DViewport()
    polygon = nil
    panning = false
    selection = tf.primitives.last?.id
    function = tf
  }
}

private extension Color {
  init(linear rgb: SIMD3<Float>) {
    self.init(.sRGBLinear, red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
  }
}

private extension TF2DPrimitive {
  var icon: String {
    switch shape {
    case .ellipse: "oval.fill"
    case .rectangle: "rectangle.fill"
    case .polygon: "pentagon.fill"
    case .arc: "rainbow"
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
