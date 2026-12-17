import Foundation

@main
struct VisionDatasetActivityGateTests {
  @MainActor
  static func main() throws {
    let gate = VisionDatasetActivityGate()
    func rejects(_ expected: VisionDatasetActivityGate.BusyError,
                 _ operation: () throws -> Void) {
      do {
        try operation()
        fatalError("Expected an activity conflict")
      } catch let error as VisionDatasetActivityGate.BusyError {
        precondition(String(describing: error) == String(describing: expected))
        precondition(!(error.errorDescription ?? "").isEmpty)
      } catch { fatalError("Unexpected error: \(error)") }
    }

    rejects(.renderer) { _ = try gate.beginImport(rendererIsIdle: false) }
    precondition(gate.canPrepareDataset)
    let importing = try gate.beginImport(rendererIsIdle: true)
    precondition(gate.isImporting && !gate.canPrepareDataset)
    rejects(.importing) { _ = try gate.beginImport(rendererIsIdle: true) }
    rejects(.importing) { _ = try gate.beginDatasetPreparation() }
    rejects(.importing) { try gate.checkRendererStart() }

    // A cancellation request or a stale completion must not release active work.
    gate.finishImport(UUID())
    rejects(.importing) { try gate.checkRendererStart() }
    gate.finishImport(importing)
    try gate.checkRendererStart()
    precondition(gate.canPrepareDataset)

    let preparing = try gate.beginDatasetPreparation()
    rejects(.preparing) { _ = try gate.beginImport(rendererIsIdle: true) }
    rejects(.preparing) { _ = try gate.beginDatasetPreparation() }
    gate.finishDatasetPreparation(UUID())
    precondition(gate.isPreparingDataset)
    // The owner of the preparation can start rendering, but imports stay blocked.
    try gate.checkRendererStart()
    gate.finishDatasetPreparation(preparing)
    precondition(gate.canPrepareDataset)

    let nextImport = try gate.beginImport(rendererIsIdle: true)
    gate.finishImport(importing)
    precondition(gate.isImporting)
    gate.finishImport(nextImport)
    precondition(gate.canPrepareDataset)

    func cancelledPreparation() throws {
      let id = try gate.beginDatasetPreparation()
      defer { gate.finishDatasetPreparation(id) }
      throw CancellationError()
    }
    do { try cancelledPreparation() }
    catch is CancellationError { }
    precondition(gate.canPrepareDataset)
    print("Vision activity gate passed: renderer/import exclusion, preparation, cancellation lifetime, stale completions")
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
