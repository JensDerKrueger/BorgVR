import SwiftUI

struct WaitingView: View {
  @EnvironmentObject private var appModel: AppModel
  @EnvironmentObject private var sharePlay: SharePlayCoordinator

  var body: some View {
    VStack(spacing: 18) {
      Spacer()
      Image("borgvr")
        .resizable()
        .scaledToFit()
        .frame(width: 140, height: 140)
        .clipShape(RoundedRectangle(cornerRadius: 8))

      Text(appModel.sharePlayWaitingReason == .datasetSource
        ? "Waiting for Data Source"
        : "Waiting for SharePlay Host")
        .font(.title2.bold())
      Text(appModel.sharePlayWaitingReason == .datasetSource
        ? "BorgVR is waiting for a participant to make the current dataset available."
        : "Waiting for the host to select and open a dataset.")
        .font(.body)
        .multilineTextAlignment(.center)
        .foregroundStyle(.secondary)

      if appModel.sharePlayWaitingReason == .datasetSource,
         let source = appModel.sharePlayDatasetSource {
        Label {
          Text(
            String(
              format: NSLocalizedString("Trying server: %@", comment: "Currently queried dataset server"),
              source.endpointDescription
            )
          )
        } icon: {
          Image(systemName: "server.rack")
        }
        .font(.callout.monospaced())
        .foregroundStyle(.secondary)
      }

      Button {
        sharePlay.leaveGroupActivity()
        appModel.closeDataset(destination: .start)
      } label: {
        Label("Leave SharePlay", systemImage: "rectangle.portrait.and.arrow.right")
      }
      .buttonStyle(.borderedProminent)
      Spacer()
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
