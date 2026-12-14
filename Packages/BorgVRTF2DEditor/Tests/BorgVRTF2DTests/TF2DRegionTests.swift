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

  @MainActor
  func testDelayedPickingAccumulatesErasesAndPreservesDepth() async throws {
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
    XCTAssertEqual(frame[0].pixels.map(\.w), base.pixels.map(\.w))
    XCTAssertEqual(frame[0].projection, base.projection)
    XCTAssertEqual(frame[0].primitives, base.primitives)
    probe.erasingSamples = true
    probe.pick(at: SIMD3(a, 0))
    probe.pick(at: SIMD3(b, 0), continuing: true)
    try await settle(probe)
    XCTAssertEqual(probe.samples, [c])
    XCTAssertEqual(probe.region?.shape, .ellipse)
    probe.pick(at: SIMD3(c, 0))
    probe.clearSelection()
    try await Task.sleep(nanoseconds: 20_000_000)
    XCTAssertTrue(probe.isPicking)
    XCTAssertTrue(probe.samples.isEmpty)
    XCTAssertNil(probe.region)
    frame = [base]
    probe.apply(to: &frame)
    XCTAssertEqual(frame[0].revision, base.revision)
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
