import SwiftUI
import UniformTypeIdentifiers

// MARK: - TransferFunctionEditorView

/**
 A SwiftUI view for editing a 1D transfer function used in volume rendering.
 */
struct TransferFunctionEditorView: View {
  @EnvironmentObject private var session: VisionBorgVRSession
  /// The shared application model, which holds the current interaction mode.
  @Environment(RuntimeAppModel.self) private var runtimeAppModel
  /// The shared rendering parameters, including the transfer function to edit.
  @Environment(SharedAppModel.self) private var sharedAppModel
  /// Application settings for auto-load/save behavior.
  @EnvironmentObject var storedAppModel: StoredAppModel

  /// Whether the file picker sheet for loading transfer functions is presented.
  @State private var showLoadFilePicker = false

  /// Whether the Save As dialog is presented.
  @State private var showSaveDialog = false
  /// The filename entered in the Save As dialog (without extension).
  @State private var saveFilename = ""
  /// The description entered in the Save As dialog.
  @State private var saveDescription = ""
  /// An error encountered during save operations.
  @State private var saveError: Error? = nil
  /// Whether to show an alert for a save error.
  @State private var showSaveError = false
  /// An error encountered during load operations.
  @State private var importError: Error? = nil
  /// Whether to show an alert for a load error.
  @State private var showImportError = false

  @State private var showICloudImporter = false
  @State private var showICloudExporter = false
  @State private var transferFunctionCatalog: [TransferFunctionCatalogEntry] = []
  @State private var histogram = TransferFunctionHistogram()
  @State private var histogram2D: BorgVRHistogram2D?

  private var transferFunction: TransferFunction1D {
    sharedAppModel.transferFunction(channel: runtimeAppModel.selectedTransferFunctionChannel)
  }

  // MARK: - Gesture Handler

  /**
   Applies a drag gesture translation to the transfer function.
   */
  private func applyDrag(_ value: DragGesture.Value, canvasSize: CGSize) {
    // Normalize translation by canvas dimensions
    let dx = value.translation.width  / max(canvasSize.width,  1)
    let dy = value.translation.height / max(canvasSize.height, 1)
    let translationTF = SIMD3<Float>(Float(dx), Float(dy), 0)

    // Determine which channels are currently enabled for editing
    var channels: [Int] = []
    if runtimeAppModel.transferEditState.red     { channels.append(0) }
    if runtimeAppModel.transferEditState.green   { channels.append(1) }
    if runtimeAppModel.transferEditState.blue    { channels.append(2) }
    if runtimeAppModel.transferEditState.opacity { channels.append(3) }

    // Apply smooth-step to the transfer function data. RGB channels may invert;
    // opacity stays monotonic to avoid large brick-visibility churn while dragging.
    let colorChannels = channels.filter { $0 != 3 }
    var operations: [TransferFunction1D.SmoothStepOperation] = []
    if !colorChannels.isEmpty {
      operations.append(.init(
        start: translationTF.x,
        shift: translationTF.y,
        channels: colorChannels
      ))
    }
    if channels.contains(3) {
      operations.append(.init(
        start: translationTF.x,
        shift: abs(translationTF.y),
        channels: [3]
      ))
    }
    transferFunction.scheduleSmoothSteps(operations) {
      self.session.commitExternalMutation(source: .userInterface, domain: .transferFunction)
      self.sharedAppModel.synchronize(kind: .full)
    }
  }

  // MARK: - View Body

  var body: some View {
    if sharedAppModel.renderMode.is2D {
      let channel = runtimeAppModel.selectedTransferFunctionChannel
      VStack(spacing: 16) {
        Text("2D transfer function").font(.title).bold()
        if sharedAppModel.componentCount > 1 {
          Picker("tf_data_channel", selection: Binding(
            get: { runtimeAppModel.selectedTransferFunctionChannel },
            set: { runtimeAppModel.selectedTransferFunctionChannel = $0 }
          )) {
            ForEach(0..<sharedAppModel.componentCount, id: \.self) { i in
              Text(String(format: String(localized: "tf_data_channel_format"), i + 1)).tag(i)
            }
          }.pickerStyle(.segmented)
        }
        TransferFunction2DEditor(function: Binding(
          get: { sharedAppModel.transferFunctions2D[channel] },
          set: { tf in
            try? session.perform(.setTransferFunction2D(channel: channel, function: tf), source: .userInterface)
          }
        ), histogram: histogram2D, channel: channel)
        .id(channel)
      }
      .padding()
      .onReceive(runtimeAppModel.volumeBrush.$currentHistogram) { histogram2D = $0 }
    } else {
      oneDimensionalEditor
    }
  }

  private var oneDimensionalEditor: some View {
    VStack(spacing: 20) {
      // Title
      Text("tf_editor_title")
        .font(.title)
        .bold()

      if sharedAppModel.componentCount > 1 {
        Picker(
          "tf_data_channel",
          selection: Binding(
            get: { runtimeAppModel.selectedTransferFunctionChannel },
            set: { runtimeAppModel.selectedTransferFunctionChannel = $0 }
          )
        ) {
          ForEach(0..<sharedAppModel.componentCount, id: \.self) { channel in
            Text(String(format: String(localized: "tf_data_channel_format"), channel + 1))
              .tag(channel)
          }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
      }

      // Drawing canvas with transfer function preview
      GeometryReader { geometry in
        ZStack {
          Canvas { context, size in
            // Draw ribbon and checkerboard background
            let ribbonHeight: CGFloat = 20
            let ribbonRect = CGRect(x: 0, y: 0, width: size.width, height: ribbonHeight)
            transferFunction.drawCheckerboard(in: context, rect: ribbonRect)
            transferFunction.drawRibbon(in: context, rect: ribbonRect)

            // Draw grid and curves below the ribbon. Two samples per display point preserve
            // the visible curve without constructing paths for all 65,536 possible entries.
            let drawingRect = CGRect(
              x: 0,
              y: ribbonHeight,
              width: size.width,
              height: size.height - ribbonHeight - 5
            )
            histogram.draw(in: context, rect: drawingRect, color: .primary)
            transferFunction.drawGrid(in: context, rect: drawingRect)
            transferFunction.drawCurves(
              in: context,
              rect: drawingRect,
              maxSampleCount: max(Int(size.width.rounded(.up)) * 2, 2)
            )
          }
          .background(Color(.systemGray6))
          .border(Color.gray, width: 2)
          .id(transferFunction.revision)

          // Transparent layer to capture drag gestures
          Color.clear
            .contentShape(Rectangle())
            .gesture(
              DragGesture()
                .onChanged { value in
                  applyDrag(value, canvasSize: geometry.size)
                }
                .onEnded { _ in
                  sharedAppModel.flushSynchronization()
                }
            )
        }
      }
      .frame(height: 400)
      .onReceive(runtimeAppModel.volumeBrush.$currentHistogram) { source in
        histogram = TransferFunctionHistogram(source, channel: runtimeAppModel.selectedTransferFunctionChannel)
      }
      .onChange(of: runtimeAppModel.selectedTransferFunctionChannel) {
        histogram = TransferFunctionHistogram(runtimeAppModel.volumeBrush.currentHistogram,
                                              channel: runtimeAppModel.selectedTransferFunctionChannel)
      }

      Picker(
        "render_picker_title",
        selection: Binding(
          get: { storedAppModel.tfMode },
          set: { newValue in
            session.mutateSettings { storedAppModel.tfMode = newValue }
          }
        )
      ) {
        Text("tfMode_windowOnly")
          .tag(TransferFunctionDisplayMode.windowOnly.rawValue)
        Text("tfMode_HUD")
          .tag(TransferFunctionDisplayMode.HUD.rawValue)
        Text("tfMode_Object")
          .tag(TransferFunctionDisplayMode.Object.rawValue)
      }
      .pickerStyle(.segmented)
      .padding(.horizontal)


      // MARK: - Channel and Storage Controls

      VStack(spacing: 20) {
        // Global toggle: enable all channels
        GroupBox(label: Label("tf_editor_group_global", systemImage: "globe")) {
          Toggle("tf_editor_toggle_all", isOn: Binding(
            get: {
              runtimeAppModel.transferEditState.red &&
              runtimeAppModel.transferEditState.green &&
              runtimeAppModel.transferEditState.blue &&
              runtimeAppModel.transferEditState.opacity
            },
            set: { newValue in
              runtimeAppModel.transferEditState.red     = newValue
              runtimeAppModel.transferEditState.green   = newValue
              runtimeAppModel.transferEditState.blue    = newValue
              runtimeAppModel.transferEditState.opacity = newValue
            }
          ))
          .frame(width: 150)
        }

        // Color-only toggle and individual channel toggles
        GroupBox(label: Label("tf_editor_group_color", systemImage: "paintpalette")) {
          Toggle("tf_editor_toggle_only_color", isOn: Binding(
            get: {
              runtimeAppModel.transferEditState.red &&
              runtimeAppModel.transferEditState.green &&
              runtimeAppModel.transferEditState.blue &&
              !runtimeAppModel.transferEditState.opacity
            },
            set: { newValue in
              runtimeAppModel.transferEditState.red   = newValue
              runtimeAppModel.transferEditState.green = newValue
              runtimeAppModel.transferEditState.blue  = newValue
              if newValue { runtimeAppModel.transferEditState.opacity = false }
            }
          ))
          .frame(width: 150)

          HStack {
            Toggle("tf_editor_toggle_red", isOn: Binding(
              get: {
                runtimeAppModel.transferEditState.red
              },
              set: {
                runtimeAppModel.transferEditState.red = $0
              }
            ))
            .frame(width: 150)

            Toggle("tf_editor_toggle_green", isOn: Binding(
              get: {
                runtimeAppModel.transferEditState.green
              },
              set: {
                runtimeAppModel.transferEditState.green = $0
              }
            ))
            .frame(width: 150)

            Toggle("tf_editor_toggle_blue", isOn: Binding(
              get: {
                runtimeAppModel.transferEditState.blue
              },
              set: {
                runtimeAppModel.transferEditState.blue = $0
              }
            ))
            .frame(width: 150)
          }
        }

        // Opacity toggle
        GroupBox(label: Label("tf_editor_group_opacity", systemImage: "circle.lefthalf.fill")) {
          Toggle("tf_editor_toggle_opacity", isOn: Binding(
            get: {
              runtimeAppModel.transferEditState.opacity
            },
            set: {
              runtimeAppModel.transferEditState.opacity = $0
            }
          ))
          .frame(width: 150)
        }

        // Load/Save controls
        GroupBox(label: Label("tf_editor_group_storage", systemImage: "folder")) {
          HStack {
            // Load button
            Button {
              showLoadFilePicker = true
            } label: {
              Label("tf_editor_button_load", systemImage: "folder.fill")
            }
            .sheet(isPresented: $showLoadFilePicker) {
              FilePickerDialog(
                sharedAppModel: sharedAppModel,
                isPresented: $showLoadFilePicker
              )
            }

            // Save button
            Button {
              saveFilename = ""
              saveDescription = currentTransferFunctionDescription
              showSaveDialog = true
            } label: {
              Label("tf_editor_button_save", systemImage: "square.and.arrow.down")
            }
            .sheet(isPresented: $showSaveDialog) {
              SaveAsDialog(
                isPresented: $showSaveDialog,
                filename: $saveFilename,
                transferFunctionDescription: $saveDescription,
                showsDescriptionField: true
              ) { name in
                let url = FileManager.default
                  .urls(for: .documentDirectory, in: .userDomainMask).first!
                  .appendingPathComponent(name)
                  .appendingPathExtension("tf1d")
                do {
                  try session.performFileAction(outputs: [url]) {
                    try transferFunction.save(to: url, description: saveDescription)
                  }
                  try TransferFunctionCatalog.store(
                    transferFunction: transferFunction,
                    description: saveDescription
                  )
                  refreshTransferFunctionCatalog()
                } catch {
                  saveError       = error
                  showSaveError   = true
                }
              }
            }
            .alert(
              "tf_editor_save_failed_title",
              isPresented: $showSaveError,
              presenting: saveError
            ) { _ in
              Button("tf_editor_ok_button", role: .cancel) {}
            } message: { error in
              Text(error.localizedDescription)
            }

            Spacer()

            // Auto-load/save toggle
            Text("tf_editor_autoload_label")
            Toggle("", isOn: session.settingsBinding($storedAppModel.autoloadTF))
              .labelsHidden()
          }
          HStack {
            Menu {
              if transferFunctionCatalog.isEmpty {
                Text("tf_catalog_empty")
              } else {
                ForEach(transferFunctionCatalog) { entry in
                  Button {
                    loadCatalogTransferFunction(entry)
                  } label: {
                    Label(
                      entry.displayName,
                      systemImage: transferFunction.identifier == entry.id ? "checkmark" : "waveform"
                    )
                  }
                }
              }
            } label: {
              Label(currentTransferFunctionMenuTitle, systemImage: currentTransferFunctionMenuIcon)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 300, alignment: .leading)
            }

            Button {
              showICloudImporter = true
            } label: {
              Label("tf_editor_button_import", systemImage: "square.and.arrow.down.on.square")
            }
            .alert(
              "tf_editor_import_failed_title",
              isPresented: $showImportError,
              presenting: importError
            ) { _ in
              Button("tf_editor_ok_button", role: .cancel) {}
            } message: { error in
              Text(error.localizedDescription)
            }
            .fileImporter(
              isPresented: $showICloudImporter,
              allowedContentTypes: [.transferFunction],
              allowsMultipleSelection: false
            ) { result in
              switch result {
                case .success(let urls):
                  if let url = urls.first {
                    if url.startAccessingSecurityScopedResource() {
                      defer { url.stopAccessingSecurityScopedResource() }
                      do {
                        try sharedAppModel.loadTransferFunction(
                          from: url,
                          channel: runtimeAppModel.selectedTransferFunctionChannel
                        )
                        sharedAppModel.synchronize(kind: .full)
                      } catch {
                        importError = error
                        showImportError = true
                      }
                    }
                  }
                case .failure(let error):
                  importError = error
                  showImportError = true
              }
            }

            Button {
              showICloudExporter = true
            } label: {
              Label("tf_editor_button_export", systemImage: "square.and.arrow.up.on.square")
            }
            .fileExporter(
              isPresented: $showICloudExporter,
              document: TransferFunctionDocument(
                transferFunction: transferFunction
              ),
              contentType: .data,
              defaultFilename: "TransferFunction.tf1d"
            ) { result in
              do {
                _ = try result.get()
                try session.captureFileExport(result)
              } catch {
                saveError = error
                showSaveError = true
              }
            }
            Spacer()
          }
          .padding(.top)
        }
      }
    }
    .padding()
    .onAppear(perform: refreshTransferFunctionCatalog)
    .onChange(of: runtimeAppModel.selectedTransferFunctionChannel) {
      refreshTransferFunctionCatalog()
    }
    .onReceive(NotificationCenter.default.publisher(
      for: TransferFunctionCatalog.didChangeNotification
    )) { _ in
      refreshTransferFunctionCatalog()
    }
  }

  private var currentTransferFunctionDescription: String {
    return currentTransferFunctionCatalogEntry?.displayName ?? ""
  }

  private var currentTransferFunctionCatalogEntry: TransferFunctionCatalogEntry? {
    let currentID = transferFunction.identifier
    return transferFunctionCatalog.first { $0.id == currentID }
  }

  private var currentTransferFunctionMenuTitle: String {
    currentTransferFunctionCatalogEntry?.displayName ?? String(localized: "tf_catalog_custom")
  }

  private var currentTransferFunctionMenuIcon: String {
    currentTransferFunctionCatalogEntry == nil ? "waveform" : "checkmark.circle"
  }

  private func refreshTransferFunctionCatalog() {
    transferFunctionCatalog = TransferFunctionCatalog.entries(
      additionalDirectoryURLs: transferFunctionCatalogDirectoryURLs,
      datasetTransferFunctionURL: datasetTransferFunctionURL,
      logger: runtimeAppModel.logger
    )
  }

  private var datasetTransferFunctionURL: URL? {
    guard let activeDataset = runtimeAppModel.activeDataset,
          let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
      return nil
    }
    let baseURL = documentsURL
      .appendingPathComponent(activeDataset.uniqueId)
      .appendingPathExtension("tf1d")
    let urls = DatasetTransferFunctionStorage.fileURLs(baseURL: baseURL, componentCount: sharedAppModel.componentCount)
    let channel = min(max(runtimeAppModel.selectedTransferFunctionChannel, 0), urls.count - 1)
    return urls[channel]
  }

  private func loadCatalogTransferFunction(_ entry: TransferFunctionCatalogEntry) {
    do {
      try sharedAppModel.loadTransferFunction(
        from: entry.url,
        channel: runtimeAppModel.selectedTransferFunctionChannel
      )
      sharedAppModel.renderMode = .transferFunction1D
      sharedAppModel.synchronize(kind: .full)
    } catch {
      importError = error
      showImportError = true
    }
  }

  private var transferFunctionCatalogDirectoryURLs: [URL] {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
  }
}

// MARK: - FilePickerDialog

/**
 A SwiftUI view that lists `.tf1d` files in the app’s Documents directory
 for loading a transfer function.
 */
struct FilePickerDialog: View {
  /// The rendering parameters containing the transfer function.
  var sharedAppModel: SharedAppModel
  @Environment(RuntimeAppModel.self) private var runtimeAppModel
  /// Binding controlling presentation.
  @Binding var isPresented: Bool
  /// URLs of available `.tf1d` files.
  @State private var availableFiles: [URL] = []
  /// Error encountered during load.
  @State private var loadError: Error? = nil
  /// Whether to show load error alert.
  @State private var showLoadError = false

  var body: some View {
    NavigationView {
      List(availableFiles, id: \.self) { fileURL in
        Button(action: {
          do {
            try sharedAppModel.loadTransferFunction(
              from: fileURL,
              channel: runtimeAppModel.selectedTransferFunctionChannel
            )
            sharedAppModel.synchronize(kind: .full)
            isPresented = false
          } catch {
            loadError     = error
            showLoadError = true
          }
        }) {
          Text(fileURL.lastPathComponent)
        }
      }
      .navigationTitle("tf_picker_title")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("tf_picker_cancel_button") { isPresented = false }
        }
      }
    }
    .onAppear { refreshAvailableFiles() }
    .alert(
      "tf_picker_load_failed_title",
      isPresented: $showLoadError,
      presenting: loadError
    ) { _ in
      Button("tf_picker_ok_button", role: .cancel) { showLoadError = false }
    } message: { error in
      Text(error.localizedDescription)
    }
  }

  /**
   Scans the Documents directory for `.tf1d` files and updates `availableFiles`.
   */
  func refreshAvailableFiles() {
    let fileManager = FileManager.default
    if let documentsURL = fileManager.urls(
      for: .documentDirectory,
      in: .userDomainMask
    ).first {
      availableFiles =
      (try? fileManager.contentsOfDirectory(
        at: documentsURL,
        includingPropertiesForKeys: nil
      )
        .filter { $0.pathExtension == "tf1d" }) ?? []
    } else {
      availableFiles = []
    }
  }
}

// MARK: - SaveAsDialog

/**
 A SwiftUI form to enter a filename and confirm saving the transfer function.
 */
struct SaveAsDialog: View {
  /// Binding controlling presentation.
  @Binding var isPresented: Bool
  /// Binding for the filename input (without extension).
  @Binding var filename: String
  /// Binding for the transfer function description.
  @Binding var transferFunctionDescription: String
  private let showsDescriptionField: Bool
  /// Closure invoked when user confirms Save.
  let onSave: (String) -> Void

  init(
    isPresented: Binding<Bool>,
    filename: Binding<String>,
    transferFunctionDescription: Binding<String> = .constant(""),
    showsDescriptionField: Bool = false,
    onSave: @escaping (String) -> Void
  ) {
    self._isPresented = isPresented
    self._filename = filename
    self._transferFunctionDescription = transferFunctionDescription
    self.showsDescriptionField = showsDescriptionField
    self.onSave = onSave
  }

  var body: some View {
    NavigationView {
      Form {
        TextField("tf_save_dialog_filename_placeholder", text: $filename)
          .textInputAutocapitalization(.never)
          .disableAutocorrection(true)
        if showsDescriptionField {
          TextField("tf_save_dialog_description_placeholder", text: $transferFunctionDescription)
        }
      }
      .navigationTitle("tf_save_dialog_title")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("tf_save_dialog_cancel_button") { isPresented = false }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("tf_save_dialog_save_button") {
            isPresented = false
            onSave(filename)
          }
          .disabled(filename.isEmpty)
        }
      }
    }
  }
}

struct TransferFunctionDocument: FileDocument {
  static var readableContentTypes: [UTType] = [.transferFunction]

  let transferFunction: TransferFunction1D

  init(transferFunction: TransferFunction1D) {
    self.transferFunction = transferFunction
  }

  init(configuration: ReadConfiguration) throws {
    throw CocoaError(.featureUnsupported)
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    let tmpURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("tf1d")

    try transferFunction.save(to: tmpURL)
    let data = try Data(contentsOf: tmpURL)
    return .init(regularFileWithContents: data)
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
