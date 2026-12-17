import SwiftUI
import XCTest
@testable import BorgVRTF2D
@testable import BorgVRTF2DEditor

final class TF2DEditHistoryTests: XCTestCase {
  @MainActor private final class Channel {
    var tf = TransferFunction2D([TF2DPrimitive(shape: .ellipse)])
    var binding: Binding<TransferFunction2D> {
      Binding(get: { self.tf }, set: { self.tf = $0 })
    }
  }

  @MainActor
  func testAcceptedSelectionRemainsEditableAndUndoable() async throws {
    let history = TF2DEditHistory()
    let channel = Channel()
    let start = channel.tf
    history.synchronize(start)
    let polygon = try XCTUnwrap(TF2DRegion.stroke([[0.2,0.2], [0.4,0.5], [0.6,0.2]], radius: 0.04))
    history.apply(start.primitives + [polygon], selecting: polygon.id, to: channel.binding)
    history.finish(channel.binding)
    let accepted = channel.tf
    XCTAssertEqual(history.selection, polygon.id)
    XCTAssertEqual(accepted.primitives.last?.shape, .polygon)
    var changed = polygon
    changed.vertices[0] = [0.4, 0.1]
    history.apply(start.primitives + [changed], selecting: changed.id, to: channel.binding)
    history.finish(channel.binding)
    XCTAssertNotEqual(channel.tf.pixels, accepted.pixels)
    history.undo(channel.binding)
    history.finish(channel.binding)
    XCTAssertEqual(channel.tf, accepted)
    history.undo(channel.binding)
    history.finish(channel.binding)
    XCTAssertEqual(channel.tf, start)
  }

  @MainActor
  func testPipetteBandAndCutoutsShareOneUndoStep() async throws {
    let history = TF2DEditHistory()
    let channel = Channel()
    let start = channel.tf
    history.synchronize(start)
    let band = try XCTUnwrap(TF2DRegion.stroke([[0.1, 0.3], [0.9, 0.3]], radius: 0.05))
    let cuts = TF2DRegion.cutouts([[0.3, 0.3], [0.7, 0.3]], radius: 0.05)
    XCTAssertEqual(cuts.count, 2)
    let additions = [band] + cuts
    let preview = TransferFunction2D(start.primitives, preview: additions)
    history.apply(start.primitives + additions, selecting: band.id, to: channel.binding)
    history.finish(channel.binding)
    XCTAssertTrue(channel.tf.pixels == preview.pixels)
    history.undo(channel.binding)
    history.finish(channel.binding)
    XCTAssertEqual(channel.tf, start)
    XCTAssertFalse(history.canUndo)
    history.redo(channel.binding)
    history.finish(channel.binding)
    XCTAssertEqual(channel.tf.primitives, start.primitives + additions)
    XCTAssertEqual(history.selection, band.id)
  }

  @MainActor
  func testOneStepPerDragEvenWhenIntermediateTablesHaveBeenPublished() async throws {
    let history = TF2DEditHistory()
    let channel = Channel()
    let start = channel.tf
    history.synchronize(start)
    var shape = start.primitives[0]
    history.editingChanged(true, in: start)
    for i in 1...40 {
      shape.center.x = Float(i) / 50
      history.apply([shape], selecting: shape.id, to: channel.binding)
      if i == 20 {
        for _ in 0..<300 where channel.tf.primitives != [shape] {
          try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(channel.tf.primitives, [shape])
        history.synchronize(channel.tf)
        XCTAssertFalse(history.canUndo)
      }
    }
    history.editingChanged(false, in: channel.tf)
    history.undo(channel.binding)
    XCTAssertEqual(history.primitives(in: channel.tf), start.primitives)
    XCTAssertFalse(history.canUndo)
    XCTAssertTrue(history.canRedo)
    history.redo(channel.binding)
    history.finish(channel.binding)
    XCTAssertEqual(channel.tf.primitives, [shape])
    XCTAssertEqual(history.selection, shape.id)
    XCTAssertFalse(history.canRedo)
    history.undo(channel.binding)
    history.finish(channel.binding)
    XCTAssertEqual(channel.tf, start)
    XCTAssertFalse(history.canUndo)
  }

  @MainActor
  func testNoOpDoesNotConsumeRedoAndNewEditStartsBranch() async {
    let history = TF2DEditHistory()
    let channel = Channel()
    let original = channel.tf.primitives[0]
    var changed = original
    changed.opacity = 0.1
    history.synchronize(channel.tf)
    history.apply([], selecting: nil, to: channel.binding)
    history.undo(channel.binding)
    XCTAssertEqual(history.selection, original.id)
    history.editingChanged(true, in: channel.tf)
    history.apply([changed], selecting: changed.id, to: channel.binding)
    history.apply([original], selecting: original.id, to: channel.binding)
    history.editingChanged(false, in: channel.tf)
    XCTAssertFalse(history.canUndo)
    XCTAssertTrue(history.canRedo)
    history.apply([changed], selecting: changed.id, to: channel.binding)
    XCTAssertFalse(history.canRedo)
    history.finish(channel.binding)
    XCTAssertEqual(channel.tf.primitives, [changed])
  }

  @MainActor
  func testChannelSwitchAndExternalReplacement() async {
    let channels = TF2DChannelHistories()
    let history = channels.history(for: 0)
    let channel = Channel()
    history.synchronize(channel.tf)
    history.apply([], selecting: nil, to: channel.binding)
    history.finish(channel.binding)
    XCTAssertFalse(channels.history(for: 1).canUndo)
    channels.history(for: 0).synchronize(channel.tf)
    XCTAssertTrue(history.canUndo)
    history.undo(channel.binding)
    let replacement = TransferFunction2D.initial
    channel.tf = replacement
    history.redo(channel.binding)
    history.finish(channel.binding)
    XCTAssertFalse(history.canUndo)
    XCTAssertFalse(history.canRedo)
    XCTAssertEqual(history.selection, replacement.primitives.first?.id)
    XCTAssertEqual(channel.tf.revision, replacement.revision)
  }

  @MainActor
  func testSeparateGesturesAndColorWells() async {
    let history = TF2DEditHistory()
    let channel = Channel()
    history.synchronize(channel.tf)
    var shape = channel.tf.primitives[0]
    for opacity: Float in [0.2, 0.5] {
      history.editingChanged(true, in: channel.tf)
      for offset: Float in [0.05, 0.01, 0] {
        shape.opacity = opacity + offset
        history.apply([shape], selecting: shape.id, to: channel.binding)
      }
      history.editingChanged(false, in: channel.tf)
    }
    let beforeColor = shape
    for red: Float in [0.2, 0.6, 0.8] {
      shape.color.x = red
      history.apply([shape], selecting: shape.id, to: channel.binding, colorKey: \.color)
    }
    let firstWell = shape
    shape.endColor.y = 0.1
    history.apply([shape], selecting: shape.id, to: channel.binding, colorKey: \.endColor)
    history.undo(channel.binding)
    XCTAssertEqual(history.primitives(in: channel.tf), [firstWell])
    history.undo(channel.binding)
    XCTAssertEqual(history.primitives(in: channel.tf), [beforeColor])
    history.undo(channel.binding)
    XCTAssertEqual(history.primitives(in: channel.tf).first?.opacity, 0.2)
    history.undo(channel.binding)
    XCTAssertFalse(history.canUndo)
    history.finish(channel.binding)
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
