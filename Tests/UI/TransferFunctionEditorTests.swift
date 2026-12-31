@testable import BorgVRTF1DEditor
@testable import BorgVRTF2D
@testable import BorgVRTF2DEditor
import AppKit
import Combine
import SwiftUI

// Isolate the real editor and TF drawing code from datasets, persistence and SharePlay.
enum DockablePanelID {
  case transfer
  var displayTitle: String { "Transfer function" }
  var tint: Color { .orange }
}
struct BorgVRTransferFunctionSnapshot {
  let channel: Int
  let samples: [SIMD4<UInt8>]
  let revision: UInt64
}
struct TransferEditing {
  var red = false, green = false, blue = false, opacity = true
}
enum RenderMode {
  case transferFunction1D, transferFunction2D
  var is2D: Bool { self == .transferFunction2D }
}
final class RenderingParameters: ObservableObject {
  let transferFunctions = (0..<4).map { channel in
    let tf = TransferFunction1D()
    tf.smoothStep(start: Float(channel) * 0.1, shift: 0.2, channels: [0, 1, 2, 3])
    return tf
  }
  @Published var componentCount = 4
  @Published var transferFunctions2D = Array(repeating: TransferFunction2D.initial, count: 4)
  @Published var selectedTransferFunctionChannel = 0
  @Published var transferEditing = TransferEditing()
  @Published var renderMode = RenderMode.transferFunction1D
  var transferFunction: TransferFunction1D { transferFunctions[selectedTransferFunctionChannel] }
  func loadTransferFunction(from url: URL) throws { try transferFunction.load(from: url) }
}
struct EditorTestLogger {
  func info(_ text: String) {}
  func warning(_ text: String) {}
}
final class ScreenBorgVRSession: ObservableObject {
  let tf1DMixer = TF1DMixer()
  let tf2DProbe = TF2DProbe()
  enum Command { case setTransferFunction2D(channel: Int, function: TransferFunction2D) }
  enum Source { case userInterface }
  func perform(_ command: Command, source: Source) throws {}
  func performFileAction(outputs: [URL], _ action: () throws -> Void) rethrows { try action() }
}
final class EditorBrush {
  func sampleHistogram(at position: SIMD3<Float>, channel: Int) async -> SIMD2<Float>? { nil }
  @Published var currentHistogram: BorgVRHistogram2D?
}
final class AppModel: ObservableObject {
  let volumeBrush = EditorBrush()
  let logger = EditorTestLogger()
  func transferFunctionFileURL() -> URL? { nil }
}
final class SharePlayCoordinator: ObservableObject {
  enum Kind { case full, stateOnly }
  func synchronize(kind: Kind) {}
  func flushSynchronization() {}
}
struct TransferFunctionCatalogEntry: Identifiable {
  let id: String
  let displayName: String
  let url: URL
}
enum TransferFunctionCatalog {
  static let didChangeNotification = Notification.Name("EditorTestCatalogChanged")
  static func entries(additionalDirectoryURLs: [URL], datasetTransferFunctionURL: URL?,
                      logger: EditorTestLogger) -> [TransferFunctionCatalogEntry] { [] }
  static func store(transferFunction: TransferFunction1D, description: String,
                    logger: EditorTestLogger) throws -> URL { throw CocoaError(.featureUnsupported) }
}
extension View {
  func screenControlButtons() -> some View { self }
  func screenControlMenu() -> some View { self }
}

private struct EditorTestFailure: Error { let message: String }

private struct TestVolumeSurface: NSViewRepresentable {
  let view: NSView
  func makeNSView(context: Context) -> NSView { view }
  func updateNSView(_ view: NSView, context: Context) {}
}

private func sampleHistogram() throws -> BorgVRHistogram2D {
  let metadata = BORGVRMetaData(width: 4, height: 2, depth: 1, componentCount: 2,
    bytePerComponent: 1, voxelSpacingX: 1, voxelSpacingY: 1, voxelSpacingZ: 1,
    brickSize: 4, overlap: 1, minValue: 0, maxValue: 255, compression: false,
    datasetDescription: "TF test", metaDescription: "")
  var counts = [UInt64](repeating: 0, count: 2 * BorgVRHistogram2D.planeSize)
  counts[64] = 2
  counts[255 * 256 + 64] = 5
  counts[128] = 1
  counts[BorgVRHistogram2D.planeSize + 192] = 8
  let histogram = try BorgVRHistogram2D(counts: counts, metadata: metadata)
  let first = TransferFunctionHistogram(histogram, channel: 0).heights
  let second = TransferFunctionHistogram(histogram, channel: 1).heights
  guard first[64] == 1, abs(first[128] - log(2.0) / log(8.0)) < 1e-10,
        first[192] == 0, second[64] == 0, second[192] == 1,
        TransferFunctionHistogram(histogram, channel: 2).heights.isEmpty,
        TransferFunctionHistogram(nil).heights.isEmpty else {
    throw EditorTestFailure(message: "Incorrect marginal distribution or channel")
  }
  return histogram
}

@MainActor
private final class EditorTestDelegate: NSObject, NSApplicationDelegate {
  private var window: NSWindow!

  private func testMixer() throws {
    let source = [SIMD4<UInt8>](repeating: [0, 255, 0, 255], count: 257)
    var red = TF1DBand(width: 0.25, color: [1, 0, 0])
    let blue = TF1DBand(shape: .gaussian, width: 0.25, opacity: 0.5, color: [0, 0, 1])
    guard red.weight(at: 0.375) == 0.5, blue.weight(at: 0.625) == 0.25,
          TF1DMix(original: source).samples() == source else {
      throw EditorTestFailure(message: "Incorrect band width or loss of the original curve")
    }
    red.shape = .pulse
    var early = TF1DBand.newBand()
    early.center = 0.2
    let sorted = TF1DMix(original: source, bands: [red, early, blue]).bandsByCenter
    guard sorted == [early, red, blue], early.color.max() == 1, early.color.min() == 0.25,
          blue.moved(centerBy: -1, opacityBy: -1).center == 0,
          blue.moved(centerBy: 1, opacityBy: 1).center == 1,
          blue.moved(opacityBy: -1).opacity == 0,
          blue.moved(opacityBy: 1).opacity == 1 else {
      throw EditorTestFailure(message: "Incorrect band order, exploration color or drag limits")
    }
    var faded = blue
    faded.opacity = 0.25
    var shifted = blue
    shifted.center = 0.75
    guard blue.moved(opacityBy: -0.25) == faded,
          blue.moved(centerBy: 0.25) == shifted,
          blue.moved(centerBy: 0.25, opacityBy: -0.25) == shifted.moved(opacityBy: -0.25) else {
      throw EditorTestFailure(message: "Moving a band changed unrelated properties")
    }
    var mix = TF1DMix(original: source, bands: [red, blue])
    let pixels = mix.samples()
    guard pixels[128] == [170, 0, 85, 255], pixels[96] == [204, 0, 51, 255],
          pixels[95].x == 0, pixels[95].z == 255, pixels[0].w == 0 else {
      throw EditorTestFailure(message: "Incorrect opacity-weighted TF blend")
    }
    mix.bands.reverse()
    guard mix.samples() == pixels else { throw EditorTestFailure(message: "Band order changed the mix") }
    mix.bands[0].enabled = false
    mix.bands[1].enabled = false
    guard mix.samples().allSatisfy({ $0 == .zero }) else {
      throw EditorTestFailure(message: "Muted bands are still visible")
    }
    mix.includeOriginal = true
    guard mix.samples() == source else { throw EditorTestFailure(message: "Lost original layer") }

    let mixer = TF1DMixer()
    let id = UUID()
    mixer.show(pixels, owner: id, channel: 0, source: 5)
    mixer.clear(owner: UUID())
    guard mixer.displayPreview()?.samples == pixels else { throw EditorTestFailure(message: "Lost preview") }
    mixer.clear(owner: id)
    guard mixer.displayPreview() == nil else { throw EditorTestFailure(message: "Stale preview") }

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let urls = DatasetTransferFunctionStorage.fileURLs(
      baseURL: directory.appendingPathComponent("test.tf1d"), componentCount: 2)
    let sidecar = TransferFunction1D.mixerURL(beside: urls[0])
    let first = try TransferFunction1D(samples: source)
    let second = try TransferFunction1D(samples: pixels)
    mix.bands[0].enabled = true
    try first.updateData(with: mix.samples(), mixerRecipe: mix)
    try DatasetTransferFunctionStorage.save([first, second], to: urls, description: "Test")
    let saved = try Data(contentsOf: sidecar)
    let loaded = [TransferFunction1D(), TransferFunction1D()]
    guard try DatasetTransferFunctionStorage.load(loaded, from: urls),
          let restored = loaded[0].mixerRecipe, restored.bands == mix.bands,
          restored.includeOriginal, restored.original == source, restored.samples() == first.data,
          loaded[0].data == first.data, loaded[1].data == pixels, loaded[1].mixerRecipe == nil else {
      throw EditorTestFailure(message: "Mixer channels or editable bands lost after reload")
    }
    try saved.write(to: TransferFunction1D.mixerURL(beside: urls[1]))
    let unrelated = try TransferFunction1D(from: urls[1])
    guard unrelated.mixerRecipe == nil, unrelated.data == pixels else {
      throw EditorTestFailure(message: "Accepted unrelated mixer data")
    }
    try Data("invalid".utf8).write(to: sidecar)
    try first.load(from: urls[0])
    guard first.mixerRecipe == nil, first.data == restored.samples() else {
      throw EditorTestFailure(message: "Broken mixer data prevented loading the TF")
    }
    try saved.write(to: sidecar)
    try first.load(from: urls[0])
    guard first.mixerRecipe?.bands == mix.bands else {
      throw EditorTestFailure(message: "Lost single-preset recipe")
    }
    try first.updateData(with: pixels)
    try first.save(to: urls[0])
    guard first.mixerRecipe == nil, !FileManager.default.fileExists(atPath: sidecar.path) else {
      throw EditorTestFailure(message: "Kept obsolete mixer data after drawing")
    }
  }

  private func testTransferFunction2D() throws {
    let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("TransferFunctions/Edges.tf2d")
    let example = try TransferFunction2D(contentsOf: sample)
    guard example.pixels.contains(where: { $0.w > 0 }) else {
      throw EditorTestFailure(message: "Invalid 2D example")
    }
    let histogram = try sampleHistogram()
    guard let image = TF2DPreview.histogram(histogram.counts, channel: 0),
          let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
          bytes[64] == 255, bytes[255 * 256 + 64] > 0, bytes[64 * 256] == 0,
          TF2DPreview.histogram(nil, channel: 0) == nil,
          TF2DPreview.histogram(histogram.counts, channel: 2) == nil else {
      throw EditorTestFailure(message: "2D histogram axes or missing channel")
    }

    var red = TF2DPrimitive(shape: .rectangle, size: [1,1], color: [1,0,0], opacity: 0.75, softness: 0)
    var blue = TF2DPrimitive(shape: .ellipse, size: [1,1], color: [0,0,1], opacity: 0.25, softness: 0)
    guard var cut = TF2DPrimitive.polygon([[0.2,0.2],[0.8,0.2],[0.8,0.8],[0.2,0.8]]) else {
      throw EditorTestFailure(message: "Cannot create polygon")
    }
    cut.subtract = true
    cut.opacity = 0.5
    let tf = TransferFunction2D([red,blue,cut])
    let center = 128 * 256 + 128
    guard tf.pixels[center] == SIMD4(191,0,64,96), tf.pixels[0] == SIMD4(255,0,0,191),
          tf.projection[128].w == 191, tf.pixels == TransferFunction2D([cut,blue,red]).pixels,
          TF2DPreview.colors(tf) != nil else {
      throw EditorTestFailure(message: "Incorrect mixing, mask, texture or skipping projection")
    }
    red.gradient = true
    red.endColor = [0,1,0]
    red.gradientAngle = .pi / 2
    blue.visible = false
    let ramp = TransferFunction2D([red,blue])
    guard ramp.pixels[128].x == 255, ramp.pixels[255*256+128].y == 255 else {
      throw EditorTestFailure(message: "Incorrect local gradient or hidden primitive")
    }
    red.rotation = -.pi / 2
    let rotated = TransferFunction2D([red])
    guard rotated.pixels[128*256+10].x == 245, rotated.pixels[128*256+245].y == 245 else {
      throw EditorTestFailure(message: "Shape rotation must also rotate the color ramp")
    }
    blue.visible = true
    blue.softness = 0.5
    let soft = TransferFunction2D([blue])
    guard soft.pixels[0].w == 0, soft.pixels[128*256+32].w > 0,
          soft.pixels[128*256+32].w < soft.pixels[center].w else {
      throw EditorTestFailure(message: "Incorrect ellipse feather")
    }
    let bytes2D = try tf.encoded()
    let restored = try TransferFunction2D(data: bytes2D)
    guard restored == tf, restored.pixels == tf.pixels,
          (try? TransferFunction2D(data: Data(#"{"version":3,"primitives":[]}"#.utf8))) == nil,
          (try? TransferFunction2D(data: TransferFunction2D([red,red]).encoded())) == nil else {
      throw EditorTestFailure(message: "Invalid TF2D round trip or version/ID validation")
    }
  }

  private func testProbe() async throws {
    let probe = TF2DProbe()
    let original = [TransferFunction2D.initial, TransferFunction2D([])]
    func frame() -> [TransferFunction2D] {
      var copy = original
      probe.apply(to: &copy)
      return copy
    }
    let sample = SIMD2<Float>(120, 34) / 255
    probe.activate(.preview, channel: 1)
    probe.preview(at: sample, in: original[1], pin: false)
    let overlay = frame()
    guard overlay[0].revision == original[0].revision,
          overlay[1].revision != original[1].revision,
          overlay[1].pixels[34 * 256 + 120].w == 255, overlay[1].pixels[120 * 256 + 34].w == 0,
          overlay[1].projection[120].w == 255, original[1].projection[120].w == 0,
          original[1].pixels.allSatisfy({ $0.w == 0 }), try overlay[1].encoded() == original[1].encoded() else {
      throw EditorTestFailure(message: "Preview is not a transient, channel-local overlay")
    }
    probe.preview(at: nil, in: original[1], pin: false)
    guard frame()[1].revision == original[1].revision else { throw EditorTestFailure(message: "Stale hover") }
    probe.isolated = true
    probe.preview(at: sample, in: original[1], pin: true)
    probe.preview(at: nil, in: original[1], pin: false)
    guard frame()[0].pixels.allSatisfy({ $0.w == 0 }), probe.ellipse?.center == sample else {
      throw EditorTestFailure(message: "Isolated or pinned selection lost")
    }
    var changed = [original[0], TransferFunction2D([])]
    let revision = changed[1].revision
    probe.apply(to: &changed)
    guard changed[1].revision == revision else { throw EditorTestFailure(message: "Stale preview after replacement") }
    probe.activate(.eyedropper, channel: 1) { position, channel in
      channel == 1 && position == SIMD3(0.3, 0.4, 0.5) ? sample : nil
    }
    probe.pick(at: SIMD3(0.3, 0.4, 0.5))
    try await waitUntil { probe.point == sample }
    probe.pick(at: nil)
    guard probe.isPicking, probe.status == .background, probe.point == nil,
          frame().map(\.revision) == original.map(\.revision) else {
      throw EditorTestFailure(message: "Background pick produced a point or carried over preview")
    }
    probe.pick(at: SIMD3(0.3, 0.4, 0.5))
    probe.stop()
    await Task.yield()
    guard probe.point == nil else { throw EditorTestFailure(message: "Late pick survived close") }
    guard !probe.isPicking else { throw EditorTestFailure(message: "Pipette still active after close") }
  }

  private func testProbeSurface() async throws {
    let probe = TF2DProbe()
    let volume = NSView()
    var strokeEvents: [Bool] = []
    let surface = TestVolumeSurface(view: volume)
      .modifier(TF2DScreenInteraction(probe: probe, strokeChanged: { strokeEvents.append($0) }) {
        SIMD3($0, 0.4)
      })
      .frame(width: 320, height: 200)
    window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                      styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let host = NSHostingView(rootView: surface)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let location = NSPoint(x: 80, y: 150)
    func hit() -> NSView? {
      host.layoutSubtreeIfNeeded()
      return host.hitTest(location)
    }
    try await waitUntil("Missing underlying volume surface") { hit() === volume }
    probe.activate(.eyedropper, channel: 0, function: .initial) { position, _ in SIMD2(position.x, position.y) }
    try await waitUntil("Pipette did not intercept the volume") { hit() !== volume && hit()?.acceptsFirstMouse(for: nil) == true }
    guard let event = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
      throw EditorTestFailure(message: "Cannot construct surface click")
    }
    hit()?.mouseDown(with: event)
    try await waitUntil("No volume pick received") { probe.point != nil }
    guard probe.point == SIMD2(0.25, 0.75) else {
      throw EditorTestFailure(message: "Incorrect pick coordinates or click leaked to the underlying volume")
    }
    let target = hit()
    for location in [NSPoint(x: 160, y: 120), NSPoint(x: 240, y: 100)] {
      guard let drag = NSEvent.mouseEvent(with: .leftMouseDragged, location: location, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 2, clickCount: 1, pressure: 1) else {
        throw EditorTestFailure(message: "Cannot construct surface drag")
      }
      target?.mouseDragged(with: drag)
    }
    try await waitUntil("Volume drag did not produce an editable contour") {
      probe.samples.count == 3 && !probe.fitting && probe.region?.shape == .polygon
    }
    guard probe.samples.last == SIMD2(0.75, 0.5),
          let shape = probe.region, probe.samples.allSatisfy({ shape.inset(shape.local($0)) >= 0 }) else {
      throw EditorTestFailure(message: "Drag samples were not included in the proposed primitive")
    }
    guard strokeEvents == [true],
          let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 3, clickCount: 1, pressure: 0) else {
      throw EditorTestFailure(message: "Pipette did not hold one depth snapshot for the stroke")
    }
    target?.mouseUp(with: up)
    guard strokeEvents == [true, false] else {
      throw EditorTestFailure(message: "Depth snapshot still held after mouse up")
    }
    target?.mouseDown(with: event)
    probe.stop()
    try await waitUntil("Depth snapshot or normal click not restored after stopping the pipette") {
      hit() === volume && strokeEvents == [true, false, true, false]
    }
  }

  private func testRapidChanges() async throws {
    let queue = TF2DBakeQueue()
    let parameters = RenderingParameters()
    let channel = Binding(get: { parameters.transferFunctions2D[0] },
                          set: { parameters.transferFunctions2D[0] = $0 })
    var point = TF2DPrimitive(shape: .ellipse)
    queue.submit([point], to: channel)
    await Task.yield()
    for i in 1...20 {
      point.center.x = Float(i) / 25
      queue.submit([point], to: channel)
    }
    try await waitUntil { queue.draft == nil }
    guard channel.wrappedValue.primitives == [point] else {
      throw EditorTestFailure(message: "Last drag change lost")
    }
    point.center.y = 0.1
    queue.submit([point], to: channel)
    queue.finish(channel)
    guard channel.wrappedValue.primitives == [point] else {
      throw EditorTestFailure(message: "Export missed the last change")
    }
    queue.submit([], to: channel)
    channel.wrappedValue = .initial
    try await waitUntil { queue.draft == nil }
    guard channel.wrappedValue == .initial else {
      throw EditorTestFailure(message: "Older work overwrote an external change")
    }
  }

  private func testRibbonPixels() throws {
    for ribbonHeight: CGFloat in [0, 32] {
      let graph = TF1DGraph(transferFunction: TF1DCurves(data: [.zero, .zero]),
                            histogram: .init(), maxSampleCount: 2, bottomRibbonHeight: ribbonHeight)
      let renderer = ImageRenderer(content: graph.frame(width: 100, height: 100))
      renderer.scale = 1
      guard let image = renderer.cgImage else { throw EditorTestFailure(message: "Missing TF plot") }
      let pixels = NSBitmapImageRep(cgImage: image)
      for y in [15, ribbonHeight == 0 ? 45 : 85] {
        guard let a = pixels.colorAt(x: 5, y: y)?.usingColorSpace(.sRGB),
              let b = pixels.colorAt(x: 15, y: y)?.usingColorSpace(.sRGB),
              (abs(a.redComponent - b.redComponent) > 0.1) == (y != 15) else {
          throw EditorTestFailure(message: "Expected checkerboard only inside the TF ribbon")
        }
      }
    }

    // At 512 pixels wide each pixel center falls exactly on a sample of this LUT.
    let tf = TransferFunction1D(count: 4097)
    func check(_ samples: [SIMD4<UInt8>], _ label: String) throws {
      let canvas = Canvas { context, size in
        TF1DCurves(data: samples).drawRibbon(in: context, rect: CGRect(origin: .zero, size: size))
      }.frame(width: 512, height: 20)
      let renderer = ImageRenderer(content: canvas)
      renderer.scale = 1
      guard let image = renderer.cgImage else { throw EditorTestFailure(message: "Missing TF ribbon") }
      let pixels = NSBitmapImageRep(cgImage: image)
      for x in 0..<512 {
        let expected = CGFloat(samples[8 * x + 4].w) / 255
        guard let actual = pixels.colorAt(x: x, y: 10)?.alphaComponent,
              abs(actual - expected) < 0.02 else {
          throw EditorTestFailure(message: "TF ribbon differs from \(label) at column \(x)")
        }
      }
    }

    for x in 152...166 {
      let center = Float(x) / 512
      tf.smoothStep(start: center, shift: 0.025, channels: [0, 1, 2, 3])
      try check(tf.data, "sweep at \(x)")
      let band = TF1DBand(center: center, width: 0.1, opacity: 0.6, color: [0, 1, 0])
      try check(TF1DMix(original: tf.data, bands: [band]).samples(), "band at \(x)")
    }
  }

  private func testMovingFill() throws {
    var box = TF2DPrimitive(shape: .rectangle, size: [0.25, 0.25], color: [0, 0, 1],
                            opacity: 1, softness: 0)
    let positions = [48, 112, 208, 48]
    for (step, x) in positions.enumerated() {
      box.center.x = Float(x) / 256
      let canvas = TransferFunction2DCanvas(function: TransferFunction2D([box]),
        histogram: nil, intensity: 0, viewport: .constant(TF2DViewport()),
        selection: .constant(box.id), polygon: .constant(nil), panning: false,
        probeMode: .off, probeRegion: nil, proposals: [], samples: [], erasingSamples: false,
        preview: { _, _ in }, acceptArc: {}, adjustSelection: { _ in },
        editingChanged: { _ in }, change: { _ in })
        .frame(width: 256, height: 256)
      let renderer = ImageRenderer(content: canvas)
      renderer.scale = 1
      guard let image = renderer.cgImage else { throw EditorTestFailure(message: "Missing TF2D preview") }
      let pixels = NSBitmapImageRep(cgImage: image)
      func color(_ column: Int) -> NSColor? {
        pixels.colorAt(x: column, y: 120)?.usingColorSpace(.sRGB)
      }
      for side in [-1, 1] {
        guard let edge = color(x + side * 32), edge.redComponent > 0.7,
              let inside = color(x + side * 26), inside.blueComponent > 0.7, inside.redComponent < 0.3,
              let outside = color(x + side * 38), outside.blueComponent < 0.3 else {
          throw EditorTestFailure(message: "TF2D outline and fill disagree at step \(step)")
        }
      }
      if step > 0, let old = color(positions[step - 1]), old.blueComponent > 0.3 {
        throw EditorTestFailure(message: "Stale TF2D fill after moving the rectangle")
      }
    }
  }

  private func testHistogramPixels() throws {
    let source = try sampleHistogram()
    for (channel, peak, scale) in [(0, 64, TF1DYScale.linear), (0, 64, .logarithmic),
                                  (1, 192, .linear), (2, -1, .logarithmic)] {
      let histogram = TransferFunctionHistogram(source, channel: channel)
      let graph = TF1DGraph(transferFunction: TF1DCurves(data: [.zero, .zero], yScale: scale),
                            histogram: histogram, maxSampleCount: 2, bottomRibbonHeight: 20)
      let renderer = ImageRenderer(content: graph.frame(width: 510, height: 120))
      renderer.scale = 1
      guard let image = renderer.cgImage else { throw EditorTestFailure(message: "Missing histogram image") }
      let pixels = NSBitmapImageRep(cgImage: image)
      func hasBar(at bin: Int, y: Int) throws -> Bool {
        let x = 2 * bin
        guard let bar = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
              let background = pixels.colorAt(x: x - 4, y: y)?.usingColorSpace(.sRGB) else {
          throw EditorTestFailure(message: "Missing histogram pixel")
        }
        return background.redComponent - bar.redComponent > 0.1
      }
      // log(2)/log(8) puts the smaller peak one third up the 100-point plot in both modes.
      if channel == 0 {
        guard try hasBar(at: 128, y: 69), try !hasBar(at: 128, y: 64) else {
          throw EditorTestFailure(message: "TF scale changed the histogram height")
        }
      }
      for bin in [64, 128, 192] {
        guard try hasBar(at: bin, y: 46) == (bin == peak) else {
          throw EditorTestFailure(message: "Incorrect histogram position or unexpected background")
        }
      }
    }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    Task { @MainActor in
      do {
        try testMixer()
        try testRibbonPixels()
        try testHistogramPixels()
        try testTransferFunction2D()
        try testMovingFill()
        try await testProbe()
        try await testProbeSurface()
        try await testRapidChanges()
        try await runEditor(flexible: false)
        try await runEditor(flexible: true)
        try await runEditor(flexible: false, twoDimensions: true)
        try await runEditor(flexible: true, twoDimensions: true)
        print("macOS TF channel picker tests passed (docked and detached layouts)")
        NSApp.terminate(nil)
      } catch {
        FileHandle.standardError.write(Data("TF editor test failed: \(error)\n".utf8))
        exit(1)
      }
    }
  }

  private func runEditor(flexible: Bool, twoDimensions: Bool = false) async throws {
    let parameters = RenderingParameters()
    if twoDimensions { parameters.renderMode = .transferFunction2D }
    let appModel = AppModel()
    let histogram = try sampleHistogram()
    let samples = parameters.transferFunctions.map(\.data)
    window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: flexible && twoDimensions ? 640 : 360),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let host = NSHostingView(rootView: TransferFunctionEditorView(usesFlexibleCanvasHeight: flexible)
      .environmentObject(parameters).environmentObject(appModel).environmentObject(SharePlayCoordinator())
      .environmentObject(ScreenBorgVRSession()))
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    try await waitUntil { self.segmented(in: host) != nil }
    guard let control = segmented(in: host) else { throw EditorTestFailure(message: "Missing channel picker") }
    appModel.volumeBrush.currentHistogram = histogram
    var inControlCallback = false
    var publishedInsideControl = false
    let observer = parameters.objectWillChange.sink {
      if inControlCallback { publishedInsideControl = true }
    }
    defer { observer.cancel() }
    for channel in [1, 2, 3, 0, 3, 1, 0, 2] {
      control.selectedSegment = channel
      inControlCallback = true
      control.sendAction(control.action, to: control.target)
      inControlCallback = false
      guard !publishedInsideControl else {
        throw EditorTestFailure(message: "Published inside SwiftUI's segmented-control update callback")
      }
      try await waitUntil { parameters.selectedTransferFunctionChannel == channel }
      guard parameters.transferFunction === parameters.transferFunctions[channel] else {
        throw EditorTestFailure(message: "Editor selected the wrong TF")
      }
    }
    parameters.selectedTransferFunctionChannel = 0
    try await waitUntil { control.selectedSegment == 0 }
    appModel.volumeBrush.currentHistogram = nil
    guard parameters.transferFunctions.map(\.data) == samples else {
      throw EditorTestFailure(message: "Channel selection modified TF samples")
    }
  }

  private func waitUntil(_ message: String = "UI update timed out", _ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !predicate() {
      guard ContinuousClock.now < deadline else { throw EditorTestFailure(message: message) }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  private func segmented(in view: NSView) -> NSSegmentedControl? {
    if let control = view as? NSSegmentedControl { return control }
    for child in view.subviews { if let control = segmented(in: child) { return control } }
    return nil
  }
}

@main
private enum TransferFunctionEditorTests {
  static func main() {
    let app = NSApplication.shared
    let delegate = EditorTestDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.prohibited)
    app.run()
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
