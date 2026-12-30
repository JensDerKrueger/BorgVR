#if os(macOS) || os(iOS)
import SwiftUI

public struct TransferFunction1DEditor<Channels: TF1DChannels, Commands: View>: View {
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Binding private var samples: [SIMD4<UInt8>]
  @Binding private var channels: Channels
  @State private var stroke = TF1DStroke()
  @State private var refresh: UInt64 = 0
  @AppStorage(TF1DYScale.preferenceKey) private var yScale = TF1DYScale.linear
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
        CachedTransferFunctionPreview(transferFunction: TF1DCurves(data: samples, yScale: yScale),
                                      histogram: histogram, revision: revision, refreshToken: refresh)
          .clipShape(RoundedRectangle(cornerRadius: 8))
          .contentShape(Rectangle())
          .gesture(DragGesture(minimumDistance: 0)
            .onChanged { value in
              guard geometry.size.width > 0, geometry.size.height > 0 else { return }
              stroke.paint(&samples, at: value.location, in: geometry.size,
                           channels: channels.indices, yScale: yScale)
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

  private var channelControls: some View { TF1DChannelControls(channels: $channels) }
}

private struct CachedTransferFunctionPreview: View {
  private struct CacheKey: Hashable {
    let histogram: TransferFunctionHistogram
    let revision: UInt64
    let refreshToken: UInt64
    let yScale: TF1DYScale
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
        yScale: transferFunction.yScale,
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
    let content = TF1DGraph(transferFunction: transferFunction, histogram: histogram, maxSampleCount: maxSampleCount)
      .frame(width: size.width, height: size.height)
      .environment(\.displayScale, scale)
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
