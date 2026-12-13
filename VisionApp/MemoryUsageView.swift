import SwiftUI

struct MemoryUsageView: View {
  @EnvironmentObject private var session: VisionBorgVRSession
  @Environment(RuntimeAppModel.self) private var runtimeAppModel
  @Environment(SharedAppModel.self) private var sharedAppModel

  var body: some View {
    VStack(spacing: 16) {
      Label("profile_memory_usage_title", systemImage: "memorychip")
        .font(.title2.bold())

      AtlasPagingGraph(model: runtimeAppModel.atlasPagingModel)

      HStack {
        Spacer()
        Button {
          try? session.perform(.action(.purgeAtlas), source: .userInterface)
        } label: {
          Label("profile_button_clear_atlas", systemImage: "arrow.counterclockwise")
        }
        .help("Remove cached bricks from the atlas, keeping the lowest-resolution brick.")
        .disabled(runtimeAppModel.activeDataset == nil)
      }
    }
    .padding(20)
    .frame(minWidth: 740, minHeight: 320)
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
