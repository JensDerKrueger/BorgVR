#if os(macOS) || os(iOS)
import SwiftUI

public struct TransferFunction1DEditor<Channels: TF1DChannels, Commands: View>: View {
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Binding private var samples: [SIMD4<UInt8>]
  @Binding private var channels: Channels
  @State private var stroke = TF1DStroke()
  @State private var refresh: UInt64 = 0
  private let revision: UInt64
  private let histogram: TransferFunctionHistogram
  private let flexibleHeight: Bool
  private let onEnd: () -> Void
  private let commands: (CGFloat?) -> Commands

  public init(samples: Binding<[SIMD4<UInt8>]>, revision: UInt64, channels: Binding<Channels>,
              histogram: TransferFunctionHistogram, flexibleHeight: Bool,
              onEnd: @escaping () -> Void, @ViewBuilder commands: @escaping (CGFloat?) -> Commands) {
    _samples = samples
    _channels = channels
    self.revision = revision
    self.histogram = histogram
    self.flexibleHeight = flexibleHeight
    self.onEnd = onEnd
    self.commands = commands
  }

  public var body: some View {
    VStack(spacing: 10) {
      GeometryReader { geometry in
        CachedTransferFunctionPreview(transferFunction: TF1DCurves(data: samples),
                                      histogram: histogram, revision: revision, refreshToken: refresh)
          .clipShape(RoundedRectangle(cornerRadius: 8))
          .contentShape(Rectangle())
          .gesture(DragGesture(minimumDistance: 0)
            .onChanged { value in
              guard geometry.size.width > 0, geometry.size.height > 0 else { return }
              stroke.paint(&samples, at: value.location, in: geometry.size, channels: channels.indices)
              refresh &+= 1
            }
            .onEnded { _ in
              stroke = TF1DStroke()
              onEnd()
            })
      }
      .frame(minHeight: 150, maxHeight: flexibleHeight ? .infinity : 150)
      transferFunctionToolbar
    }
  }

  @ViewBuilder
  private var transferFunctionToolbar: some View {
    if horizontalSizeClass == .compact {
      twoLineTransferFunctionToolbar
    } else {
      adaptiveTransferFunctionToolbar
    }
  }

  private var adaptiveTransferFunctionToolbar: some View {
    ViewThatFits(in: .horizontal) {
      oneLineTransferFunctionToolbar
      twoLineTransferFunctionToolbar
    }
  }

  private var oneLineTransferFunctionToolbar: some View {
    HStack(spacing: 12) {
      channelControls
      Spacer(minLength: 8)
      commands(220)
    }
  }

  private var twoLineTransferFunctionToolbar: some View {
    VStack(spacing: 8) {
      HStack(spacing: 12) {
        channelControls
        Spacer(minLength: 0)
      }

      HStack(spacing: 12) {
        commands(nil)
      }
    }
  }

  private var channelControls: some View {
    HStack(spacing: 10) {
      channelButton(
        "R",
        color: .red,
        activeForeground: .white,
        help: "tf_editor_red_channel_help",
        isSelected: channels.red
      ) {
        channels.red.toggle()
      }
      channelButton(
        "G",
        color: .green,
        activeForeground: .white,
        help: "tf_editor_green_channel_help",
        isSelected: channels.green
      ) {
        channels.green.toggle()
      }
      channelButton(
        "B",
        color: .blue,
        activeForeground: .white,
        help: "tf_editor_blue_channel_help",
        isSelected: channels.blue
      ) {
        channels.blue.toggle()
      }
      channelButton(
        "A",
        color: .white,
        activeForeground: .black,
        help: "tf_editor_alpha_channel_help",
        isSelected: channels.opacity
      ) {
        channels.opacity.toggle()
      }
    }
  }

  private func channelButton(
    _ title: String,
    color: Color,
    activeForeground: Color,
    help: LocalizedStringKey,
    isSelected: Bool,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      ZStack(alignment: .topTrailing) {
        RoundedRectangle(cornerRadius: 7)
          .fill(isSelected ? color : Color.secondary.opacity(0.16))
          .overlay {
            RoundedRectangle(cornerRadius: 7)
              .strokeBorder(
                isSelected ? Color.primary : Color.secondary.opacity(0.5),
                lineWidth: isSelected ? 2.5 : 1
              )
          }
          .shadow(
            color: isSelected ? color.opacity(0.45) : .clear,
            radius: 4,
            x: 0,
            y: 0
          )

        VStack {
          Spacer()
          HStack {
            Text(title)
              .font(.headline.weight(isSelected ? .black : .semibold))
              .monospaced()
              .foregroundStyle(isSelected ? activeForeground : Color.secondary)
            Spacer()
          }
        }
        .padding(.leading, 7)
        .padding(.bottom, 3)

        if isSelected {
          Image(systemName: "checkmark.circle.fill")
            .font(.system(size: 12, weight: .bold))
            .symbolRenderingMode(.palette)
            .foregroundStyle(activeForeground, color)
            .background(Circle().fill(color))
            .offset(x: 4, y: -4)
        }
      }
      .frame(width: 34, height: 30)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .help(help)
    .accessibilityLabel(help)
  }
}

private struct CachedTransferFunctionPreview: View {
  private struct CacheKey: Hashable {
    let histogram: TransferFunctionHistogram
    let revision: UInt64
    let refreshToken: UInt64
    let pixelWidth: Int
    let pixelHeight: Int
  }

  let transferFunction: TF1DCurves
  let histogram: TransferFunctionHistogram
  let revision: UInt64
  let refreshToken: UInt64

  @Environment(\.displayScale) private var displayScale
  @State private var cachedImage: CGImage?

  var body: some View {
    GeometryReader { geometry in
      let size = CGSize(
        width: max(1, geometry.size.width),
        height: max(1, geometry.size.height)
      )
      let key = CacheKey(
        histogram: histogram,
        revision: revision,
        refreshToken: refreshToken,
        pixelWidth: max(1, Int((size.width * displayScale).rounded())),
        pixelHeight: max(1, Int((size.height * displayScale).rounded()))
      )

      Group {
        if let cachedImage {
          Image(decorative: cachedImage, scale: displayScale, orientation: .up)
            .resizable()
            .interpolation(.high)
        } else {
          Color.black
        }
      }
      .transaction { transaction in
        transaction.animation = nil
        transaction.disablesAnimations = true
      }
      .task(id: key) {
        cachedImage = renderImage(size: size, scale: displayScale)
      }
    }
  }

  @MainActor
  private func renderImage(size: CGSize, scale: CGFloat) -> CGImage? {
    let maxSampleCount = max(2, Int((size.width * scale).rounded(.up)))
    let content = Canvas(opaque: true, colorMode: .nonLinear) { context, canvasSize in
      let rect = CGRect(origin: .zero, size: canvasSize)
      transferFunction.drawCheckerboard(in: context, rect: rect)
      histogram.draw(in: context, rect: rect, color: .black)
      transferFunction.drawRibbon(
        in: context,
        rect: rect.insetBy(dx: 0, dy: canvasSize.height * 0.38)
      )
      transferFunction.drawGrid(in: context, rect: rect)
      transferFunction.drawCurves(
        in: context,
        rect: rect,
        maxSampleCount: maxSampleCount
      )
    }
    .frame(width: size.width, height: size.height)
    .background(.black)

    let renderer = ImageRenderer(content: content)
    renderer.proposedSize = ProposedViewSize(size)
    renderer.scale = scale
    renderer.isOpaque = true
    return renderer.cgImage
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
