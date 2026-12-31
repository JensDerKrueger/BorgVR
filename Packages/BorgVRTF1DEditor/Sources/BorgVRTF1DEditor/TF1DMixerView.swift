import SwiftUI

private func title(_ key: LocalizedStringKey) -> Text {
#if SWIFT_PACKAGE
  Text(key, bundle: .module)
#else
  Text(key)
#endif
}

public enum TF1DEditorMode: Int, CaseIterable {
  case mixer, curves

  public var label: String {
#if SWIFT_PACKAGE
    let bundle = Bundle.module
#else
    let bundle = Bundle.main
#endif
    switch self {
      case .mixer: return String(localized: "Mixer", bundle: bundle)
      case .curves: return String(localized: "Curves", bundle: bundle)
    }
  }
}

extension TF1DYScale {
  public static var logLabel: String {
#if SWIFT_PACKAGE
    String(localized: "Logarithmic Y-axis", bundle: .module)
#else
    String(localized: "Logarithmic Y-axis")
#endif
  }

  public mutating func toggle() {
    self = self == .linear ? .logarithmic : .linear
  }
}

public struct TF1DModePicker: View {
  @AppStorage(TF1DYScale.preferenceKey) private var yScale = TF1DYScale.linear
  @Binding private var selection: TF1DEditorMode

  public init(selection: Binding<TF1DEditorMode>) {
    _selection = selection
  }

  public var body: some View {
    HStack(spacing: 8) {
      Picker(selection: $selection) {
        ForEach(TF1DEditorMode.allCases, id: \.self) { mode in
          Text(mode.label).tag(mode)
        }
      } label: { title("Editor") }
      .labelsHidden()
      .pickerStyle(.segmented)
      .frame(maxWidth: 360)
      Toggle(isOn: Binding(get: { yScale == .logarithmic },
                           set: { yScale = $0 ? .logarithmic : .linear })) {
        Text(verbatim: "Log Y")
      }
      .toggleStyle(.button)
      .fixedSize()
      .help(TF1DYScale.logLabel)
      .accessibilityLabel(TF1DYScale.logLabel)
    }
  }
}

public struct TF1DEditorModes<Drawing: View, Commands: View>: View {
  private let mixer: TF1DMixer
  private let function: AnyObject
  private let channel: Int
  private let revision: () -> UInt64
  private let samples: [SIMD4<UInt8>]
  private let recipe: TF1DMix?
  private let histogram: TransferFunctionHistogram
  private let drawing: Drawing
  private let commands: Commands
  private let apply: ([SIMD4<UInt8>], TF1DMix?) -> Void
  private let mode: TF1DEditorMode

  public init(mode: TF1DEditorMode, mixer: TF1DMixer, function: AnyObject, channel: Int,
              revision: @escaping () -> UInt64,
              samples: [SIMD4<UInt8>], recipe: TF1DMix?, histogram: TransferFunctionHistogram,
              apply: @escaping ([SIMD4<UInt8>], TF1DMix?) -> Void, @ViewBuilder drawing: () -> Drawing,
              @ViewBuilder commands: () -> Commands) {
    self.mode = mode
    self.mixer = mixer
    self.function = function
    self.channel = channel
    self.revision = revision
    self.samples = samples
    self.recipe = recipe
    self.histogram = histogram
    self.apply = apply
    self.drawing = drawing()
    self.commands = commands()
  }

  public var body: some View {
    if mode == .mixer {
      let source = revision()
      BandEditor(mixer: mixer, channel: channel, source: source, committed: samples,
                 recipe: recipe ?? TF1DMix(original: samples),
                 histogram: histogram, commands: commands) { mix in
        guard revision() == source else { return }
        apply(mix.samples(), mix.bands.isEmpty ? nil : mix)
      }
      .id(source)
      .id(ObjectIdentifier(function))
    } else {
      drawing.id(ObjectIdentifier(function))
    }
  }
}

private struct Draft: Equatable {
  var band: TF1DBand
  var solo: Bool
}

private struct BandEditor<Commands: View>: View {
  let mixer: TF1DMixer
  let channel: Int
  let source: UInt64
  let committed: [SIMD4<UInt8>]
  let recipe: TF1DMix
  let histogram: TransferFunctionHistogram
  let commands: Commands
  let commit: (TF1DMix) -> Void
  @AppStorage(TF1DYScale.preferenceKey) private var yScale = TF1DYScale.linear
  @State private var previewOwner = UUID()
  @State private var preview: [SIMD4<UInt8>]?
  @State private var draft: Draft?
  @State private var nextBand = TF1DBand.newBand()
  @GestureState private var placing: Draft?
  @GestureState private var dragging: TF1DBand?
  @Environment(\.self) private var environment

  private var eyeSize: CGFloat {
#if os(macOS)
    32
#else
    44
#endif
  }

  private var ribbonHeight: CGFloat {
    // Keep the plot geometry stable when the first band is committed.
    draft == nil ? eyeSize : 0
  }

  var body: some View {
    VStack(spacing: 8) {
      GeometryReader { proxy in
        let plot = CGSize(width: proxy.size.width, height: max(1, proxy.size.height - ribbonHeight))
        TF1DGraph(transferFunction: TF1DCurves(data: preview ?? committed, yScale: yScale),
                  histogram: histogram, maxSampleCount: max(2, Int(proxy.size.width * 2)),
                  bottomRibbonHeight: ribbonHeight)
          .clipShape(RoundedRectangle(cornerRadius: 6))
          .contentShape(Rectangle())
          .gesture(placementGesture(in: plot))
          .accessibilityAction(named: title("Explore")) {
            if draft == nil { finish(replacing(nextBand)) }
          }
        if ribbonHeight > 0 && !recipe.bands.isEmpty {
          ForEach(recipe.bandsByCenter) { band in
            if band.enabled { bandHandle(band, in: plot) }
          }
          visibilityControls(width: plot.width)
            .frame(width: plot.width, height: ribbonHeight)
            .offset(y: plot.height)
        }
      }
      .frame(minHeight: 56 + ribbonHeight, idealHeight: 150 + ribbonHeight, maxHeight: .infinity)
      if let current = draft {
        // Sliders may still read their binding as the draft leaves the view tree.
        let binding = Binding(get: { draft ?? current }, set: { updated in
          if draft?.band.id == current.band.id { draft = updated }
        })
        ViewThatFits(in: .vertical) {
          adjustment(binding).fixedSize(horizontal: false, vertical: true)
          ScrollView { adjustment(binding) }
        }
        .layoutPriority(1)
      } else {
        commands
      }
    }
    .onChange(of: draft ?? placing ?? dragging.map { Draft(band: $0, solo: false) }) { _, value in
      guard let value else { stopPreview(); return }
      let mix = value.solo
        ? TF1DMix(original: recipe.original, bands: [soloBand(value.band)])
        : replacing(value.band)
      let samples = mix.samples()
      preview = samples
      mixer.show(samples, owner: previewOwner, channel: channel, source: source)
    }
    .onDisappear {
      draft = nil
      stopPreview()
    }
  }

  private func soloBand(_ band: TF1DBand) -> TF1DBand {
    var visible = band
    visible.enabled = true
    return visible
  }

  private func stopPreview() {
    mixer.clear(owner: previewOwner)
    preview = nil
  }

  private func replacing(_ band: TF1DBand) -> TF1DMix {
    var mix = recipe
    if let index = mix.bands.firstIndex(where: { $0.id == band.id }) {
      mix.bands[index] = band
    } else {
      mix.bands.append(band)
    }
    return mix
  }

  private func swatch(_ band: TF1DBand) -> Color {
    Color(.sRGB, red: Double(band.color.x), green: Double(band.color.y), blue: Double(band.color.z))
  }

  private func displayed(_ band: TF1DBand) -> TF1DBand {
    if let dragging, dragging.id == band.id { return dragging }
    return band
  }

  private func placementGesture(in plot: CGSize) -> some Gesture {
    // Keep the random color and ID stable even if GestureState resets before onEnded.
    return DragGesture(minimumDistance: 0)
      .updating($placing) { event, state, _ in
        guard draft == nil, event.startLocation.y < plot.height else { return }
        state = Draft(band: nextBand.positioned(at: event.location, in: plot, yScale: yScale), solo: true)
      }
      .onChanged { event in
        if let band = draft?.band {
          draft?.band = band.positioned(at: event.location.x, width: plot.width)
        }
      }
      .onEnded { event in
        guard draft == nil, event.startLocation.y < plot.height else { return }
        finish(replacing(nextBand.positioned(at: event.location, in: plot, yScale: yScale)))
      }
  }

  private func bandDrag(_ band: TF1DBand, width: CGFloat, height: CGFloat) -> some Gesture {
    // SwiftUI can reset GestureState before onEnded, so derive both values from the original band.
    func adjusted(_ movement: CGSize) -> TF1DBand {
      var result = band.moved(centerBy: Float(movement.width / width))
      result.opacity = yScale.moving(band.opacity, by: -Float(movement.height / height))
      return result
    }
    return DragGesture(minimumDistance: 3, coordinateSpace: .global)
      .updating($dragging) { event, state, _ in
        state = adjusted(event.translation)
      }
      .onEnded { event in
        let changed = adjusted(event.translation)
        if changed != band { commit(replacing(changed)) }
      }
  }

  private func bandHandle(_ band: TF1DBand, in size: CGSize) -> some View {
    let current = displayed(band)
    let x = min(max(14, size.width * CGFloat(current.center)), size.width - 14)
    let y = min(max(8, size.height * CGFloat(1 - yScale.height(for: current.opacity))), size.height - 8)
    return Capsule()
      .fill(swatch(band))
      .overlay(Capsule().strokeBorder(.white, lineWidth: 2))
      .overlay(Capsule().strokeBorder(.black.opacity(0.7)))
      .frame(width: 28, height: 16)
      .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
      .frame(width: 40, height: 40)
      .contentShape(Rectangle())
      .gesture(bandDrag(band, width: max(1, size.width), height: size.height))
      .onTapGesture(count: 2) { draft = Draft(band: band, solo: false) }
      .position(x: x, y: y)
      .zIndex(dragging?.id == band.id ? 1 : 0)
      .help(title("Drag to move the band and change opacity. Double-click to edit."))
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(Text("\(title("Opacity")) \(band.center, format: .number)"))
      .accessibilityValue(Text(current.opacity, format: .percent))
      .accessibilityAction(named: title("Edit band")) { draft = Draft(band: band, solo: false) }
      .accessibilityAdjustableAction { direction in
        let changed = band.moved(opacityBy: direction == .increment ? 0.05 : -0.05)
        if changed != band { commit(replacing(changed)) }
      }
  }

  private func toggleVisibility(_ band: TF1DBand) {
    var changed = band
    changed.enabled.toggle()
    commit(replacing(changed))
  }

  private func visibilityControls(width: CGFloat) -> some View {
    let bands = recipe.bands.map(displayed).sorted { $0.center < $1.center }
    let eyes = eyePositions(bands, width: width)
    return ZStack {
      ForEach(bands) { band in
        if let x = eyes[band.id] {
          Button { toggleVisibility(band) } label: {
            Image(systemName: band.enabled ? "eye.fill" : "eye.slash")
              .font(.system(size: eyeSize * 0.41, weight: .medium))
              .foregroundStyle(.white)
              .frame(width: eyeSize - 4, height: eyeSize - 8)
              .background(.black.opacity(band.enabled ? 0.78 : 0.58), in: Capsule())
              .overlay(Capsule().strokeBorder(swatch(band), lineWidth: 2))
              .frame(width: eyeSize, height: eyeSize)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help(title("Band visibility"))
          .accessibilityLabel(Text("\(title("Band visibility")) \(band.center, format: .number)"))
          .accessibilityAddTraits(band.enabled ? .isSelected : [])
          .position(x: x, y: eyeSize / 2)
        }
      }
      Menu {
        Toggle(isOn: Binding(get: { recipe.includeOriginal }, set: { include in
          var mix = recipe
          mix.includeOriginal = include
          commit(mix)
        })) { title("Original curve") }
        Divider()
        ForEach(bands) { band in
          Menu {
            Button { draft = Draft(band: band, solo: !band.enabled) } label: { title("Edit band") }
            Toggle(isOn: Binding(get: { band.enabled }, set: { _ in toggleVisibility(band) })) {
              title("Band visibility")
            }
          } label: {
            Label {
              Text(band.center, format: .number.precision(.fractionLength(3)))
            } icon: {
              Image(systemName: band.enabled ? "eye" : "eye.slash")
            }
          }
        }
      } label: {
        Image(systemName: "ellipsis.circle.fill")
          .font(.system(size: eyeSize * 0.66))
          .foregroundStyle(.white, Color.black.opacity(0.75))
          .frame(width: eyeSize, height: eyeSize)
          .contentShape(Rectangle())
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      .accessibilityLabel(title("Mixer"))
      .help(title("Mixer"))
      .position(x: width - eyeSize / 2, y: eyeSize / 2)
    }
  }

  // Keep the eyes centered unless adjacent bands would share a hit target.
  // Very dense mixes remain fully accessible through the menu.
  private func eyePositions(_ bands: [TF1DBand], width: CGFloat) -> [UUID: CGFloat] {
    var positions: [UUID: CGFloat] = [:]
    let count = min(bands.count, max(0, Int(width / eyeSize) - 1))
    var minimum = eyeSize / 2
    for (index, band) in bands.prefix(count).enumerated() {
      let maximum = width - eyeSize * (CGFloat(count - index) + 0.5)
      let x = min(maximum, max(minimum, CGFloat(band.center) * width))
      positions[band.id] = x
      minimum = x + eyeSize
    }
    return positions
  }

  private func adjustment(_ value: Binding<Draft>) -> some View {
    let band = value.band
    let style = HStack(spacing: 10) {
      Picker(selection: band.shape) {
        title("Pulse").tag(TF1DBand.Shape.pulse)
        title("Soft pulse").tag(TF1DBand.Shape.smooth)
        title("Gaussian").tag(TF1DBand.Shape.gaussian)
      } label: { title("Shape") }
      .labelsHidden()
      .pickerStyle(.menu)
      .fixedSize()
      ColorPicker(selection: Binding(get: { swatch(band.wrappedValue) }, set: { color in
        let c = color.resolve(in: environment)
        band.color.wrappedValue = SIMD3(c.red, c.green, c.blue).clamped(lowerBound: .zero, upperBound: .one)
      }), supportsOpacity: false) { title("Color") }
      .labelsHidden()
      Spacer(minLength: 0)
      Toggle(isOn: value.solo) { title("Solo") }.toggleStyle(.button)
    }
    let actions = HStack {
      Button(role: .destructive) {
        var mix = recipe
        mix.bands.removeAll { $0.id == band.wrappedValue.id }
        finish(mix)
      } label: { Image(systemName: "trash") }
      .help(title("Remove band"))
      .accessibilityLabel(title("Remove band"))
      Spacer(minLength: 0)
      Button { draft = nil } label: { title("Cancel") }
      Button { finish(replacing(band.wrappedValue)) } label: { title("Apply") }
        .buttonStyle(.borderedProminent)
    }
    return VStack(spacing: 6) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) {
          style
          actions
        }
        VStack {
          style
          actions
        }
      }
      slider(title("Center"), band.center)
      slider(title("Width"), band.width, minimum: 1 / Float(max(2, recipe.original.count - 1)))
      slider(title("Opacity"), band.opacity)
    }
  }

  private func finish(_ mix: TF1DMix) {
    draft = nil
    stopPreview()
    commit(mix)
  }

  private func slider(_ label: Text, _ value: Binding<Float>, minimum: Float = 0) -> some View {
    HStack {
      label.frame(minWidth: 85, alignment: .leading)
      Slider(value: value, in: minimum...1) { label }
        .labelsHidden()
      Text(value.wrappedValue, format: .number.precision(.fractionLength(3)))
        .monospacedDigit().fixedSize()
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
