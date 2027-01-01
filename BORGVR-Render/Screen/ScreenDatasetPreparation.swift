import Foundation
import Metal

/// Exclusive ownership transfers to the renderer after the worker has finished.
struct ScreenDatasetResources: @unchecked Sendable {
  let atlas: VolumeAtlas
  let hashTable: GPUHashtable
}

/// Data sources synchronize their own reads; TF copies belong only to this preparation.
struct ScreenDatasetPreparation: @unchecked Sendable {
  let dataset: BORGVRDatasetProtocol
  let device: MTLDevice
  let transferFunctions: [TransferFunction1D]
  let isoValue: Float
  let atlasSizeMB: Int
  let astcBlockSize: Int
  let initialBricks: Int
  let minimumHashTableSizeMB: Int
  let logger: LoggerBase?

  func prepare(progress: VolumeLoadingProgress? = nil) async throws -> ScreenDatasetResources {
    let worker = Task.detached(priority: .userInitiated) {
      try Task.checkCancellation()
      let atlas = try VolumeAtlas(device: device, maxMemory: atlasSizeMB * 1024 * 1024,
        borgData: dataset, transferFunctions: transferFunctions, isoValue: isoValue,
        astcBlockSize: astcBlockSize, startup: progress, logger: logger)
      try Task.checkCancellation()
      try? VolumeRenderResources.pageInInitialBricks(atlas: atlas, dataset: dataset,
        maximumCount: initialBricks, progress: progress)
      try Task.checkCancellation()
      let count = VolumeRenderResources.minimumHashTableElementCount(metadata: dataset.getMetadata(),
        representedMemoryMB: minimumHashTableSizeMB, minimumElementCount: 64)
      return ScreenDatasetResources(atlas: atlas,
        hashTable: GPUHashtable(minTableElementCount: count, device: device, logger: logger))
    }
    return try await withTaskCancellationHandler {
      try await worker.value
    } onCancel: { worker.cancel() }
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
