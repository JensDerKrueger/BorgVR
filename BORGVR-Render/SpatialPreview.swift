import Foundation
import simd

/// One render instant, before conversion from tracking space. Tool tips are
/// already relative to the dataset; hand joints still use tracking-space meters.
struct SpatialPreviewSample: Sendable {
  var hands: [VisionHandPose] = []
  var controllers: [VolumeMarkerPoint] = []
  var stylus: VolumeMarkerPoint?
  var toolColor: SIMD4<Float> = .one

  var isEmpty: Bool { hands.isEmpty && controllers.isEmpty && stylus == nil }

  func permitted(sharing: Bool, trackHands: Bool) -> Self {
    guard sharing else { return Self() }
    var sample = self
    if !trackHands { sample.hands = [] }
    return sample
  }
}

/// One 20 Hz clock for the entire sample. Immediately clear the last preview
/// when sharing ends, even if the last movement was less than 50 ms ago.
struct SpatialPreviewThrottle {
  private var lastSend = -TimeInterval.infinity
  private var wasSharing = false

  mutating func shouldSend(_ sample: SpatialPreviewSample, at time: TimeInterval) -> Bool {
    let active = !sample.isEmpty
    guard active ? (!wasSharing || time - lastSend >= 0.05) : wasSharing else { return false }
    wasSharing = active
    lastSend = time
    return true
  }
}

/// Every datagram replaces all previews from one participant. Omitted sources
/// disappear without requiring a reliably delivered stop event.
struct SpatialPreviewMessage: Codable, Sendable {
  static let maximumToolCount = 8
  let version: BorgVRSharePlayStateVersion
  let sequence: UInt64
  let metersPerUnit: SIMD3<Float>
  let left: Data?
  let right: Data?
  let controllers: [VolumeMarkerPoint]
  let stylus: VolumeMarkerPoint?
  let toolColor: SIMD4<Float>?

  init(sample: SpatialPreviewSample, modelMatrix: simd_float4x4,
       version: BorgVRSharePlayStateVersion, sequence: UInt64) {
    self.version = version
    self.sequence = sequence
    stylus = sample.stylus
    let capacity = Self.maximumToolCount - (sample.stylus == nil ? 0 : 1)
    controllers = Array(sample.controllers.prefix(capacity))
    toolColor = controllers.isEmpty && stylus == nil ? nil : sample.toolColor
    let poses = sample.hands
    let scale = SIMD3(length(simd_make_float3(modelMatrix.columns.0)),
                      length(simd_make_float3(modelMatrix.columns.1)),
                      length(simd_make_float3(modelMatrix.columns.2)))
    guard !poses.isEmpty, scale.min() > 0, length_squared(scale).isFinite else {
      metersPerUnit = .one
      left = nil
      right = nil
      return
    }
    metersPerUnit = scale
    // Keep anatomical lengths in meters for mesh generation, even for scaled volumes.
    let relative = simd_float4x4(diagonal: SIMD4(scale, 1)) * modelMatrix.inverse
    left = poses.first { $0.side == .left }?.packed(relativeTo: relative)
    right = poses.first { $0.side == .right }?.packed(relativeTo: relative)
  }
}

private extension VisionHandPose {
  // 21 joints, each three little-endian Float32s. Do not send SIMD3's padding.
  func packed(relativeTo transform: simd_float4x4) -> Data? {
    var words = [UInt32]()
    words.reserveCapacity(63)
    func append(_ point: SIMD3<Float>) {
      let p = transform * SIMD4(point, 1)
      words.append(p.x.bitPattern.littleEndian)
      words.append(p.y.bitPattern.littleEndian)
      words.append(p.z.bitPattern.littleEndian)
    }
    append(wrist)
    for finger in [thumb, index, middle, ring, little] {
      append(finger.knuckle)
      append(finger.proximal)
      append(finger.distal)
      append(finger.tip)
    }
    return words.withUnsafeBytes { Data($0) }
  }

  init?(packed data: Data, side: Side) {
    guard data.count == 63 * MemoryLayout<UInt32>.size else { return nil }
    var points = [SIMD3<Float>]()
    points.reserveCapacity(21)
    data.withUnsafeBytes { bytes in
      func component(_ offset: Int) -> Float {
        Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
      }
      for i in stride(from: 0, to: bytes.count, by: 12) {
        points.append(SIMD3(component(i), component(i + 4), component(i + 8)))
      }
    }
    guard points.allSatisfy({ length_squared($0).isFinite && distance($0, points[0]) < 0.4 }) else { return nil }
    func finger(_ i: Int) -> Finger { Finger(points[i], points[i+1], points[i+2], points[i+3]) }
    self.init(side: side, wrist: points[0], thumb: finger(1), index: finger(5),
              middle: finger(9), ring: finger(13), little: finger(17))
  }
}

struct SpatialToolPreview: Equatable, Sendable {
  let point: VolumeMarkerPoint
  let color: SIMD4<Float>

  init?(point: VolumeMarkerPoint, color: SIMD4<Float>) {
    let p = point.position
    guard p.x.isFinite, p.y.isFinite, p.z.isFinite, point.radius.isFinite,
          color.x.isFinite, color.y.isFinite, color.z.isFinite, color.w.isFinite else { return nil }
    let range = BorgVRMarkerFormat.positionRange
    self.point = VolumeMarkerPoint(
      position: simd_clamp(p, SIMD3(repeating: range.lowerBound), SIMD3(repeating: range.upperBound)),
      radius: VolumeMarkerRadius.clamp(point.radius, for: .stroke))
    self.color = simd_clamp(color, .zero, .one)
  }
}

struct RemoteSpatialPreview: Sendable {
  let sequence: UInt64
  let hands: [VisionHandPose]
  let modelFromMeters: simd_float4x4
  let tools: [SpatialToolPreview]
  let expiresAt: TimeInterval
}

/// Keep the last sequence even after an empty update so that reordered packets
/// cannot restore a preview after the user stops sharing.
struct RemoteSpatialPreviews: Sendable {
  private static let lifetime: TimeInterval = 0.35
  private(set) var participants: [UUID: RemoteSpatialPreview] = [:]

  func activeTools(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [SpatialToolPreview] {
    participants.values.filter { $0.expiresAt > now }.flatMap(\.tools)
  }

  mutating func receive(_ message: SpatialPreviewMessage, from participant: UUID,
                        now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    if let last = participants[participant], message.sequence <= last.sequence { return }
    let scale = message.metersPerUnit
    guard scale.min() > 0, length_squared(scale).isFinite, length_squared(1 / scale).isFinite else { return }
    var hands: [VisionHandPose] = []
    for (side, data) in [(VisionHandPose.Side.left, message.left), (.right, message.right)] {
      guard let data else { continue }
      guard let pose = VisionHandPose(packed: data, side: side) else { return }
      hands.append(pose)
    }
    let count = message.controllers.count + (message.stylus == nil ? 0 : 1)
    guard count <= SpatialPreviewMessage.maximumToolCount else { return }
    var tools: [SpatialToolPreview] = []
    if count > 0 {
      guard let color = message.toolColor else { return }
      var points = message.controllers
      if let stylus = message.stylus { points.append(stylus) }
      for point in points {
        guard let tool = SpatialToolPreview(point: point, color: color) else { return }
        tools.append(tool)
      }
    }
    participants[participant] = RemoteSpatialPreview(
      sequence: message.sequence, hands: hands, modelFromMeters: simd_float4x4(diagonal: SIMD4(1 / scale, 1)),
      tools: tools, expiresAt: now + Self.lifetime)
  }

  mutating func retainParticipants(_ ids: Set<UUID>) {
    participants = participants.filter { ids.contains($0.key) }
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
