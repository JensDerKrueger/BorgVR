import SwiftUI

@MainActor
final class DatasetOpenHistory: ObservableObject {
  struct Opening: Codable, Equatable {
    let datasetID: String
    let date: Date
  }

  static let shared = DatasetOpenHistory()
  private let defaults: UserDefaults
  private let key = "datasetOpenHistory.v1"
  private let limit = 100
  @Published private(set) var openings: [Opening]

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    let saved = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Opening].self, from: $0) }
    openings = Array((saved ?? []).prefix(limit))
  }

  // Keep repeated openings for time-based queries; only the UI collapses them.
  func record(_ id: String, at date: Date = Date()) {
    guard !id.isEmpty else { return }
    openings = [Opening(datasetID: id, date: date)] + openings.prefix(limit - 1)
    if let data = try? JSONEncoder().encode(openings) { defaults.set(data, forKey: key) }
  }

  func clear() {
    openings = []
    defaults.removeObject(forKey: key)
  }

  func lastOpened(_ id: String) -> Date? {
    openings.first { $0.datasetID.caseInsensitiveCompare(id) == .orderedSame }?.date
  }

  func recent<Entry: DatasetListEntry>(_ entries: [Entry]) -> [Entry] {
    var available: [String: Entry] = [:]
    for entry in entries {
      let key = entry.uniqueId.lowercased()
      if let other = available[key] {
        switch (other.listSource, entry.listSource) {
          case (.remote, .local), (.remote, .builtIn), (.builtIn, .local): break
          default: continue
        }
      }
      available[key] = entry
    }
    return openings.compactMap { available.removeValue(forKey: $0.datasetID.lowercased()) }
  }
}

struct DatasetListMetadata: Equatable, Sendable {
  let voxelCount: Double
  let physicalVolume: Double?
  let dimensions: SIMD3<Int>
  let channels: Int
  let bits: Int
  let brickSize: Int
  var rawBytes: Double { voxelCount * Double(channels) * Double(bits / 8) }

  init(_ metadata: BORGVRMetaData) {
    self.init(dimensions: SIMD3(metadata.width, metadata.height, metadata.depth),
      voxelSpacing: SIMD3(metadata.voxelSpacingX, metadata.voxelSpacingY, metadata.voxelSpacingZ),
      channels: metadata.componentCount, bytesPerComponent: metadata.bytesPerComponent, brickSize: metadata.brickSize)
  }

  init(dimensions: SIMD3<Int>, voxelSpacing: SIMD3<Float>, channels: Int, bytesPerComponent: Int, brickSize: Int) {
    self.dimensions = dimensions
    self.channels = channels
    bits = bytesPerComponent * 8
    self.brickSize = brickSize
    voxelCount = Double(dimensions.x) * Double(dimensions.y) * Double(dimensions.z)
    let spacing = [voxelSpacing.x, voxelSpacing.y, voxelSpacing.z]
    let volume = voxelCount * spacing.reduce(1) { $0 * Double($1) }
    physicalVolume = spacing.allSatisfy { $0.isFinite && $0 > 0 } && volume.isFinite && volume > 0
      ? volume : nil
  }
}

enum DatasetListSource {
  case local, builtIn
  case remote(address: String, port: Int)

  var identifier: String {
    switch self {
      case .local: return "local"
      case .builtIn: return "builtIn"
      case let .remote(address, port): return "remote:\(address.lowercased()):\(port)"
    }
  }

  var title: String {
    switch self {
      case .local: return String(localized: "Local")
      case .builtIn: return String(localized: "Built-in")
      case let .remote(address, port): return "\(String(localized: "Remote")) - \(address):\(port)"
    }
  }
}

protocol DatasetListEntry {
  var uniqueId: String { get }
  var description: String { get }
  var listID: String { get }
  var listSource: DatasetListSource { get }
  var listMetadata: DatasetListMetadata? { get }
}

enum DatasetListSort: String, CaseIterable, Identifiable {
  case description, physicalVolume, voxelCount, rawBytes, channels, bits, brickSize
  var id: String { rawValue }
  var title: String {
    switch self {
      case .description: return String(localized: "Description")
      case .physicalVolume: return String(localized: "Physical volume")
      case .voxelCount: return String(localized: "Voxel count")
      case .rawBytes: return String(localized: "Uncompressed size")
      case .channels: return String(localized: "Channel count")
      case .bits: return String(localized: "Bits per component")
      case .brickSize: return String(localized: "Brick size")
    }
  }

  func label(_ data: DatasetListMetadata?) -> String? {
    guard let data, let value = value(data) else { return nil }
    switch self {
      case .description: return nil
      case .physicalVolume: return (value * 1e6).formatted(.number.precision(.significantDigits(1...4))) + " cm³"
      case .voxelCount: return value.formatted()
      case .rawBytes:
        return ByteCountFormatter.string(fromByteCount: Int64(exactly: value) ?? .max, countStyle: .file)
      case .channels: return data.channelLabel
      case .bits: return "\(data.bits) bit"
      case .brickSize: return "\(data.brickSize)³"
    }
  }

  func value(_ data: DatasetListMetadata?) -> Double? {
    guard let data else { return nil }
    switch self {
      case .description: return nil
      case .physicalVolume: return data.physicalVolume
      case .voxelCount: return data.voxelCount
      case .rawBytes: return data.rawBytes
      case .channels: return Double(data.channels)
      case .bits: return Double(data.bits)
      case .brickSize: return Double(data.brickSize)
    }
  }
}

enum DatasetListGrouping: String, CaseIterable, Identifiable {
  case none, source, dimensions, channels, bits, brickSize
  var needsMetadata: Bool { self != .none && self != .source }
  var id: String { rawValue }
  var title: String {
    switch self {
      case .none: return String(localized: "No grouping")
      case .source: return String(localized: "Data source")
      case .dimensions: return String(localized: "Dimensions")
      case .channels: return DatasetListSort.channels.title
      case .bits: return DatasetListSort.bits.title
      case .brickSize: return DatasetListSort.brickSize.title
    }
  }
}

struct DatasetListSection<Entry: DatasetListEntry>: Identifiable {
  let id: String
  let title: String?
  var entries: [Entry]
}

enum DatasetListPresentation {
  // Keep the individual source rows, but resolve their metadata by global dataset ID.
  static func localSources<Entry: DatasetListEntry>(_ entries: [Entry]) -> [String: Entry] {
    var sources: [String: Entry] = [:]
    for entry in entries {
      switch entry.listSource {
        case .local: sources[entry.uniqueId] = entry
        case .builtIn: if sources[entry.uniqueId] == nil { sources[entry.uniqueId] = entry }
        case .remote: continue
      }
    }
    return sources
  }

  static func sections<Entry: DatasetListEntry>(
    _ entries: [Entry], sort: DatasetListSort, ascending: Bool, grouping: DatasetListGrouping,
    metadata: [String: DatasetListMetadata] = [:]
  ) -> [DatasetListSection<Entry>] {
    let sorted = entries.sorted { left, right in
      if sort != .description {
        let a = sort.value(left.listMetadata ?? metadata[left.uniqueId])
        let b = sort.value(right.listMetadata ?? metadata[right.uniqueId])
        if a == nil, b != nil { return false }
        if b == nil, a != nil { return true }
        if let a, let b, a != b { return ascending ? a < b : a > b }
      }
      let byName = left.description.localizedStandardCompare(right.description)
      if byName != .orderedSame {
        return sort == .description && !ascending ? byName == .orderedDescending : byName == .orderedAscending
      }
      return left.listID < right.listID
    }
    guard grouping != .none else {
      return [DatasetListSection(id: "all", title: nil, entries: sorted)]
    }
    var groups: [String: DatasetListSection<Entry>] = [:]
    for entry in sorted {
      let group = group(for: entry, grouping: grouping, data: entry.listMetadata ?? metadata[entry.uniqueId])
      if groups[group.id] == nil {
        groups[group.id] = DatasetListSection(id: group.id, title: group.title, entries: [])
      }
      groups[group.id]?.entries.append(entry)
    }
    return groups.values.sorted {
      if $0.id == "unknown" || $1.id == "unknown" { return $0.id != "unknown" }
      return ($0.title ?? "").localizedStandardCompare($1.title ?? "") == .orderedAscending
    }
  }

  private static func group<Entry: DatasetListEntry>(
    for entry: Entry, grouping: DatasetListGrouping, data: DatasetListMetadata?
  ) -> (id: String, title: String) {
    if grouping == .source { return (entry.listSource.identifier, entry.listSource.title) }
    guard let data else { return ("unknown", String(localized: "Metadata unavailable")) }
    let title: String
    switch grouping {
      case .dimensions: title = "\(data.dimensions.x) × \(data.dimensions.y) × \(data.dimensions.z)"
      case .channels: title = data.channelLabel
      case .bits: title = "\(data.bits) bit"
      case .brickSize: title = "\(grouping.title): \(data.brickSize)³"
      case .source, .none: return ("all", "")
    }
    return ("\(grouping.rawValue):\(title)", title)
  }
}

private extension DatasetListMetadata {
  var channelLabel: String {
    channels == 1 ? String(localized: "1 channel") :
      String(format: String(localized: "metadata_channel_count_format"), channels)
  }
}

struct DatasetListSectionHeader: View {
  let title: String

  var body: some View {
    Text(title)
      .font(.title3.weight(.semibold))
      .foregroundStyle(Color.accentColor)
      .textCase(nil)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .background(Color.accentColor.opacity(0.14))
      .background(.background)
      .overlay(alignment: .leading) {
        Rectangle().fill(Color.accentColor).frame(width: 4)
      }
      .accessibilityAddTraits(.isHeader)
  }
}

struct DatasetListControls: View {
  @Binding var sort: DatasetListSort
  @Binding var ascending: Bool
  @Binding var grouping: DatasetListGrouping
  @Binding var recentOnly: Bool
  @ObservedObject private var history = DatasetOpenHistory.shared
  @State private var confirmClear = false

  var body: some View {
    HStack {
      Toggle(isOn: $recentOnly) {
        Label("Recently opened", systemImage: "clock.arrow.circlepath")
      }
      .toggleStyle(.button)
      .labelStyle(.iconOnly)
      .help("Recently opened")
      .disabled(!recentOnly && history.openings.isEmpty)
      if recentOnly {
        Text("Recently opened").font(.headline)
        Spacer()
        Button {
          confirmClear = true
        } label: {
          Label("Clear history", systemImage: "trash")
        }
        .labelStyle(.iconOnly)
        .help("Clear history")
        .confirmationDialog("Clear history", isPresented: $confirmClear, titleVisibility: .visible) {
          Button("Clear history", role: .destructive) {
            recentOnly = false
            history.clear()
          }
        }
      } else {
        listOptions
      }
    }
    .padding(.horizontal)
    .padding(.vertical, 10)
  }

  private var listOptions: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 18) {
        sortPicker
        directionPicker
        groupingPicker
      }
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          sortPicker
          Spacer(minLength: 8)
          directionPicker
        }
        groupingPicker
      }
      VStack(alignment: .leading, spacing: 8) {
        sortPicker
        directionPicker
        groupingPicker
      }
    }
    .pickerStyle(.menu)
  }

  private var sortPicker: some View {
    Picker("Sort by", selection: $sort) {
      ForEach(DatasetListSort.allCases) { Text($0.title).tag($0) }
    }
  }

  private var directionPicker: some View {
    Picker("Sort direction", selection: $ascending) {
      Text("Ascending").tag(true)
      Text("Descending").tag(false)
    }
    .labelsHidden()
    .accessibilityLabel("Sort direction")
  }

  private var groupingPicker: some View {
    Picker("Group by", selection: $grouping) {
      ForEach(DatasetListGrouping.allCases) { Text($0.title).tag($0) }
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
