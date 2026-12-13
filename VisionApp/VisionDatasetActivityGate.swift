import Foundation
import Observation

/// Serializes import work and dataset preparation across windows and automation.
@MainActor @Observable
final class VisionDatasetActivityGate {
  enum BusyError: LocalizedError {
    case renderer, importing, preparing

    var errorDescription: String? {
      switch self {
        case .renderer:
          String(localized: "Close the current dataset before importing another dataset.", table: "ImportMessages")
        case .importing:
          String(localized: "An import is still running. Wait until it finishes or cancellation completes.", table: "ImportMessages")
        case .preparing:
          String(localized: "A dataset is already being opened. Wait until it finishes.", table: "ImportMessages")
      }
    }
  }

  private var importID: UUID?
  private var preparationID: UUID?
  var isImporting: Bool { importID != nil }
  var isPreparingDataset: Bool { preparationID != nil }
  var canPrepareDataset: Bool { !isImporting && !isPreparingDataset }

  func beginImport(rendererIsIdle: Bool) throws -> UUID {
    guard !isImporting else { throw BusyError.importing }
    guard !isPreparingDataset else { throw BusyError.preparing }
    guard rendererIsIdle else { throw BusyError.renderer }
    let id = UUID()
    importID = id
    return id
  }

  func finishImport(_ id: UUID) {
    if importID == id { importID = nil }
  }

  func beginDatasetPreparation() throws -> UUID {
    guard !isImporting else { throw BusyError.importing }
    guard !isPreparingDataset else { throw BusyError.preparing }
    let id = UUID()
    preparationID = id
    return id
  }

  func finishDatasetPreparation(_ id: UUID) {
    if preparationID == id { preparationID = nil }
  }

  func checkRendererStart() throws {
    guard !isImporting else { throw BusyError.importing }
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
