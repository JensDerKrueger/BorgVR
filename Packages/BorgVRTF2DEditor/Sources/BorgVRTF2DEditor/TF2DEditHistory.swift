import BorgVRTF2D
import SwiftUI

/// The channel view is recreated on a channel switch. Its editing history lives
/// for the lifetime of the enclosing editor, without retaining any app bindings.
@MainActor
final class TF2DChannelHistories {
  private var channels: [Int: TF2DEditHistory] = [:]

  func history(for channel: Int) -> TF2DEditHistory {
    if let history = channels[channel] { return history }
    let history = TF2DEditHistory()
    channels[channel] = history
    return history
  }
}

@MainActor
@Observable
final class TF2DEditHistory {
  private struct Snapshot {
    let primitives: [TF2DPrimitive]
    let selection: UUID?
  }

  private let queue = TF2DBakeQueue()
  private var undoSteps: [Snapshot] = []
  private var redoSteps: [Snapshot] = []
  private var gestureStart: Snapshot?
  private var lastColorEdit: (id: UUID, key: WritableKeyPath<TF2DPrimitive, SIMD3<Float>>, time: ContinuousClock.Instant)?
  var selection: UUID?

  var canUndo: Bool { gestureStart == nil && !undoSteps.isEmpty }
  var canRedo: Bool { gestureStart == nil && !redoSteps.isEmpty }

  func primitives(in tf: TransferFunction2D) -> [TF2DPrimitive] {
    queue.baseRevision == tf.revision ? queue.draft ?? tf.primitives : tf.primitives
  }

  private func snapshot(_ tf: TransferFunction2D) -> Snapshot {
    Snapshot(primitives: primitives(in: tf), selection: selection)
  }

  /// A different revision came from outside this editor, e.g. through MCP.
  func synchronize(_ tf: TransferFunction2D) {
    guard queue.baseRevision != tf.revision else { return }
    queue.cancel()
    gestureStart = nil
    lastColorEdit = nil
    undoSteps.removeAll()
    redoSteps.removeAll()
    selection = tf.primitives.last?.id
  }

  func editingChanged(_ editing: Bool, in tf: TransferFunction2D) {
    if editing {
      lastColorEdit = nil
      if gestureStart == nil { gestureStart = snapshot(tf) }
    } else if let before = gestureStart {
      gestureStart = nil
      if before.primitives != primitives(in: tf) { remember(before) }
    }
  }

  private func remember(_ before: Snapshot) {
    undoSteps.append(before)
    if undoSteps.count > 100 { undoSteps.removeFirst() }
    redoSteps.removeAll()
  }

  func apply(_ shapes: [TF2DPrimitive], selecting id: UUID?, to function: Binding<TransferFunction2D>,
             colorKey: WritableKeyPath<TF2DPrimitive, SIMD3<Float>>? = nil) {
    let tf = function.wrappedValue
    if let revision = queue.baseRevision, revision != tf.revision { synchronize(tf); return }
    let before = snapshot(tf)
    guard before.primitives != shapes else { return }

    // ColorPicker has no editing-ended callback. Coalesce only a continuous
    // stream from the same color well; all other operations have exact boundaries.
    var mergeColor = false
    if let id, let colorKey {
      let now = ContinuousClock.now
      if let prior = lastColorEdit {
        mergeColor = prior.id == id && prior.key == colorKey && now - prior.time < .milliseconds(500)
      }
      lastColorEdit = (id, colorKey, now)
    } else {
      lastColorEdit = nil
    }
    if gestureStart == nil && !mergeColor { remember(before) }
    selection = id
    queue.submit(shapes, to: function)
  }

  func undo(_ function: Binding<TransferFunction2D>) {
    synchronize(function.wrappedValue)
    guard canUndo, let target = undoSteps.popLast() else { return }
    redoSteps.append(snapshot(function.wrappedValue))
    restore(target, to: function)
  }

  func redo(_ function: Binding<TransferFunction2D>) {
    synchronize(function.wrappedValue)
    guard canRedo, let target = redoSteps.popLast() else { return }
    undoSteps.append(snapshot(function.wrappedValue))
    restore(target, to: function)
  }

  private func restore(_ target: Snapshot, to function: Binding<TransferFunction2D>) {
    lastColorEdit = nil
    selection = target.selection
    // Never let a superseded bake publish an intermediate state after undo.
    queue.cancel()
    queue.submit(target.primitives, to: function)
  }

  func finish(_ function: Binding<TransferFunction2D>) {
    synchronize(function.wrappedValue)
    editingChanged(false, in: function.wrappedValue)
    lastColorEdit = nil
    queue.finish(function)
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
