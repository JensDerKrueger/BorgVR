import SwiftUI

extension View {
  func datasetCacheFailureAlert(_ failure: RemoteCacheMappingFailure?,
                                dismiss: @escaping () -> Void) -> some View {
    alert("Local cache failed", isPresented: Binding(
      get: { failure != nil },
      set: { if !$0 && failure != nil { dismiss() } }
    )) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(verbatim: failure?.localizedDescription ?? "")
    }
  }
}

enum DatasetBufferingPhase: Sendable, Equatable {
  case loadingData
  case connecting
  case openingRemote
  case volume(VolumeLoadingProgress)
  case preparingRenderer
  case renderingFirstFrame

  var title: LocalizedStringKey {
    switch self {
      case .loadingData, .connecting, .openingRemote, .volume: "Buffering..."
      case .preparingRenderer: "Preparing renderer..."
      case .renderingFirstFrame: "Rendering first frame..."
    }
  }

  var explanation: LocalizedStringKey {
    switch self {
      case .loadingData, .connecting, .openingRemote, .volume: "Loading the initial volume data and preparing the atlas."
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
      switch phase {
        case .connecting:
          Text("Connecting to dataset server...")
        case .openingRemote:
          Text("Opening remote dataset...")
        case .volume(let progress):
          TimelineView(.periodic(from: .now, by: 0.15)) { _ in
            let state = progress.snapshot
            VStack(spacing: 12) {
              switch state.step {
                case .creatingAtlas: Text("Allocating volume atlas...")
                case .overview: Text("Loading overview brick...")
                case .bricks(let current, let total, let uploaded):
                  Text("Brick \(current) of \(total) · \(uploaded) uploaded")
                    .monospacedDigit()
                case .resources: Text("Preparing rendering resources and shaders.")
              }
              switch state.step {
                case .overview, .bricks:
                  Button("Open render window now") { progress.requestOpen() }
                    .disabled(state.openNow)
                default: EmptyView()
              }
            }
          }
        default: EmptyView()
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
