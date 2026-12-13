import Combine
import Foundation
import simd

/// One local probe per volume. Neither the session snapshot nor its command history
/// ever contains a preview. The compositor only reads the immutable overlay below.
@MainActor
public final class TF2DProbe: ObservableObject {
  public typealias Sample = @MainActor (SIMD3<Float>, Int) async -> SIMD2<Float>?
  package enum Mode { case off, preview, eyedropper }
  package enum PickStatus { case idle, loading, background, unavailable }

  private final class RenderState: @unchecked Sendable {
    private struct Overlay {
      let channel: Int
      let revision: UInt64
      let isolated: Bool
      let table: TransferFunction2D
    }

    private static let empty = TransferFunction2D([])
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

    fileprivate func preview(_ tf: TransferFunction2D, channel: Int, center: SIMD2<Float>,
                             radius: Float, isolated: Bool) {
      let table = TransferFunction2D(previewOf: isolated ? Self.empty : tf, center: center, radius: radius)
      let value = Overlay(channel: channel, revision: tf.revision, isolated: isolated, table: table)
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
  @Published package var isolated = false
  private var pinned = false
  private var channel = 0
  private var sample: Sample?
  private var read: Task<Void, Never>?

  public nonisolated init() {}

  package func stop() {
    read?.cancel()
    read = nil
    sample = nil
    renderState.reset(picking: false)
    pinned = false
    if point != nil { point = nil }
    if status != .idle { status = .idle }
    if mode != .off { mode = .off }
  }

  package func activate(_ mode: Mode, channel: Int, sample: Sample? = nil) {
    stop()
    self.channel = channel
    self.sample = sample
    self.mode = mode
    renderState.reset(picking: mode == .eyedropper)
  }

  package func preview(at location: SIMD2<Float>?, in tf: TransferFunction2D, pin: Bool) {
    guard mode == .preview, pin || !pinned else { return }
    pinned = pin
    point = location.map { simd_clamp($0, .zero, SIMD2(repeating: 1)) }
    refresh(in: tf)
  }

  package func refresh(in tf: TransferFunction2D) {
    guard mode == .preview else { return }
    guard let point else { renderState.reset(picking: false); return }
    renderState.preview(tf, channel: channel, center: point, radius: radius, isolated: isolated)
  }

  package var ellipse: TF2DPrimitive? {
    guard let point else { return nil }
    return TF2DPrimitive(shape: .ellipse, center: point, size: SIMD2(repeating: 2 * radius),
                         color: SIMD3(0, 0.9, 1))
  }

  public func pick(at position: SIMD3<Float>?) {
    guard mode == .eyedropper else { return }
    read?.cancel()
    point = nil
    guard let position else { status = .background; return }
    guard let sample else { status = .unavailable; return }
    status = .loading
    read = Task { [weak self, channel] in
      let result = await sample(position, channel)
      guard !Task.isCancelled, let self else { return }
      point = result
      status = result == nil ? .unavailable : .idle
      read = nil
    }
  }
}
