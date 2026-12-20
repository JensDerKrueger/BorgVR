import Foundation

// Only the header fields used by the list; no volume data or networking is needed.
struct BORGVRMetaData {
  var width: Int = 10
  var height: Int = 10
  var depth: Int = 10
  var voxelSpacingX: Float = 1
  var voxelSpacingY: Float = 1
  var voxelSpacingZ: Float = 1
  var componentCount = 1
  var bytesPerComponent = 1
  var brickSize = 32
}

private struct Entry: DatasetListEntry {
  var uniqueId: String { globalID ?? listID }
  var globalID: String? = nil
  let listID: String
  let description: String
  let listSource: DatasetListSource
  var listMetadata: DatasetListMetadata?
}

@main
struct DatasetListPresentationTests {
  @MainActor
  static func main() {
    let small = DatasetListMetadata(BORGVRMetaData(width: 100, height: 100, depth: 100,
      voxelSpacingX: 0.0001, voxelSpacingY: 0.0001, voxelSpacingZ: 0.0001))
    let large = DatasetListMetadata(BORGVRMetaData())
    let invalid = DatasetListMetadata(BORGVRMetaData(voxelSpacingX: .nan))
    precondition(invalid.physicalVolume == nil)
    precondition(DatasetListMetadata(BORGVRMetaData(voxelSpacingX: 0)).physicalVolume == nil)
    let entries = [
      Entry(listID: "small", description: "B", listSource: .local, listMetadata: small),
      Entry(listID: "unknown", description: "C", listSource: .remote(address: "server", port: 1234)),
      Entry(listID: "large", description: "A", listSource: .builtIn, listMetadata: large),
      Entry(listID: "invalid", description: "D", listSource: .remote(address: "server", port: 5678), listMetadata: invalid)
    ]
    let suite = "DatasetListTests-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let history = DatasetOpenHistory(defaults: defaults)
    for i in 0..<101 { history.record("older-\(i)") }
    precondition(history.openings.count == 100 && history.openings.last?.datasetID == "older-1")
    let now = Date(timeIntervalSince1970: 1234567890)
    history.record("small", at: now.addingTimeInterval(-86400))
    history.record("large")
    history.record("SMALL", at: now)
    let restored = DatasetOpenHistory(defaults: defaults)
    precondition(restored.openings == history.openings && restored.lastOpened("small") == now)
    let remoteCopy = Entry(globalID: "small", listID: "copy", description: "B", listSource: .remote(address: "a", port: 1))
    precondition(restored.recent([remoteCopy] + entries).map(\.listID) == ["small", "large"])
    restored.clear()
    precondition(DatasetOpenHistory(defaults: defaults).openings.isEmpty)
    func ids(_ sort: DatasetListSort, _ ascending: Bool) -> [String] {
      DatasetListPresentation.sections(entries, sort: sort, ascending: ascending, grouping: .none)
        .flatMap(\.entries).map(\.listID)
    }
    precondition(ids(.description, true) == ["large", "small", "unknown", "invalid"])
    precondition(ids(.description, false) == ["invalid", "unknown", "small", "large"])
    precondition(ids(.physicalVolume, true) == ["small", "large", "unknown", "invalid"])
    precondition(ids(.physicalVolume, false) == ["large", "small", "unknown", "invalid"])
    precondition(ids(.voxelCount, true) == ["large", "invalid", "small", "unknown"])
    precondition(ids(.voxelCount, false) == ["small", "large", "invalid", "unknown"])
    let remote = DatasetListMetadata(BORGVRMetaData(componentCount: 3, bytesPerComponent: 2, brickSize: 64))
    for sort in [DatasetListSort.channels, .bits, .brickSize, .rawBytes] {
      let section = DatasetListPresentation.sections([entries[1], entries[2]], sort: sort, ascending: false,
        grouping: .none, metadata: ["unknown": remote])
      precondition(section.first?.entries.first?.listID == "unknown")
    }
    for grouping in [DatasetListGrouping.channels, .bits, .brickSize, .dimensions] {
      let sections = DatasetListPresentation.sections(entries, sort: .description, ascending: true, grouping: grouping)
      precondition(sections.last?.id == "unknown" && sections.last?.entries.count == 1)
      let resolved = DatasetListPresentation.sections(entries, sort: .description, ascending: true,
        grouping: grouping, metadata: ["unknown": remote])
      precondition(resolved.count == 2 && !resolved.contains { $0.id == "unknown" })
    }

    let grouped = DatasetListPresentation.sections(entries, sort: .voxelCount, ascending: false, grouping: .source)
    precondition(grouped.count == 4, "Different server ports must not be merged")
    let remoteGroup = grouped.first { $0.id == "remote:server:1234" }
    precondition(remoteGroup?.title == "Remote - server:1234", "Remote group headings must include the source type and endpoint")
    precondition(Set(grouped.flatMap(\.entries).map(\.listID)) == Set(entries.map(\.listID)))
    precondition(grouped.allSatisfy { $0.title != nil })
    let multiple = [entries[0], Entry(listID: "local2", description: "E", listSource: .local, listMetadata: large)]
    let localGroup = DatasetListPresentation.sections(multiple, sort: .voxelCount, ascending: true, grouping: .source)
    precondition(localGroup.count == 1 && localGroup[0].entries.map(\.listID) == ["local2", "small"])
    let duplicates = [entries[0], Entry(globalID: "small", listID: "remote-copy", description: "B",
                                        listSource: .remote(address: "server", port: 1234))]
    for order in [duplicates, Array(duplicates.reversed())] {
      let local = DatasetListPresentation.localSources(order)
      precondition(local.count == 1 && local["small"]?.listID == "small" && local["small"]?.listMetadata == small)
    }
    precondition(DatasetListPresentation.sections(duplicates, sort: .description, ascending: true, grouping: .none)[0].entries.count == 2)
    let natural = [Entry(listID: "10", description: "Scan 10", listSource: .local),
                   Entry(listID: "2", description: "Scan 2", listSource: .local)]
    precondition(DatasetListPresentation.sections(natural, sort: .description, ascending: true, grouping: .none)[0].entries.map(\.listID) == ["2", "10"])
    precondition(entries.map(\.listID) == ["small", "unknown", "large", "invalid"], "Presentation must not reorder the underlying catalog")
    print("Dataset list sorting and source grouping tests passed")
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
