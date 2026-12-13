#if !BORGVR_DISABLE_ASSISTANT
import BorgVRAssistant
#endif
import SwiftUI

struct ContentView: View {
  @EnvironmentObject private var appModel: AppModel
  @EnvironmentObject private var docking: DockingController
  @EnvironmentObject private var scriptRunner: BorgVRScriptRunner
  @EnvironmentObject private var appSettings: AppSettings
  @EnvironmentObject private var storedAppModel: StoredAppModel
  @EnvironmentObject private var sharePlay: SharePlayCoordinator
  @StateObject private var importOpenWorkflow = DatasetOpenWorkflow()
  @Environment(\.openWindow) private var openWindow
  @Environment(\.dismissWindow) private var dismissWindow

  var body: some View {
    routedView
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color(nsColor: .windowBackgroundColor))
      .disabled(importOpenWorkflow.isOpening)
      .alert("Dataset could not be opened", isPresented: Binding(
        get: { importOpenWorkflow.openErrorMessage != nil },
        set: { if !$0 { importOpenWorkflow.openErrorMessage = nil } }
      )) {
        Button("OK", role: .cancel) {}
      } message: {
        Text(importOpenWorkflow.openErrorMessage ?? "")
      }
      .onChange(of: scriptRunner.scriptLogWindowRequest) { _, _ in
        openWindow(id: "ScriptLogView")
      }
      .onDisappear {
        closeAuxiliaryWindows()
      }
  }

  private func closeAuxiliaryWindows() {
    docking.closeDatasetPanels { dismissWindow(id: $0) }
#if !BORGVR_DISABLE_ASSISTANT
    dismissWindow(id: VoiceAgentView.windowID)
#endif
  }

  @ViewBuilder
  private var routedView: some View {
    switch appModel.datasetSessionState {
      case .opening, .rendering, .closing:
        RenderView()
          .onDisappear {
            docking.closeDatasetPanels { dismissWindow(id: $0) }
          }
      case .waitingForSharePlay, .resolving:
        WaitingView()
      case .inactive:
        switch appModel.navigationState {
          case .start:
            ModeSelectionView()
          case .settings:
            SettingsView()
          case .importData:
            ConverterView(
              onClose: {
                appModel.navigationState = .start
              },
              onMeshImport: { outputURL in
                NotificationCenter.default.post(
                  name: SceneMeshAssetCatalog.didChangeNotification,
                  object: outputURL
                )
              },
              onOpenDataset: { url in
                importOpenWorkflow.startOpeningImportedDataset(
                  at: url, appModel: appModel, appSettings: appSettings, sharePlay: sharePlay,
                  storage: DatasetStorageAccess(
                    directoryURL: storedAppModel.resolvedDataDirectoryURL(),
                    beginAccess: { storedAppModel.startAccessingDataDirectory() },
                    endAccess: { storedAppModel.stopAccessingDataDirectory($0) }
                  )
                )
              }
            )
          case .selectData:
            OpenDatasetView()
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
