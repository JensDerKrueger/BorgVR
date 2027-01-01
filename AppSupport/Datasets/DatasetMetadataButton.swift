import SwiftUI

struct DatasetListMetadataRequest: Equatable, Sendable {
  var groups: [DatasetOrigin: [String]] = [:]
  let timeout: TimeInterval

  init<Entry: DatasetListEntry>(_ entries: [Entry], enabled: Bool, timeout: TimeInterval,
                                origin: (Entry) -> DatasetOrigin?) {
    self.timeout = timeout
    guard enabled else { return }
    for entry in entries where entry.listMetadata == nil {
      if let server = origin(entry) { groups[server, default: []].append(entry.uniqueId) }
    }
  }

  private func fetch() -> [String: DatasetListMetadata] {
    var result: [String: DatasetListMetadata] = [:]
    for (server, ids) in groups {
      if Task.isCancelled { break }
      do {
        try DatasetMetadataService.shared.read(ids.filter { result[$0] == nil }, from: .server(server),
          timeout: { timeout }) { metadata in
          result[metadata.uniqueID] = DatasetListMetadata(metadata)
        }
      } catch { continue }
    }
    return result
  }

  func load() async -> [String: DatasetListMetadata] {
    let worker = Task.detached(priority: .utility) { fetch() }
    return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
  }
}

struct DatasetListMetadataProgress: View {
  let request: DatasetListMetadataRequest
  @Binding var metadata: [String: DatasetListMetadata]
  @State private var loading = false

  var body: some View {
    Color.clear.frame(height: 1).overlay {
      if loading { ProgressView().progressViewStyle(.linear) }
    }
    .task(id: request) {
      loading = !request.groups.isEmpty
      guard loading else { return }
      let result = await request.load()
      guard !Task.isCancelled else { return }
      metadata = result
      loading = false
    }
  }
}

struct IncompleteDatasetCacheButton: View {
  #if os(macOS)
  @EnvironmentObject private var storedAppModel: StoredAppModel
  #endif
  @State private var confirming = false
  @State private var deleting = false
  @State private var deleted: Int?
  @State private var failure: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button(role: .destructive) {
        confirming = true
      } label: {
        Label("Delete Incomplete Downloads", systemImage: "trash")
      }
      .disabled(deleting)
      .confirmationDialog("Delete incomplete downloads?", isPresented: $confirming, titleVisibility: .visible) {
        Button("Delete", role: .destructive) { Task { await clearCache() } }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("Partial local copies will be deleted. Active downloads and complete datasets will be kept.")
      }
      if deleting {
        ProgressView().controlSize(.small)
      } else if let failure {
        Text(verbatim: failure).font(.caption).foregroundStyle(.red)
      } else if let deleted {
        Text("Deleted cache files: \(deleted)").font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  @MainActor private func clearCache() async {
    deleting = true
    failure = nil
    defer { deleting = false }
    do {
      #if os(macOS)
      let access = storedAppModel.startAccessingDataDirectory()
      defer { storedAppModel.stopAccessingDataDirectory(access) }
      let directory = storedAppModel.resolvedDataDirectoryURL()
      #else
      let directory = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: false)
      #endif
      deleted = try await Task.detached(priority: .utility) {
        try RemoteDatasetCacheFiles.clearIncomplete(in: directory)
      }.value
    } catch {
      failure = error.localizedDescription
    }
  }
}

struct DatasetMetadataCacheSetting: View {
  @Binding var megabytes: Int

  var body: some View {
    HStack {
      Text("Metadata cache")
      Spacer()
      TextField("MB", value: $megabytes, format: .number.grouping(.never))
        .multilineTextAlignment(.trailing)
        .textFieldStyle(.roundedBorder)
        .frame(width: 82)
      Text("MB")
      Stepper("Metadata cache", value: $megabytes, in: 0...10_000, step: 10).labelsHidden()
    }
    .onChange(of: megabytes) { _, value in
      let bounded = min(max(value, 0), 10_000)
      if bounded != value { megabytes = bounded }
      Task.detached(priority: .utility) { DatasetMetadataCache.shared.trim() }
    }
  }
}

struct DatasetMetadataButton: View {
  enum Source: Sendable {
    case file(URL)
    case remote(String, Int, String, TimeInterval)

    func read(id: String) throws -> Details {
      let service = DatasetMetadataService.shared
      let metadata: BORGVRMetaData
      switch self {
        case .file(let url):
          metadata = try service.read(id, from: .file(url))
        case let .remote(address, port, password, timeout):
          let origin = DatasetOrigin(address: address, port: port, password: password)
          metadata = try service.read(id, from: .server(origin), timeout: timeout)
      }
      return Details(metadata)
    }
  }

  struct Details: Sendable {
    let description: String
    let fields: [(String, String)]
    let text: String
    let provenance: [BORGVRProvenanceEntry]

    init(_ data: BORGVRMetaData) {
      description = data.metaDescription
      text = data.meta
      provenance = data.provenance
      let spacing = [data.voxelSpacingX, data.voxelSpacingY, data.voxelSpacingZ]
        .map { ($0 * 1000).formatted(.number.precision(.significantDigits(1...6))) }.joined(separator: " × ")
      var rows = [
        ("XYZ", "\(data.width) × \(data.height) × \(data.depth)"),
        ("Voxel", spacing + " mm"),
        ("Format", "\(data.componentCount) × \(data.componentType.valueTypeName) \(data.bytesPerComponent * 8) bit · \(data.channelInterpretation.name)"),
      ]
      if data.channelInterpretation.colorInterpretation != .rgb {
        rows.append(("Min / Max", "\(data.valueRange.minimum) / \(data.valueRange.maximum)"))
      }
      for (index, range) in data.componentRanges.enumerated() where data.componentRanges.count > 1 {
        rows.append(("[\(index)]", "\(range.minimum) / \(range.maximum)"))
      }
      rows.append(("Bricks", "\(data.catalogBrickCount) · \(data.brickSize)³ + \(data.overlap) · \(data.levelMetadata.count) LoD"))
      rows.append((String(localized: "Compression"), data.compression ? "✓" : "−"))
      rows.append(("UUID", data.uniqueID))
      fields = rows
    }
  }

  let id: String
  let name: String
  let source: Source
  var beginAccess: () -> URL? = { nil }
  var endAccess: (URL?) -> Void = { _ in }
  @State private var showing = false
  @State private var details: Details?
  @State private var failure: String?

  var body: some View {
    Button {
      details = nil
      failure = nil
      showing = true
    } label: { Image(systemName: "info.circle").frame(minWidth: 28, minHeight: 28) }
      .buttonStyle(.borderless)
      .accessibilityLabel("dataset_info_title")
      .help("dataset_info_title")
      .sheet(isPresented: $showing) {
        NavigationStack {
          Group {
            if let details {
              ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                  Text(verbatim: name).font(.headline)
                  if !details.description.isEmpty { Text(verbatim: details.description) }
                  ForEach(details.fields.indices, id: \.self) { i in
                    let (key, value) = details.fields[i]
                    LabeledContent { Text(verbatim: value) } label: { Text(verbatim: key) }
                  }
                  if !details.text.isEmpty {
                    Divider()
                    Text(verbatim: details.text).font(.callout.monospaced())
                  }
                  Divider()
                  DatasetProvenanceView(entries: details.provenance)
                }
                .textSelection(.enabled).padding()
              }
            } else if let failure {
              ContentUnavailableView("dataset_info_title", systemImage: "exclamationmark.triangle",
                description: Text(verbatim: failure))
            } else { ProgressView() }
          }
          .navigationTitle("dataset_info_title")
          .toolbar {
            ToolbarItem(placement: .confirmationAction) {
              Button { showing = false } label: { Label("Close", systemImage: "xmark") }
            }
          }
        }
        #if os(macOS)
        .frame(width: 520, height: 500)
        #endif
        .task(id: id) {
          let access = beginAccess()
          defer { endAccess(access) }
          do {
            let result = try await Task.detached(priority: .userInitiated) { [source, id] in
              try source.read(id: id)
            }.value
            if !Task.isCancelled { details = result }
          } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
          }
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
