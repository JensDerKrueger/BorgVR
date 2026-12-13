import SwiftUI

struct PerformanceGraphView: View {
  @EnvironmentObject private var appModel: AppModel
  @EnvironmentObject private var session: ScreenBorgVRSession
  @State private var selectedTab = Tab.frameTiming

  private enum Tab { case frameTiming, paging }

  var body: some View {
    VStack(spacing: 16) {
      Picker("Performance view", selection: $selectedTab) {
        Text("FPS / ms").tag(Tab.frameTiming)
        Text("Paging / Atlas").tag(Tab.paging)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .frame(width: 300)

      switch selectedTab {
        case .frameTiming:
          PerformanceGraph(model: appModel.performanceModel)
        case .paging:
          AtlasPagingGraph(model: appModel.atlasPagingModel)
          HStack {
            Spacer()
            Button {
              try? session.perform(.action(.purgeAtlas), source: .userInterface)
            } label: {
              Label("Clear Atlas", systemImage: "arrow.counterclockwise")
            }
            .help("Remove cached bricks from the atlas, keeping the lowest-resolution brick.")
            .disabled(!appModel.rendererHasActiveDataset)
          }
      }
    }
    .padding(16)
    .frame(minWidth: 720, minHeight: 340)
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
