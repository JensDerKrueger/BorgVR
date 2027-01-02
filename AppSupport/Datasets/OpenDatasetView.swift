import SwiftUI

struct OpenDatasetView: View {
  @EnvironmentObject private var appModel: AppModel
  @EnvironmentObject private var appSettings: AppSettings
  @EnvironmentObject private var sharePlay: SharePlayCoordinator
#if os(macOS)
  @EnvironmentObject private var storedAppModel: StoredAppModel
#endif

  @StateObject private var workflow = DatasetOpenWorkflow()
  @State private var showDeleteConfirmation = false
  @State private var pendingDeleteKey: String?
  @ObservedObject private var history = DatasetOpenHistory.shared
  @State private var recentOnly = false
  @AppStorage("datasetListSort") private var listSort: DatasetListSort = .description
  @AppStorage("datasetListAscending") private var listAscending = true
  @AppStorage("datasetListGrouping") private var listGrouping: DatasetListGrouping = .none
  @State private var remoteMetadata: [String: DatasetListMetadata] = [:]

  private var metadataRequest: DatasetListMetadataRequest {
    DatasetListMetadataRequest(workflow.datasets,
      enabled: !recentOnly && !workflow.isLoading && (listSort != .description || listGrouping.needsMetadata),
      timeout: appSettings.timeout) { entry in
        guard case let .remote(address, port, password) = entry.source else { return nil }
        return DatasetOrigin(address: address, port: port, password: password)
      }
  }

  private var datasetSections: [DatasetListSection<AppModel.DatasetEntry>] {
    if recentOnly {
      let entries = history.recent(workflow.datasets)
      let title = entries.isEmpty ? String(localized: "No recent datasets available") : nil
      return [DatasetListSection(id: "recent", title: title, entries: entries)]
    }
    return DatasetListPresentation.sections(workflow.datasets, sort: listSort,
      ascending: listAscending, grouping: listGrouping, metadata: remoteMetadata)
  }

  var body: some View {
    let localSources = DatasetListPresentation.localSources(workflow.datasets)
    NavigationStack {
      Group {
        if workflow.isLoading && workflow.datasets.isEmpty {
          loadingPanel
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if workflow.datasets.isEmpty {
          ContentUnavailableView(
            "No datasets found",
            systemImage: "externaldrive.badge.questionmark",
            description: Text(emptyDatasetDescription)
          )
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
              ForEach(datasetSections) { section in
                Section {
                  ForEach(section.entries, id: \.selectionKey) { dataset in
                    datasetRow(dataset, info: localSources[dataset.uniqueId] ?? dataset)
                    if dataset.selectionKey != section.entries.last?.selectionKey {
                      Divider().padding(.leading, 52)
                    }
                  }
                } header: {
                  if let title = section.title {
                    DatasetListSectionHeader(title: title)
                  }
                }
              }
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
            .padding()
          }
          .background(datasetListBackground)
        }
      }
      .safeAreaInset(edge: .top, spacing: 0) {
        datasetHeader
          .background(.bar)
          .overlay(alignment: .bottom) {
            DatasetListMetadataProgress(request: metadataRequest, metadata: $remoteMetadata)
          }
      }
      .overlay {
        if workflow.isDeleting || workflow.isOpening || (workflow.isLoading && !workflow.datasets.isEmpty) {
          loadingPanel
            .padding(22)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
      }
      .navigationTitle("Open dataset")
#if os(iOS)
      .toolbar { datasetToolbar }
#endif
      .alert(
        "Dataset could not be opened",
        isPresented: Binding(
          get: { workflow.openErrorMessage != nil },
          set: { if !$0 { workflow.openErrorMessage = nil } }
        )
      ) {
        Button("OK", role: .cancel) {}
      } message: {
        Text(workflow.openErrorMessage ?? "")
      }
      .confirmationDialog("Delete dataset?", isPresented: $showDeleteConfirmation) {
        Button("Delete", role: .destructive) {
          if let pendingDeleteKey {
            Task {
              await workflow.deleteDataset(
                withKey: pendingDeleteKey,
                storage: storage,
                appModel: appModel
              )
            }
          }
        }
      }
      .task { await refresh() }
      .onChange(of: appSettings.hideBuiltInDatasets) { _, _ in
        Task { await refresh() }
      }
      .disabled(workflow.isDeleting)
    }
  }

  private var datasetHeader: some View {
    let controls = DatasetListControls(sort: $listSort, ascending: $listAscending, grouping: $listGrouping, recentOnly: $recentOnly)
      .onChange(of: recentOnly) { _, _ in workflow.selectedDatasetKey = nil }
      .frame(maxWidth: .infinity, alignment: .leading)
#if os(macOS)
    // Keep navigation in the content area even when macOS hides the full-screen toolbar.
    return HStack(spacing: 0) {
      controls
      HStack(spacing: 8) {
        Button("Back") { appModel.navigationState = .start }
          .keyboardShortcut(.cancelAction)
          .help("dataset_open_back_help")
        refreshButton.labelStyle(.iconOnly)
        importButton.labelStyle(.iconOnly)
        openButton.keyboardShortcut(.defaultAction)
      }
      .fixedSize()
      .padding(.trailing)
    }
#else
    return controls
#endif
  }

#if os(iOS)
  @ToolbarContentBuilder
  private var datasetToolbar: some ToolbarContent {
    ToolbarItem(placement: .topBarLeading) {
      Button {
        appModel.navigationState = .start
      } label: {
        Label("Back", systemImage: "chevron.backward")
      }
      .help("dataset_open_back_help")
    }
    ToolbarItemGroup(placement: .topBarTrailing) {
      refreshButton
      importButton
    }
    ToolbarItem(placement: .bottomBar) { openButton }
  }
#endif

  private var refreshButton: some View {
    Button { Task { await refresh() } } label: {
      Label("Refresh", systemImage: "arrow.clockwise")
    }
    .help("dataset_open_refresh_help")
  }

  private var importButton: some View {
    Button { appModel.navigationState = .importData } label: {
      Label("Import", systemImage: "square.and.arrow.down")
    }
    .help("dataset_open_import_help")
    .disabled(appModel.backgroundImportID != nil)
  }

  private var openButton: some View {
    Button { startOpeningSelectedDataset() } label: {
      Label("Open", systemImage: "play.fill")
        .frame(maxWidth: .infinity)
    }
    .buttonStyle(.borderedProminent)
    .disabled(workflow.selectedDataset == nil || workflow.isLoading || workflow.isOpening || appModel.backgroundImportID != nil)
    .help("dataset_open_open_help")
  }

  private var loadingPanel: some View {
    VStack(spacing: 14) {
      if let progress = workflow.openProgress {
        ProgressView(value: progress)
      } else {
        ProgressView()
      }
      Text(workflow.statusText)
        .foregroundStyle(.secondary)
      if workflow.openProgress != nil {
        Button("Stop now and continue later") { workflow.cancelOpening() }
          .buttonStyle(.bordered)
          .help("dataset_open_stop_download_help")
      }
    }
  }

  private func datasetRow(_ dataset: AppModel.DatasetEntry, info: AppModel.DatasetEntry) -> some View {
    HStack(spacing: 12) {
      Button {
        workflow.selectedDatasetKey = dataset.selectionKey
      } label: {
        HStack(spacing: 12) {
          Image(systemName: icon(for: dataset.source))
            .foregroundStyle(isSelected(dataset) ? .blue : .secondary)
            .frame(width: 24)
          VStack(alignment: .leading, spacing: 3) {
            Text(dataset.description)
              .font(.headline)
              .foregroundStyle(.primary)
              .lineLimit(2)
            Text(subtitle(for: dataset))
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(2)
            if recentOnly, let date = history.lastOpened(dataset.uniqueId) {
              Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
          }
          Spacer()
          if !recentOnly, let value = listSort.label(dataset.listMetadata ?? remoteMetadata[dataset.uniqueId]) {
            Text(verbatim: value).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
          }
          if isSelected(dataset) {
            Image(systemName: "checkmark.circle.fill")
              .foregroundStyle(.blue)
          }
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .simultaneousGesture(TapGesture(count: 2).onEnded { startOpening(dataset) })
      .help("dataset_open_select_help")

      switch info.source {
        case let .remote(address, port, password):
          DatasetMetadataButton(id: dataset.uniqueId, name: dataset.description,
            source: .remote(address, port, password, appSettings.timeout))
        case .local, .builtIn:
          DatasetMetadataButton(id: dataset.uniqueId, name: dataset.description,
            source: .file(URL(fileURLWithPath: info.identifier)),
            beginAccess: { info.source == .local ? storage.beginAccess() : nil },
            endAccess: { storage.endAccess($0) })
      }

      if dataset.source == .local {
        Button(role: .destructive) {
          pendingDeleteKey = dataset.selectionKey
          showDeleteConfirmation = true
        } label: {
          Image(systemName: "trash")
        }
        .accessibilityLabel("Delete dataset")
        .help("Delete dataset")
        .buttonStyle(.borderless)
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .background(isSelected(dataset) ? Color.accentColor.opacity(0.12) : Color.clear)
  }

  private func startOpeningSelectedDataset() {
    guard let dataset = workflow.selectedDataset else { return }
    startOpening(dataset)
  }

  private func startOpening(_ dataset: AppModel.DatasetEntry) {
    workflow.startOpening(
      dataset,
      appModel: appModel,
      appSettings: appSettings,
      sharePlay: sharePlay,
      storage: storage
    )
  }

  private func refresh() async {
    await workflow.loadDatasetFiles(
      appSettings: appSettings,
      storage: storage,
      logger: appModel.logger
    )
  }

  private func isSelected(_ dataset: AppModel.DatasetEntry) -> Bool {
    workflow.selectedDatasetKey == dataset.selectionKey
  }

  private func icon(for source: AppModel.DatasetSource) -> String {
    switch source {
      case .local, .builtIn: return "internaldrive"
      case .remote: return "network"
    }
  }

  private func subtitle(for dataset: AppModel.DatasetEntry) -> String {
    if let metadataSummary = dataset.metadataSummary {
      return metadataSummary
    }
    switch dataset.source {
      case .local: return String(localized: "Local")
      case let .remote(address, port, _): return "Remote - \(address):\(port)"
      case .builtIn: return String(localized: "built in")
    }
  }

  private var storage: DatasetStorageAccess {
#if os(macOS)
    DatasetStorageAccess(
      directoryURL: storedAppModel.resolvedDataDirectoryURL(),
      beginAccess: { storedAppModel.startAccessingDataDirectory() },
      endAccess: { storedAppModel.stopAccessingDataDirectory($0) },
      accessError: { storedAppModel.lastDataDirectoryAccessError }
    )
#else
    DatasetStorageAccess(
      directoryURL: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    )
#endif
  }

  private var datasetListBackground: Color {
#if os(macOS)
    Color(nsColor: .controlBackgroundColor)
#else
    Color(.systemGroupedBackground)
#endif
  }

  private var emptyDatasetDescription: String {
    let message = String(
      localized: "Built-in datasets are hidden. Import a dataset, configure a remote server, or show built-in datasets again in Settings."
    )
    if let accessMessage = workflow.dataDirectoryAccessMessage {
      return "\(accessMessage)\n\n\(message)"
    }
    return message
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
