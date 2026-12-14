import BorgVRTF1DEditor
import BorgVRTF2D
import SwiftUI

/// The host supplies the active channel and its native 1D file decoder.
public struct TF1DFillSource {
  let samples: [SIMD4<UInt8>]
  let load: (URL) throws -> [SIMD4<UInt8>]

  public init(samples: [SIMD4<UInt8>], load: @escaping (URL) throws -> [SIMD4<UInt8>]) {
    self.samples = samples
    self.load = load
  }
}

struct TF2DFillEditor: View {
  let shape: TF2DPrimitive
  let counts: [UInt64]?
  let channel: Int
  @Binding var samples: [SIMD4<UInt8>]
  let editingChanged: (Bool) -> Void
  @State private var histogram = TransferFunctionHistogram()

  // Painting changes the samples, not the footprint or projection direction.
  private struct Projection: Equatable {
    let shape: TF2DPrimitive
    let counts: [UInt64]?
    let channel: Int
  }

  private var projection: Projection {
    var mask = shape
    mask.curve?.samples = []
    mask.opacity = 1
    mask.softness = 0
    return Projection(shape: mask, counts: counts, channel: channel)
  }

  var body: some View {
    let input = projection
    EmbeddedTF1DEditor(samples: $samples, histogram: histogram, editingChanged: editingChanged)
      .task(id: input) {
        guard input.counts != nil else { histogram = .init(); return }
        // Debounce geometry changes during a drag, not the interactive curve.
        do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
        let bins = await Task.detached(priority: .userInitiated) {
          TransferFunction2D.fillHistogram(input.counts, channel: input.channel, shape: input.shape)
        }.value
        if !Task.isCancelled { histogram = TransferFunctionHistogram(counts: bins) }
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
