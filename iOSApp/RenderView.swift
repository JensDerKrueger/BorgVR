import BorgVRAssistant
import BorgVRTF2DEditor
import SwiftUI
import simd

private enum RenderSheet: String, Identifiable {
  case log
  case datasetInfo
  case objects
  case isoEditor
  case transferEditor
  case lighting
  case measurements
  case volumeBrush

  var id: String { rawValue }
}

private struct HeaderIconButtonStyle: ButtonStyle {
  var isBordered = false

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(.primary)
      .frame(width: 28, height: 28)
      .contentShape(Rectangle())
      .background(
        isBordered ? ScreenControlAppearance.surface : .clear,
        in: RoundedRectangle(cornerRadius: 6)
      )
      .overlay {
        if isBordered {
          RoundedRectangle(cornerRadius: 6)
            .stroke(Color.primary.opacity(0.16), lineWidth: 1)
        }
      }
      .opacity(configuration.isPressed ? 0.62 : 1)
  }
}

private struct ModeActionButtonStyle: ButtonStyle {
  var isPresented = false
  var tint: Color = .primary
  var horizontalInset: CGFloat = 4

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(.primary)
      .frame(maxWidth: .infinity)
      .frame(height: 34)
      .background(ScreenControlAppearance.surface, in: RoundedRectangle(cornerRadius: 6))
      .overlay {
        RoundedRectangle(cornerRadius: 6)
          .strokeBorder(isPresented ? tint : tint.opacity(0.35), lineWidth: isPresented ? 2 : 1)
      }
      .overlay(alignment: .bottom) {
        Capsule().fill(tint).frame(width: 18, height: 2).padding(.bottom, 3)
      }
      .opacity(configuration.isPressed ? 0.65 : 1)
      .padding(.horizontal, horizontalInset)
      .padding(.vertical, 2)
      .contentShape(Rectangle())
  }
}

struct RenderView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  @EnvironmentObject private var appModel: AppModel
  @EnvironmentObject private var renderingParameters: RenderingParameters
  @EnvironmentObject var appSettings: AppSettings
  @EnvironmentObject private var serverController: BackgroundServerController
  @EnvironmentObject private var sharePlay: SharePlayCoordinator
  @EnvironmentObject private var session: ScreenBorgVRSession
  @EnvironmentObject private var voiceAgent: VoiceAgentController

  @State private var presentedSheet: RenderSheet?
  @State private var showRenderControls = true
  @State private var previousDragTranslation = CGSize.zero
  @State private var previousMagnification: CGFloat = 1
  @State private var transferSmoothCenter: Float = 0.25
  @State private var transferSmoothWidth: Float = 0.3
  @State private var copiedWebGPUShareLink = false
  @State private var markerDragID: UUID?
  @State private var strokeDragID: UUID?
  @State private var brushPosition: SIMD3<Float>?
  @State private var clippingInteraction = ClippingInteraction()
  @State private var sceneObjectDragID: UUID?
  @State private var measurementDragMeasurementID: UUID?
  @State private var measurementDragPointID: UUID?
  @State private var arcballStartOrientation: simd_quatf?
  @State private var showLeaveSharePlayConfirmation = false
  @State private var pendingModeReset: AppModel.InteractionMode?
  @State private var pendingDatasetStateSave: DatasetStateSavePlan?
  @State private var showDatasetStateOverwriteConfirmation = false
  @State private var showNoDatasetStateToSave = false
  @State private var datasetStateSaveError: Error?
  @State private var showNoDatasetStateToRestore = false
  @State private var datasetStateRestoreError: Error?
  @StateObject private var renderSurface = MobileRenderSurface()

  private let clippingSensitivity: Float = 0.0012
  private let clippingPinchSensitivity: Float = 0.45
  private let transferSmoothCenterSensitivity: Float = 0.003
  private let transferSmoothSlopeSensitivity: Float = 0.003

  private var interfaceVisibility: InterfaceVisibility {
    appSettings.interfaceVisibility.forDataset(supportsTransferFunctions:
      appModel.activeDatasetMetadata.map { $0.channelInterpretation == .independentChannels } ?? true,
      uses2DTransferFunction: renderingParameters.renderMode.is2D)
  }

  private var shows2DEditor: Bool {
    presentedSheet == .transferEditor && renderingParameters.renderMode.is2D
  }

  private var transferEditor: some View {
    TransferFunctionEditorView(
      usesPanelBackground: false,
      usesFlexibleCanvasHeight: true,
      catalogDirectoryURLs: transferFunctionCatalogDirectoryURLs,
      onMutation: {
        session.commitExternalMutation(source: .userInterface, domain: .transferFunction)
      },
      onClose: { dismissToolSheet(.transferEditor) }
    )
    .environmentObject(renderingParameters)
  }

  var body: some View {
    GeometryReader { proxy in
      let layout = AdaptiveLayout(
        size: proxy.size,
        safeAreaInsets: proxy.safeAreaInsets,
        horizontalSizeClass: horizontalSizeClass,
        verticalSizeClass: verticalSizeClass
      )

      renderContent(for: layout)
        .modifier(TF2DWorkspace(presented: shows2DEditor, probe: session.tf2DProbe) { transferEditor })
    }
    .sheet(item: Binding(get: { shows2DEditor ? nil : presentedSheet },
                         set: { if !shows2DEditor { presentedSheet = $0 } })) { sheet in
      switch sheet {
        case .log:
          LoggerView(logger: appModel.logger)

        case .datasetInfo:
          DatasetInfoView(
            dataset: appModel.activeDataset,
            metadata: appModel.activeDatasetMetadata
          ) {
            dismissToolSheet(.datasetInfo)
          }

        case .volumeBrush:
          VolumeBrushControls(model: appModel.volumeBrush)
            .padding()
            .presentationDetents([.height(440), .large])
            .presentationDragIndicator(.visible)
            .presentationBackgroundInteraction(.enabled)

        case .objects:
          MobileMarkerView()
            .environmentObject(appModel)
            .environmentObject(sharePlay)

        case .isoEditor:
          IsovalueEditorView(
            usesPanelBackground: false,
            onClose: { dismissToolSheet(.isoEditor) }
          )
          .environmentObject(renderingParameters)
          .frame(maxWidth: 720)
          .padding()
          .presentationDetents([.height(140), .medium])
          .presentationDragIndicator(.visible)
          .presentationBackgroundInteraction(.enabled)

        case .transferEditor:
          transferEditor
            .frame(maxWidth: 720, maxHeight: .infinity)
            .padding()
            .presentationDetents([.height(300), .medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackgroundInteraction(.enabled)

        case .lighting:
          LightingEditorView(
            renderMode: renderingParameters.renderMode,
            lightDirection: session.binding($renderingParameters.lightDirection),
            ambientLightColor: session.binding($renderingParameters.ambientLightColor),
            diffuseLightColor: session.binding($renderingParameters.diffuseLightColor),
            specularLightColor: session.binding($renderingParameters.specularLightColor),
            usesPanelBackground: false,
            usesHorizontalLayout: true,
            onChange: synchronizeState,
            onCommit: sharePlay.flushSynchronization,
            onClose: { dismissToolSheet(.lighting) }
          )
          .padding()
          .presentationDetents([
            .height([.transferFunction1D, .transferFunction2D].contains(renderingParameters.renderMode) ? 290 : 240),
            .medium,
            .large
          ])
          .presentationBackgroundInteraction(.enabled)

        case .measurements:
          MobileMeasurementView()
            .environmentObject(appModel)
            .environmentObject(sharePlay)
      }
    }
    .datasetCacheFailureAlert(appModel.datasetCacheFailure, dismiss: appModel.dismissDatasetCacheFailure)
    .alert("Leave SharePlay?", isPresented: $showLeaveSharePlayConfirmation) {
      Button("Cancel", role: .cancel) {}
      Button("Leave SharePlay", role: .destructive) {
        closeDataset(leavingSharePlay: true)
      }
    } message: {
      Text("Closing this dataset will leave the current SharePlay session.")
    }
    .alert(resetTitle(for: pendingModeReset), isPresented: Binding(
      get: { pendingModeReset != nil },
      set: { if !$0 { pendingModeReset = nil } }
    ), presenting: pendingModeReset) { mode in
      Button("Cancel", role: .cancel) {}
      Button(resetConfirmationLabel(for: mode), role: .destructive) {
        performModeReset(mode)
      }
    } message: { mode in
      Text(resetMessage(for: mode))
    }
    .alert(
      "Overwrite Existing Files?",
      isPresented: $showDatasetStateOverwriteConfirmation
    ) {
      Button("Cancel", role: .cancel) { pendingDatasetStateSave = nil }
      Button("Overwrite") {
        if let plan = pendingDatasetStateSave { saveDatasetState(using: plan) }
      }
    } message: {
      Text("One or more files for this dataset already exist. Do you want to replace them?")
    }
    .alert("Nothing to Save", isPresented: $showNoDatasetStateToSave) {
      Button("OK", role: .cancel) {}
    } message: {
      Text("There is no active transfer function and there are no objects or measurements to save.")
    }
    .alert(
      "Unable to Save Dataset State",
      isPresented: Binding(
        get: { datasetStateSaveError != nil },
        set: { if !$0 { datasetStateSaveError = nil } }
      )
    ) {
      Button("OK", role: .cancel) { datasetStateSaveError = nil }
    } message: {
      Text(datasetStateSaveError?.localizedDescription ?? "")
    }
    .alert("Nothing to Restore", isPresented: $showNoDatasetStateToRestore) {
      Button("OK", role: .cancel) {}
    } message: {
      Text("No saved state is available for this dataset.")
    }
    .alert(
      "Unable to Restore Dataset State",
      isPresented: Binding(
        get: { datasetStateRestoreError != nil },
        set: { if !$0 { datasetStateRestoreError = nil } }
      )
    ) {
      Button("OK", role: .cancel) { datasetStateRestoreError = nil }
    } message: {
      Text(datasetStateRestoreError?.localizedDescription ?? "")
    }
    .onChange(of: appModel.activeDatasetMetadata?.channelInterpretation, initial: true) { _, interpretation in
      guard let interpretation, interpretation != .independentChannels,
            let sheet = presentedSheet, [.transferEditor, .isoEditor, .lighting].contains(sheet) else { return }
      presentedSheet = nil
    }
    .onChange(of: appSettings.showBrickVisualization) { _, isVisible in
      guard !isVisible, renderingParameters.brickVis else { return }
      renderingParameters.brickVis = false
      synchronizeState()
    }
    .onChange(of: interfaceVisibility, initial: true) { _, visibility in
      for (option, sheets) in [
        (InterfaceVisibility.Panel.lighting, [RenderSheet.lighting]),
        (.transfer, [.transferEditor, .isoEditor]), (.objects, [.objects]),
        (.measurements, [.measurements]), (.brush, [.volumeBrush])
      ] where !visibility.showsScreenPanel(option) {
        if let sheet = presentedSheet, sheets.contains(sheet) { presentedSheet = nil }
      }
      if appModel.automaticallyLoadsDatasetState, !visibility.allowsInteraction(appModel.interactionMode.rawValue),
         let first = visibility.interactionModes.first,
         let mode = AppModel.InteractionMode(rawValue: first.rawValue) {
        appModel.interactionMode = mode
        session.commitExternalMutation(source: .userInterface, domain: .interaction)
      }
      applyVisibleRenderMode()
    }
    .onChange(of: appModel.activeDatasetMetadata?.uniqueID) { applyVisibleRenderMode() }
    .onChange(of: sharePlay.isInSession) { _, active in
      if !active { applyVisibleRenderMode() }
    }
    .onChange(of: appSettings.showLogButton) { _, isVisible in
      if !isVisible, presentedSheet == .log {
        presentedSheet = nil
      }
    }
  }

  private var displayedRenderModeIDs: [UInt8] {
    interfaceVisibility.displayedRenderModeIDs(
      active: renderingParameters.renderMode.rawValue, inSharePlay: sharePlay.isInSession)
  }

  private var renderModeBinding: Binding<RenderMode> {
    Binding(get: { renderingParameters.renderMode }, set: { mode in
      guard interfaceVisibility.renderModeIDs.contains(mode.rawValue) else { return }
      renderingParameters.renderMode = mode
    })
  }

  private func applyVisibleRenderMode() {
    let visibility = interfaceVisibility
    guard appModel.automaticallyLoadsDatasetState, !sharePlay.isInSession,
          appModel.activeDatasetMetadata?.channelInterpretation == .independentChannels,
          !visibility.renderModeIDs.contains(renderingParameters.renderMode.rawValue),
          let first = visibility.renderModeIDs.first, let mode = RenderMode(rawValue: first) else { return }
    try? session.perform(.setRenderMode(mode), source: .userInterface)
  }

  @ViewBuilder
  private func renderContent(for layout: AdaptiveLayout) -> some View {
    ZStack(alignment: .top) {
      renderBackground
        .ignoresSafeArea()

      MobileMetalView(renderSurface: renderSurface)
        .gesture(interactionGesture)
        .simultaneousGesture(zoomGesture)
        .simultaneousGesture(doubleTapInteractionGesture)
        .simultaneousGesture(markerTapGesture)
        .modifier(TF2DScreenInteraction(probe: session.tf2DProbe, strokeChanged: { active in
          if active { appModel.beginProjectedStrokeHandler?() }
          else { appModel.endProjectedStrokeHandler?() }
        }) { screen in
          appModel.projectedVolumePositionHandler?(screen, nil)
        })
        .ignoresSafeArea()

      if !shows2DEditor {
        measurementLabels
        switch layout.renderControlPlacement {
          case .overlayTop:
            topOverlayControls(
              usesCompactRenderModeLabels: layout.usesCompactRenderModeLabels,
              usesCompactActionLabels: layout.usesCompactActionLabels,
              usesCompactInteractionModeLabels: layout.usesCompactInteractionModeLabels
            )
        }
      }

    }
    .overlay(alignment: .bottomTrailing) {
      if !shows2DEditor, case .rendering = appModel.datasetSessionState {
        VoiceShortcutButton(agent: voiceAgent)
          .padding(16)
      }
    }
    .overlay {
      if case .opening(let dataset, _) = appModel.datasetSessionState,
         !appModel.rendererFailedActiveDataset {
        DatasetBufferingView(datasetDescription: dataset.description, phase: appModel.datasetBufferingPhase)
          .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
          .padding()
      }
    }
  }

  @ViewBuilder
  private func topOverlayControls(
    usesCompactRenderModeLabels: Bool,
    usesCompactActionLabels: Bool,
    usesCompactInteractionModeLabels: Bool
  ) -> some View {
    if showRenderControls {
      VStack(spacing: 8) {
        HStack(spacing: 6) {
          Button {
            requestDatasetClose()
          } label: {
            Image(systemName: "xmark")
          }
          .accessibilityLabel(String(localized: "Close"))
          .buttonStyle(.borderedProminent)

          Spacer()

          Text(appModel.activeDataset?.description ?? "BorgVR Mobile")
            .font(.headline)
            .italic(appModel.isDatasetStreaming)
            .foregroundStyle(ScreenControlAppearance.datasetTitleColor(
              isStreaming: appModel.isDatasetStreaming, colorScheme: colorScheme
            ))
            .lineLimit(1)

          Spacer()

          headerActionGroup(tint: .green) {
            ShareLink(
              item: BorgVRSharePlayActivity(),
              preview: SharePreview(String(localized: "BorgVR Mobile Live Collaboration"))
            ) {
              Image(systemName: "shareplay")
            }
            .simultaneousGesture(
              TapGesture().onEnded {
                sharePlay.markLocalActivityStarter()
              }
            )
            .accessibilityLabel(
              sharePlay.isInSession
                ? String(localized: "SharePlay active")
                : String(localized: "Start SharePlay")
            )
            .buttonStyle(HeaderIconButtonStyle())

            if sharePlay.isInSession, !sharePlay.participants.isEmpty {
              Menu {
                ForEach(sharePlay.participants) { participant in
                  Label(participant.displayName, systemImage: participant.platform.systemImage)
                }
              } label: {
                Image(systemName: "person.2")
              }
              .accessibilityLabel("Participants")
              .buttonStyle(HeaderIconButtonStyle())
            }

            if canCopyWebGPUShareLink {
              Button {
                copyWebGPUShareLink()
              } label: {
                Image(systemName: copiedWebGPUShareLink ? "checkmark" : "link")
              }
              .accessibilityLabel("Copy WebGPU link")
              .help("Copy WebGPU link")
              .buttonStyle(HeaderIconButtonStyle())
            }
          }

          headerActionGroup(tint: .teal) {
            Button {
              requestDatasetStateSave()
            } label: {
              Image(systemName: "tray.and.arrow.down")
            }
            .accessibilityLabel("Save Dataset State")
            .help("Save Dataset State")
            .buttonStyle(HeaderIconButtonStyle())

            Button {
              restoreDatasetState()
            } label: {
              Image(systemName: "tray.and.arrow.up")
            }
            .accessibilityLabel("Restore Dataset State")
            .help("Restore Dataset State")
            .buttonStyle(HeaderIconButtonStyle())
          }

          headerActionGroup(tint: .blue) {
            Button {
              toggleToolSheet(.datasetInfo)
            } label: {
              Image(systemName: "info.circle")
            }
            .accessibilityLabel("dataset_info_button")
            .help("dataset_info_button_help")
            .buttonStyle(HeaderIconButtonStyle())

            if appSettings.showLogButton {
              Button {
                toggleToolSheet(.log)
              } label: {
                Image(systemName: "text.alignleft")
              }
              .accessibilityLabel("Log")
              .buttonStyle(HeaderIconButtonStyle())
            }
          }

          headerActionGroup(tint: .gray) {
            visibilityButton(grouped: true)
          }
        }
        .overlay(alignment: .bottom) {
          DatasetStreamingProgressLine(progress: appModel.datasetStreaming)
            .padding(.horizontal, -12)
            .offset(y: 4)
        }

        HStack(spacing: 8) {
          if let interpretation = appModel.activeDatasetMetadata?.channelInterpretation,
             interpretation != .independentChannels {
            Label(interpretation.colorInterpretation == .rgb ? "RGB" : "RGBA", systemImage: "photo")
              .frame(maxWidth: .infinity)
          } else if displayedRenderModeIDs.count > 1 {
          Picker("Render Mode", selection: renderModeBinding) {
            ForEach(RenderMode.allCases.filter { displayedRenderModeIDs.contains($0.rawValue) }) { mode in
              renderModeLabel(for: mode, compact: usesCompactRenderModeLabels)
                .tag(mode)
                .disabled(!interfaceVisibility.renderModeIDs.contains(mode.rawValue))
            }
          }
          .pickerStyle(.segmented)
          .onChange(of: renderingParameters.renderMode) { _, mode in
            if mode == .isoValue, presentedSheet == .transferEditor {
              presentedSheet = nil
            } else if mode != .isoValue, presentedSheet == .isoEditor {
              presentedSheet = nil
            }
            synchronizeState()
          }
          }

          if sharePlay.isInSession {
            Toggle(isOn: screenViewSynchronizationBinding) {
              Label(
                "Synchronize View",
                systemImage: sharePlay.isScreenViewSynchronized ? "link" : "link.badge.plus"
              )
              .labelStyle(.iconOnly)
            }
            .toggleStyle(.button)
            .buttonStyle(ScreenControlButtonStyle(accent: .green, isSelected: sharePlay.isScreenViewSynchronized))
            .accessibilityLabel("Synchronize View")
            .accessibilityHint("Keep this device's view synchronized with other iPhone, iPad, and Mac participants.")
          }

          if appSettings.showBrickVisualization {
            Toggle(isOn: Binding(get: { renderingParameters.brickVis },
              set: { try? session.perform(.setBrickVisualization(enabled: $0), source: .userInterface) })) {
              actionLabel(
                "Bricks",
                systemImage: "square.grid.3x3",
                compact: usesCompactActionLabels,
                color: .primary
              )
            }
            .toggleStyle(.button)
            .buttonStyle(ScreenControlButtonStyle(isSelected: renderingParameters.brickVis))
            .accessibilityLabel("Bricks")
          }
        }

        VolumeEditSynchronizationStatus(model: appModel.volumeBrush)
        VoiceAgentButton(agent: voiceAgent)
        interactionModePicker(compact: usesCompactInteractionModeLabels)
        .onChange(of: appModel.interactionMode) { _, mode in
          appModel.volumeBrush.context.finish(source: "touch")
          appModel.endProjectedStrokeHandler?()
          if mode != .measurement {
            appModel.clearVolumeMeasurementSelection()
          }
        }

        modeActionButtons(compact: usesCompactActionLabels)
      }
      .padding(12)
      .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
      .padding(.horizontal, usesCompactActionLabels ? 8 : 16)
      .padding(.vertical, 16)
    } else {
      HStack {
        Spacer()
        visibilityButton(grouped: false)
      }
      .padding()
    }
  }

  @ViewBuilder
  private func modeActionButtons(compact: Bool) -> some View {
    let visibility = interfaceVisibility
    let panels = InterfaceVisibility.Panel.allCases.filter { visibility.showsScreenPanel($0) }
    if !panels.isEmpty || visibility.showsResets {
      GeometryReader { geometry in
        let spacing: CGFloat = 4
        let count = panels.count + (visibility.showsResets ? 1 : 0)
        let columns = visibility.isCustomized ? count : 7
        let width = max(0, (geometry.size.width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        HStack(spacing: spacing) {
          if visibility.showsResets {
            Button {
              renderingParameters.reset()
              synchronizeFullState()
              synchronizeTransform()
              sharePlay.flushSynchronization()
            } label: {
              modeActionLabel("Reset", systemImage: "arrow.counterclockwise", compact: compact, color: .primary)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(ModeActionButtonStyle(horizontalInset: compact ? 4 : 6))
            .accessibilityLabel("Reset")
            .frame(width: width)
          }
          ForEach(panels) { panel in
            let span: CGFloat = !visibility.isCustomized && panel == .objects ? 2 : 1
            panelActionButton(panel, compact: compact)
              .frame(width: width * span + spacing * (span - 1))
          }
        }
      }
      .frame(height: 38)
      .padding(.horizontal, 4)
    }
  }

  private func panelActionButton(_ panel: InterfaceVisibility.Panel, compact: Bool) -> some View {
    let sheet: RenderSheet = switch panel {
      case .lighting: .lighting
      case .transfer: renderingParameters.renderMode == .isoValue ? .isoEditor : .transferEditor
      case .objects: .objects
      case .measurements: .measurements
      case .brush: .volumeBrush
    }
    let icon = switch panel {
      case .lighting: "lightbulb.max"
      case .transfer: "slider.horizontal.3"
      case .objects: "cube.transparent"
      case .measurements: "ruler"
      case .brush: "eraser"
    }
    let tint: Color = switch panel {
      case .lighting: .secondary
      case .transfer: .purple
      case .objects: .orange
      case .measurements: .green
      case .brush: .red
    }
    let title = LocalizedStringKey(panel == .transfer ? "Editor" : panel.title)
    let selected = isToolSheetPresented(sheet)
    return Button {
      toggleToolSheet(sheet)
    } label: {
      modeActionLabel(title, systemImage: icon, compact: compact, color: .primary)
        .frame(maxWidth: .infinity)
    }
    .buttonStyle(ModeActionButtonStyle(isPresented: selected, tint: tint, horizontalInset: compact ? 4 : 6))
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityLabel(title)
    .disabled((panel == .lighting || panel == .transfer) &&
      appModel.activeDatasetMetadata?.channelInterpretation != .independentChannels)
  }

  private func modeActionLabel(
    _ title: LocalizedStringKey,
    systemImage: String,
    compact: Bool,
    color: Color
  ) -> some View {
    ViewThatFits(in: .horizontal) {
      if !compact {
        Label(title, systemImage: systemImage)
          .lineLimit(1)
          .fixedSize(horizontal: true, vertical: false)
      }
      Image(systemName: systemImage)
        .frame(width: 20, height: 20)
        .accessibilityLabel(title)
    }
    .foregroundStyle(color)
  }

  private var currentEditorIsPresented: Bool {
    presentedSheet == (
      renderingParameters.renderMode == .isoValue ? .isoEditor : .transferEditor
    )
  }

  private func isToolSheetPresented(_ sheet: RenderSheet) -> Bool {
    presentedSheet == sheet
  }

  private func toggleToolSheet(_ sheet: RenderSheet) {
    if presentedSheet != sheet, [.transferEditor, .isoEditor, .lighting].contains(sheet),
       appModel.activeDatasetMetadata?.channelInterpretation != .independentChannels {
      return
    }
    presentedSheet = presentedSheet == sheet ? nil : sheet
  }

  private func dismissToolSheet(_ sheet: RenderSheet) {
    guard presentedSheet == sheet else { return }
    presentedSheet = nil
  }

  @ViewBuilder
  private func actionLabel(
    _ title: LocalizedStringKey,
    systemImage: String,
    compact: Bool,
    color: Color
  ) -> some View {
    if compact {
      Image(systemName: systemImage)
        .foregroundStyle(color)
        .frame(width: 20, height: 20)
        .padding(.horizontal, 6)
        .accessibilityLabel(title)
    } else {
      HStack(spacing: 6) {
        Image(systemName: systemImage)
          .foregroundStyle(color)
          .frame(width: 20, height: 20)
        Text(title)
          .foregroundStyle(.primary)
      }
    }
  }

  @ViewBuilder
  private func interactionModePicker(compact: Bool) -> some View {
    let visibility = interfaceVisibility
    if visibility.interactionModes.count > 1 || visibility.showsResets {
      VStack(spacing: 2) {
        if visibility.showsResets {
          HStack(spacing: 4) {
            ForEach(visibility.interactionModes) { option in
              if let mode = AppModel.InteractionMode(rawValue: option.rawValue) {
                if mode == .volumeEditing {
                  VolumeEditResetButton(model: appModel.volumeBrush)
                    .frame(maxWidth: .infinity, minHeight: 32)
                } else {
                  modeResetButton(mode)
                }
              }
            }
          }
        }
        if visibility.interactionModes.count > 1 {
          HStack(spacing: 4) {
            ForEach(visibility.interactionModes) { option in
              if let mode = AppModel.InteractionMode(rawValue: option.rawValue) {
                interactionModeSegment(mode, title: LocalizedStringKey(option.title), systemImage: option.icon, compact: compact)
              }
            }
          }
        }
      }
      .padding(4)
      .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
      .accessibilityElement(children: .contain)
      .accessibilityLabel("Interaction")
    }
  }

  private func modeResetButton(_ mode: AppModel.InteractionMode) -> some View {
    Button {
      pendingModeReset = mode
    } label: {
      Image(systemName: "arrow.counterclockwise")
        .foregroundStyle(interactionModeColor(for: mode))
        .frame(maxWidth: .infinity, minHeight: 32)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(Text(resetTitle(for: mode)))
    .help(Text(resetTitle(for: mode)))
    .disabled(mode == .transferEditing &&
      appModel.activeDatasetMetadata?.channelInterpretation != .independentChannels)
  }

  private func resetTitle(for mode: AppModel.InteractionMode?) -> LocalizedStringKey {
    switch mode {
      case .model: "Reset Model?"
      case .clipping: "Reset Clipping?"
      case .transferEditing:
        renderingParameters.renderMode == .isoValue ? "Reset Isovalue?" : "Reset Transfer Function?"
      case .drawing, .objectPlacement: "Delete All Objects?"
      case .measurement: "measurement_delete_all_confirmation_title"
      default: "Reset"
    }
  }

  private func resetConfirmationLabel(for mode: AppModel.InteractionMode) -> LocalizedStringKey {
    switch mode {
      case .drawing, .objectPlacement: "Delete All Objects"
      case .measurement: "measurement_delete_all_confirmation_delete"
      default: "Reset"
    }
  }

  private func resetMessage(for mode: AppModel.InteractionMode) -> LocalizedStringKey {
    switch mode {
      case .model: "Do you really want to reset the model transformation?"
      case .clipping: "Do you really want to reset the clipping bounds?"
      case .transferEditing:
        renderingParameters.renderMode == .isoValue
          ? "Do you really want to reset the isovalue?"
          : "Do you really want to reset the current transfer function?"
      case .drawing, .objectPlacement: "This removes every annotation object from the current session."
      case .measurement: "measurement_delete_all_confirmation_message"
      default: "Reset"
    }
  }

  private func performModeReset(_ mode: AppModel.InteractionMode) {
    let command: BorgVRCommand
    switch mode {
      case .model: command = .reset(.transform)
      case .clipping: command = .reset(.clipping)
      case .transferEditing:
        command = renderingParameters.renderMode == .isoValue ? .setNormalizedIsoValue(0.1) : .reset(.transferFunction)
      case .drawing, .objectPlacement: command = .clearObjects
      case .measurement: command = .clearMeasurements
      case .volumeEditing: return
    }
    do {
      try session.perform(command, source: .userInterface)
      sharePlay.flushSynchronization()
    } catch { appModel.logger.error(error.localizedDescription) }
  }

  private func interactionModeSegment(
    _ mode: AppModel.InteractionMode,
    title: LocalizedStringKey,
    systemImage: String,
    compact: Bool
  ) -> some View {
    let selected = appModel.interactionMode == mode
    let color = interactionModeColor(for: mode)

    return Button {
      appModel.interactionMode = mode
      session.commitExternalMutation(source: .touch, domain: .interaction)
    } label: {
      Group {
        if compact {
          Image(systemName: systemImage)
            .foregroundStyle(.primary)
            .accessibilityLabel(title)
        } else {
          HStack(spacing: 6) {
            Image(systemName: systemImage)
              .foregroundStyle(.primary)
            Text(title)
              .foregroundStyle(.primary)
          }
        }
      }
      .font(.callout)
      .fontWeight(selected ? .semibold : .regular)
      .lineLimit(1)
      .frame(maxWidth: .infinity, minHeight: 34)
      .padding(.horizontal, compact ? 3 : 6)
      .background(ScreenControlAppearance.surface, in: RoundedRectangle(cornerRadius: 6))
      .overlay {
        RoundedRectangle(cornerRadius: 6)
          .strokeBorder(color.opacity(selected ? 1 : 0.3), lineWidth: selected ? 2 : 1)
      }
      .overlay(alignment: .bottom) {
        Capsule().fill(color).frame(width: 18, height: 2).padding(.bottom, 3)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .overlay(alignment: .topTrailing) {
      if mode == .volumeEditing { VolumeBrushActivityIndicator(model: appModel.volumeBrush) }
    }
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private func interactionModeColor(for mode: AppModel.InteractionMode) -> Color {
    switch mode {
      case .model: .blue
      case .clipping: .cyan
      case .transferEditing: .purple
      case .drawing, .objectPlacement: .orange
      case .measurement: .green
      case .volumeEditing: .red
    }
  }

  @ViewBuilder
  private func renderModeLabel(for mode: RenderMode, compact: Bool) -> some View {
    if compact || displayedRenderModeIDs.count > 3 {
      Text(mode.compactTitle).accessibilityLabel(mode.description)
    } else {
      Text(mode.description)
    }
  }

  @ViewBuilder
  private var renderBackground: some View {
    switch RenderBackgroundMode(rawValue: appSettings.renderBackgroundMode) ?? .system {
      case .system:
        Color(.systemBackground)
      case .solid:
        appSettings.renderBackgroundPrimaryColor
      case .gradient:
        LinearGradient(
          colors: [
            appSettings.renderBackgroundPrimaryColor,
            appSettings.renderBackgroundSecondaryColor
          ],
          startPoint: .top,
          endPoint: .bottom
        )
    }
  }

  private var transferFunctionCatalogDirectoryURLs: [URL] {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
  }

  private var screenViewSynchronizationBinding: Binding<Bool> {
    Binding(
      get: { sharePlay.isScreenViewSynchronized },
      set: { sharePlay.setScreenViewSynchronizationEnabled($0) }
    )
  }

  private var canCopyWebGPUShareLink: Bool {
    guard let baseURL = serverController.shareableWebServerURL,
          let dataset = appModel.activeDataset,
          serverController.datasets.contains(where: {
            $0.id.caseInsensitiveCompare(dataset.uniqueId) == .orderedSame
          }) else {
      return false
    }

    return baseURL.scheme == "https"
  }

  private func shareableWebGPUURL() -> URL? {
    guard let baseURL = serverController.shareableWebServerURL,
          let dataset = appModel.activeDataset else {
      return nil
    }
    return WebGPUShareLink.datasetURL(
      baseURL: baseURL,
      datasetID: dataset.uniqueId,
      transferFunctions: Array(renderingParameters.activeTransferFunctions),
      transferFunctions2D: renderingParameters.transferFunctions2D,
      renderMode: renderingParameters.renderMode,
      normalizedIsoValue: renderingParameters.normIsoValue
    )
  }

  private func copyWebGPUShareLink() {
    guard let url = shareableWebGPUURL() else { return }
    WebGPUShareLink.copyToPasteboard(url.absoluteString)
    copiedWebGPUShareLink = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
      copiedWebGPUShareLink = false
    }
  }

  @ViewBuilder
  private func visibilityButton(grouped: Bool) -> some View {
    Button {
      showRenderControls.toggle()
    } label: {
      Image(systemName: showRenderControls ? "eye.slash" : "eye")
    }
    .accessibilityLabel(
      showRenderControls
        ? String(localized: "Hide UI")
        : String(localized: "Show UI")
    )
    .buttonStyle(grouped ? HeaderIconButtonStyle() : HeaderIconButtonStyle(isBordered: true))
  }

  private func headerActionGroup<Content: View>(
    tint: Color,
    @ViewBuilder content: () -> Content
  ) -> some View {
    HStack(spacing: 0) {
      content()
    }
    .padding(2)
    .foregroundStyle(.primary)
    .background(ScreenControlAppearance.surface, in: Capsule())
    .overlay(Capsule().strokeBorder(tint.opacity(0.65), lineWidth: 1.5))
  }

  private var doubleTapInteractionGesture: some Gesture {
    SpatialTapGesture(count: 2, coordinateSpace: .global)
      .onEnded { value in
        if appModel.interactionMode == .model {
          if let screen = renderSurface.normalizedScreenPosition(forGlobalPoint: value.location),
             let hit = appModel.focusPositionHandler?(screen) {
            _ = try? session.focus(on: hit, source: .touch)
            sharePlay.flushSynchronization()
          }
          return
        }
        if appModel.interactionMode == .volumeEditing { return }
        if appModel.interactionMode == .measurement {
          if appModel.removeSelectedVolumeMeasurementPoint() {
            synchronizeMeasurements(immediately: true)
          }
          return
        }
        appModel.interactionMode = appModel.interactionMode == .clipping ? .model : .clipping
        session.commitExternalMutation(source: .touch, domain: .interaction)
      }
  }

  private var interactionGesture: some Gesture {
    DragGesture(minimumDistance: 1, coordinateSpace: .global)
      .onChanged { value in
        let delta = CGSize(
          width: value.translation.width - previousDragTranslation.width,
          height: value.translation.height - previousDragTranslation.height
        )
        previousDragTranslation = value.translation

        switch appModel.interactionMode {
          case .volumeEditing:
            guard let screen = renderSurface.normalizedScreenPosition(forGlobalPoint: value.location) else { return }
            applyVolumeBrush(at: screen)
          case .model:
            guard let start = renderSurface.localPointAndSize(forGlobalPoint: value.startLocation),
                  let current = renderSurface.localPointAndSize(forGlobalPoint: value.location) else {
              return
            }
            rotateModel(
              from: start.point,
              to: current.point,
              in: current.size
            )
            synchronizeTransform()
          case .clipping:
            applyViewAlignedClipping(delta: delta)
            synchronizeState()
          case .transferEditing:
            applyTransferInteraction(delta: delta)
          case .drawing:
            updateStrokeInteraction(atGlobalPoint: value.location)
          case .objectPlacement:
            updateObjectInteraction(atGlobalPoint: value.location)
          case .measurement:
            updateMeasurementInteraction(atGlobalPoint: value.location)
        }
      }
      .onEnded { _ in
        appModel.volumeBrush.context.finish(source: "touch")
        previousDragTranslation = .zero
        clippingInteraction = ClippingInteraction()
        arcballStartOrientation = nil
        markerDragID = nil
        strokeDragID = nil
        appModel.endProjectedStrokeHandler?()
        sceneObjectDragID = nil
        measurementDragMeasurementID = nil
        measurementDragPointID = nil
        sharePlay.flushSynchronization()
      }
  }

  private func updateObjectInteraction(atGlobalPoint point: CGPoint) {
    guard let screenPosition = renderSurface.normalizedScreenPosition(forGlobalPoint: point) else {
      return
    }
    if markerDragID == nil && sceneObjectDragID == nil {
      beginObjectInteraction(at: screenPosition)
    }
    if let sceneObjectDragID,
       let index = appModel.sceneMeshInstances.firstIndex(where: { $0.id == sceneObjectDragID }),
       let extent = appModel.activeDatasetMetadata?.physicalExtentMeters {
      let safeExtent = simd_max(extent, SIMD3<Float>(repeating: 0.000_001))
      let currentPosition = appModel.sceneMeshInstances[index].translationMeters / safeExtent +
        SIMD3<Float>(repeating: 0.5)
      guard let position = interactionPosition(
        at: screenPosition,
        preservingDepthOf: currentPosition,
        projected: appModel.projectObjectsOntoVolume
      ) else { return }
      appModel.sceneMeshInstances[index].translationMeters =
        (position - SIMD3<Float>(repeating: 0.5)) * extent
      synchronizeMarkers()
      return
    }

    guard let markerDragID,
          let index = appModel.volumeMarkers.firstIndex(where: { $0.id == markerDragID }),
          let position = interactionPosition(
            at: screenPosition,
            preservingDepthOf: appModel.volumeMarkers[index].position,
            projected: appModel.projectObjectsOntoVolume
          ) else { return }
    let offset = position - appModel.volumeMarkers[index].position
    for selectedIndex in appModel.volumeMarkers.indices
      where appModel.selectedVolumeMarkerIDs.contains(appModel.volumeMarkers[selectedIndex].id) {
      appModel.volumeMarkers[selectedIndex].translate(by: offset)
    }
    synchronizeMarkers()
  }

  private func beginObjectInteraction(at screenPosition: SIMD2<Float>) {
    if let instanceID = appModel.sceneObjectHitTestHandler?(screenPosition) {
      appModel.clearVolumeMarkerSelection()
      appModel.selectedSceneMeshInstanceID = instanceID
      sceneObjectDragID = instanceID
    } else if let markerID = appModel.markerHitTestHandler?(screenPosition),
              appModel.volumeMarkers.first(where: { $0.id == markerID })?.kind == .sphere {
      appModel.selectedSceneMeshInstanceID = nil
      appModel.selectedVolumeMarkerID = markerID
      markerDragID = markerID
    } else if let position = interactionPosition(
      at: screenPosition,
      preservingDepthOf: nil,
      projected: appModel.projectObjectsOntoVolume
    ) {
      switch appModel.validateSelectedSceneObjectPrototype() {
        case .sphere:
          guard let directionOrigin = appModel.markerDirectionOriginHandler?(screenPosition) else { return }
          let marker = VolumeMarker(
            id: UUID(),
            name: appModel.nextVolumeMarkerName(),
            position: position,
            radius: appModel.defaultVolumeMarkerRadius,
            color: appModel.defaultVolumeMarkerColor,
            directionOrigin: directionOrigin,
            showsDirection: appModel.defaultVolumeMarkerShowsDirection
          )
          appModel.volumeMarkers.append(marker)
          appModel.selectedSceneMeshInstanceID = nil
          appModel.selectedVolumeMarkerID = marker.id
          markerDragID = marker.id
        case .mesh(let assetID):
          guard let asset = appModel.sceneMeshAssets[assetID],
                let extent = appModel.activeDatasetMetadata?.physicalExtentMeters else { return }
          let instance = SceneMeshInstance(
            name: appModel.nextSceneMeshInstanceName(assetName: asset.name),
            asset: asset.reference,
            translationMeters: (position - SIMD3<Float>(repeating: 0.5)) * extent
          )
          appModel.sceneMeshInstances.append(instance)
          appModel.clearVolumeMarkerSelection()
          appModel.selectedSceneMeshInstanceID = instance.id
          sceneObjectDragID = instance.id
      }
      synchronizeMarkers(immediately: true)
    }
  }

  private func beginStrokeInteraction(at screenPosition: SIMD2<Float>) {
    if appModel.projectObjectsOntoVolume {
      appModel.beginProjectedStrokeHandler?()
    }
    guard let position = interactionPosition(
      at: screenPosition,
      preservingDepthOf: nil,
      projected: appModel.projectObjectsOntoVolume
    ) else {
      appModel.endProjectedStrokeHandler?()
      return
    }
    let stroke = VolumeMarker.stroke(
      name: appModel.nextVolumeMarkerName(for: .stroke),
      firstPoint: VolumeMarkerPoint(position: position, radius: VolumeMarkerRadius.strokeDefault),
      color: appModel.defaultVolumeMarkerColor
    )
    appModel.volumeMarkers.append(stroke)
    appModel.selectedSceneMeshInstanceID = nil
    appModel.selectedVolumeMarkerID = stroke.id
    strokeDragID = stroke.id
    synchronizeMarkers(immediately: true)
  }

  private func updateStrokeInteraction(atGlobalPoint point: CGPoint) {
    guard let screenPosition = renderSurface.normalizedScreenPosition(forGlobalPoint: point) else { return }
    if strokeDragID == nil { beginStrokeInteraction(at: screenPosition) }
    guard let strokeDragID,
          let index = appModel.volumeMarkers.firstIndex(where: { $0.id == strokeDragID }),
          let position = interactionPosition(
            at: screenPosition,
            preservingDepthOf: appModel.volumeMarkers[index].points.last?.position,
            projected: appModel.projectObjectsOntoVolume
          ) else { return }
    let coordinateScale = appModel.activeDatasetMetadata.map {
      VolumeRenderResources.normalizedVolumeExtent(for: $0)
    } ?? .one
    if appModel.volumeMarkers[index].appendStrokePoint(
      VolumeMarkerPoint(position: position, radius: VolumeMarkerRadius.strokeDefault),
      coordinateScale: coordinateScale
    ) {
      synchronizeMarkers()
    }
  }

  private var markerTapGesture: some Gesture {
    SpatialTapGesture(count: 1, coordinateSpace: .global)
      .onEnded { value in
        guard let screenPosition = renderSurface.normalizedScreenPosition(
                forGlobalPoint: value.location
              ) else { return }
        switch appModel.interactionMode {
          case .volumeEditing:
            applyVolumeBrush(at: screenPosition)
            appModel.volumeBrush.context.finish(source: "touch")
            appModel.endProjectedStrokeHandler?()
          case .drawing:
            beginStrokeInteraction(at: screenPosition)
            strokeDragID = nil
            appModel.endProjectedStrokeHandler?()
          case .objectPlacement:
            beginObjectInteraction(at: screenPosition)
            markerDragID = nil
            sceneObjectDragID = nil
          case .measurement:
            beginMeasurementInteraction(at: screenPosition)
            measurementDragMeasurementID = nil
            measurementDragPointID = nil
          default:
            return
        }
        sharePlay.flushSynchronization()
      }
  }

  private func applyVolumeBrush(at screenPosition: SIMD2<Float>) {
    if appModel.volumeBrush.projectsOntoVolume { appModel.beginProjectedStrokeHandler?() }
    guard let position = interactionPosition(at: screenPosition,
      preservingDepthOf: appModel.volumeBrush.context.previewPosition() ?? brushPosition,
      projected: appModel.volumeBrush.projectsOntoVolume) else { return }
    brushPosition = position
    appModel.volumeBrush.context.apply(at: position, source: "touch")
  }

  private func interactionPosition(
    at screenPosition: SIMD2<Float>,
    preservingDepthOf existingPosition: SIMD3<Float>?,
    projected: Bool
  ) -> SIMD3<Float>? {
    if projected,
       let position = appModel.projectedVolumePositionHandler?(
         screenPosition,
         existingPosition
       ) {
      return position
    }
    return appModel.markerPositionHandler?(screenPosition, existingPosition)
  }

  private func updateMeasurementInteraction(atGlobalPoint point: CGPoint) {
    guard let screenPosition = renderSurface.normalizedScreenPosition(forGlobalPoint: point) else {
      return
    }
    if measurementDragPointID == nil {
      beginMeasurementInteraction(at: screenPosition)
    }
    guard let measurementID = measurementDragMeasurementID,
          let pointID = measurementDragPointID,
          let measurementIndex = appModel.volumeMeasurements.firstIndex(where: {
            $0.id == measurementID
          }),
          let point = appModel.volumeMeasurements[measurementIndex].points.first(where: {
            $0.id == pointID
          }),
          let position = interactionPosition(
            at: screenPosition,
            preservingDepthOf: point.position,
            projected: appModel.projectMeasurementsOntoVolume
          ),
          let extent = appModel.activeDatasetMetadata?.physicalExtentMeters else { return }
    appModel.volumeMeasurements[measurementIndex].setPoint(
      id: pointID,
      position: position,
      physicalExtent: extent
    )
    synchronizeMeasurements()
  }

  private func beginMeasurementInteraction(at screenPosition: SIMD2<Float>) {
    if let hit = appModel.measurementHitTestHandler?(screenPosition) {
      appModel.selectedVolumeMeasurementID = hit.measurementID
      appModel.selectedVolumeMeasurementPointID = hit.pointID
      measurementDragMeasurementID = hit.measurementID
      measurementDragPointID = hit.pointID
      if let measurement = appModel.volumeMeasurements.first(where: { $0.id == hit.measurementID }) {
        appModel.measurementKind = measurement.kind
      }
      return
    }
    guard let position = interactionPosition(
            at: screenPosition,
            preservingDepthOf: nil,
            projected: appModel.projectMeasurementsOntoVolume
          ),
          let extent = appModel.activeDatasetMetadata?.physicalExtentMeters else { return }
    var measurementID = appModel.selectedVolumeMeasurementID
    if measurementID.flatMap({ id in
      appModel.volumeMeasurements.first(where: { $0.id == id })?.kind
    }) != appModel.measurementKind {
      measurementID = appModel.volumeMeasurements.last(where: {
        $0.kind == appModel.measurementKind
      })?.id
    }
    if measurementID == nil {
      measurementID = appModel.createVolumeMeasurement()
    }
    guard let measurementID,
          let index = appModel.volumeMeasurements.firstIndex(where: { $0.id == measurementID }),
          let pointID = appModel.volumeMeasurements[index].addPoint(
            at: position,
            physicalExtent: extent
          ) else { return }
    appModel.selectedVolumeMeasurementID = measurementID
    appModel.selectedVolumeMeasurementPointID = pointID
    measurementDragMeasurementID = measurementID
    measurementDragPointID = pointID
    synchronizeMeasurements(immediately: true)
  }

  private var measurementLabels: some View {
    GeometryReader { proxy in
      ForEach(appModel.measurementScreenLabels) { label in
        Text(label.text)
          .font(.caption2.monospacedDigit())
          .padding(.horizontal, 5)
          .padding(.vertical, 2)
          .foregroundStyle(.white)
          .background(
            Color(
              red: Double(label.color.x),
              green: Double(label.color.y),
              blue: Double(label.color.z)
            ).opacity(0.82),
            in: Capsule()
          )
          .position(
            x: CGFloat(label.position.x) * proxy.size.width,
            y: CGFloat(label.position.y) * proxy.size.height
          )
      }
    }
    .allowsHitTesting(false)
  }

  private func rotateModel(from start: CGPoint, to current: CGPoint, in viewSize: CGSize) {
    guard viewSize.width > 0, viewSize.height > 0 else { return }
    let startOrientation = arcballStartOrientation ?? renderingParameters.orientation
    if arcballStartOrientation == nil {
      arcballStartOrientation = startOrientation
    }

    let startVector = arcballVector(at: start, in: viewSize)
    let currentVector = arcballVector(at: current, in: viewSize)
    let rotation = quaternionRotating(from: startVector, to: currentVector)
    renderingParameters.orientation = simd_normalize(rotation * startOrientation)
  }

  private func arcballVector(at location: CGPoint, in viewSize: CGSize) -> SIMD3<Float> {
    let radius = Float(max(1, min(viewSize.width, viewSize.height) * 0.5))
    var vector = SIMD3<Float>(
      (Float(location.x) - Float(viewSize.width) * 0.5) / radius,
      (Float(viewSize.height) * 0.5 - Float(location.y)) / radius,
      0
    )
    let distanceSquared = vector.x * vector.x + vector.y * vector.y
    if distanceSquared <= 1 {
      vector.z = sqrt(1 - distanceSquared)
      return vector
    }
    return simd_normalize(vector)
  }

  private func quaternionRotating(
    from start: SIMD3<Float>,
    to end: SIMD3<Float>
  ) -> simd_quatf {
    let cosine = min(1, max(-1, simd_dot(start, end)))
    if cosine < -0.9999 {
      let reference = abs(start.x) < 0.9
        ? SIMD3<Float>(1, 0, 0)
        : SIMD3<Float>(0, 1, 0)
      return simd_quatf(angle: .pi, axis: simd_normalize(simd_cross(start, reference)))
    }

    let axis = simd_cross(start, end)
    return simd_normalize(
      simd_quatf(ix: axis.x, iy: axis.y, iz: axis.z, r: 1 + cosine)
    )
  }

  private func applyTransferInteraction(delta: CGSize) {
    guard !renderingParameters.renderMode.is2D else { return }
    if renderingParameters.renderMode == .isoValue {
      let transferDelta = Float(delta.width) * 0.0006
      renderingParameters.normIsoValue = min(1, max(0, renderingParameters.normIsoValue + transferDelta))
      synchronizeState()
      return
    }

    renderingParameters.objectWillChange.send()
    transferSmoothCenter = clamp(transferSmoothCenter + Float(delta.width) * transferSmoothCenterSensitivity)
    transferSmoothWidth = clamp(
      transferSmoothWidth - Float(delta.height) * transferSmoothSlopeSensitivity,
      ScreenInteractionLimits.transferSmoothWidth.lowerBound,
      ScreenInteractionLimits.transferSmoothWidth.upperBound
    )
    renderingParameters.transferFunction.smoothStep(
      start: transferSmoothCenter - transferSmoothWidth * 0.5,
      shift: transferSmoothWidth,
      channels: [0, 1, 2, 3]
    )
    synchronizeFullState()
  }

  private func clamp(_ value: Float, _ lowerBound: Float = 0, _ upperBound: Float = 1) -> Float {
    min(upperBound, max(lowerBound, value))
  }

  private func applyViewAlignedClipping(delta: CGSize) {
    let axes = rotatedVolumeAxes()
    let horizontalAxis = bestProjectedAxis(axes, component: 0)
    let verticalAxis = bestProjectedAxis(axes, component: 1, excluding: horizontalAxis)

    if abs(delta.width) > 0 {
      let axisDirection = axes[horizontalAxis].x >= 0 ? Float(1) : Float(-1)
      updateClipping(axis: horizontalAxis, delta: Float(delta.width) * axisDirection * clippingSensitivity)
    }

    if abs(delta.height) > 0 {
      let axisDirection = axes[verticalAxis].y >= 0 ? Float(1) : Float(-1)
      updateClipping(axis: verticalAxis, delta: -Float(delta.height) * axisDirection * clippingSensitivity)
    }
  }

  private func applyDepthAlignedClipping(magnificationDelta: CGFloat) {
    let axes = rotatedVolumeAxes()
    let horizontalAxis = bestProjectedAxis(axes, component: 0)
    let verticalAxis = bestProjectedAxis(axes, component: 1, excluding: horizontalAxis)
    let depthAxis = axes.indices.first { $0 != horizontalAxis && $0 != verticalAxis } ?? bestProjectedAxis(axes, component: 2)
    let axisDirection = axes[depthAxis].z >= 0 ? Float(1) : Float(-1)
    let delta = -Float(log(Double(magnificationDelta))) * axisDirection * clippingPinchSensitivity
    updateClipping(axis: depthAxis, delta: delta)
  }

  private func rotatedVolumeAxes() -> [SIMD3<Float>] {
    let rotation = simd_float4x4(renderingParameters.orientation)
    let localAxes = [
      SIMD4<Float>(1, 0, 0, 0),
      SIMD4<Float>(0, 1, 0, 0),
      SIMD4<Float>(0, 0, 1, 0)
    ]

    return localAxes.map { axis in
      let projected = rotation * axis
      return SIMD3<Float>(projected.x, projected.y, projected.z)
    }
  }

  private func bestProjectedAxis(_ axes: [SIMD3<Float>], component: Int, excluding excludedAxis: Int? = nil) -> Int {
    var bestAxis = 0
    var bestAlignment: Float = -1

    for axis in axes.indices where axis != excludedAxis {
      let alignment = abs(axes[axis][component])
      if alignment > bestAlignment {
        bestAlignment = alignment
        bestAxis = axis
      }
    }

    return bestAxis
  }

  private func updateClipping(axis: Int, delta: Float) {
    renderingParameters.clippingTranslation[axis] = clippingInteraction.move(
      axis: axis, delta: delta, current: renderingParameters.clippingTranslation[axis])
    let translation = renderingParameters.clippingTranslation[axis]

    if translation >= 0 {
      renderingParameters.clipMin[axis] = translation
      renderingParameters.clipMax[axis] = 1
    } else {
      renderingParameters.clipMin[axis] = 0
      renderingParameters.clipMax[axis] = 1 + translation
    }
  }

  private var zoomGesture: some Gesture {
    MagnifyGesture()
      .onChanged { value in
        let delta = value.magnification / previousMagnification
        previousMagnification = value.magnification
        if appModel.interactionMode == .volumeEditing {
          appModel.volumeBrush.radius = min(0.15, max(0.002, appModel.volumeBrush.radius * Double(delta)))
        } else if appModel.interactionMode == .clipping {
          applyDepthAlignedClipping(magnificationDelta: delta)
          synchronizeState()
        } else if appModel.interactionMode == .objectPlacement {
          scaleSelectedMarker(by: Float(delta))
        } else {
          renderingParameters.scale = min(
            ScreenInteractionLimits.modelScale.upperBound,
            max(
              ScreenInteractionLimits.modelScale.lowerBound,
              renderingParameters.scale * Float(delta)
            )
          )
          synchronizeTransform()
        }
      }
      .onEnded { _ in
        previousMagnification = 1
        clippingInteraction = ClippingInteraction()
        sharePlay.flushSynchronization()
      }
  }

  private func scaleSelectedMarker(by factor: Float) {
    guard let markerID = appModel.selectedVolumeMarkerID,
          let index = appModel.volumeMarkers.firstIndex(where: { $0.id == markerID }) else { return }
    for selectedIndex in appModel.volumeMarkers.indices
      where appModel.selectedVolumeMarkerIDs.contains(appModel.volumeMarkers[selectedIndex].id) {
      appModel.volumeMarkers[selectedIndex].scaleRadii(by: factor)
    }
    if appModel.volumeMarkers[index].kind == .sphere {
      appModel.defaultVolumeMarkerRadius = appModel.volumeMarkers[index].radius
    }
    synchronizeMarkers()
  }

  private func requestDatasetClose() {
    if sharePlay.isInSession, !appModel.groupSessionHost {
      showLeaveSharePlayConfirmation = true
    } else {
      closeDataset(leavingSharePlay: false)
    }
  }

  private func closeDataset(leavingSharePlay: Bool) {
    appModel.saveAutomaticallyManagedDatasetState(
      appSettings: appSettings,
      renderingParameters: renderingParameters
    )
    if leavingSharePlay {
      sharePlay.leaveGroupActivity()
    } else {
      sharePlay.closeSharedDataset()
    }
    appModel.removeAllVolumeMarkers()
    appModel.replaceSceneMeshInstances([])
    appModel.removeAllVolumeMeasurements()
    appModel.closeDataset(destination: .datasetSelection)
  }

  private func requestDatasetStateSave() {
    let plan = makeDatasetStateSavePlan()
    guard !plan.isEmpty else {
      showNoDatasetStateToSave = true
      return
    }
    pendingDatasetStateSave = plan
    if plan.hasExistingFiles {
      showDatasetStateOverwriteConfirmation = true
    } else {
      saveDatasetState(using: plan)
    }
  }

  private func makeDatasetStateSavePlan() -> DatasetStateSavePlan {
    let hasObjects = !appModel.volumeMarkers.isEmpty || !appModel.sceneMeshInstances.isEmpty
    let hasMeasurements = appModel.volumeMeasurements.contains { !$0.points.isEmpty }
    return DatasetStateSavePlan(
      transferFunctionURLs: renderingParameters.renderMode == .isoValue ? [] :
        appModel.transferFunctionFileURL().map {
          DatasetTransferFunctionStorage.fileURLs(baseURL: $0, componentCount: renderingParameters.componentCount,
            twoDimensional: renderingParameters.renderMode.is2D)
        } ?? [],
      viewStateURL: appModel.viewStateFileURL(),
      objectURL: hasObjects ? appModel.objectFileURL() : nil,
      measurementURL: hasMeasurements ? appModel.measurementFileURL() : nil
    )
  }

  private func saveDatasetState(using plan: DatasetStateSavePlan) {
    defer { pendingDatasetStateSave = nil }
    guard let dataset = appModel.activeDataset else { return }
    do {
      try session.performFileAction(outputs: plan.fileURLs) {
        if !plan.transferFunctionURLs.isEmpty {
          try renderingParameters.saveDatasetTransferFunctions(to: plan.transferFunctionURLs, description: dataset.description)
        }
        if let url = plan.viewStateURL {
          let state = renderingParameters.makeDatasetViewState(datasetID: dataset.uniqueId)
          try DatasetStateStorage.saveViewState(
            state,
            to: url
          )
          try PanelParameterStorage.saveDataset(common: state.common, brush: appModel.volumeBrush, beside: url)
        }
        if let url = plan.objectURL {
          try DatasetStateStorage.saveObjects(
            datasetID: dataset.uniqueId,
            markers: appModel.volumeMarkers,
            meshInstances: appModel.sceneMeshInstances,
            to: url
          )
        }
        if let url = plan.measurementURL {
          try DatasetStateStorage.saveMeasurements(
            datasetID: dataset.uniqueId,
            measurements: appModel.volumeMeasurements,
            to: url
          )
        }
      }
    } catch {
      datasetStateSaveError = error
    }
  }

  private func restoreDatasetState() {
    do {
      guard try appModel.restoreSavedDatasetState(
        renderingParameters: renderingParameters
      ) else {
        showNoDatasetStateToRestore = true
        return
      }
      synchronizeFullState()
      synchronizeMarkers(immediately: true)
      synchronizeMeasurements(immediately: true)
    } catch {
      datasetStateRestoreError = error
    }
  }

  private func synchronizeTransform() {
    session.commitExternalMutation(source: .touch, domain: .visualization)
    sharePlay.synchronize(kind: .transformOnly)
  }

  private func synchronizeState() {
    session.commitExternalMutation(source: .touch, domain: .visualization)
    sharePlay.synchronize(kind: .stateOnly)
  }

  private func synchronizeFullState() {
    session.commitExternalMutation(source: .touch, domain: .transferFunction)
    sharePlay.synchronize(kind: .full)
  }

  private func synchronizeMarkers(immediately: Bool = false) {
    session.commitExternalMutation(source: .touch, domain: .objects)
    sharePlay.synchronizeMarkers(immediately: immediately)
  }

  private func synchronizeMeasurements(immediately: Bool = false) {
    session.commitExternalMutation(source: .touch, domain: .measurements)
    sharePlay.synchronizeMeasurements(immediately: immediately)
  }
}

private struct WindowPresentationButtonStyle: ViewModifier {
  let isPresented: Bool
  let tint: Color

  @ViewBuilder
  func body(content: Content) -> some View {
    if isPresented {
      content
        .buttonStyle(.borderedProminent)
        .tint(tint)
    } else {
      content.buttonStyle(.bordered)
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
