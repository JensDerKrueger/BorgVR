import BorgVRAssistant
import SwiftUI
import AppKit

struct ModeSelectionView: View {
  @EnvironmentObject private var appModel: AppModel
  @EnvironmentObject private var storedAppModel: StoredAppModel
  @EnvironmentObject private var serverController: BackgroundServerController
  @EnvironmentObject private var mcpController: BorgVRMCPServerController
  @EnvironmentObject private var voiceAgent: VoiceAgentController
  @State private var showingAbout = false

  var body: some View {
    GeometryReader { proxy in
      let panelWidth = controlPanelWidth(for: proxy.size.width)

      HStack(spacing: 0) {
        mandelbulbArtwork
          .scaledToFill()
          .frame(
            width: max(proxy.size.width - panelWidth, 0),
            height: proxy.size.height
          )
          .clipped()
          .modifier(ScriptDropTarget())
          .modifier(MandelbulbEasterEgg())

        controlPanel
          .frame(width: panelWidth)
          .frame(maxHeight: .infinity)
          .background(.regularMaterial)
          .overlay(alignment: .leading) {
            Rectangle()
              .fill(Color(nsColor: .separatorColor))
              .frame(width: 1)
          }
      }
    }
    .sheet(isPresented: $showingAbout) {
      MacAboutView()
        .frame(minWidth: 720, idealWidth: 820, minHeight: 460)
    }
  }

  private var controlPanel: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 7) {
        Text("BorgVR")
          .font(.system(size: 44, weight: .bold))

        Text("modeselection_tagline")
          .font(.title3)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)

        Text(
          String(
            format: NSLocalizedString(
              "modeselection_version_format",
              comment: "Version label with app version and build number"
            ),
            Bundle.main.appVersion,
            Bundle.main.appBuild
          )
        )
        .font(.callout.weight(.medium))
        .foregroundStyle(.tertiary)
      }

      Spacer(minLength: 16)

      VStack(spacing: 14) {
        commandButton(
          "modeselection_open_dataset",
          systemImage: "folder",
          shortcut: .openDataset
        ) {
          appModel.navigationState = .selectData
        }

        commandButton(
          "modeselection_import",
          systemImage: "arrow.up.arrow.down.square",
          shortcut: .importExport
        ) {
          appModel.navigationState = .importData
        }
        .disabled(appModel.backgroundImportID != nil)

        commandButton("modeselection_settings", systemImage: "gearshape") {
          appModel.navigationState = .settings
        }

        VoiceAgentButton(agent: voiceAgent, fullWidth: true)
          .controlSize(.large)
          .frame(maxWidth: .infinity, alignment: .leading)
          .modifier(MenuButtonFocusRing())

        if storedAppModel.enableDatasetServer {
          Divider()
            .padding(.vertical, 8)

          commandButton(
            serverController.isRunning ? "modeselection_stop_background_server" : "modeselection_start_background_server",
            systemImage: serverController.isRunning ? "stop.circle" : "play.circle"
          ) {
            if serverController.isRunning {
              serverController.stop()
            } else {
              serverController.start(using: storedAppModel)
            }
          }
        }

        commandButton("modeselection_about", systemImage: "info.circle") {
          showingAbout = true
        }
      }

      Spacer(minLength: 16)

      VStack(alignment: .leading, spacing: 16) {
        VStack(spacing: 8) {
          serviceRow("Dataset server", status: serverController.datasetStatus,
                     enabled: storedAppModel.enableDatasetServer, detail: serverController.datasetDetail)
          serviceRow("WebGPU web server", status: serverController.webStatus,
                     enabled: storedAppModel.enableDatasetServer && storedAppModel.enableWebServer,
                     detail: serverController.webDetail)
          serviceRow(mcpServerTitle, status: mcpController.status,
                     enabled: storedAppModel.enableMCPServer, detail: mcpController.statusText)
        }

        footer
      }
    }
    .padding(.horizontal, 42)
    .padding(.vertical, 38)
  }

  private func controlPanelWidth(for windowWidth: CGFloat) -> CGFloat {
    min(max(windowWidth * 0.36, 380), 460)
  }

  @ViewBuilder
  private var mandelbulbArtwork: some View {
    if let url = Bundle.main.url(forResource: "mandelbulb-background", withExtension: "jpg"),
       let image = NSImage(contentsOf: url) {
      Image(nsImage: image)
        .resizable()
    } else {
      Image("borgvr")
        .resizable()
    }
  }

  private var mcpServerTitle: LocalizedStringKey {
    guard mcpController.isRunning else { return "MCP server" }
    return mcpController.acceptsRemoteConnections ? "MCP server (network)" : "MCP server (local only)"
  }

  private func serviceRow(_ title: LocalizedStringKey, status: BorgVRServiceStatus,
                          enabled: Bool, detail: String) -> some View {
    let presentation: (text: LocalizedStringKey, icon: String, color: Color, hint: String)
    switch status {
      case .running:
        presentation = ("service_running", "checkmark.circle.fill", .green, detail)
      case .starting:
        presentation = ("service_starting", "clock", .secondary, "")
      case .stopped where !enabled, .failed where !enabled:
        presentation = ("service_disabled", "circle.slash", .secondary, "")
      case .failed(let reason):
        presentation = ("service_stopped", "exclamationmark.triangle", .orange, reason)
      case .stopped:
        presentation = ("service_stopped", "circle", .secondary, "")
    }

    return HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: presentation.icon)
        .foregroundStyle(presentation.color)
        .frame(width: 16)
        .accessibilityHidden(true)
      Text(title)
      Spacer(minLength: 0)
      Text(presentation.text)
        .foregroundStyle(presentation.color)
        .fixedSize()
    }
    .contentShape(Rectangle())
    .accessibilityElement(children: .combine)
    .accessibilityHint(Text(presentation.hint))
    .help(presentation.hint)
  }

  private var footer: some View {
    HStack(spacing: 5) {
      Text("modeselection_footer_years")
      Link(
        "modeselection_footer_cgvis",
        destination: URL(string: "https://www.cgvis.de")!
      )
    }
    .font(.footnote)
    .foregroundStyle(.secondary)
  }

  private func commandButton(
    _ title: String,
    systemImage: String,
    shortcut: MacKeyboardShortcut? = nil,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Label(LocalizedStringKey(title), systemImage: systemImage)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }
    .buttonStyle(.bordered)
    .controlSize(.large)
    .frame(maxWidth: .infinity)
    .modifier(MenuButtonFocusRing())
    .help(
      shortcut.map { MacKeyboardShortcut.help(title, shortcut: $0) }
        ?? String(localized: String.LocalizationValue(title))
    )
  }
}

// SwiftUI's separate focus ring can retain the old button width during live resize.
private struct MenuButtonFocusRing: ViewModifier {
  @FocusState private var focused: Bool
  @Environment(\.appearsActive) private var appearsActive

  func body(content: Content) -> some View {
    content
      .focusEffectDisabled()
      .focused($focused)
      .overlay {
        if focused && appearsActive {
          ringShape
            .stroke(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
            .padding(-1.5)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
      }
  }

  private var ringShape: AnyShape {
    if #available(macOS 26, *) { return AnyShape(Capsule(style: .circular)) }
    return AnyShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
  }
}

private struct MacAboutView: View {
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack(alignment: .center, spacing: 18) {
        Image("borgvr")
          .resizable()
          .scaledToFit()
          .frame(width: 96, height: 96)
          .clipShape(RoundedRectangle(cornerRadius: 8))

        VStack(alignment: .leading, spacing: 6) {
          Text("info_heading")
            .font(.title2.weight(.semibold))

          Text(
            String(
              format: NSLocalizedString(
                "modeselection_version_format",
                comment: "Version label with app version and build number"
              ),
              Bundle.main.appVersion,
              Bundle.main.appBuild
            )
          )
          .foregroundStyle(.secondary)
        }

        Spacer()
      }

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          Text("info_paragraph_intro")
          Text("info_paragraph_papers")

          VStack(alignment: .leading, spacing: 8) {
            Link(
              "info_paper1_title",
              destination: URL(string: "https://ieeexplore.ieee.org/document/10771092")!
            )
            .font(.headline)

            Text("info_paper1_venue")

            Link(
              "info_paper2_title",
              destination: URL(string: "https://www.cgvis.de/publications.shtml#2025")!
            )
            .font(.headline)

            Text("info_paper2_venue")
          }

          Text("info_paragraph_future")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
      }

      HStack {
        HStack(spacing: 5) {
          Text("info_footer_years")
          Link(
            "info_footer_cgvis",
            destination: URL(string: "https://www.cgvis.de")!
          )
        }
        .font(.footnote)
        .foregroundStyle(.secondary)

        Spacer()

        Button {
          dismiss()
        } label: {
          Label("info_button_close", systemImage: "xmark.circle")
        }
        .keyboardShortcut(.cancelAction)
      }
    }
    .padding(28)
  }
}

private extension Bundle {
  var appVersion: String {
    object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
  }

  var appBuild: String {
    object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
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
