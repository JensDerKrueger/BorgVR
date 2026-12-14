#if !BORGVR_DISABLE_ASSISTANT
import BorgVRAssistant
#endif
import SwiftUI

struct HandInteractionControlsView: View {
  @Environment(RuntimeAppModel.self) private var runtimeAppModel
  @Environment(SharedAppModel.self) private var sharedAppModel

  @Environment(\.openWindow) private var openWindow
  @Environment(\.dismissWindow) private var dismissWindow

  @EnvironmentObject var storedAppModel: StoredAppModel
#if !BORGVR_DISABLE_ASSISTANT
  @EnvironmentObject private var voiceAgent: VoiceAgentController
#endif
  @State private var showResetModelConfirmation = false
  @State private var showResetClippingConfirmation = false
  @State private var showDeleteAllObjectsConfirmation = false
  @State private var showDeleteAllMeasurementsConfirmation = false
  @State private var showDiscardAllEditsConfirmation = false
  @State private var transferFunctionCatalog: [TransferFunctionCatalogEntry] = []
  @State private var transferFunctionLoadError: Error?
  @State private var showTransferFunctionLoadError = false

  private var interfaceVisibility: InterfaceVisibility {
    storedAppModel.interfaceVisibility.forDataset(supportsTransferFunctions:
      runtimeAppModel.activeDatasetInfo.map { $0.channelInterpretation == .independentChannels } ?? true,
      uses2DTransferFunction: sharedAppModel.renderMode.is2D)
  }

  var body: some View {
    VStack(spacing: 10) {
      if interfaceVisibility.interactionModes.count > 1 {
        Text("private_interaction_title")
          .font(.headline)
          .bold()
      }

      interactionControls(showTitles: false)
      VolumeEditSynchronizationStatus(model: runtimeAppModel.volumeBrush)

      if !sharedAppModel.sharePlayParticipants.isEmpty {
        HStack(spacing: 36) {
          Menu {
            ForEach(sharedAppModel.sharePlayParticipants) { participant in
              Label {
                Text(participant.displayName)
              } icon: {
                Image(systemName: participant.platform.systemImage)
                  .foregroundStyle(participantColor(participant))
              }
            }
          } label: {
            Label("Participants", systemImage: "person.2")
          }

          HStack(spacing: 8) {
            Text("Show Names")
            Toggle(
              "Show Names",
              isOn: Binding(
                get: { sharedAppModel.screenViewNamesVisible },
                set: { sharedAppModel.screenViewNamesVisible = $0 }
              )
            )
            .labelsHidden()
            .toggleStyle(.switch)
          }
          .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .center)
      }

#if !BORGVR_DISABLE_ASSISTANT
      HStack {
        VoiceAgentButton(agent: voiceAgent)
        VoiceKnowledgeButton(agent: voiceAgent, iconOnly: true)
          .buttonStyle(.bordered)
      }
#endif
    }
    .alert("Reset Model?", isPresented: $showResetModelConfirmation) {
      Button("Cancel", role: .cancel) {}
      Button("Reset", role: .destructive) {
        sharedAppModel.resetModel()
        sharedAppModel.synchronize(kind: .full)
      }
    } message: {
      Text("Do you really want to reset the model transformation?")
    }
    .alert("Reset Clipping?", isPresented: $showResetClippingConfirmation) {
      Button("Cancel", role: .cancel) {}
      Button("Reset", role: .destructive) {
        sharedAppModel.resetClipBoundsToVolume()
        sharedAppModel.synchronize(kind: .full)
      }
    } message: {
      Text("Do you really want to reset the clipping bounds?")
    }
    .alert(
      "marker_clear_all_confirmation_title",
      isPresented: $showDeleteAllObjectsConfirmation
    ) {
      Button("marker_clear_all_confirmation_delete", role: .destructive) {
        deleteAllObjects()
      }
      Button("marker_clear_all_confirmation_cancel", role: .cancel) {}
    } message: {
      Text("marker_clear_all_confirmation_message")
    }
    .alert(
      "measurement_delete_all_confirmation_title",
      isPresented: $showDeleteAllMeasurementsConfirmation
    ) {
      Button("measurement_delete_all_confirmation_delete", role: .destructive) {
        deleteAllMeasurements()
      }
      Button("marker_clear_all_confirmation_cancel", role: .cancel) {}
    } message: {
      Text("measurement_delete_all_confirmation_message")
    }
    .alert("Discard All Volume Edits?", isPresented: $showDiscardAllEditsConfirmation) {
      Button("Cancel", role: .cancel) {}
      Button("Discard All Edits", role: .destructive) {
        runtimeAppModel.volumeBrush.discardAllEdits()
      }
    } message: {
      Text("All edits in the active state will be removed. During SharePlay this clears the shared state for everyone. Other states and the original dataset are preserved.")
    }
    .alert(
      "tf_editor_import_failed_title",
      isPresented: $showTransferFunctionLoadError,
      presenting: transferFunctionLoadError
    ) { _ in
      Button("tf_editor_ok_button", role: .cancel) {}
    } message: { error in
      Text(error.localizedDescription)
    }
    .onAppear(perform: refreshTransferFunctionCatalog)
    .onChange(of: interfaceVisibility, initial: true) { _, visibility in
      guard runtimeAppModel.automaticallyLoadsDatasetState else { return }
      if runtimeAppModel.interactionMode == .screenView, hasSharedScreenView,
         visibility.interactionModes.count > 1 { return }
      guard !visibility.allowsInteraction(runtimeAppModel.interactionMode.rawValue),
            let first = visibility.interactionModes.first else { return }
      interactionModeBinding.wrappedValue = first.rawValue
    }
    .onChange(of: runtimeAppModel.selectedTransferFunctionChannel) {
      refreshTransferFunctionCatalog()
    }
    .onReceive(NotificationCenter.default.publisher(
      for: TransferFunctionCatalog.didChangeNotification
    )) { _ in
      refreshTransferFunctionCatalog()
    }
    .onChange(of: runtimeAppModel.activeDataset?.uniqueId) { _, _ in
      refreshTransferFunctionCatalog()
    }
  }

  private func color(_ value: SIMD4<Float>) -> Color {
    Color(
      red: Double(value.x),
      green: Double(value.y),
      blue: Double(value.z),
      opacity: Double(value.w)
    )
  }

  private func participantColor(_ participant: BorgVRSharePlayParticipant) -> Color {
    guard participant.platform == .iOS || participant.platform == .macOS else {
      return .primary
    }
    return color(ScreenViewPresentation.color(for: participant))
  }

  private var hasSharedScreenView: Bool {
    sharedAppModel.screenSharePlayViewState != nil &&
      sharedAppModel.sharePlayParticipants.contains {
        $0.platform == .iOS || $0.platform == .macOS
      }
  }

  private var editorButtonTitle: String {
    String(
      format: NSLocalizedString(
        "private_editor_title_format",
        comment: "Button title: '<render mode> Editor'"
      ),
      String(describing: sharedAppModel.renderMode)
    )
  }

  private var interactionModeBinding: Binding<String> {
    Binding(
      get: { runtimeAppModel.interactionMode.rawValue },
      set: { value in
        if value != "drawing" && value != "objectPlacement" {
          sharedAppModel.clearVolumeMarkerSelection()
        }
        if value != "measurement" {
          sharedAppModel.selectedVolumeMeasurementPointID = nil
        }
        if let mode = RuntimeAppModel.InteractionMode(rawValue: value) {
          runtimeAppModel.interactionMode = mode
        }
      }
    )
  }

  private func interactionControls(showTitles: Bool) -> some View {
    VStack(spacing: 8) {
      if interfaceVisibility.interactionModes.count > 1
        || storedAppModel.showModeResetButtons
      {
        InteractionModePicker(
          selection: interactionModeBinding,
          showsScreenView: hasSharedScreenView,
          volumeBrush: runtimeAppModel.volumeBrush,
          resetModel: { showResetModelConfirmation = true },
          resetClipping: { showResetClippingConfirmation = true },
          transferFunctionCatalog: transferFunctionCatalog,
          resetTransfer: resetTransferFunction,
          loadTransferFunction: loadTransferFunction,
          resetDrawing: { showDeleteAllObjectsConfirmation = true },
          resetPlacement: { showDeleteAllObjectsConfirmation = true },
          resetMeasurement: { showDeleteAllMeasurementsConfirmation = true },
          resetEdits: { showDiscardAllEditsConfirmation = true },
          visibility: interfaceVisibility
        )
      }
      if interfaceVisibility.hasPanels {
        Text("private_windows_title")
          .font(.headline)
          .bold()
        modeWindowButtons(showTitles: showTitles)
      }
    }
    .frame(minWidth: showTitles ? 640 : 480)
    .frame(maxWidth: .infinity, alignment: .center)
  }

  @ViewBuilder
  private func modeWindowButtons(showTitles: Bool) -> some View {
    if interfaceVisibility.isCustomized {
      HStack(spacing: 8) {
        if interfaceVisibility.showsPanel(.lighting) {
          lightingButton(showTitles: showTitles)
            .disabled(
              runtimeAppModel.activeDatasetInfo?.channelInterpretation != .independentChannels)
        }
        if interfaceVisibility.showsPanel(.transfer) {
          editorButton(showTitles: showTitles)
            .disabled(
              runtimeAppModel.activeDatasetInfo?.channelInterpretation != .independentChannels)
        }
        if interfaceVisibility.showsPanel(.objects) {
          markerWindowButton(showTitles: showTitles)
        }
        if interfaceVisibility.showsPanel(.measurements) {
          measurementWindowButton(showTitles: showTitles)
        }
        if interfaceVisibility.showsPanel(.brush) {
          brushWindowButton(showTitles: showTitles)
        }
      }
      .buttonStyle(.bordered)
    } else {
      GeometryReader { geometry in
        let columnCount = hasSharedScreenView ? 8 : 7
        let spacing: CGFloat = 4
        let columnWidth = max(
          0,
          (geometry.size.width - spacing * CGFloat(columnCount - 1)) / CGFloat(columnCount)
        )
        let columnStride = columnWidth + spacing
        let doubleColumnWidth = columnWidth * 2 + spacing

        ZStack(alignment: .leading) {
          lightingButton(showTitles: showTitles)
            .disabled(
              runtimeAppModel.activeDatasetInfo?.channelInterpretation != .independentChannels
            )
            .frame(width: columnWidth)
            .offset(x: columnStride)

          editorButton(showTitles: showTitles)
            .disabled(
              runtimeAppModel.activeDatasetInfo?.channelInterpretation != .independentChannels
            )
            .frame(width: columnWidth)
            .offset(x: columnStride * 2)

          markerWindowButton(showTitles: showTitles)
            .frame(width: doubleColumnWidth)
            .offset(x: columnStride * 3)

          measurementWindowButton(showTitles: showTitles)
            .frame(width: columnWidth)
            .offset(x: columnStride * 5)

          brushWindowButton(showTitles: showTitles)
            .frame(width: columnWidth)
            .offset(x: columnStride * 6)
        }
        .buttonStyle(.bordered)
      }
      .frame(height: showTitles ? 46 : 40)
    }
  }

  private func markerWindowButton(showTitles: Bool) -> some View {
    Button {
      if !runtimeAppModel.isViewOpen("MarkerView") {
        openWindow(id: "MarkerView")
      }
    } label: {
      toolLabel(
        String(localized: "private_marker_open_button"),
        systemImage: "cube.transparent",
        color: InteractionModeColor.objects,
        showTitle: showTitles
      )
      .frame(maxWidth: .infinity)
    }
    .help(String(localized: "private_marker_open_button"))
  }

  private func measurementWindowButton(showTitles: Bool) -> some View {
    Button {
      if !runtimeAppModel.isViewOpen("MeasurementView") {
        openWindow(id: "MeasurementView")
      }
    } label: {
      toolLabel(
        String(localized: "measurement_window_title"),
        systemImage: "ruler",
        color: InteractionModeColor.measurement,
        showTitle: showTitles
      )
      .frame(maxWidth: .infinity)
    }
    .help(String(localized: "measurement_window_title"))
  }

  private func lightingButton(showTitles: Bool) -> some View {
    Button {
      if !runtimeAppModel.isViewOpen("LightingEditorView") {
        openWindow(id: "LightingEditorView")
      }
    } label: {
      toolLabel(
        String(localized: "Lighting"),
        systemImage: "lightbulb.max",
        color: .primary,
        showTitle: showTitles
      )
      .frame(maxWidth: .infinity)
    }
    .help(String(localized: "Lighting"))
  }

  private func brushWindowButton(showTitles: Bool) -> some View {
    let isPresented = runtimeAppModel.isViewOpen("VolumeBrushEditorView")
    return Button {
      if isPresented {
        dismissWindow(id: "VolumeBrushEditorView")
      } else {
        openWindow(id: "VolumeBrushEditorView")
      }
    } label: {
      toolLabel(
        String(localized: "Brush"),
        systemImage: "eraser",
        color: isPresented ? .white : .red,
        showTitle: showTitles
      )
      .frame(maxWidth: .infinity)
    }
    .tint(isPresented ? Color.red : nil)
    .accessibilityAddTraits(isPresented ? .isSelected : [])
    .help(String(localized: "Brush"))
  }

  private func editorButton(showTitles: Bool) -> some View {
    Button(action: openSelectedEditor) {
      toolLabel(
        editorButtonTitle,
        systemImage: "slider.horizontal.3",
        color: InteractionModeColor.transfer,
        showTitle: showTitles,
        compactWidth: 60,
        compactHeight: 38,
        compactFont: .title3
      )
      .frame(maxWidth: .infinity)
    }
    .help(editorButtonTitle)
  }

  @ViewBuilder
  private func toolLabel(
    _ title: String,
    systemImage: String,
    color: Color,
    showTitle: Bool,
    compactWidth: CGFloat = 44,
    compactHeight: CGFloat = 32,
    compactFont: Font = .body
  ) -> some View {
    if showTitle {
      HStack(spacing: 7) {
        Image(systemName: systemImage)
          .foregroundStyle(color)
        Text(title)
      }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    } else {
      Image(systemName: systemImage)
        .font(compactFont)
        .foregroundStyle(color)
        .frame(width: compactWidth, height: compactHeight)
        .accessibilityLabel(title)
    }
  }

  func openSelectedEditor() {
    let targetId = (sharedAppModel.renderMode == .isoValue)
    ? "IsovalueEditorView"
    : "TransferFunctionEditorView"

    let otherId = (sharedAppModel.renderMode == .isoValue)
    ? "TransferFunctionEditorView"
    : "IsovalueEditorView"

    if !self.runtimeAppModel.isViewOpen(targetId) {
      openWindow(id: targetId)
    }

    if self.runtimeAppModel.isViewOpen(otherId) {
      dismissWindow(id: otherId)
    }
  }

  private func deleteAllObjects() {
    let removedMarkers = sharedAppModel.removeAllVolumeMarkers()
    let removedMeshes = !sharedAppModel.sceneMeshInstances.isEmpty
    sharedAppModel.sceneMeshInstances.removeAll()
    sharedAppModel.selectedSceneMeshInstanceID = nil
    if removedMarkers || removedMeshes {
      sharedAppModel.synchronizeMarkers()
    }
  }

  private func deleteAllMeasurements() {
    if sharedAppModel.removeAllVolumeMeasurements() {
      sharedAppModel.synchronizeMeasurements()
    }
  }

  private func resetTransferFunction() {
    sharedAppModel.transferFunction(
      channel: runtimeAppModel.selectedTransferFunctionChannel
    ).reset()
    sharedAppModel.renderMode = .transferFunction1D
    sharedAppModel.synchronize(kind: .full)
  }

  private func loadTransferFunction(_ entry: TransferFunctionCatalogEntry) {
    do {
      try sharedAppModel.loadTransferFunction(
        from: entry.url,
        channel: runtimeAppModel.selectedTransferFunctionChannel
      )
      sharedAppModel.renderMode = .transferFunction1D
      sharedAppModel.synchronize(kind: .full)
    } catch {
      transferFunctionLoadError = error
      showTransferFunctionLoadError = true
      refreshTransferFunctionCatalog()
    }
  }

  private func refreshTransferFunctionCatalog() {
    transferFunctionCatalog = TransferFunctionCatalog.entries(
      additionalDirectoryURLs: FileManager.default.urls(
        for: .documentDirectory,
        in: .userDomainMask
      ),
      datasetTransferFunctionURL: datasetTransferFunctionURL,
      logger: runtimeAppModel.logger
    )
  }

  private var datasetTransferFunctionURL: URL? {
    guard let activeDataset = runtimeAppModel.activeDataset,
          let documentsURL = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
          ).first else {
      return nil
    }
    let baseURL = documentsURL
      .appendingPathComponent(activeDataset.uniqueId)
      .appendingPathExtension("tf1d")
    let urls = DatasetTransferFunctionStorage.fileURLs(baseURL: baseURL, componentCount: sharedAppModel.componentCount)
    let channel = min(max(runtimeAppModel.selectedTransferFunctionChannel, 0), urls.count - 1)
    return urls[channel]
  }

}

enum InteractionModeColor {
  static let model = Color.blue
  static let clipping = Color.cyan
  static let transfer = Color.purple
  static let objects = Color.orange
  static let measurement = Color.green
  static let screenView = Color.purple

  static func color(for rawValue: String) -> Color {
    switch rawValue {
      case "model": model
      case "clipping": clipping
      case "transferEditing": transfer
      case "drawing", "objectPlacement": objects
      case "measurement": measurement
      case "volumeEditing": .red
      case "screenView": screenView
      default: .primary
    }
  }
}

struct InteractionModePicker: View {
  @Binding var selection: String
  let showsScreenView: Bool
  let volumeBrush: VolumeBrushModel
  var resetModel: (() -> Void)? = nil
  var resetClipping: (() -> Void)? = nil
  var transferFunctionCatalog: [TransferFunctionCatalogEntry] = []
  var resetTransfer: (() -> Void)? = nil
  var loadTransferFunction: ((TransferFunctionCatalogEntry) -> Void)? = nil
  var resetDrawing: (() -> Void)? = nil
  var resetPlacement: (() -> Void)? = nil
  var resetMeasurement: (() -> Void)? = nil
  var resetEdits: (() -> Void)? = nil
  var visibility = InterfaceVisibility()

  var body: some View {
    HStack(spacing: 4) {
      segment(
        "private_interaction_option_model",
        icon: "move.3d",
        value: "model",
        resetAction: resetModel,
        resetTitle: "Reset Model"
      )
      segment(
        "private_interaction_option_clipping",
        icon: "viewfinder",
        value: "clipping",
        resetAction: resetClipping,
        resetTitle: "Reset Clipping"
      )
      segment(
        "Transfer",
        icon: "slider.horizontal.3",
        value: "transferEditing",
        resetAction: resetTransfer,
        resetTitle: "Reset Transfer Function",
        showsTransferFunctionMenu: true
      )
      segment(
        "Draw",
        icon: "scribble",
        value: "drawing",
        resetAction: resetDrawing,
        resetTitle: "private_marker_clear_all_button"
      )
      segment(
        "Place",
        icon: "cube",
        value: "objectPlacement",
        resetAction: resetPlacement,
        resetTitle: "private_marker_clear_all_button"
      )
      segment(
        "private_interaction_option_measurement",
        icon: "ruler",
        value: "measurement",
        resetAction: resetMeasurement,
        resetTitle: "measurement_delete_all_button"
      )
      segment("Edit", icon: "eraser", value: "volumeEditing",
        resetAction: resetEdits, resetTitle: "Discard All Edits")
      if showsScreenView && visibility.interactionModes.count > 1 {
        segment("Screen View", icon: "display", value: "screenView")
      }
    }
    .padding(4)
    .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    .accessibilityElement(children: .contain)
    .accessibilityLabel(Text("private_interaction_picker_label"))
  }

  private func segment(
    _ title: LocalizedStringKey,
    icon: String,
    value: String,
    resetAction: (() -> Void)? = nil,
    resetTitle: LocalizedStringKey? = nil,
    showsTransferFunctionMenu: Bool = false
  ) -> some View {
    let isSelected = selection == value
    let color = InteractionModeColor.color(for: value)
    return Group {
      if value == "screenView" || visibility.allowsInteraction(value) {
        VStack(spacing: 2) {
          if visibility.showsResets {
            if showsTransferFunctionMenu, let resetAction, let resetTitle {
              Menu {
                Button(action: resetAction) {
                  Label("tf_reset_default", systemImage: "arrow.counterclockwise")
                }

                let presets = transferFunctionCatalog.filter { $0.source == .builtIn }
                if !presets.isEmpty {
                  Section("tf_reset_presets") {
                    ForEach(presets) { entry in
                      Button {
                        loadTransferFunction?(entry)
                      } label: {
                        Label(entry.displayName, systemImage: "waveform")
                      }
                    }
                  }
                }

                let files = transferFunctionCatalog.filter { $0.source != .builtIn }
                if !files.isEmpty {
                  Section("tf_reset_files") {
                    ForEach(files) { entry in
                      Button {
                        loadTransferFunction?(entry)
                      } label: {
                        Label(entry.displayName, systemImage: "doc")
                      }
                    }
                  }
                }
              } label: {
                resetIcon(color: color)
              }
              .buttonStyle(.bordered)
              .buttonBorderShape(.circle)
              .controlSize(.mini)
              .accessibilityLabel(Text(resetTitle))
              .help(Text(resetTitle))
            } else if let resetAction, let resetTitle {
              Button(action: resetAction) {
                resetIcon(color: color)
              }
              .buttonStyle(.bordered)
              .buttonBorderShape(.circle)
              .controlSize(.mini)
              .accessibilityLabel(Text(resetTitle))
              .help(Text(resetTitle))
            } else {
              Color.clear
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            }
          }

          if visibility.interactionModes.count > 1 {
            Button {
              selection = value
            } label: {
              ViewThatFits(in: .horizontal) {
                Label(title, systemImage: icon).fixedSize(horizontal: true, vertical: false)
                if value == "volumeEditing" || value == "screenView" {
                  VStack(spacing: 0) {
                    Image(systemName: icon)
                    Text(title)
                      .font(.caption)
                      .lineLimit(value == "screenView" ? 2 : 1)
                      .multilineTextAlignment(.center)
                      .minimumScaleFactor(0.75)
                  }
                } else {
                  Image(systemName: icon)
                }
              }
              .font(.callout)
              .fontWeight(isSelected ? .semibold : .regular)
              .lineLimit(1)
              .frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(VisionSelectionButtonStyle(isSelected: isSelected, tint: color))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityLabel(Text(title))
            .help(Text(title))
            .overlay(alignment: .topTrailing) {
              if value == "volumeEditing" { VolumeBrushActivityIndicator(model: volumeBrush) }
            }
          }
        }
        .frame(maxWidth: .infinity)
      }
    }
  }

  private func resetIcon(color: Color) -> some View {
    Image(systemName: "arrow.counterclockwise")
      .font(.caption)
      .foregroundStyle(color)
      .frame(width: 16, height: 16)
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
