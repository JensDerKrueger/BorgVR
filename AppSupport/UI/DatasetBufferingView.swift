import SwiftUI

enum DatasetBufferingPhase: Sendable {
  case loadingData
  case preparingRenderer
  case renderingFirstFrame

  var title: LocalizedStringKey {
    switch self {
      case .loadingData: "Buffering..."
      case .preparingRenderer: "Preparing renderer..."
      case .renderingFirstFrame: "Rendering first frame..."
    }
  }

  var explanation: LocalizedStringKey {
    switch self {
      case .loadingData: "Loading the initial volume data and preparing the atlas."
      case .preparingRenderer: "Preparing rendering resources and shaders."
      case .renderingFirstFrame: "The view will open as soon as the first volume frame is ready."
    }
  }
}

struct DatasetBufferingView: View {
  var datasetDescription: String? = nil
  var phase: DatasetBufferingPhase = .loadingData

  var body: some View {
    VStack(spacing: 12) {
      ProgressView()
      Text(phase.title)
        .font(.headline)
      Text(phase.explanation)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if let datasetDescription, !datasetDescription.isEmpty {
        Text(verbatim: datasetDescription)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .multilineTextAlignment(.center)
    .padding(24)
    .frame(maxWidth: 360)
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
