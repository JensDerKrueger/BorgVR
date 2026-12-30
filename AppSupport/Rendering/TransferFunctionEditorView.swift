import BorgVRTF1DEditor
import BorgVRTF2DEditor
import SwiftUI

extension TransferEditing: TF1DChannels {}

struct TransferFunctionEditorView: View {
  @EnvironmentObject private var session: ScreenBorgVRSession
#if os(macOS)
  @Environment(\.panelWindow) private var panelWindow
  @AppStorage(TF1DYScale.preferenceKey) private var yScale = TF1DYScale.linear
#endif
  @EnvironmentObject private var appModel: AppModel
  @EnvironmentObject private var renderingParameters: RenderingParameters
  @EnvironmentObject private var sharePlay: SharePlayCoordinator
  var usesPanelBackground = true
  var usesFlexibleCanvasHeight = false
  var catalogDirectoryURLs: [URL] = []
  var onMutation: (() -> Void)?
  var onClose: (() -> Void)?
  @State private var editorMode = TF1DEditorMode.mixer
  @State private var histogram = TransferFunctionHistogram()
  @State private var histogram2D: BorgVRHistogram2D?
  @State private var transferFunctionCatalog: [TransferFunctionCatalogEntry] = []
  @State private var saveDescription = ""
  @State private var showingSaveDescriptionPrompt = false

  @ViewBuilder
  var body: some View {
    if usesPanelBackground {
      editorContent
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
    } else {
      editorContent
    }
  }

  @ViewBuilder
  private var editorContent: some View {
    if renderingParameters.renderMode.is2D {
      let channel = renderingParameters.selectedTransferFunctionChannel
      VStack(spacing: 8) {
        if renderingParameters.componentCount > 1 { dataChannelPicker }
        TransferFunction2DEditor(function: Binding(
          get: { renderingParameters.transferFunctions2D[channel] },
          set: { tf in
            try? session.perform(.setTransferFunction2D(channel: channel, function: tf), source: .userInterface)
          }
        ), histogramCounts: histogram2D?.counts, channel: channel, probe: session.tf2DProbe,
          sample: appModel.volumeBrush.sampleHistogram,
          source: .init(samples: renderingParameters.transferFunctions[channel].data,
                        load: TransferFunction1D.readSamples), onClose: onClose)
      }
      .onReceive(appModel.volumeBrush.$currentHistogram) { histogram2D = $0 }
#if os(macOS)
      .frame(minHeight: 300, idealHeight: 350, maxHeight: usesFlexibleCanvasHeight ? .infinity : 350)
#endif
    } else {
      oneDimensionalEditor
    }
  }

  private var oneDimensionalEditor: some View {
    VStack(spacing: 10) {
      if renderingParameters.componentCount > 1 {
        dataChannelPicker
      }
#if os(macOS)
      if panelWindow == nil { TF1DModePicker(selection: $editorMode) }
#else
      TF1DModePicker(selection: $editorMode)
#endif
      transferFunctionCanvas
    }
    .onAppear(perform: refreshTransferFunctionCatalog)
    .onChange(of: catalogDirectoryURLs) {
      refreshTransferFunctionCatalog()
    }
    .onReceive(NotificationCenter.default.publisher(
      for: TransferFunctionCatalog.didChangeNotification
    )) { _ in
      refreshTransferFunctionCatalog()
    }
#if os(macOS)
    .panelActions(.standard(
      reset: .button("reset", icon: "arrow.counterclockwise", text: String(localized: "Reset"), action: resetTransferFunction),
      load: .button("load", icon: "folder", text: String(localized: "tf_editor_load"),
        enabled: transferFunctionFileURL != nil, action: loadTransferFunction),
      save: .button("save", icon: "square.and.arrow.down", text: String(localized: "tf_editor_save"),
        enabled: transferFunctionFileURL != nil) {
          saveDescription = currentTransferFunctionDescription
          showingSaveDescriptionPrompt = true
        },
      additional: [.button("logY", icon: "chart.line.uptrend.xyaxis", text: TF1DYScale.logLabel,
                           selected: yScale == .logarithmic) { yScale.toggle() }],
      titlePicker: PanelTitlePicker(labels: TF1DEditorMode.allCases.map(\.label),
                                    selectedIndex: editorMode.rawValue) { index in
        if let mode = TF1DEditorMode(rawValue: index) { editorMode = mode }
      }))
#endif
    .alert("tf_save_dialog_title", isPresented: $showingSaveDescriptionPrompt) {
      TextField("tf_save_dialog_description_placeholder", text: $saveDescription)
      Button("tf_save_dialog_save_button") {
        saveTransferFunction(description: saveDescription)
      }
      Button("tf_save_dialog_cancel_button", role: .cancel) {}
    } message: {
      Text("tf_save_dialog_message")
    }
  }

  private var dataChannelPicker: some View {
    Picker(
      "tf_data_channel",
      selection: dataChannelSelection
    ) {
      ForEach(0..<renderingParameters.componentCount, id: \.self) { channel in
        Text(String(format: String(localized: "tf_data_channel_format"), channel + 1))
          .tag(channel)
      }
    }
    .pickerStyle(.segmented)
    .onChange(of: renderingParameters.selectedTransferFunctionChannel) {
      refreshTransferFunctionCatalog()
    }
  }

  private var dataChannelSelection: Binding<Int> {
    #if os(macOS)
    // AppKit's segmented-control callback runs inside SwiftUI's UpdateGroup.
    // Publish the model change after that callback, not during the view update.
    Binding(
      get: { renderingParameters.selectedTransferFunctionChannel },
      set: { channel in
        Task { @MainActor in
          guard (0..<renderingParameters.componentCount).contains(channel),
                renderingParameters.selectedTransferFunctionChannel != channel else { return }
          renderingParameters.selectedTransferFunctionChannel = channel
        }
      }
    )
    #else
    session.binding($renderingParameters.selectedTransferFunctionChannel)
    #endif
  }

  private var transferFunctionCanvas: some View {
    let tf = renderingParameters.transferFunction
    func update(_ samples: [SIMD4<UInt8>], recipe: TF1DMix?) {
      do {
        try tf.updateData(with: samples, mixerRecipe: recipe)
        onMutation?()
        sharePlay.synchronize(kind: .full)
      } catch { appModel.logger.warning(error.localizedDescription) }
    }
    return TF1DEditorModes(
      mode: editorMode, mixer: session.tf1DMixer, function: tf,
      channel: renderingParameters.selectedTransferFunctionChannel,
      revision: { tf.revision }, samples: tf.data, recipe: tf.mixerRecipe, histogram: histogram,
      apply: { samples, recipe in
        renderingParameters.objectWillChange.send()
        update(samples, recipe: recipe)
        sharePlay.flushSynchronization()
      }
    ) {
      TransferFunction1DEditor(
        samples: Binding(get: { tf.data }, set: { update($0, recipe: nil) }), revision: tf.revision,
        channels: Binding(get: { renderingParameters.transferEditing }, set: { channels in
          renderingParameters.transferEditing = channels
          sharePlay.synchronize(kind: .stateOnly)
        }),
        histogram: histogram, flexibleHeight: usesFlexibleCanvasHeight,
        onEnd: { sharePlay.flushSynchronization() }, commands: commandControls)
    } commands: {
      commandControls(menuMaxWidth: nil)
    }
    .onReceive(appModel.volumeBrush.$currentHistogram) { source in
      histogram = TransferFunctionHistogram(source, channel: renderingParameters.selectedTransferFunctionChannel)
    }
    .onChange(of: renderingParameters.selectedTransferFunctionChannel) {
      histogram = TransferFunctionHistogram(appModel.volumeBrush.currentHistogram,
                                            channel: renderingParameters.selectedTransferFunctionChannel)
    }
  }

  private var showsLocalActions: Bool {
#if os(macOS)
    panelWindow == nil
#else
    true
#endif
  }

  private func resetTransferFunction() {
    renderingParameters.objectWillChange.send()
    renderingParameters.transferFunction.reset()
    onMutation?()
    sharePlay.synchronize(kind: .full)
    sharePlay.flushSynchronization()
  }

  private func commandControls(menuMaxWidth: CGFloat?) -> some View {
    HStack(spacing: 12) {
      if showsLocalActions {
        Button {
          saveDescription = currentTransferFunctionDescription
          showingSaveDescriptionPrompt = true
        } label: {
          Image(systemName: "square.and.arrow.down")
        }
        .disabled(transferFunctionFileURL == nil)
        .help("tf_editor_save_help")
        .accessibilityLabel("tf_editor_save")

        Button {
          loadTransferFunction()
        } label: {
          Image(systemName: "square.and.arrow.up")
        }
        .disabled(transferFunctionFileURL == nil)
        .help("tf_editor_load_help")
        .accessibilityLabel("tf_editor_load")
      }

      transferFunctionMenu(menuMaxWidth: menuMaxWidth)
        .frame(maxWidth: menuMaxWidth == nil ? .infinity : menuMaxWidth, alignment: .leading)

      if showsLocalActions {
        Button(action: resetTransferFunction) {
          Image(systemName: "arrow.counterclockwise")
        }
        .help("Reset")
        .accessibilityLabel("Reset")
      }

      if let onClose {
        Button(action: onClose) {
          Image(systemName: "checkmark")
        }
        .help("Done")
        .accessibilityLabel("Done")
      }
    }
    .screenControlButtons()
  }

  private func transferFunctionMenu(menuMaxWidth: CGFloat?) -> some View {
    Menu {
      if transferFunctionCatalog.isEmpty {
        Text("tf_catalog_empty")
      } else {
        ForEach(transferFunctionCatalog) { entry in
          Button {
            loadTransferFunction(from: entry)
          } label: {
            Label(entry.displayName, systemImage: currentTransferFunctionID == entry.id ? "checkmark" : "waveform")
          }
        }
      }
    } label: {
      Label(currentTransferFunctionMenuTitle, systemImage: currentTransferFunctionMenuIcon)
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(maxWidth: menuMaxWidth ?? .infinity, alignment: .leading)
    }
    .help("tf_catalog_menu")
    .accessibilityLabel("tf_catalog_menu")
    .screenControlMenu()
  }

  private var transferFunctionFileURL: URL? {
    guard let baseURL = appModel.transferFunctionFileURL() else { return nil }
    let urls = DatasetTransferFunctionStorage.fileURLs(baseURL: baseURL, componentCount: renderingParameters.componentCount)
    let channel = min(max(renderingParameters.selectedTransferFunctionChannel, 0), urls.count - 1)
    return urls[channel]
  }

  private var currentTransferFunctionID: String {
    renderingParameters.transferFunction.identifier
  }

  private var currentTransferFunctionCatalogEntry: TransferFunctionCatalogEntry? {
    transferFunctionCatalog.first { $0.id == currentTransferFunctionID }
  }

  private var currentTransferFunctionDescription: String {
    currentTransferFunctionCatalogEntry?.displayName ?? ""
  }

  private var currentTransferFunctionMenuTitle: String {
    currentTransferFunctionCatalogEntry?.displayName ?? String(localized: "tf_catalog_custom")
  }

  private var currentTransferFunctionMenuIcon: String {
    currentTransferFunctionCatalogEntry == nil ? "waveform" : "checkmark.circle"
  }

  private func refreshTransferFunctionCatalog() {
    transferFunctionCatalog = TransferFunctionCatalog.entries(
      additionalDirectoryURLs: catalogDirectoryURLs,
      datasetTransferFunctionURL: transferFunctionFileURL,
      logger: appModel.logger
    )
  }

  private func saveTransferFunction(description: String) {
    guard let fileURL = transferFunctionFileURL else { return }
    do {
      try session.performFileAction(outputs: [fileURL]) {
        try renderingParameters.transferFunction.save(to: fileURL, description: description)
      }
      let catalogURL = try TransferFunctionCatalog.store(
        transferFunction: renderingParameters.transferFunction,
        description: description,
        logger: appModel.logger
      )
      refreshTransferFunctionCatalog()
      appModel.logger.info(
        String(localized: "tf_editor_save_success") + " \(catalogURL.lastPathComponent)"
      )
    } catch {
      appModel.logger.warning(
        String(localized: "tf_editor_save_failed") + " \(error.localizedDescription)"
      )
    }
  }

  private func loadTransferFunction() {
    guard let fileURL = transferFunctionFileURL else { return }
    do {
      renderingParameters.objectWillChange.send()
      try renderingParameters.loadTransferFunction(from: fileURL)
      onMutation?()
      sharePlay.synchronize(kind: .full)
      appModel.logger.info(
        String(localized: "tf_editor_load_success") + " \(fileURL.lastPathComponent)"
      )
    } catch {
      appModel.logger.warning(
        String(localized: "tf_editor_load_failed") + " \(error.localizedDescription)"
      )
    }
  }

  private func loadTransferFunction(from entry: TransferFunctionCatalogEntry) {
    do {
      renderingParameters.objectWillChange.send()
      try renderingParameters.loadTransferFunction(from: entry.url)
      renderingParameters.renderMode = .transferFunction1D
      onMutation?()
      sharePlay.synchronize(kind: .full)
      appModel.logger.info(
        String(localized: "tf_editor_load_success") + " \(entry.url.lastPathComponent)"
      )
    } catch {
      appModel.logger.warning(
        String(localized: "tf_editor_load_failed") + " \(error.localizedDescription)"
      )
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
