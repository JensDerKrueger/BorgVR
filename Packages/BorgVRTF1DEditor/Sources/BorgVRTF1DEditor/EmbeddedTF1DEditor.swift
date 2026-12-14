import SwiftUI

/// A compact, live curve editor without the host's dataset and file controls.
public struct EmbeddedTF1DEditor: View {
  private struct Channels: TF1DChannels {
    var red = false, green = false, blue = false, opacity = true
  }

  @Binding private var samples: [SIMD4<UInt8>]
  private let histogram: TransferFunctionHistogram
  private let editingChanged: (Bool) -> Void
  @State private var channels = Channels()
  @State private var ramp = false
  @State private var stroke: TF1DStroke?
  @GestureState private var drawing = false

  public init(samples: Binding<[SIMD4<UInt8>]>, histogram: TransferFunctionHistogram,
              editingChanged: @escaping (Bool) -> Void) {
    _samples = samples
    self.histogram = histogram
    self.editingChanged = editingChanged
  }

  public var body: some View {
    VStack(spacing: 5) {
      TF1DCurvePreview(samples: samples, histogram: histogram)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay {
          GeometryReader { area in
            Color.clear.contentShape(Rectangle())
              .gesture(DragGesture(minimumDistance: 0)
                .updating($drawing) { _, active, _ in active = true }
                .onChanged { value in
                  if stroke == nil {
                    editingChanged(true)
                    stroke = TF1DStroke()
                  }
                  var values = samples
                  if ramp {
                    TF1DStroke.ramp(&values, from: value.startLocation, to: value.location,
                                    in: area.size, channels: channels.indices)
                  } else {
                    stroke?.paint(&values, at: value.location, in: area.size, channels: channels.indices)
                  }
                  samples = values
                }
                .onEnded { _ in finish() })
          }
        }
        .onChange(of: drawing) { if !drawing { finish() } }
        .onDisappear(perform: finish)
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 12) {
          TF1DChannelControls(channels: $channels)
          Picker("Drawing tool", selection: $ramp) {
            Image(systemName: "scribble").accessibilityLabel("Freehand").help("Freehand").tag(false)
            Image(systemName: "line.diagonal").accessibilityLabel("Linear ramp").help("Linear ramp").tag(true)
          }
          .pickerStyle(.segmented).labelsHidden().frame(width: 92)
          Button {
            TF1DStroke.smooth(&samples, channels: channels.indices)
          } label: { Image(systemName: "waveform.path") }
          .accessibilityLabel("Smooth curves").help("Smooth curves")
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 2)
      }
      .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func finish() {
    guard stroke != nil else { return }
    stroke = nil
    editingChanged(false)
  }
}

public struct TF1DCurvePreview: View {
  private let samples: [SIMD4<UInt8>]
  private let histogram: TransferFunctionHistogram

  public init(samples: [SIMD4<UInt8>], histogram: TransferFunctionHistogram = .init()) {
    self.samples = samples
    self.histogram = histogram
  }

  public var body: some View {
    TF1DGraph(transferFunction: TF1DCurves(data: samples), histogram: histogram,
              maxSampleCount: samples.count)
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
