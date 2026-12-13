import SwiftUI

struct IsovalueEditorView: View {
  @Environment(RuntimeAppModel.self) private var runtimeAppModel
  @Environment(SharedAppModel.self) private var sharedAppModel

  var body: some View {
    VStack(spacing: 20) {
      Text("isovalue_editor_title")
        .font(.title)
        .bold()

      // Slider for adjusting isovalue between 0 and 1
      Slider(
        value: Binding(
          get: { sharedAppModel.normIsoValue },
          set: { sharedAppModel.normIsoValue = $0 }
        ),
        in: 0.0...1.0
      )
      .onChange(of: sharedAppModel.normIsoValue) {
        sharedAppModel.synchronize(kind: .stateOnly)
      }
      .simultaneousGesture(
        DragGesture(minimumDistance: 0)
          .onEnded { _ in
            sharedAppModel.flushSynchronization()
          }
      )
      .padding()

      Text(
        String(
          format: NSLocalizedString(
            "isovalue_normalized_value",
            comment: "Label for normalized isovalue"
          ),
          sharedAppModel.normIsoValue
        )
      )
      .foregroundColor(.secondary)
    }
    .padding()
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
