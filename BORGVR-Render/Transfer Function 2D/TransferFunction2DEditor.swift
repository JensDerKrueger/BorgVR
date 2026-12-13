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

struct TransferFunction2DEditor: View {
  @Binding var function: TransferFunction2D
  let histogram: BorgVRHistogram2D?
  let channel: Int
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

  var body: some View {
    VStack(spacing: 8) {
      toolbar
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
    .onChange(of: histogram, initial: true) {
      histogramImage = TF2DPreview.histogram(histogram, channel: channel)
    }
    .onChange(of: function.revision, initial: true) {
      if queue.draft != nil && queue.baseRevision != function.revision { queue.cancel() }
      colors = TF2DPreview.colors(function)
      if selected == nil { selection = function.primitives.last?.id }
    }
    .onDisappear { queue.finish($function) }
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
          selection: $selection, polygon: $polygon, panning: panning, change: update)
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
    .frame(minHeight: 208, maxHeight: .infinity)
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
            Group {
              tool("Add ellipse", "oval") { add(.ellipse) }
              tool("Add rectangle", "rectangle") { add(.rectangle) }
              tool("Draw polygon", "pentagon") { polygon = []; selection = nil; panning = false }
            }.disabled(full)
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
    let v = shape[keyPath: key]
    let control = Slider(value: Binding(get: { v }, set: { newValue in
      modify(shape) { $0[keyPath: key] = newValue }
    }), in: angle ? -Float.pi...Float.pi : 0...1) { Text(label) }.labelsHidden()
    let readout = Text(angle ? "\(Int((v * 180 / .pi).rounded()))°" : v.formatted(.percent.precision(.fractionLength(0))))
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
    append(TF2DPrimitive(shape: shape, center: viewport.center,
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
    }
  }
}
