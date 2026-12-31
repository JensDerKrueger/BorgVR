import SwiftUI

struct TF1DGraph: View {
  let transferFunction: TF1DCurves
  let histogram: TransferFunctionHistogram
  let maxSampleCount: Int
  var bottomRibbonHeight: CGFloat = 0

  var body: some View {
    Canvas(opaque: true, colorMode: .nonLinear) { context, canvasSize in
      let bounds = CGRect(origin: .zero, size: canvasSize)
      let rect = CGRect(origin: .zero, size: CGSize(width: bounds.width,
                                                    height: max(0, bounds.height - bottomRibbonHeight)))
      let ribbon = bottomRibbonHeight > 0
        ? CGRect(x: 0, y: rect.maxY, width: bounds.width, height: bottomRibbonHeight)
        : rect.insetBy(dx: 0, dy: rect.height * 0.38)
      context.fill(Path(bounds), with: .color(Color(white: 0.7)))
      transferFunction.drawCheckerboard(in: context, rect: ribbon)
      histogram.draw(in: context, rect: rect, color: .black)
      transferFunction.drawRibbon(in: context, rect: ribbon)
      transferFunction.drawGrid(in: context, rect: rect)
      transferFunction.drawCurves(
        in: context,
        rect: rect,
        maxSampleCount: maxSampleCount
      )
    }
  }
}

struct TF1DChannelControls<Channels: TF1DChannels>: View {
  @Binding var channels: Channels

  var body: some View {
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
#if os(visionOS)
    let names: [String: LocalizedStringKey] = [
      "R": "tf_editor_toggle_red", "G": "tf_editor_toggle_green",
      "B": "tf_editor_toggle_blue", "A": "tf_editor_toggle_opacity"
    ]
    let help = names[title] ?? help
#endif
    return Button(action: action) {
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
