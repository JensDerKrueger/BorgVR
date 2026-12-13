#if !BORGVR_DISABLE_ASSISTANT
import BorgVRAssistant
#endif
import SwiftUI

/**
 A view that presents the mode selection interface for the BorgVR application.

 This view displays the current application version, an image, descriptive text about BorgVR,
 and provides options to either import a dataset or open an existing one. It also includes footer
 copyright information and a link to the CGVIS Duisburg website.
 */
struct ModeSelectionView: View {

  /// The shared application model, providing access to the application state.
  @Environment(RuntimeAppModel.self) private var runtimeAppModel
  @Environment(SharedAppModel.self) private var sharedAppModel
  @EnvironmentObject private var storedAppModel: StoredAppModel
  @EnvironmentObject private var serverController: BackgroundServerController
#if !BORGVR_DISABLE_ASSISTANT
  @EnvironmentObject private var voiceAgent: VoiceAgentController
#endif

  /// An environment value that provides a closure to open new windows.
  @Environment(\.openWindow) private var openWindow

  @State private var showingAbout = false

  var body: some View {
    VStack() {
      HStack {
        VStack() {
          Text("mode_title_app_name")
            .font(.largeTitle)
            .bold()
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)

          Text(
            String(
              format: NSLocalizedString(
                "mode_version_format",
                comment: "Version label with app version and build number"
              ),
              Bundle.main.appVersion,
              Bundle.main.appBuild
            )
          )
          .font(.title)
          .bold()
          .padding()
          .frame(maxWidth: .infinity, alignment: .leading)

          Spacer()

          Text("mode_prompt_choose_option")
            .font(.title2)
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)

          MCPServerStatusLabel()
            .padding(.horizontal)
            .frame(maxWidth: .infinity, alignment: .leading)

          if storedAppModel.enableDatasetServer {
            serverStatus
              .padding(.horizontal)
          }
        }

        Spacer()

        VStack() {
          Image("borgvr")
            .resizable()
            .scaledToFit()
            .frame(width: 300, height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .shadow(radius: 10)
            .modifier(MandelbulbEasterEgg())
            .padding()
          Spacer()
        }
      }

      Spacer()

      // Main action buttons
      HStack {
        Button {
          runtimeAppModel.navigationState = .selectData
        } label: {
          Label("mode_button_open_dataset", systemImage: "folder")
        }
        .padding()
        .buttonStyle(.borderedProminent)

        Button {
          guard runtimeAppModel.canImportDataset else { return }
          openWindow(id: "ImportDataset")
        } label: {
          Label("mode_button_import_dataset", systemImage: "tray.and.arrow.down")
        }
        .disabled(!runtimeAppModel.canImportDataset)
        .padding()
        .buttonStyle(.borderedProminent)

        Button {
          runtimeAppModel.navigationState = .settings
        } label: {
          Label("mode_button_settings", systemImage: "gearshape")
        }
        .padding()
        .buttonStyle(.borderedProminent)

        ShareLink(
          item: BorgVRActivity(),
          preview: SharePreview(
            NSLocalizedString(
              "mode_share_preview_title",
              comment: "Share preview title for BorgVR collaboration"
            )
          )
        ) {
          Label("SharePlay", systemImage: "shareplay")
        }
        .simultaneousGesture(
          TapGesture().onEnded {
            sharedAppModel.markLocalActivityStarter()
          }
        )
        .padding()
        .buttonStyle(.borderedProminent)

        Button {
          showingAbout = true
        } label: {
          Label("mode_button_about", systemImage: "info.circle")
        }
        .padding()
        .buttonStyle(.borderedProminent)
      }

#if !BORGVR_DISABLE_ASSISTANT
      VoiceAgentButton(agent: voiceAgent)
#endif

      // Footer
      HStack(spacing: 5) {
        Text("mode_footer_copyright")
        Link(
          "mode_footer_link",
          destination: URL(string: "https://www.cgvis.de")!
        )
      }
      .font(.footnote)
      .foregroundColor(.gray)
      .padding()
    }
    .padding()
    .sheet(isPresented: $showingAbout) {
      InfoView()
        .frame(
          minWidth: 900,
          minHeight: 300
        )
    }
  }

  private var serverStatus: some View {
    HStack(alignment: .center, spacing: 18) {
      VStack(alignment: .leading, spacing: 6) {
        Label(
          serverController.isRunning ? "mode_server_running" : "mode_server_stopped",
          systemImage: serverController.isRunning ? "checkmark.circle.fill" : "circle"
        )
        .foregroundStyle(serverController.isRunning ? .green : .secondary)

        Text(serverController.statusText)
          .font(.callout)
          .foregroundStyle(.secondary)
          .lineLimit(3)
      }

      Spacer(minLength: 16)

      serverButton
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var serverButton: some View {
    Button {
      if serverController.isRunning {
        serverController.stop()
      } else {
        serverController.start(using: storedAppModel)
      }
    } label: {
      Label(
        serverController.isRunning ? "mode_button_stop_background_server" : "mode_button_start_background_server",
        systemImage: serverController.isRunning ? "stop.circle" : "play.circle"
      )
    }
    .buttonStyle(.borderedProminent)
    .fixedSize()
  }
}

/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of Duisburg-
 Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of this
 software and associated documentation files (the "Software"), to deal in the Software
 without restriction, including without limitation the rights to use, copy, modify,
 merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
 permit persons to whom the Software is furnished to do so, subject to the following
 conditions:

 The above copyright notice and this permission notice shall be included in all copies
 or substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
 INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
 PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
 HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
 CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR
 THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */
