#if os(visionOS)
import SwiftUI

public struct TransferFunction1DEditor<Channels: TF1DChannels, DisplayMode: View>: View {
  private let transferFunction: TF1DCurves
  private let revision: UInt64
  @Binding private var channels: Channels
  private let histogram: TransferFunctionHistogram
  private let onDrag: ([TF1DRamp]) -> Void
  private let onEnd: () -> Void
  private let displayMode: DisplayMode

  public init(samples: [SIMD4<UInt8>], revision: UInt64, channels: Binding<Channels>,
              histogram: TransferFunctionHistogram, onDrag: @escaping ([TF1DRamp]) -> Void,
              onEnd: @escaping () -> Void, @ViewBuilder displayMode: () -> DisplayMode) {
    transferFunction = TF1DCurves(data: samples)
    self.revision = revision
    _channels = channels
    self.histogram = histogram
    self.onDrag = onDrag
    self.onEnd = onEnd
    self.displayMode = displayMode()
  }

  public var body: some View {
    VStack(spacing: 20) {
      // Drawing canvas with transfer function preview
      GeometryReader { geometry in
        ZStack {
          Canvas { context, size in
            // Draw ribbon and checkerboard background
            let ribbonHeight: CGFloat = 20
            let ribbonRect = CGRect(x: 0, y: 0, width: size.width, height: ribbonHeight)
            transferFunction.drawCheckerboard(in: context, rect: ribbonRect)
            transferFunction.drawRibbon(in: context, rect: ribbonRect)

            // Draw grid and curves below the ribbon. Two samples per display point preserve
            // the visible curve without constructing paths for all 65,536 possible entries.
            let drawingRect = CGRect(
              x: 0,
              y: ribbonHeight,
              width: size.width,
              height: max(0, size.height - ribbonHeight - 5)
            )
            histogram.draw(in: context, rect: drawingRect, color: .primary)
            transferFunction.drawGrid(in: context, rect: drawingRect)
            transferFunction.drawCurves(
              in: context,
              rect: drawingRect,
              maxSampleCount: max(Int(size.width.rounded(.up)) * 2, 2)
            )
          }
          .background(Color(.systemGray6))
          .border(Color.gray, width: 2)
          .id(revision)

          // Transparent layer to capture drag gestures
          Color.clear
            .contentShape(Rectangle())
            .gesture(
              DragGesture()
                .onChanged { value in
                  onDrag(TF1DRamp.drag(by: value.translation, in: geometry.size, channels: channels.indices))
                }
                .onEnded { _ in
                  onEnd()
                }
            )
        }
      }
      .frame(height: 400)

      displayMode
      // Global toggle: enable all channels
      GroupBox(label: Label("tf_editor_group_global", systemImage: "globe")) {
        Toggle("tf_editor_toggle_all", isOn: Binding(
          get: {
            channels.red &&
            channels.green &&
            channels.blue &&
            channels.opacity
          },
          set: { newValue in
            channels.red     = newValue
            channels.green   = newValue
            channels.blue    = newValue
            channels.opacity = newValue
          }
        ))
        .frame(width: 150)
      }

      // Color-only toggle and individual channel toggles
      GroupBox(label: Label("tf_editor_group_color", systemImage: "paintpalette")) {
        Toggle("tf_editor_toggle_only_color", isOn: Binding(
          get: {
            channels.red &&
            channels.green &&
            channels.blue &&
            !channels.opacity
          },
          set: { newValue in
            channels.red   = newValue
            channels.green = newValue
            channels.blue  = newValue
            if newValue { channels.opacity = false }
          }
        ))
        .frame(width: 150)

        HStack {
          Toggle("tf_editor_toggle_red", isOn: $channels.red)
          .frame(width: 150)

          Toggle("tf_editor_toggle_green", isOn: $channels.green)
          .frame(width: 150)

          Toggle("tf_editor_toggle_blue", isOn: $channels.blue)
          .frame(width: 150)
        }
      }

      // Opacity toggle
      GroupBox(label: Label("tf_editor_group_opacity", systemImage: "circle.lefthalf.fill")) {
        Toggle("tf_editor_toggle_opacity", isOn: $channels.opacity)
        .frame(width: 150)
      }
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
