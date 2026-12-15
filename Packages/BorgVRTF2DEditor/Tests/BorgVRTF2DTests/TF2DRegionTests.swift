import XCTest
import simd
@testable import BorgVRTF2D

final class TF2DRegionTests: XCTestCase {
  private func point(_ x: Int, _ y: Int) -> SIMD2<Float> { SIMD2(Float(x), Float(y)) / 255 }

  private func contains(_ shape: TF2DPrimitive, _ x: Int, _ y: Int) -> Bool {
    shape.inset(shape.local(point(x, y))) >= 0
  }

  func testWandFollowsOnlyConnectedDensityAndRespectsChannel() throws {
    var counts = [UInt64](repeating: 0, count: 2 * 65536)
    for y in 40...70 {
      for x in 10...80 {
        counts[65536 + y*256+x] = x < 36 || x > 54 ? 1000 : 2
      }
      for x in 82...110 { counts[65536 + y*256+x] = 1000 }
    }
    let seed = point(20, 50)
    XCTAssertNil(TF2DRegion.Wand(counts: counts, channel: 2))
    XCTAssertNil(TF2DRegion.Wand(counts: counts, channel: 0)?.select(at: seed, tolerance: 1))
    let wand = try XCTUnwrap(TF2DRegion.Wand(counts: counts, channel: 1))
    XCTAssertNil(wand.select(at: point(81, 50), tolerance: 1))
    let narrow = try XCTUnwrap(wand.select(at: seed, tolerance: 0.3))
    XCTAssertTrue(contains(narrow, 20, 50))
    XCTAssertFalse(contains(narrow, 60, 50))
    let wide = try XCTUnwrap(wand.select(at: seed, tolerance: 1))
    XCTAssertTrue(contains(wide, 60, 50))
    XCTAssertFalse(contains(wide, 92, 50))
    XCTAssertEqual(wide.shape, .polygon)
  }

  func testWandKeepsConcavityAndWorksAtBoundaries() throws {
    var counts = [UInt64](repeating: 0, count: 65536)
    for y in 0...80 {
      for x in 0...(y < 15 ? 80 : 15) { counts[y*256+x] = 30 }
    }
    counts[65535] = 1
    let wand = try XCTUnwrap(TF2DRegion.Wand(counts: counts, channel: 0))
    let l = try XCTUnwrap(wand.select(at: .zero, tolerance: 1))
    XCTAssertTrue(contains(l, 0, 0))
    XCTAssertTrue(contains(l, 5, 65))
    XCTAssertTrue(contains(l, 70, 5))
    XCTAssertFalse(contains(l, 40, 40))
    let bin = try XCTUnwrap(wand.select(at: [1,1], tolerance: 0.5))
    XCTAssertTrue(contains(bin, 255, 255))
    XCTAssertTrue(bin.valid)
    XCTAssertGreaterThan(TransferFunction2D([bin]).pixels[65535].w, 0)
  }

  func testNoisyContourFitsEditableBudgetAndRoundTrips() throws {
    var counts = [UInt64](repeating: 0, count: 65536)
    for x in 0..<256 {
      for y in 0...(x % 2 == 0 ? 50 : 63) { counts[y*256+x] = 1 }
    }
    let wand = try XCTUnwrap(TF2DRegion.Wand(counts: counts, channel: 0))
    var shape = try XCTUnwrap(wand.select(at: .zero, tolerance: 1))
    XCTAssertTrue(TF2DPrimitive.vertexCount.contains(shape.vertices.count))
    XCTAssertTrue(contains(shape, 128, 22))
    shape.vertices[0] = [0.2, 0.4]
    let tf = try TransferFunction2D(validating: [shape])
    let copy = try TransferFunction2D(data: tf.encoded())
    XCTAssertEqual(copy, tf)
    XCTAssertEqual(copy.pixels, tf.pixels)
  }

  func testStrokeEnvelopePreservesCurvedBandAlongBothAxes() throws {
    let band = (15...145).map { x in point(x, 100 - (x-80)*(x-80)/60) }
    for vertical in [true, false] {
      let samples = band.map { vertical ? SIMD2($0.y, $0.x) : $0 }
      let shape = try XCTUnwrap(TF2DRegion.stroke(samples, radius: 3 / 255))
      XCTAssertTrue(shape.valid)
      XCTAssertEqual(shape.shape, .polygon)
      let missed = samples.filter { shape.inset(shape.local($0)) <= 0 }
      XCTAssertTrue(missed.isEmpty, "Missed \(missed.count) of \(samples.count) stroke samples")
      XCTAssertFalse(contains(shape, 55, 55))
      let reverse = try XCTUnwrap(TF2DRegion.stroke(samples.reversed(), radius: 3 / 255))
      XCTAssertEqual(shape.vertices, reverse.vertices)
    }
  }

  @MainActor private func settle(_ probe: TF2DProbe) async throws {
    for _ in 0..<500 where probe.fitting || probe.status == .loading {
      try await Task.sleep(nanoseconds: 5_000_000)
    }
    XCTAssertFalse(probe.fitting)
    XCTAssertNotEqual(probe.status, .loading)
  }

  func testSpatialTipUsesTheRenderedVolumeTransform() throws {
    // Rotate by 90 degrees, scale each axis differently and move the center.
    let matrix = simd_float4x4([0, 2, 0, 0], [-4, 0, 0, 0], [0, 0, 0.5, 0], [1, 2, -3, 1])
    let hand: SIMD3<Float> = [2, 2.5, -2.875]
    let position: SIMD3<Float> = [0.75, 0.25, 0.75]
    let direct = try XCTUnwrap(TF2DProbe.SpatialTip(pinch: hand, worldFromVolume: matrix))
    XCTAssertEqual(direct.samplePosition, position)
    XCTAssertEqual(direct.worldPosition, hand)
    let projected = try XCTUnwrap(TF2DProbe.SpatialTip(projected: position, worldFromVolume: matrix))
    XCTAssertEqual(projected.samplePosition, position)
    XCTAssertEqual(projected.worldPosition, hand)
    let outside = try XCTUnwrap(TF2DProbe.SpatialTip(pinch: .zero, worldFromVolume: matrix))
    XCTAssertEqual(outside.worldPosition, .zero)
    XCTAssertNil(outside.samplePosition)
    XCTAssertNil(TF2DProbe.SpatialTip(projected: [0, 1.1, 0], worldFromVolume: matrix))
  }

  @MainActor
  func testProjectedHoverOnlySamplesTheSurfaceDuringPinch() async throws {
    let probe = TF2DProbe()
    let matrix = matrix_identity_float4x4
    let left: SIMD3<Float> = [-0.25, 0, 0]
    let right: SIMD3<Float> = [0.25, 0, 0]
    var reads: [SIMD3<Float>] = []
    XCTAssertNil(probe.updateFingertips(left: left, right: right, worldFromVolume: matrix))
    probe.activate(.eyedropper, channel: 0, function: TransferFunction2D([])) { position, _ in
      reads.append(position)
      return SIMD2(position.x, position.z)
    }
    guard case .hover(.projected, let l, let r)? = probe.updateFingertips(
      left: left, right: right, worldFromVolume: matrix
    ) else { return XCTFail("Both tracked hands should have a preview") }
    XCTAssertEqual(l?.worldPosition, left)
    XCTAssertEqual(r?.worldPosition, right)
    XCTAssertEqual(probe.fingertip(hand: nil, near: left)?.hand, .left)
    XCTAssertNil(probe.spatialTip)
    let surface = try XCTUnwrap(TF2DProbe.SpatialTip(projected: [0.5, 0.25, 0.75], worldFromVolume: matrix))
    probe.pickSpatial(surface, mode: .projected, hand: .left, continuing: false)
    guard case .sampling(let active, true)? = probe.updateFingertips(
      left: left, right: right, worldFromVolume: matrix
    ) else { return XCTFail("The projected tip should replace both previews") }
    XCTAssertEqual(active.worldPosition, surface.worldPosition)
    probe.endSpatialPick()
    guard case .hover(.projected, nil, let remaining)? = probe.updateFingertips(
      left: nil, right: right, worldFromVolume: matrix
    ) else { return XCTFail("Releasing should restore the tracked fingertip") }
    XCTAssertEqual(remaining?.worldPosition, right)
    try await settle(probe)
    XCTAssertEqual(reads, [[0.5, 0.25, 0.75]])
    XCTAssertEqual(probe.exclusions, [[0.5, 0.75]])
    XCTAssertTrue(probe.erasingPoint)
    XCTAssertFalse(probe.erasingSamples)
  }

  @MainActor
  func testDirectHoverDoesNotPaintAndKeepsThePinchingHand() async throws {
    let probe = TF2DProbe()
    let matrix = matrix_identity_float4x4
    let left: SIMD3<Float> = [-0.25, 0, 0.125]
    let right: SIMD3<Float> = [0.25, 0, -0.125]
    var reads: [SIMD3<Float>] = []
    probe.spatialMode = .direct
    probe.activate(.eyedropper, channel: 0, function: TransferFunction2D([])) { position, _ in
      reads.append(position)
      return SIMD2(position.x, position.z)
    }
    for i in 0...10 {
      let hand = left + SIMD3<Float>(0, 0, Float(10 - i) / 10)
      guard case .hover(.direct, let l, _)? = probe.updateFingertips(
        left: hand, right: right, worldFromVolume: matrix
      ) else { return XCTFail("The fingertip should be visible even outside the volume") }
      XCTAssertEqual(l?.worldPosition, hand)
    }
    try await settle(probe)
    XCTAssertTrue(reads.isEmpty)
    XCTAssertTrue(probe.samples.isEmpty)
    XCTAssertTrue(probe.exclusions.isEmpty)
    XCTAssertEqual(probe.status, .idle)
    XCTAssertNil(probe.fingertip(hand: nil, near: .zero))
    XCTAssertEqual(probe.fingertip(hand: nil, near: right)?.hand, .right)
    let pinch = try XCTUnwrap(probe.fingertip(hand: .left, near: right))
    XCTAssertEqual(pinch.tip.worldPosition, left)
    probe.pickSpatial(pinch.tip, mode: .direct, hand: pinch.hand, continuing: false)
    _ = probe.updateFingertips(left: nil, right: left, worldFromVolume: matrix)
    XCTAssertNil(probe.fingertip(hand: pinch.hand, near: left))
    probe.endSpatialPick()
    XCTAssertNil(probe.updateFingertips(left: nil, right: nil, worldFromVolume: matrix))
    try await settle(probe)
    XCTAssertEqual(reads, [[0.25, 0.5, 0.625]])
    XCTAssertEqual(probe.exclusions, [[0.25, 0.625]])
    probe.stop()
    XCTAssertNil(probe.updateFingertips(left: left, right: right, worldFromVolume: matrix))
  }

  @MainActor
  func testPinchHandDeterminesEachQueuedOperationAndPreservesManualChoice() async throws {
    let matrix = matrix_identity_float4x4
    let a = try XCTUnwrap(TF2DProbe.SpatialTip(pinch: [-0.25, 0, 0], worldFromVolume: matrix))
    let b = try XCTUnwrap(TF2DProbe.SpatialTip(pinch: [0.25, 0, 0], worldFromVolume: matrix))
    for mode in [TF2DProbe.SpatialMode.direct, .projected] {
      let probe = TF2DProbe()
      probe.spatialMode = mode
      probe.activate(.eyedropper, channel: 0, function: TransferFunction2D([])) { position, _ in
        await Task.yield()
        return SIMD2(position.x, position.y)
      }
      probe.erasingSamples = true
      probe.pickSpatial(a, mode: mode, hand: .right, continuing: false)
      probe.pickSpatial(b, mode: mode, hand: .right, continuing: true)
      guard case .sampling(_, false)? = probe.updateFingertips(left: nil, right: nil, worldFromVolume: matrix)
        else { return XCTFail("The right hand should show the add pipette") }
      probe.endSpatialPick()
      probe.pickSpatial(a, mode: mode, hand: .left, continuing: false)
      probe.endSpatialPick()
      try await settle(probe)
      XCTAssertEqual(probe.samples, [[0.75, 0.5]])
      XCTAssertEqual(probe.exclusions, [[0.25, 0.5]])
      XCTAssertTrue(probe.erasingPoint)
      probe.pickSpatial(a, mode: mode, hand: .right, continuing: false)
      probe.endSpatialPick()
      try await settle(probe)
      XCTAssertTrue(probe.exclusions.isEmpty)
      XCTAssertFalse(probe.erasingPoint)
      XCTAssertTrue(probe.erasingSamples)
      probe.pickSpatial(b, mode: mode, continuing: false)
      probe.endSpatialPick()
      try await settle(probe)
      XCTAssertEqual(probe.samples, [[0.25, 0.5]])
      XCTAssertEqual(probe.exclusions, [[0.75, 0.5]])
    }
  }

  @MainActor
  func testSpatialPickingPreservesSelectionAcrossModesAndRejectsLateEvents() async throws {
    let probe = TF2DProbe()
    let matrix = matrix_identity_float4x4
    let surface = try XCTUnwrap(TF2DProbe.SpatialTip(projected: [0.25, 0.5, 0.8], worldFromVolume: matrix))
    let inside = try XCTUnwrap(TF2DProbe.SpatialTip(pinch: .zero, worldFromVolume: matrix))
    let outside = try XCTUnwrap(TF2DProbe.SpatialTip(pinch: [0, 0, 0.6], worldFromVolume: matrix))
    var reads: [SIMD3<Float>] = []
    probe.activate(.eyedropper, channel: 0, function: TransferFunction2D([])) { position, _ in
      reads.append(position)
      return SIMD2(position.x, position.z)
    }
    XCTAssertEqual(probe.activeSpatialMode, .projected)
    probe.pickSpatial(surface, mode: .projected, continuing: false)
    try await settle(probe)
    XCTAssertEqual(probe.spatialTip?.worldPosition, surface.worldPosition)
    probe.spatialMode = .direct
    XCTAssertEqual(probe.activeSpatialMode, .direct)
    XCTAssertNil(probe.spatialTip)
    XCTAssertEqual(probe.samples, [[0.25, 0.8]])
    probe.pickSpatial(surface, mode: .projected, continuing: false)
    XCTAssertNil(probe.spatialTip)
    probe.pickSpatial(outside, mode: .direct, continuing: false)
    XCTAssertEqual(probe.spatialTip?.worldPosition, outside.worldPosition)
    XCTAssertEqual(probe.status, .background)
    probe.pickSpatial(inside, mode: .direct, continuing: true)
    XCTAssertEqual(probe.spatialTip?.worldPosition, .zero)
    probe.endSpatialPick()
    XCTAssertNil(probe.spatialTip)
    try await settle(probe)
    XCTAssertEqual(reads, [[0.25, 0.5, 0.8], [0.5, 0.5, 0.5]])
    XCTAssertEqual(probe.samples, [[0.25, 0.8], [0.5, 0.5]])
    probe.pickSpatial(inside, mode: .direct, continuing: false)
    probe.stop()
    XCTAssertNil(probe.spatialTip)
    XCTAssertNil(probe.activeSpatialMode)
  }

  @MainActor
  func testDelayedPickingAccumulatesAndPreviewsCommittedOpacity() async throws {
    let probe = TF2DProbe()
    let base = TransferFunction2D.initial
    probe.activate(.eyedropper, channel: 0, function: base) { position, _ in
      try? await Task.sleep(nanoseconds: 3_000_000)
      return SIMD2(position.x, position.y)
    }
    let a = point(60, 30), b = point(120, 35), c = point(180, 55)
    probe.pick(at: SIMD3(a, 0))
    probe.pick(at: SIMD3(b, 0), continuing: true)
    probe.pick(at: nil, continuing: true)
    probe.pick(at: SIMD3(c, 0), continuing: true)
    probe.pick(at: SIMD3(c, 0), continuing: true)
    try await settle(probe)
    XCTAssertEqual(probe.samples, [a,b,c])
    XCTAssertEqual(probe.region?.shape, .polygon)
    let region = try XCTUnwrap(probe.region)
    for point in [a, b, c] { XCTAssertGreaterThan(region.inset(region.local(point)), 0) }
    var frame = [base]
    probe.apply(to: &frame)
    XCTAssertNotEqual(frame[0].revision, base.revision)
    let committed = try TransferFunction2D(validating: base.primitives + probe.proposals)
    XCTAssertGreaterThan(frame[0].pixels[35*256 + 120].w, base.pixels[35*256 + 120].w)
    XCTAssertTrue(frame[0].pixels == committed.pixels)
    XCTAssertTrue(frame[0].projection == committed.projection)
    XCTAssertEqual(frame[0].primitives, base.primitives)
    probe.erasingSamples = true
    probe.pick(at: SIMD3(a, 0))
    probe.pick(at: SIMD3(b, 0), continuing: true)
    try await settle(probe)
    XCTAssertEqual(probe.samples, [c])
    XCTAssertEqual(probe.region?.shape, .ellipse)
    XCTAssertEqual(probe.proposals.filter(\.subtract).count, 2)
    probe.pick(at: SIMD3(c, 0))
    probe.clearSelection()
    try await Task.sleep(nanoseconds: 20_000_000)
    XCTAssertTrue(probe.isPicking)
    XCTAssertTrue(probe.samples.isEmpty)
    XCTAssertTrue(probe.exclusions.isEmpty)
    XCTAssertTrue(probe.proposals.isEmpty)
    XCTAssertNil(probe.region)
    frame = [base]
    probe.apply(to: &frame)
    XCTAssertEqual(frame[0].revision, base.revision)
  }

  @MainActor
  func testPipetteRevealsInvisibleBandAndCanExcludeInterpolatedBins() async throws {
    let probe = TF2DProbe()
    let base = TransferFunction2D([])
    func preview() -> TransferFunction2D {
      var frame = [base]
      probe.apply(to: &frame)
      return frame[0]
    }
    probe.activate(.eyedropper, channel: 0, function: base) { position, _ in SIMD2(position.x, position.y) }
    probe.pick(at: SIMD3(point(32, 90), 0))
    probe.pick(at: SIMD3(point(224, 90), 0))
    try await settle(probe)
    let band = preview()
    XCTAssertGreaterThan(band.pixels[90*256 + 96].w, 0)
    XCTAssertGreaterThan(band.projection[96].w, 0)
    XCTAssertTrue(band.primitives.isEmpty)
    XCTAssertTrue(base.pixels.allSatisfy { $0.w == 0 })
    probe.pick(at: SIMD3(point(224, 90), 0.5))
    try await settle(probe)
    XCTAssertEqual(preview().revision, band.revision)

    probe.erasingSamples = true
    probe.pick(at: SIMD3(point(96, 90), 0))
    probe.pick(at: SIMD3(point(160, 90), 0))
    try await settle(probe)
    let masked = preview()
    XCTAssertEqual(masked.pixels[90*256 + 96].w, 0)
    XCTAssertEqual(masked.pixels[90*256 + 160].w, 0)
    XCTAssertGreaterThan(masked.pixels[90*256 + 128].w, 0)
    XCTAssertEqual(probe.proposals.filter(\.subtract).count, 2)
    let saved = try TransferFunction2D(validating: probe.proposals).encoded()
    let restored = try TransferFunction2D(data: saved)
    XCTAssertTrue(masked.pixels == restored.pixels)
    XCTAssertTrue(masked.projection == restored.projection)

    probe.erasingSamples = false
    probe.pick(at: SIMD3(point(96, 90), 0))
    try await settle(probe)
    XCTAssertGreaterThan(preview().pixels[90*256 + 96].w, 0)
    XCTAssertEqual(preview().pixels[90*256 + 160].w, 0)
    probe.stop()
    XCTAssertEqual(preview().revision, base.revision)
  }

  @MainActor
  func testRemoveOnlyFromExistingTFWithOverlappingStamps() async throws {
    let probe = TF2DProbe()
    let base = TransferFunction2D.initial
    probe.activate(.eyedropper, channel: 0, function: base) { position, _ in SIMD2(position.x, position.y) }
    probe.erasingSamples = true
    probe.pick(at: SIMD3(point(125, 80), 0))
    probe.pick(at: SIMD3(point(130, 80), 0), continuing: true)
    try await settle(probe)
    var frame = [base]
    probe.apply(to: &frame)
    XCTAssertEqual(probe.proposals.count, 1)
    XCTAssertTrue(try XCTUnwrap(probe.proposals.first).subtract)
    XCTAssertEqual(frame[0].pixels[80*256 + 127].w, 0)
    XCTAssertGreaterThan(base.pixels[80*256 + 127].w, 0)
    XCTAssertEqual(frame[0].pixels[80*256 + 180], base.pixels[80*256 + 180])
  }

  @MainActor
  func testWandDoesNotCommitOrReuseStaleResults() async throws {
    let probe = TF2DProbe()
    let base = TransferFunction2D([])
    var counts = [UInt64](repeating: 0, count: 65536)
    counts[0] = 12
    counts[65535] = 12
    probe.activate(.wand, channel: 0, histogram: counts)
    probe.preview(at: .zero, in: base, pin: true)
    probe.preview(at: [1,1], in: base, pin: true)
    try await settle(probe)
    var frame = [base]
    probe.apply(to: &frame)
    XCTAssertEqual(frame[0].pixels[0].w, 0)
    XCTAssertEqual(frame[0].pixels[65535].w, 255)
    XCTAssertTrue(frame[0].primitives.isEmpty)
    probe.preview(at: [0.5,0.5], in: base, pin: true)
    try await settle(probe)
    XCTAssertNil(probe.region)
    frame = [base]
    probe.apply(to: &frame)
    XCTAssertEqual(frame[0].revision, base.revision)
    probe.preview(at: .zero, in: base, pin: true)
    probe.stop()
    try await Task.sleep(nanoseconds: 20_000_000)
    XCTAssertNil(probe.region)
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
