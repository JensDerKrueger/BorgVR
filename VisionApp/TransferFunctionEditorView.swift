import BorgVRTF1DEditor
import BorgVRTF2DEditor
import SwiftUI
import UniformTypeIdentifiers

extension RuntimeAppModel.TransferEditState: TF1DChannels {}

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
  @State private var exportDocuments: [TransferFunctionDocument] = []
  @State private var editorMode = TF1DEditorMode.mixer
  @State private var transferFunctionCatalog: [TransferFunctionCatalogEntry] = []
  @State private var histogram = TransferFunctionHistogram()
  @State private var histogram2D: BorgVRHistogram2D?

  private var transferFunction: TransferFunction1D {
    sharedAppModel.transferFunction(channel: runtimeAppModel.selectedTransferFunctionChannel)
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
        ), histogramCounts: histogram2D?.counts, channel: channel, probe: session.tf2DProbe,
          sample: runtimeAppModel.volumeBrush.sampleHistogram,
          source: .init(samples: transferFunction.data, load: TransferFunction1D.readSamples))
      }
      .padding()
      .onReceive(runtimeAppModel.volumeBrush.$currentHistogram) { histogram2D = $0 }
    } else {
      oneDimensionalEditor
    }
  }

  private var oneDimensionalEditor: some View {
    VStack(spacing: 20) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 16) {
          Text("tf_editor_title").font(.title2).bold().fixedSize()
          Spacer(minLength: 0)
          TF1DModePicker(selection: $editorMode).fixedSize()
        }
        TF1DModePicker(selection: $editorMode)
      }
      .padding(.horizontal)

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

      let tf = transferFunction
      TF1DEditorModes(
        mode: editorMode, mixer: session.tf1DMixer, function: tf,
        channel: runtimeAppModel.selectedTransferFunctionChannel,
        revision: { tf.revision }, samples: tf.data, recipe: tf.mixerRecipe, histogram: histogram,
        apply: { samples, recipe in
          do {
            try tf.updateData(with: samples, mixerRecipe: recipe)
            session.commitExternalMutation(source: .userInterface, domain: .transferFunction)
            sharedAppModel.synchronize(kind: .full)
            sharedAppModel.flushSynchronization()
          } catch {
            importError = error
            showImportError = true
          }
        }
      ) {
        TransferFunction1DEditor(
          samples: tf.data, revision: tf.revision,
          channels: Binding(get: { runtimeAppModel.transferEditState },
                            set: { runtimeAppModel.transferEditState = $0 }),
          histogram: histogram,
          onDrag: { ramps in
            tf.scheduleSmoothSteps(ramps.map {
              .init(start: $0.start, shift: $0.shift, channels: $0.channels)
            }) {
              self.session.commitExternalMutation(source: .userInterface, domain: .transferFunction)
              self.sharedAppModel.synchronize(kind: .full)
            }
          },
          onEnd: { sharedAppModel.flushSynchronization() }
        )
      } commands: { EmptyView() }
      .onReceive(runtimeAppModel.volumeBrush.$currentHistogram) { source in
        histogram = TransferFunctionHistogram(source, channel: runtimeAppModel.selectedTransferFunctionChannel)
      }
      .onChange(of: runtimeAppModel.selectedTransferFunctionChannel) {
        histogram = TransferFunctionHistogram(runtimeAppModel.volumeBrush.currentHistogram,
                                              channel: runtimeAppModel.selectedTransferFunctionChannel)
      }

      VStack(spacing: 20) {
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
              allowedContentTypes: [.transferFunction, .json],
              allowsMultipleSelection: true
            ) { result in
              do {
                let urls = try result.get()
                guard let url = urls.first(where: { $0.pathExtension.lowercased() == "tf1d" }),
                      urls.allSatisfy({ $0 == url || $0 == TransferFunction1D.mixerURL(beside: url) })
                else { throw CocoaError(.fileReadCorruptFile) }
                let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
                defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
                try sharedAppModel.loadTransferFunction(
                  from: url, channel: runtimeAppModel.selectedTransferFunctionChannel
                )
                sharedAppModel.synchronize(kind: .full)
              } catch {
                importError = error
                showImportError = true
              }
            }

            Button {
              do {
                exportDocuments = try TransferFunctionDocument.files(for: transferFunction)
                showICloudExporter = true
              } catch {
                saveError = error
                showSaveError = true
              }
            } label: {
              Label("tf_editor_button_export", systemImage: "square.and.arrow.up.on.square")
            }
            .fileExporter(
              isPresented: $showICloudExporter,
              documents: exportDocuments,
              contentType: .data
            ) { result in
              do {
                let urls = try result.get()
                try session.performFileAction(outputs: urls) {}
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

private struct TransferFunctionDocument: FileDocument {
  static var readableContentTypes: [UTType] = [.data]

  let filename: String
  let data: Data

  init(filename: String, data: Data) {
    self.filename = filename
    self.data = data
  }

  static func files(for tf: TransferFunction1D) throws -> [Self] {
    let name = "TransferFunction.tf1d"
    var files = [Self(filename: name, data: tf.serialize())]
    if let mix = tf.mixerRecipe {
      files.append(Self(filename: name + ".mixer.json", data: try mix.encoded(rgbaID: tf.identifier)))
    }
    return files
  }

  init(configuration: ReadConfiguration) throws {
    throw CocoaError(.featureUnsupported)
  }

  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    let wrapper = FileWrapper(regularFileWithContents: data)
    wrapper.preferredFilename = filename
    return wrapper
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
