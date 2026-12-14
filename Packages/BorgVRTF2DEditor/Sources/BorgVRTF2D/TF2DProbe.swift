import Combine
import Foundation
import simd

/// One local probe per volume. Neither the session snapshot nor its command history
/// ever contains a preview. The compositor only reads the immutable overlay below.
@MainActor
public final class TF2DProbe: ObservableObject {
  public typealias Sample = @MainActor (SIMD3<Float>, Int) async -> SIMD2<Float>?
  package enum Mode { case off, preview, eyedropper, wand, arc }
  package enum PickStatus { case idle, loading, background, unavailable }

  private final class RenderState: @unchecked Sendable {
    private struct Overlay {
      let channel: Int
      let revision: UInt64
      let isolated: Bool
      let table: TransferFunction2D
    }

    static let empty = TransferFunction2D([])
    private let lock = NSLock()
    private var overlay: Overlay?
    private var picking = false

    var isPicking: Bool { lock.withLock { picking } }

    fileprivate func reset(picking: Bool) {
      lock.withLock {
        self.picking = picking
        overlay = nil
      }
    }

    func publish(_ table: TransferFunction2D, revision: UInt64, channel: Int, isolated: Bool) {
      let value = Overlay(channel: channel, revision: revision, isolated: isolated, table: table)
      lock.withLock { overlay = value }
    }

    func apply(to tables: inout [TransferFunction2D]) {
      guard let overlay = lock.withLock({ overlay }), tables.indices.contains(overlay.channel),
            tables[overlay.channel].revision == overlay.revision else { return }
      if overlay.isolated {
        for i in tables.indices where i != overlay.channel { tables[i] = Self.empty }
      }
      tables[overlay.channel] = overlay.table
    }
  }

  nonisolated private let renderState = RenderState()
  public nonisolated var isPicking: Bool { renderState.isPicking }

  public nonisolated func apply(to tables: inout [TransferFunction2D]) {
    renderState.apply(to: &tables)
  }

  @Published package private(set) var mode: Mode = .off
  @Published package private(set) var point: SIMD2<Float>?
  @Published package private(set) var status: PickStatus = .idle
  @Published package var radius: Float = 0.035
  @Published package var thickness: Float = 5 / 255
  @Published package private(set) var region: TF2DPrimitive?
  package var arc: TF2DPrimitive? { mode == .arc ? region : nil }
  @Published package private(set) var fitting = false
  @Published package private(set) var samples: [SIMD2<Float>] = []
  @Published package var erasingSamples = false
  @Published package var tolerance: Float = 0.45
  @Published package var isolated = false
  private var pinned = false
  private var channel = 0
  private var sample: Sample?
  private var read: Task<Void, Never>?
  private var positions: [(position: SIMD3<Float>, erase: Bool)] = []
  private var lastPosition: SIMD3<Float>?
  private var sampleBase: TransferFunction2D?
  private var wand: TF2DRegion.Wand?
  private var finder: TF2DArcFinder?
  private var anchor: SIMD2<Float>?
  private var search: Task<Void, Never>?
  private var pending: TransferFunction2D?
  private var accept: ((TF2DPrimitive) -> Void)?

  public nonisolated init() {}

  package func clearSelection() {
    clearSearch()
    read?.cancel()
    read = nil
    positions.removeAll()
    lastPosition = nil
    if !samples.isEmpty { samples = [] }
    if erasingSamples { erasingSamples = false }
    renderState.reset(picking: mode == .eyedropper)
    pinned = false
    if point != nil { point = nil }
    if status != .idle { status = .idle }
  }

  package func stop() {
    clearSelection()
    finder = nil
    wand = nil
    sample = nil
    sampleBase = nil
    renderState.reset(picking: false)
    if mode != .off { mode = .off }
  }

  package func activate(_ mode: Mode, channel: Int, histogram: [UInt64]? = nil,
                        function: TransferFunction2D? = nil, sample: Sample? = nil) {
    stop()
    if mode == .arc {
      guard let histogram, let finder = TF2DArcFinder(counts: histogram, channel: channel) else { return }
      self.finder = finder
    }
    if mode == .wand {
      guard let histogram, let wand = TF2DRegion.Wand(counts: histogram, channel: channel) else { return }
      self.wand = wand
    }
    sampleBase = mode == .eyedropper ? function : nil
    self.channel = channel
    self.sample = sample
    self.mode = mode
    renderState.reset(picking: mode == .eyedropper)
  }

  package func preview(at location: SIMD2<Float>?, in tf: TransferFunction2D, pin: Bool) {
    guard mode == .preview || mode == .arc || mode == .wand, pin || !pinned else { return }
    pinned = pin && location != nil
    let target = location.map { simd_clamp($0, .zero, SIMD2(repeating: 1)) }
    if mode == .arc || mode == .wand {
      if target == anchor { return }
      anchor = target
      accept = nil
    } else {
      point = target
    }
    refresh(in: tf)
  }

  package func acceptArc(_ commit: @escaping (TF2DPrimitive) -> Void) {
    guard mode == .arc, anchor != nil else { return }
    if search != nil {
      pinned = true
      accept = commit
    } else if let arc {
      commit(arc)
    } else {
      pinned = false
    }
  }

  package func refresh(in tf: TransferFunction2D) {
    if mode == .eyedropper {
      sampleBase = tf
      if samples.isEmpty {
        clearSearch()
        renderState.reset(picking: true)
      } else {
        scheduleSearch(in: tf)
      }
      return
    }
    if mode == .arc || mode == .wand {
      guard anchor != nil else {
        clearSearch()
        point = nil
        renderState.reset(picking: false)
        return
      }
      scheduleSearch(in: tf)
      return
    }
    guard mode == .preview else { return }
    guard let ellipse else { renderState.reset(picking: false); return }
    let table = TransferFunction2D(previewOf: isolated ? RenderState.empty : tf, region: ellipse)
    renderState.publish(table, revision: tf.revision, channel: channel, isolated: isolated)
  }

  private func clearSearch() {
    search?.cancel()
    search = nil
    pending = nil
    accept = nil
    anchor = nil
    if fitting { fitting = false }
    if region != nil { region = nil }
  }

  /// One fit in flight, plus the latest input. Preview and commit use the same polygon.
  private func scheduleSearch(in tf: TransferFunction2D) {
    pending = tf
    guard search == nil else { return }
    fitting = true
    search = Task { @MainActor [self] in
      guard !Task.isCancelled else { return }
      while let base = pending {
        pending = nil
        let target = anchor
        let picking = mode == .eyedropper, solo = isolated && !picking
        let worker = Task.detached(priority: .userInitiated) { [finder, wand, thickness, tolerance, samples, radius] in
          let shape: TF2DPrimitive?
          if let target, let finder {
            shape = finder.fit(through: target, thickness: thickness)
          } else if let target, let wand {
            shape = wand.select(at: target, tolerance: tolerance)
          } else {
            shape = TF2DRegion.stroke(samples, radius: radius)
          }
          let table = shape.map {
            TransferFunction2D(previewOf: solo ? RenderState.empty : base, region: $0, preserveOpacity: picking)
          }
          return (shape, table)
        }
        let (shape, table) = await withTaskCancellationHandler {
          await worker.value
        } onCancel: { worker.cancel() }
        guard !Task.isCancelled else { return }
        if let pending, accept != nil || (!picking && solo != isolated) || pending.revision != base.revision {
          continue
        }
        if !picking { point = target }
        region = shape
        if let table {
          renderState.publish(table, revision: base.revision, channel: channel, isolated: solo)
        } else {
          renderState.reset(picking: picking)
        }
      }
      search = nil
      fitting = false
      if let commit = accept {
        accept = nil
        pinned = false
        if let arc { commit(arc) }
      }
    }
  }

  package var ellipse: TF2DPrimitive? {
    guard let point else { return nil }
    let diameter = mode == .arc ? arc?.thickness ?? thickness : 2 * radius
    return TF2DPrimitive(shape: .ellipse, center: point, size: SIMD2(repeating: diameter),
                         color: SIMD3(0, 0.9, 1))
  }

  /// Keep reads in stroke order. If a streamed brick is slow, thin out only
  /// queued intermediate positions rather than cancelling every previous hit.
  public func pick(at position: SIMD3<Float>?, continuing: Bool = false) {
    guard mode == .eyedropper else { return }
    guard let position else {
      lastPosition = nil
      if read == nil && !continuing { point = nil; status = .background }
      return
    }
    guard let sample else { status = .unavailable; return }
    if continuing, let lastPosition, distance_squared(position, lastPosition) < 0.000001 { return }
    lastPosition = position
    if positions.count >= 48 {
      positions = stride(from: 0, to: positions.count, by: 2).map { positions[$0] }
    }
    positions.append((position, erasingSamples))
    guard read == nil else { return }
    status = .loading
    read = Task { @MainActor [self, channel] in
      while !Task.isCancelled, !positions.isEmpty {
        let input = positions.removeFirst()
        let result = await sample(input.position, channel)
        guard !Task.isCancelled else { return }
        guard let result, (0...1).contains(result.x), (0...1).contains(result.y) else {
          if positions.isEmpty { status = .unavailable }
          continue
        }
        point = result
        if input.erase {
          samples.removeAll { distance_squared($0, result) <= radius * radius }
        } else if !samples.contains(result) {
          samples.append(result)
        } else { continue }
        if let sampleBase { refresh(in: sampleBase) }
      }
      guard !Task.isCancelled else { return }
      if status == .loading { status = .idle }
      read = nil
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
