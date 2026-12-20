import SwiftUI

/**
 A view that displays available datasets and provides options to open, delete, and refresh them.

 This view interacts with the shared application model and immersive space environment to manage dataset
 operations and state transitions.
 */
struct OpenDatasetView: View {

  enum LoadingStage: Equatable {
    case idle
    case scanningFiles
    case connectingServer(String, Int)

    var message: String {
      switch self {
        case .idle:
          return ""
        case .scanningFiles:
          return NSLocalizedString(
            "open_loading_scanning_files",
            comment: "Status text while scanning local files"
          )
        case let .connectingServer(address,port):
          return String(
            format: NSLocalizedString(
              "open_loading_connecting_server",
              comment: "Status text while connecting to server"
            ),
            address,
            port
          )
      }
    }

    var systemImage: String {
      switch self {
        case .idle:
          return ""
        case .scanningFiles:
          return "folder"
        case .connectingServer:
          return "network"
      }
    }
  }

  @State private var datasets: [RuntimeAppModel.DatasetEntry] = []
  @State private var selectedDatasetKey: String?
  @ObservedObject private var history = DatasetOpenHistory.shared
  @State private var recentOnly = false
  @AppStorage("datasetListSort") private var listSort: DatasetListSort = .description
  @AppStorage("datasetListAscending") private var listAscending = true
  @AppStorage("datasetListGrouping") private var listGrouping: DatasetListGrouping = .none
  @State private var remoteMetadata: [String: DatasetListMetadata] = [:]

  private var metadataRequest: DatasetListMetadataRequest {
    DatasetListMetadataRequest(datasets,
      enabled: !recentOnly && !isLoading && (listSort != .description || listGrouping.needsMetadata),
      timeout: storedAppModel.timeout) { entry in
        guard case let .remote(address, port, password) = entry.source else { return nil }
        return DatasetOrigin(address: address, port: port, password: password)
      }
  }
  @State private var showDeleteConfirmation = false
  @State private var datasetToDelete: RuntimeAppModel.DatasetEntry?
  @State private var isDeleting = false

  @State private var isLoading = false
  @State private var loadingStage: LoadingStage = .idle

  @State private var showPrefetchDialog = false
  @State private var prefetchProgress: Double = 0.0
  @State private var prefetchStatusText: String = NSLocalizedString(
    "open_prefetch_starting",
    comment: "Initial prefetch status text"
  )
  @State private var prefetchContinue = true
  @State private var prefetchWasCancelled = false
  @State private var prefetchCancellation: RemoteRequestCancellation?
  @State private var downloadError: String?

  @Environment(RuntimeAppModel.self) private var runtimeAppModel
  @EnvironmentObject var storedAppModel: StoredAppModel
  @Environment(\.openWindow) private var openWindow
  @Environment(\.dismissWindow) var dismissWindow

  private var selectedDataset: RuntimeAppModel.DatasetEntry? {
    datasets.first { $0.listID == selectedDatasetKey }
  }

  private var datasetSections: [DatasetListSection<RuntimeAppModel.DatasetEntry>] {
    if recentOnly {
      let entries = history.recent(datasets)
      let title = entries.isEmpty ? String(localized: "No recent datasets available") : nil
      return [DatasetListSection(id: "recent", title: title, entries: entries)]
    }
    return DatasetListPresentation.sections(datasets, sort: listSort,
      ascending: listAscending, grouping: listGrouping, metadata: remoteMetadata)
  }

  var body: some View {
    let localSources = DatasetListPresentation.localSources(datasets)
    ZStack {
      VStack {
        Text("open_title_available_datasets")
          .font(.title2)
          .bold()
          .padding(.top)

        DatasetListControls(sort: $listSort, ascending: $listAscending, grouping: $listGrouping, recentOnly: $recentOnly)
          .onChange(of: recentOnly) { _, _ in selectedDatasetKey = nil }
          .overlay(alignment: .bottom) {
            DatasetListMetadataProgress(request: metadataRequest, metadata: $remoteMetadata)
          }

        if datasets.isEmpty && !isLoading {
          Text("open_no_datasets_built_in_hidden_message")
            .padding()
        } else {
          List(selection: $selectedDatasetKey) {
            ForEach(datasetSections) { section in
              Section {
                ForEach(section.entries, id: \.listID) { dataset in
                  datasetRow(dataset, info: localSources[dataset.uniqueId] ?? dataset)
                    .tag(dataset.listID)
                }
              } header: {
                if let title = section.title {
                  DatasetListSectionHeader(title: title)
                    .listRowInsets(EdgeInsets())
                }
              }
            }
          }
          .confirmationDialog(
            String(
              format: NSLocalizedString(
                "open_delete_confirmation_title",
                comment: "Confirm deletion of dataset (name)"
              ),
              datasetToDelete?.description
              ?? NSLocalizedString(
                "open_delete_default_dataset_name",
                comment: "Fallback name for dataset in delete dialog"
              )
            ),
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
          ) {
            Button(
              NSLocalizedString(
                "open_cancel_button",
                comment: "Button title: cancel deletion"
              ),
              role: .close
            ) { }
            Button(
              NSLocalizedString(
                "open_delete_button",
                comment: "Button title: delete dataset"
              ),
              role: .destructive
            ) {
              if let datasetToDelete {
                Task { await deleteDataset(datasetToDelete) }
              }
            }
          }
        }

        Spacer()

        HStack {
          Text("open_immersion_style_label")
            .foregroundColor(.gray)
            .padding()

          Picker(
            NSLocalizedString(
              "open_immersion_style_label",
              comment: "Label for immersion style picker"
            ),
            selection: Binding(
              get: { runtimeAppModel.mixedImmersionStyle },
              set: { newValue in runtimeAppModel.mixedImmersionStyle = newValue }
            )
          ) {
            Text("open_immersion_style_mixed").tag(true)
            Text("open_immersion_style_full").tag(false)
          }
          .pickerStyle(.segmented)
          .padding()

          Spacer()

          Button(action: openLoggerView) {
            Text("open_button_show_log")
              .font(.headline)
              .padding(.horizontal, 20)
              .padding(.vertical, 10)
          }
          .padding()
        }

        HStack {
          ShareLink(
            item: BorgVRActivity(),
            preview: SharePreview(
              NSLocalizedString(
                "mode_share_preview_title",
                comment: "Share preview title for BorgVR collaboration"
              )
            )
          )
          .hidden()

          Button {
            Task { @MainActor in
              let preparation: UUID
              do { preparation = try runtimeAppModel.beginDatasetOpeningPreparation() }
              catch { downloadError = error.localizedDescription; return }
              defer { runtimeAppModel.finishDatasetOpeningPreparation(preparation) }
              if let selected = selectedDataset {
                let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                let editURL: URL?
                switch selected.source {
                  case .builtIn: editURL = nil
                  case .local:
                    editURL = selected.identifier.hasPrefix("/") ? URL(fileURLWithPath: selected.identifier) : documents?.appendingPathComponent(selected.identifier)
                  case .remote: editURL = documents?.appendingPathComponent("\(selected.uniqueId).data")
                }
                do { try await runtimeAppModel.volumeBrush.prepareOpening(datasetID: selected.uniqueId, datasetURL: editURL) }
                catch { return }
                switch selected.source {
                  case .builtIn:
                    runtimeAppModel.startImmersiveSpace(
                      dataset: selected,
                      asGroupSessionHost: true
                    )
                  case .local:
                    let documentsDirectory = FileManager.default.urls(
                      for: .documentDirectory,
                      in: .userDomainMask
                    ).first!

                    let localFilename = selected.identifier.hasPrefix("/") ? selected.identifier :
                      documentsDirectory.appendingPathComponent(selected.identifier).path

                    runtimeAppModel.startImmersiveSpace(
                      identifier: localFilename,
                      description: selected.description,
                      source: selected.source,
                      uniqueId: selected.uniqueId,
                      asGroupSessionHost: true
                    )

                  case let .remote(addr, port, password):
                    guard let resolvedDataset = await resolveRemoteDataset(
                      selected,
                      fallback: DatasetOrigin(address: addr, port: port, password: password)
                    ) else {
                      runtimeAppModel.logger.error(
                        "The dataset is not available from any known source."
                      )
                      return
                    }
                    if storedAppModel.progressiveLoading {
                      runtimeAppModel.startImmersiveSpace(
                        dataset: resolvedDataset,
                        asGroupSessionHost: true
                      )
                    } else {
                      guard case let .remote(resolvedAddress, resolvedPort, resolvedPassword) = resolvedDataset.source else {
                        return
                      }
                      await downloadAndOpenSpace(
                        datasetID: resolvedDataset.identifier,
                        serverAddress: resolvedAddress,
                        serverPort: resolvedPort,
                        authSecret: resolvedPassword,
                        asGroupSessionHost: true
                      )
                    }
                }
              }
            }
          } label: {
            Text("open_button_open_dataset")
          }
          .disabled(
            selectedDataset == nil || !runtimeAppModel.canOpenDataset
          )
          .animation(.none, value: 0)
          .fontWeight(.semibold)
          .buttonStyle(.borderedProminent)
          .padding()

          Button(action: {
            guard runtimeAppModel.canImportDataset else { return }
            openWindow(id: "ImportDataset")
          }) {
            Text("open_button_import_data")
          }
          .disabled(!runtimeAppModel.canImportDataset)

          Button(
            NSLocalizedString(
              "open_button_refresh_list",
              comment: "Button title: refresh dataset list"
            )
          ) {
            Task { await loadDatasetFilesAsync() }
          }
          .padding()

          Button(action: {
            runtimeAppModel.navigationState = .start
          }) {
            Text("open_button_back_to_main_menu")
          }
          .padding()
        }
        .onAppear {
          Task { await loadDatasetFilesAsync() }
        }
        .onDisappear { prefetchCancellation?.cancel() }
        .onChange(of: storedAppModel.hideBuiltInDatasets) { _, _ in
          Task { await loadDatasetFilesAsync() }
        }
        .onChange(of: runtimeAppModel.isViewOpen("ImportDataset")) { _, isOpen in
          if !isOpen, runtimeAppModel.activeDataset == nil {
            Task { await loadDatasetFilesAsync() }
          }
        }
      }
      .disabled(isDeleting)
      .overlay {
        if isDeleting { ProgressView().controlSize(.large) }
      }
      .sheet(isPresented: $showPrefetchDialog) {
        PrefetchDialog(
          isPresented: $showPrefetchDialog,
          progress: $prefetchProgress,
          statusText: $prefetchStatusText,
          continueExecution: $prefetchContinue,
          wasCancelled: $prefetchWasCancelled
        )
        .onChange(of: prefetchContinue) { _, value in if !value { prefetchCancellation?.cancel() } }
      }
      .alert("Error", isPresented: Binding(get: { downloadError != nil }, set: { if !$0 { downloadError = nil } })) {
        Button("OK", role: .cancel) { downloadError = nil }
      } message: { Text(downloadError ?? "") }

      if isLoading {
        ZStack {
          Color.black.opacity(0.3)
            .ignoresSafeArea()
            .transition(.opacity)
            .zIndex(1)
            .allowsHitTesting(true)

          VStack(spacing: 16) {
            ProgressView()
              .progressViewStyle(CircularProgressViewStyle(tint: .blue))
              .scaleEffect(1.5)

            Image(systemName: loadingStage.systemImage)
              .font(.system(size: 36))
              .foregroundColor(.blue)

            Text(loadingStage.message)
              .font(.headline)
              .foregroundColor(.primary)
              .transition(.opacity)
          }
          .padding(40)
          .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
              .fill(.ultraThinMaterial)
          )
          .shadow(radius: 10)
          .transition(.scale)
          .zIndex(2)
        }
        .animation(.easeInOut, value: isLoading)
      }
    }
  }

  private func datasetRow(_ dataset: RuntimeAppModel.DatasetEntry, info: RuntimeAppModel.DatasetEntry) -> some View {
    HStack(spacing: 12) {
      Image(systemName: iconForDatasetType(type: dataset.source))
      VStack(alignment: .leading) {
        Text(datasetDescription(dataset))
        if recentOnly, let date = history.lastOpened(dataset.uniqueId) {
          Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      if !recentOnly, let value = listSort.label(dataset.listMetadata ?? remoteMetadata[dataset.uniqueId]) {
        Text(verbatim: value).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      }
      switch info.source {
        case let .remote(address, port, password):
          DatasetMetadataButton(id: dataset.uniqueId, name: dataset.description,
            source: .remote(address, port, password, storedAppModel.timeout))
        case .local, .builtIn:
          let url = info.identifier.hasPrefix("/") ? URL(fileURLWithPath: info.identifier)
            : URL.documentsDirectory.appendingPathComponent(info.identifier)
          DatasetMetadataButton(id: dataset.uniqueId, name: dataset.description, source: .file(url))
      }
      if dataset.source == .local {
        Button {
          datasetToDelete = dataset
          showDeleteConfirmation = true
        } label: {
          Image(systemName: "trash").foregroundColor(.red)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Delete dataset")
      }
    }
  }

  private func datasetDescription(_ dataset: RuntimeAppModel.DatasetEntry) -> String {
    switch dataset.source {
      case .local:
        return String(format: NSLocalizedString("open_dataset_description_local_suffix", comment: ""), dataset.description)
      case .builtIn:
        return String(format: NSLocalizedString("open_dataset_description_built_in_suffix", comment: ""), dataset.description)
      case let .remote(address, port, _):
        return String(format: NSLocalizedString("open_dataset_description_remote_suffix", comment: ""), dataset.description, address, port)
    }
  }

  @MainActor
  private func deleteDataset(_ dataset: RuntimeAppModel.DatasetEntry) async {
    guard !isLoading, !isDeleting, dataset.source == .local else { return }
    isDeleting = true
    defer { isDeleting = false }
    guard let documentsDirectory = FileManager.default.urls(
      for: .documentDirectory,
      in: .userDomainMask
    ).first else { return }
    let fileURL = dataset.identifier.hasPrefix("/")
      ? URL(fileURLWithPath: dataset.identifier)
      : documentsDirectory.appendingPathComponent(dataset.identifier)

    do {
      guard runtimeAppModel.activeDataset?.uniqueId != dataset.uniqueId else {
        throw BorgVRVolumeEditingCommandError.busy
      }
      try await runtimeAppModel.volumeBrush.deleteClosedDataset(at: fileURL, datasetID: dataset.uniqueId)
    } catch {
      runtimeAppModel.logger.error(
        String(
          format: NSLocalizedString(
            "open_error_deleting_file",
            comment: "Error deleting dataset file"
          ),
          error.localizedDescription
        )
      )
    }
    if !FileManager.default.fileExists(atPath: fileURL.path) {
      datasets.removeAll { $0.source == .local && $0.identifier == dataset.identifier }
      if selectedDataset == nil { selectedDatasetKey = nil }
    }
  }

  private func openLoggerView() {
    dismissWindow(id: "LoggerView")
    openWindow(id: "LoggerView")
  }

  private func loadRemoteDatasets() async -> [RuntimeAppModel.DatasetEntry] {
    var datasets: [RuntimeAppModel.DatasetEntry] = []

    for server in storedAppModel.servers where server.isEnabled {

      if !server.address.isEmpty {
        await MainActor.run { loadingStage = .connectingServer(server.address,server.port) }
        do {
          let manager = BORGVRRemoteDataManager(
            host: server.address,
            port: UInt16(server.port),
            authSecret: server.password,
            logger: runtimeAppModel.logger
          )
          try manager.connect(timeout: storedAppModel.timeout)
          do {
            let syncedCount = try TransferFunctionCatalog.storeRemoteTransferFunctions(
              from: manager,
              logger: runtimeAppModel.logger
            )
            if syncedCount > 0 {
              runtimeAppModel.logger.info("Synced \(syncedCount) transfer functions from \(server.address):\(server.port).")
            }
          } catch {
            runtimeAppModel.logger.warning(
              "Transfer function sync failed for \(server.address):\(server.port): \(error.localizedDescription)"
            )
          }
          do {
            let syncedCount = try VolumeMarkerCatalog.storeRemoteMarkerFiles(
              from: manager,
              logger: runtimeAppModel.logger
            )
            if syncedCount > 0 {
              runtimeAppModel.logger.info("Synced \(syncedCount) marker files from \(server.address):\(server.port).")
            }
          } catch {
            runtimeAppModel.logger.warning(
              "Marker file sync failed for \(server.address):\(server.port): \(error.localizedDescription)"
            )
          }
          do {
            let syncedCount = try SceneMeshAssetCatalog.storeRemoteMeshes(
              from: manager,
              logger: runtimeAppModel.logger
            )
            if syncedCount > 0 {
              runtimeAppModel.logger.info(
                "Synced \(syncedCount) meshes from \(server.address):\(server.port)."
              )
            }
          } catch {
            runtimeAppModel.logger.warning(
              "Mesh sync failed for \(server.address):\(server.port): \(error.localizedDescription)"
            )
          }
          let remoteDatasets = try manager.requestDatasetList()
          DatasetOriginCatalog.shared.recordServerSnapshot(
            origin: DatasetOrigin(address: server.address, port: server.port, password: server.password),
            datasetIDs: remoteDatasets.map(\.id),
            allowsSharing: server.shareViaSharePlay
          )
          for dataset in remoteDatasets {
            datasets.append(
              RuntimeAppModel.DatasetEntry(
                identifier: dataset.id,
                description: dataset.description,
                source: .remote(
                  address: server.address,
                  port: server.port,
                  password: server.password
                ),
                uniqueId: dataset.id
              )
            )
          }
        } catch {
          runtimeAppModel.logger.error(
            String(
              format: NSLocalizedString(
                "open_error_connecting_remote_server",
                comment: "Error while connecting to remote server"
              ),
              error.localizedDescription
            )
          )
        }
      }
    }


    return datasets
  }

  private func resolveRemoteDataset(
    _ dataset: RuntimeAppModel.DatasetEntry,
    fallback: DatasetOrigin
  ) async -> RuntimeAppModel.DatasetEntry? {
    let origins = DatasetOriginCatalog.deduplicated(
      [fallback] + DatasetOriginCatalog.shared.origins(for: dataset.uniqueId)
    )
    let timeout = storedAppModel.timeout

    for origin in origins {
      let remoteDatasets = try? await Task.detached(priority: .userInitiated) {
        let manager = BORGVRRemoteDataManager(
          host: origin.address,
          port: UInt16(clamping: origin.port),
          authSecret: origin.password,
          logger: nil
        )
        try manager.connect(timeout: timeout)
        return try manager.requestDatasetList()
      }.value
      guard let remoteDatasets else { continue }
      DatasetOriginCatalog.shared.recordServerSnapshot(
        origin: origin,
        datasetIDs: remoteDatasets.map(\.id),
        allowsSharing: DatasetOriginCatalog.shared.sharingAllowed(for: origin)
      )
      guard remoteDatasets.contains(where: { $0.id == dataset.uniqueId }) else { continue }
      return RuntimeAppModel.DatasetEntry(
        identifier: dataset.uniqueId,
        description: dataset.description,
        source: .remote(address: origin.address, port: origin.port, password: origin.password),
        uniqueId: dataset.uniqueId
      )
    }
    return nil
  }

  private func iconForDatasetType(type: RuntimeAppModel.DatasetSource) -> String {
    switch type {
      case .local:
        return "doc.fill"
      case .builtIn:
        return "internaldrive"
      case .remote:
        return "network"
    }
  }

  @MainActor
  private func downloadAndOpenSpace(
    datasetID: String,
    serverAddress: String,
    serverPort: Int,
    authSecret: String,
    asGroupSessionHost: Bool
  ) async {
    prefetchProgress = 0.0
    prefetchStatusText = NSLocalizedString(
      "open_prefetch_initializing",
      comment: "Prefetch status: initializing"
    )
    prefetchContinue = true
    prefetchWasCancelled = false
    showPrefetchDialog = true


    prefetchCancellation?.cancel()
    let cancellation = RemoteRequestCancellation()
    prefetchCancellation = cancellation
    defer {
      if prefetchCancellation === cancellation {
        showPrefetchDialog = false
        prefetchCancellation = nil
      }
    }
    do {
      guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
        throw RemoteDatasetOpenError.documentsDirectoryUnavailable
      }
      let origin = DatasetOrigin(address: serverAddress, port: serverPort, password: authSecret)
      let url = try await RemoteDatasetDownloader.download(datasetID: datasetID, origin: origin,
        to: documents.appendingPathComponent("\(datasetID).data"), timeout: storedAppModel.timeout,
        cancellation: cancellation,
        originProvider: { DatasetOriginCatalog.deduplicated([origin] + DatasetOriginCatalog.shared.origins(for: datasetID)) },
        progress: { value in
          Task { @MainActor in
            guard prefetchCancellation === cancellation, !cancellation.isCancelled else { return }
            prefetchProgress = value
            prefetchStatusText = value.formatted(.percent.precision(.fractionLength(1)))
          }
        })
      guard prefetchCancellation === cancellation, !cancellation.isCancelled, prefetchContinue else { return }
      let metadata = try BORGVRMetaData(url: url)
      runtimeAppModel.startImmersiveSpace(dataset: .init(identifier: url.path,
        description: metadata.datasetDescription, source: .local, uniqueId: metadata.uniqueID),
        asGroupSessionHost: asGroupSessionHost)
    } catch is CancellationError {
    } catch {
      guard prefetchCancellation === cancellation, !cancellation.isCancelled else { return }
      runtimeAppModel.logger.error("Could not download dataset: \(error.localizedDescription)")
      downloadError = error.localizedDescription
    }
  }

  private func listLocalDataset() async -> [RuntimeAppModel.DatasetEntry] {
    let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    let scan = await BORGVRMetaData.scanListHeaders(in: directory, includeBuiltIn: !storedAppModel.hideBuiltInDatasets)
    if let error = scan.directoryError {
      runtimeAppModel.logger.error(String(format: NSLocalizedString(
        "open_error_loading_dataset_files", comment: "Error loading local dataset files"
      ), error))
    }

    return scan.entries.map { entry in
      let header = entry.header
      return RuntimeAppModel.DatasetEntry(
        identifier: entry.isBuiltIn ? entry.url.path() : entry.url.lastPathComponent,
        description: header.datasetDescription,
        source: entry.isBuiltIn ? .builtIn : .local,
        uniqueId: header.uniqueID,
        listMetadata: DatasetListMetadata(dimensions: header.dimensions, voxelSpacing: header.voxelSpacing,
          channels: header.componentCount, bytesPerComponent: header.bytesPerComponent, brickSize: header.brickSize)
      )
    }
  }

  @MainActor
  private func loadDatasetFilesAsync() async {
    guard !isDeleting, !isLoading else { return }
    isLoading = true
    loadingStage = .scanningFiles
    selectedDatasetKey = nil
    datasets.removeAll()
    defer {
      isLoading = false
      loadingStage = .idle
    }

    var loadedDatasets: [RuntimeAppModel.DatasetEntry] = await listLocalDataset()
    guard !Task.isCancelled else { return }
    let localSources = DatasetListPresentation.localSources(loadedDatasets)
    loadedDatasets.append(contentsOf: await loadRemoteDatasets().map { dataset in
      var dataset = dataset
      dataset.listMetadata = localSources[dataset.uniqueId]?.listMetadata
      return dataset
    })

    guard !Task.isCancelled else { return }
    datasets = loadedDatasets.sorted { $0.description < $1.description }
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
