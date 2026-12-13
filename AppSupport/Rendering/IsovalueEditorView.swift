import SwiftUI

struct IsovalueEditorView: View {
  @EnvironmentObject private var renderingParameters: RenderingParameters
  @EnvironmentObject private var sharePlay: SharePlayCoordinator
  @EnvironmentObject private var session: ScreenBorgVRSession
  var usesPanelBackground = true
  var showsTitle = true
  var onClose: (() -> Void)?

  @ViewBuilder
  var body: some View {
    Group {
      if usesPanelBackground {
        editorContent
          .padding(12)
          .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
      } else {
        editorContent
      }
    }
#if os(macOS)
    .panelParameters(kind: "isovalue",
      reset: .button("reset", icon: "arrow.counterclockwise", text: String(localized: "Reset Isovalue")) {
        try? session.perform(.setNormalizedIsoValue(0.1), source: .userInterface)
        sharePlay.flushSynchronization()
      },
      snapshot: { IsoPanelPreset(value: renderingParameters.normIsoValue) },
      apply: { preset in
        guard preset.value.isFinite, (0...1).contains(preset.value) else { throw PanelPresetError.invalid }
        try session.perform(.setNormalizedIsoValue(preset.value), source: .userInterface)
        sharePlay.flushSynchronization()
      })
#endif
  }

  private var editorContent: some View {
    HStack(spacing: 12) {
      if showsTitle {
        Text("Isovalue")
          .font(.headline)
      }

      Slider(value: session.binding($renderingParameters.normIsoValue), in: 0...1)
        .onChange(of: renderingParameters.normIsoValue) {
          sharePlay.synchronize(kind: .stateOnly)
        }
        .simultaneousGesture(
          DragGesture(minimumDistance: 0)
            .onEnded { _ in
              sharePlay.flushSynchronization()
            }
        )

      Text("\(renderingParameters.isoValue, specifier: "%.3f")")
        .monospacedDigit()
        .frame(minWidth: 64, alignment: .trailing)

      if let onClose {
        Button {
          onClose()
        } label: {
          Image(systemName: "xmark")
        }
        .help("Close isovalue editor")
        .accessibilityLabel("Close isovalue editor")
        .screenControlButtons()
      }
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
