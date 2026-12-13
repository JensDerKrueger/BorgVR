import Foundation

final class BorgVRRegistrationLevel: @unchecked Sendable {
  let source: BorgVRRawVolumeSource
  let isSigned: Bool
  let pixelPaddingValue: Int32?
  private let temporaryURL: URL?

  var size: Vec3<Int> { source.size }

  init(
    source: BorgVRRawVolumeSource,
    isSigned: Bool,
    pixelPaddingValue: Int32?,
    temporaryURL: URL?
  ) {
    self.source = source
    self.isSigned = isSigned
    self.pixelPaddingValue = pixelPaddingValue
    self.temporaryURL = temporaryURL
  }

  deinit {
    if let temporaryURL {
      try? FileManager.default.removeItem(at: temporaryURL)
    }
  }
}

enum BorgVRRegistrationDownsampler {
  static func downsample(
    _ level: BorgVRRegistrationLevel,
    factors: Vec3<Int>,
    cancellationToken: BorgVRVolumeConversionCancellationToken? = nil
  ) throws -> BorgVRRegistrationLevel {
    guard level.source.componentCount == 1,
          [1, 2, 4].contains(level.source.bytesPerComponent) else {
      throw BorgVRVolumeConversionError.incompatibleFusionSampleFormats
    }

    let source = try RawFileAccessor(
      filename: level.source.url.path,
      size: level.source.size,
      bytesPerComponent: level.source.bytesPerComponent,
      componentCount: 1,
      voxelSpacing: level.source.voxelSpacing,
      offset: level.source.offset,
      readOnly: true
    )
    let targetSize = Vec3<Int>(
      x: reducedSize(source.size.x, factor: factors.x),
      y: reducedSize(source.size.y, factor: factors.y),
      z: reducedSize(source.size.z, factor: factors.z)
    )
    let voxelCount = try checkedProduct(targetSize.x, targetSize.y, targetSize.z)
    let byteCount = try checkedProduct(voxelCount, source.bytesPerComponent)
    let outputURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("borgvr-registration-\(UUID().uuidString).raw")

    do {
      let target = try MemoryMappedFile(filename: outputURL.path, size: Int64(byteCount))
      switch (source.bytesPerComponent, level.isSigned) {
        case (1, false):
          try downsampleValues(
            source: source.mappedMemory.assumingMemoryBound(to: UInt8.self),
            target: target.mappedMemory.assumingMemoryBound(to: UInt8.self),
            sourceSize: source.size,
            targetSize: targetSize,
            paddingValue: level.pixelPaddingValue.map { UInt8(truncatingIfNeeded: $0) },
            factors: factors,
            cancellationToken: cancellationToken
          )
        case (1, true):
          try downsampleValues(
            source: source.mappedMemory.assumingMemoryBound(to: Int8.self),
            target: target.mappedMemory.assumingMemoryBound(to: Int8.self),
            sourceSize: source.size,
            targetSize: targetSize,
            paddingValue: level.pixelPaddingValue.map { Int8(truncatingIfNeeded: $0) },
            factors: factors,
            cancellationToken: cancellationToken
          )
        case (2, false):
          try downsampleValues(
            source: source.mappedMemory.assumingMemoryBound(to: UInt16.self),
            target: target.mappedMemory.assumingMemoryBound(to: UInt16.self),
            sourceSize: source.size,
            targetSize: targetSize,
            paddingValue: level.pixelPaddingValue.map { UInt16(truncatingIfNeeded: $0) },
            factors: factors,
            cancellationToken: cancellationToken
          )
        case (2, true):
          try downsampleValues(
            source: source.mappedMemory.assumingMemoryBound(to: Int16.self),
            target: target.mappedMemory.assumingMemoryBound(to: Int16.self),
            sourceSize: source.size,
            targetSize: targetSize,
            paddingValue: level.pixelPaddingValue.map { Int16(truncatingIfNeeded: $0) },
            factors: factors,
            cancellationToken: cancellationToken
          )
        case (4, false):
          try downsampleValues(
            source: source.mappedMemory.assumingMemoryBound(to: UInt32.self),
            target: target.mappedMemory.assumingMemoryBound(to: UInt32.self),
            sourceSize: source.size,
            targetSize: targetSize,
            paddingValue: level.pixelPaddingValue.map { UInt32(truncatingIfNeeded: $0) },
            factors: factors,
            cancellationToken: cancellationToken
          )
        case (4, true):
          try downsampleValues(
            source: source.mappedMemory.assumingMemoryBound(to: Int32.self),
            target: target.mappedMemory.assumingMemoryBound(to: Int32.self),
            sourceSize: source.size,
            targetSize: targetSize,
            paddingValue: level.pixelPaddingValue,
            factors: factors,
            cancellationToken: cancellationToken
          )
        default:
          throw BorgVRVolumeConversionError.incompatibleFusionSampleFormats
      }
      try target.sync()
    } catch {
      try? FileManager.default.removeItem(at: outputURL)
      throw error
    }

    return BorgVRRegistrationLevel(
      source: BorgVRRawVolumeSource(
        url: outputURL,
        offset: 0,
        size: targetSize,
        bytesPerComponent: level.source.bytesPerComponent,
        componentCount: 1,
        voxelSpacing: Vec3<Float>(
          x: level.source.voxelSpacing.x * Float(factors.x),
          y: level.source.voxelSpacing.y * Float(factors.y),
          z: level.source.voxelSpacing.z * Float(factors.z)
        )
      ),
      isSigned: level.isSigned,
      pixelPaddingValue: level.pixelPaddingValue,
      temporaryURL: outputURL
    )
  }

  private static func downsampleValues<Value: FixedWidthInteger>(
    source: UnsafePointer<Value>,
    target: UnsafeMutablePointer<Value>,
    sourceSize: Vec3<Int>,
    targetSize: Vec3<Int>,
    paddingValue: Value?,
    factors: Vec3<Int>,
    cancellationToken: BorgVRVolumeConversionCancellationToken?
  ) throws {
    let xTaps = kernelTaps(factor: factors.x)
    let yTaps = kernelTaps(factor: factors.y)
    let zTaps = kernelTaps(factor: factors.z)

    for z in 0..<targetSize.z {
      try cancellationToken?.checkCancellation()
      let sourceZCenter = z * factors.z
      for y in 0..<targetSize.y {
        let sourceYCenter = y * factors.y
        for x in 0..<targetSize.x {
          let sourceXCenter = x * factors.x
          var weightedSum: Double = 0
          var validWeight: Double = 0

          for zTap in zTaps {
            let sourceZ = reflectedIndex(sourceZCenter + zTap.offset, count: sourceSize.z)
            for yTap in yTaps {
              let sourceY = reflectedIndex(sourceYCenter + yTap.offset, count: sourceSize.y)
              for xTap in xTaps {
                let sourceX = reflectedIndex(sourceXCenter + xTap.offset, count: sourceSize.x)
                let sourceIndex = (sourceZ * sourceSize.y + sourceY) * sourceSize.x + sourceX
                let value = source[sourceIndex]
                if value == paddingValue { continue }
                let weight = Double(xTap.weight * yTap.weight * zTap.weight)
                weightedSum += Double(value) * weight
                validWeight += weight
              }
            }
          }

          let targetIndex = (z * targetSize.y + y) * targetSize.x + x
          target[targetIndex] = validWeight > 0
            ? quantize(weightedSum / validWeight, as: Value.self)
            : paddingValue ?? 0
        }
      }
    }
  }

  private struct KernelTap {
    let offset: Int
    let weight: Int
  }

  private static func kernelTaps(factor: Int) -> [KernelTap] {
    factor == 2
      ? [KernelTap(offset: -1, weight: 1),
         KernelTap(offset: 0, weight: 2),
         KernelTap(offset: 1, weight: 1)]
      : [KernelTap(offset: 0, weight: 1)]
  }

  private static func reflectedIndex(_ index: Int, count: Int) -> Int {
    guard count > 1 else { return 0 }
    if index < 0 { return -index }
    if index >= count { return 2 * count - index - 2 }
    return index
  }

  private static func reducedSize(_ size: Int, factor: Int) -> Int {
    factor == 2 ? (size + 1) / 2 : size
  }

  private static func quantize<Value: FixedWidthInteger>(
    _ value: Double,
    as: Value.Type
  ) -> Value {
    let rounded = min(max(value.rounded(), Double(Value.min)), Double(Value.max))
    return Value(clamping: Int64(rounded))
  }

  private static func checkedProduct(_ values: Int...) throws -> Int {
    var result = 1
    for value in values {
      let next = result.multipliedReportingOverflow(by: value)
      guard value > 0, !next.overflow else {
        throw BorgVRVolumeConversionError.invalidIntermediateVolumeSize
      }
      result = next.partialValue
    }
    return result
  }
}

struct BorgVRVoxelTransform: Sendable, CustomStringConvertible {
  let xAxis: Vec3<Float>
  let yAxis: Vec3<Float>
  let zAxis: Vec3<Float>
  let translation: Vec3<Float>

  static let identity = BorgVRVoxelTransform(
    xAxis: Vec3<Float>(x: 1, y: 0, z: 0),
    yAxis: Vec3<Float>(x: 0, y: 1, z: 0),
    zAxis: Vec3<Float>(x: 0, y: 0, z: 1),
    translation: .zero
  )

  init(
    metricTransform: BorgVRRigidTransform,
    referenceSpacing: Vec3<Float>,
    movingSpacing: Vec3<Float>
  ) {
    xAxis = Vec3<Float>(
      x: metricTransform.xAxis.x * referenceSpacing.x / movingSpacing.x,
      y: metricTransform.xAxis.y * referenceSpacing.x / movingSpacing.y,
      z: metricTransform.xAxis.z * referenceSpacing.x / movingSpacing.z
    )
    yAxis = Vec3<Float>(
      x: metricTransform.yAxis.x * referenceSpacing.y / movingSpacing.x,
      y: metricTransform.yAxis.y * referenceSpacing.y / movingSpacing.y,
      z: metricTransform.yAxis.z * referenceSpacing.y / movingSpacing.z
    )
    zAxis = Vec3<Float>(
      x: metricTransform.zAxis.x * referenceSpacing.z / movingSpacing.x,
      y: metricTransform.zAxis.y * referenceSpacing.z / movingSpacing.y,
      z: metricTransform.zAxis.z * referenceSpacing.z / movingSpacing.z
    )
    translation = Vec3<Float>(
      x: metricTransform.translation.x / movingSpacing.x,
      y: metricTransform.translation.y / movingSpacing.y,
      z: metricTransform.translation.z / movingSpacing.z
    )
  }

  private init(
    xAxis: Vec3<Float>,
    yAxis: Vec3<Float>,
    zAxis: Vec3<Float>,
    translation: Vec3<Float>
  ) {
    self.xAxis = xAxis
    self.yAxis = yAxis
    self.zAxis = zAxis
    self.translation = translation
  }

  func applying(to point: Vec3<Float>) -> Vec3<Float> {
    xAxis * point.x
      + yAxis * point.y
      + zAxis * point.z
      + translation
  }

  var matrixRows: [[Float]] {
    [
      [xAxis.x, yAxis.x, zAxis.x, translation.x],
      [xAxis.y, yAxis.y, zAxis.y, translation.y],
      [xAxis.z, yAxis.z, zAxis.z, translation.z],
      [0, 0, 0, 1]
    ]
  }

  var description: String {
    matrixRows.map { row in
      "[" + row.map { String(format: "%8.2f", $0) }.joined(separator: " ") + " ]"
    }.joined(separator: "\n")
  }
}

struct BorgVRRigidTransform: Sendable {
  let xAxis: Vec3<Float>
  let yAxis: Vec3<Float>
  let zAxis: Vec3<Float>
  let translation: Vec3<Float>

  static let identity = BorgVRRigidTransform(
    xAxis: Vec3<Float>(x: 1, y: 0, z: 0),
    yAxis: Vec3<Float>(x: 0, y: 1, z: 0),
    zAxis: Vec3<Float>(x: 0, y: 0, z: 1),
    translation: .zero
  )

  /// Maps reference-local metric coordinates to moving-local metric coordinates.
  func applying(to point: Vec3<Float>) -> Vec3<Float> {
    xAxis * point.x
      + yAxis * point.y
      + zAxis * point.z
      + translation
  }

  func translated(by delta: Vec3<Float>) -> BorgVRRigidTransform {
    BorgVRRigidTransform(
      xAxis: xAxis,
      yAxis: yAxis,
      zAxis: zAxis,
      translation: translation + delta
    )
  }

  func rotated(
    around axis: Vec3<Float>,
    angle: Float,
    pivot referencePivot: Vec3<Float>
  ) -> BorgVRRigidTransform {
    let movingPivot = applying(to: referencePivot)
    return BorgVRRigidTransform(
      xAxis: Self.rotate(xAxis, around: axis, angle: angle),
      yAxis: Self.rotate(yAxis, around: axis, angle: angle),
      zAxis: Self.rotate(zAxis, around: axis, angle: angle),
      translation: Self.rotate(
        translation - movingPivot,
        around: axis,
        angle: angle
      ) + movingPivot
    )
  }

  private static func rotate(
    _ vector: Vec3<Float>,
    around axis: Vec3<Float>,
    angle: Float
  ) -> Vec3<Float> {
    let cosine = cos(angle)
    let sine = sin(angle)
    return vector * cosine
      + axis.cross(vector) * sine
      + axis * (axis.dot(vector) * (1 - cosine))
  }
}

extension BorgVRUnbrickedVolume {
  var metricCenter: Vec3<Float> {
    Vec3<Float>(
      x: Float(max(0, source.size.x - 1)) * source.voxelSpacing.x * 0.5,
      y: Float(max(0, source.size.y - 1)) * source.voxelSpacing.y * 0.5,
      z: Float(max(0, source.size.z - 1)) * source.voxelSpacing.z * 0.5
    )
  }

  func dicomTransform(to moving: BorgVRUnbrickedVolume) -> BorgVRRigidTransform? {
    guard let frameOfReferenceUID,
          frameOfReferenceUID == moving.frameOfReferenceUID,
          let origin,
          let movingOrigin = moving.origin,
          let movingOrientation = moving.orientation,
          let rotation = orientationTransform(to: moving) else {
      return nil
    }
    let originDelta = origin - movingOrigin
    return BorgVRRigidTransform(
      xAxis: rotation.xAxis,
      yAxis: rotation.yAxis,
      zAxis: rotation.zAxis,
      translation: Vec3<Float>(
        x: originDelta.dot(movingOrientation.xAxis),
        y: originDelta.dot(movingOrientation.yAxis),
        z: originDelta.dot(movingOrientation.zAxis)
      )
    )
  }

  fileprivate func orientationTransform(
    to moving: BorgVRUnbrickedVolume
  ) -> BorgVRRigidTransform? {
    guard let orientation,
          let movingOrientation = moving.orientation else {
      return nil
    }
    return BorgVRRigidTransform(
      xAxis: Vec3<Float>(
        x: movingOrientation.xAxis.dot(orientation.xAxis),
        y: movingOrientation.yAxis.dot(orientation.xAxis),
        z: movingOrientation.zAxis.dot(orientation.xAxis)
      ),
      yAxis: Vec3<Float>(
        x: movingOrientation.xAxis.dot(orientation.yAxis),
        y: movingOrientation.yAxis.dot(orientation.yAxis),
        z: movingOrientation.zAxis.dot(orientation.yAxis)
      ),
      zAxis: Vec3<Float>(
        x: movingOrientation.xAxis.dot(orientation.zAxis),
        y: movingOrientation.yAxis.dot(orientation.zAxis),
        z: movingOrientation.zAxis.dot(orientation.zAxis)
      ),
      translation: .zero
    )
  }
}

private struct BorgVRRegistrationMetricEvaluator {
  let sampleCount: Int
  let binCount: Int
  let evaluate: (BorgVRRigidTransform) throws -> BorgVRRegistrationMetricEvaluation
}

enum BorgVRRegistrationSampling {
  /// Fixed spatial jitter: identical for every evaluation and every registration run.
  static func position(x: Int, y: Int, z: Int, size: Vec3<Int>) -> Vec3<Float> {
    var state = UInt64(x) &* 0xD6E8FEB86659FD93
      ^ UInt64(y) &* 0xA5A3564E27F8862F
      ^ UInt64(z) &* 0x9E3779B97F4A7C15
    func coordinate(_ index: Int, count: Int) -> Float {
      guard count > 1 else { return 0 }
      state &+= 0x9E3779B97F4A7C15
      var bits = state
      bits = (bits ^ (bits >> 30)) &* 0xBF58476D1CE4E5B9
      bits = (bits ^ (bits >> 27)) &* 0x94D049BB133111EB
      bits ^= bits >> 31
      let offset = (Float(bits >> 41) + 0.5) / 8_388_608 - 0.5
      let point = Float(index) + offset
      let maximum = Float(count - 1)
      // Reflect boundary samples rather than dropping or clamping them to voxel centers.
      if point < 0 { return -point }
      if point > maximum { return 2 * maximum - point }
      return point
    }
    return Vec3(x: coordinate(x, count: size.x), y: coordinate(y, count: size.y),
      z: coordinate(z, count: size.z))
  }
}

private struct BorgVRRegistrationMetricEvaluation {
  let nmi: Double
  let overlap: Double
}

private final class BorgVRNormalizedMutualInformation<
  ReferenceValue: FixedWidthInteger,
  MovingValue: FixedWidthInteger
> {
  private struct ReferenceSample {
    let position: Vec3<Float>
    let bin: Int
  }

  private static var maximumSampleCount: Int { 1_000_000 }

  private let referenceAccessor: RawFileAccessor
  private let movingAccessor: RawFileAccessor
  private let binCount: Int
  private let referenceSamples: [ReferenceSample]
  private let movingSampler: BorgVRIntegerVolumeSampler<MovingValue>
  private let referenceSpacing: Vec3<Float>
  private let movingSpacing: Vec3<Float>
  private let movingMinimum: Double
  private let movingBinScale: Double
  private let cancellationToken: BorgVRVolumeConversionCancellationToken?
  private var jointHistogram: [Double]
  private var referenceHistogram: [Double]
  private var movingHistogram: [Double]

  init(
    reference: BorgVRRegistrationLevel,
    moving: BorgVRRegistrationLevel,
    cancellationToken: BorgVRVolumeConversionCancellationToken?
  ) throws {
    referenceAccessor = try RawFileAccessor(
      filename: reference.source.url.path,
      size: reference.size,
      bytesPerComponent: reference.source.bytesPerComponent,
      componentCount: 1,
      voxelSpacing: reference.source.voxelSpacing,
      offset: reference.source.offset,
      readOnly: true
    )
    movingAccessor = try RawFileAccessor(
      filename: moving.source.url.path,
      size: moving.size,
      bytesPerComponent: moving.source.bytesPerComponent,
      componentCount: 1,
      voxelSpacing: moving.source.voxelSpacing,
      offset: moving.source.offset,
      readOnly: true
    )
    guard referenceAccessor.supportsAlignedTypedAccess,
          movingAccessor.supportsAlignedTypedAccess else {
      throw BorgVRVolumeConversionError.incompatibleFusionSampleFormats
    }

    let referenceValues = UnsafePointer(
      referenceAccessor.mappedMemory.assumingMemoryBound(to: ReferenceValue.self)
    )
    let movingValues = UnsafePointer(
      movingAccessor.mappedMemory.assumingMemoryBound(to: MovingValue.self)
    )
    referenceSpacing = reference.source.voxelSpacing
    movingSpacing = moving.source.voxelSpacing
    self.cancellationToken = cancellationToken
    let referencePadding = reference.pixelPaddingValue.map {
      ReferenceValue(truncatingIfNeeded: $0)
    }
    let movingPadding = moving.pixelPaddingValue.map {
      MovingValue(truncatingIfNeeded: $0)
    }
    movingSampler = BorgVRIntegerVolumeSampler(
      values: movingValues,
      size: moving.size,
      paddingValue: movingPadding
    )
    let referenceSampler = BorgVRIntegerVolumeSampler(
      values: referenceValues, size: reference.size, paddingValue: referencePadding
    )

    let referenceStride = Self.samplingStride(for: reference.size)
    var rawSamples: [(position: Vec3<Float>, value: Double)] = []
    rawSamples.reserveCapacity(Self.maximumSampleCount)
    var referenceRangeValues: [Double] = []
    referenceRangeValues.reserveCapacity(Self.maximumSampleCount)
    var sampleIndex = 0
    for z in Self.sampleIndices(count: reference.size.z, stride: referenceStride) {
      try cancellationToken?.checkCancellation()
      for y in Self.sampleIndices(count: reference.size.y, stride: referenceStride) {
        for x in Self.sampleIndices(count: reference.size.x, stride: referenceStride) {
          let value = referenceValues[(z * reference.size.y + y) * reference.size.x + x]
          if value == referencePadding { continue }
          // Keep the original intensity bounds; only the spatial sampling changes.
          referenceRangeValues.append(Double(value))
          let jittered = BorgVRRegistrationSampling.position(x: x, y: y, z: z, size: reference.size)
          let position = Vec3<Float>(x: Self.snapToVoxel(jittered.x),
            y: Self.snapToVoxel(jittered.y), z: Self.snapToVoxel(jittered.z))
          guard let numericValue = referenceSampler.trilinear(at: position) else { continue }
          rawSamples.append((
            position: position,
            value: numericValue
          ))
          sampleIndex += 1
          if sampleIndex & 4095 == 0 {
            try cancellationToken?.checkCancellation()
          }
        }
      }
    }

    let selectedBinCount = Self.histogramBinCount(for: rawSamples.count)
    binCount = selectedBinCount
    let referenceBounds = Self.robustIntensityBounds(referenceRangeValues)
    let referenceMinimum = referenceBounds.minimum
    let referenceRange = referenceBounds.maximum - referenceBounds.minimum
    let referenceScale = referenceRange > 0
      ? Double(selectedBinCount - 1) / referenceRange
      : 0
    referenceSamples = rawSamples.map {
      ReferenceSample(
        position: $0.position,
        bin: Self.histogramBin(
          value: $0.value,
          minimum: referenceMinimum,
          scale: referenceScale,
          binCount: selectedBinCount
        )
      )
    }

    let movingStride = Self.samplingStride(for: moving.size)
    var sampledMovingValues: [Double] = []
    sampledMovingValues.reserveCapacity(Self.maximumSampleCount)
    for z in Self.sampleIndices(count: moving.size.z, stride: movingStride) {
      try cancellationToken?.checkCancellation()
      for y in Self.sampleIndices(count: moving.size.y, stride: movingStride) {
        for x in Self.sampleIndices(count: moving.size.x, stride: movingStride) {
          let value = movingValues[(z * moving.size.y + y) * moving.size.x + x]
          if value == movingPadding { continue }
          sampledMovingValues.append(Double(value))
        }
      }
    }
    let movingBounds = Self.robustIntensityBounds(sampledMovingValues)
    movingMinimum = movingBounds.minimum
    let movingRange = movingBounds.maximum - movingBounds.minimum
    movingBinScale = movingRange > 0
      ? Double(selectedBinCount - 1) / movingRange
      : 0
    jointHistogram = [Double](
      repeating: 0,
      count: selectedBinCount * selectedBinCount
    )
    referenceHistogram = [Double](repeating: 0, count: selectedBinCount)
    movingHistogram = [Double](repeating: 0, count: selectedBinCount)
  }

  var evaluator: BorgVRRegistrationMetricEvaluator {
    BorgVRRegistrationMetricEvaluator(
      sampleCount: referenceSamples.count,
      binCount: binCount,
      evaluate: { [self] transform in
        try evaluate(transform)
      }
    )
  }

  private func evaluate(
    _ transform: BorgVRRigidTransform
  ) throws -> BorgVRRegistrationMetricEvaluation {
    guard referenceSamples.count >= 2,
          movingMinimum.isFinite,
          movingBinScale > 0 else {
      return BorgVRRegistrationMetricEvaluation(nmi: -Double.infinity, overlap: 0)
    }
    for index in jointHistogram.indices { jointHistogram[index] = 0 }
    for index in referenceHistogram.indices { referenceHistogram[index] = 0 }
    for index in movingHistogram.indices { movingHistogram[index] = 0 }

    var validPairCount = 0
    let voxelTransform = BorgVRVoxelTransform(
      metricTransform: transform,
      referenceSpacing: referenceSpacing,
      movingSpacing: movingSpacing
    )
    for (index, sample) in referenceSamples.enumerated() {
      if index & 4095 == 0 {
        try cancellationToken?.checkCancellation()
      }
      let movingPoint = voxelTransform.applying(to: sample.position)
      let movingCoordinate = Vec3<Float>(
        x: Self.snapToVoxel(movingPoint.x),
        y: Self.snapToVoxel(movingPoint.y),
        z: Self.snapToVoxel(movingPoint.z)
      )
      guard let movingValue = movingSampler.trilinear(at: movingCoordinate) else {
        continue
      }
      let movingBin = Self.histogramBin(
        value: movingValue,
        minimum: movingMinimum,
        scale: movingBinScale,
        binCount: binCount
      )
      jointHistogram[sample.bin * binCount + movingBin] += 1
      validPairCount += 1
    }

    let minimumPairCount = min(
      referenceSamples.count,
      max(16, referenceSamples.count / 20)
    )
    let overlap = Double(validPairCount) / Double(referenceSamples.count)
    guard validPairCount >= minimumPairCount else {
      return BorgVRRegistrationMetricEvaluation(
        nmi: -Double.infinity,
        overlap: overlap
      )
    }

    for referenceBin in 0..<binCount {
      let rowOffset = referenceBin * binCount
      for movingBin in 0..<binCount {
        let count = jointHistogram[rowOffset + movingBin]
        referenceHistogram[referenceBin] += count
        movingHistogram[movingBin] += count
      }
    }
    let totalWeight = Double(validPairCount)
    let referenceEntropy = Self.entropy(referenceHistogram, totalWeight: totalWeight)
    let movingEntropy = Self.entropy(movingHistogram, totalWeight: totalWeight)
    let jointEntropy = Self.entropy(jointHistogram, totalWeight: totalWeight)
    guard referenceEntropy > 0,
          movingEntropy > 0,
          jointEntropy > 0 else {
      return BorgVRRegistrationMetricEvaluation(
        nmi: -Double.infinity,
        overlap: overlap
      )
    }
    return BorgVRRegistrationMetricEvaluation(
      nmi: (referenceEntropy + movingEntropy) / jointEntropy,
      overlap: overlap
    )
  }

  private static func entropy(_ histogram: [Double], totalWeight: Double) -> Double {
    var result: Double = 0
    for count in histogram where count > 0 {
      let probability = count / totalWeight
      result -= probability * log(probability)
    }
    return result
  }

  private static func samplingStride(for size: Vec3<Int>) -> Int {
    var stride = 1
    while sampledCount(size: size, stride: stride) > maximumSampleCount {
      stride += 1
    }
    return stride
  }

  private static func sampledCount(size: Vec3<Int>, stride: Int) -> Int {
    ((size.x + stride - 1) / stride)
      * ((size.y + stride - 1) / stride)
      * ((size.z + stride - 1) / stride)
  }

  private static func sampleIndices(count: Int, stride: Int) -> StrideTo<Int> {
    Swift.stride(from: min(stride / 2, count - 1), to: count, by: stride)
  }

  private static func histogramBin(
    value: Double,
    minimum: Double,
    scale: Double,
    binCount: Int
  ) -> Int {
    let coordinate = (value - minimum) * scale
    return min(max(Int(coordinate.rounded()), 0), binCount - 1)
  }

  private static func histogramBinCount(for sampleCount: Int) -> Int {
    if sampleCount >= 250_000 { return 256 }
    if sampleCount >= 50_000 { return 128 }
    return 64
  }

  private static func robustIntensityBounds(
    _ values: [Double]
  ) -> (minimum: Double, maximum: Double) {
    guard !values.isEmpty else { return (.infinity, -.infinity) }
    let sorted = values.sorted()
    let lastIndex = sorted.count - 1
    let lower = sorted[Int(Double(lastIndex) * 0.005)]
    let upper = sorted[Int(Double(lastIndex) * 0.995)]
    if upper > lower { return (lower, upper) }
    return (sorted[0], sorted[lastIndex])
  }

  private static func snapToVoxel(_ coordinate: Float) -> Float {
    let rounded = coordinate.rounded()
    return abs(coordinate - rounded) < 0.0001 ? rounded : coordinate
  }
}

private enum BorgVRRigidRegistrationOptimizer {
  struct Result {
    let transform: BorgVRRigidTransform
    let initialEvaluation: BorgVRRegistrationMetricEvaluation
    let finalEvaluation: BorgVRRegistrationMetricEvaluation
    let triedTransformationCount: Int
  }

  static func optimize(
    initialTransform: BorgVRRigidTransform,
    reference: BorgVRRegistrationLevel,
    moving: BorgVRRegistrationLevel,
    evaluator: BorgVRRegistrationMetricEvaluator
  ) throws -> Result {
    let referenceExtent = Vec3<Float>(
      x: Float(max(0, reference.size.x - 1)) * reference.source.voxelSpacing.x,
      y: Float(max(0, reference.size.y - 1)) * reference.source.voxelSpacing.y,
      z: Float(max(0, reference.size.z - 1)) * reference.source.voxelSpacing.z
    )
    let referenceCenter = referenceExtent * 0.5
    let radius = max(referenceExtent.magnitude * 0.5, maximumSpacing(reference, moving))
    var translationSteps = Vec3<Float>(
      x: 2 * max(reference.source.voxelSpacing.x, moving.source.voxelSpacing.x),
      y: 2 * max(reference.source.voxelSpacing.y, moving.source.voxelSpacing.y),
      z: 2 * max(reference.source.voxelSpacing.z, moving.source.voxelSpacing.z)
    )
    let largestTranslationStep = max(
      translationSteps.x,
      max(translationSteps.y, translationSteps.z)
    )
    var rotationStep = min(
      5 * .pi / 180,
      max(0.5 * .pi / 180, largestTranslationStep / radius)
    )
    let minimumTranslationSteps = translationSteps / 64
    let minimumRotationStep = rotationStep / 64

    let initialEvaluation = try evaluator.evaluate(initialTransform)
    // Different crops can lose substantial grid overlap at the correct pose. Keep a
    // lower bound against tiny-overlap matches, not a constraint to the initial crop.
    let minimumOverlap = initialEvaluation.nmi.isFinite
      ? max(0.05, initialEvaluation.overlap * 0.50)
      : 0.05
    var currentTransform = initialTransform
    var currentEvaluation = initialEvaluation
    var currentMerit = merit(
      currentEvaluation,
      initialOverlap: initialEvaluation.overlap,
      minimumOverlap: minimumOverlap
    )
    var triedTransformationCount = 0
    let candidateCountPerRound = 12
    let maximumOptimizationRoundCount = 100
    let maximumTriedTransformationCount = maximumOptimizationRoundCount
      * candidateCountPerRound
    let scoreEpsilon = 1e-5

    while triedTransformationCount + candidateCountPerRound
      <= maximumTriedTransformationCount {
      var bestTransform = currentTransform
      var bestEvaluation = currentEvaluation
      var bestMerit = currentMerit
      for parameter in 0..<6 {
        for direction: Float in [-1, 1] {
          let candidate = candidateTransform(
            from: currentTransform,
            parameter: parameter,
            direction: direction,
            translationSteps: translationSteps,
            rotationStep: rotationStep,
            referenceCenter: referenceCenter
          )
          let candidateEvaluation = try evaluator.evaluate(candidate)
          let candidateMerit = merit(
            candidateEvaluation,
            initialOverlap: initialEvaluation.overlap,
            minimumOverlap: minimumOverlap
          )
          triedTransformationCount += 1
          if candidateMerit > bestMerit + scoreEpsilon {
            bestMerit = candidateMerit
            bestEvaluation = candidateEvaluation
            bestTransform = candidate
          }
        }
      }

      if bestMerit > currentMerit + scoreEpsilon {
        currentTransform = bestTransform
        currentEvaluation = bestEvaluation
        currentMerit = bestMerit
      } else {
        translationSteps = translationSteps / 2
        rotationStep /= 2
        if translationSteps.x <= minimumTranslationSteps.x,
           translationSteps.y <= minimumTranslationSteps.y,
           translationSteps.z <= minimumTranslationSteps.z,
           rotationStep <= minimumRotationStep {
          break
        }
      }
    }
    if initialEvaluation.nmi.isFinite,
       currentEvaluation.nmi < initialEvaluation.nmi + 0.0001 {
      currentTransform = initialTransform
      currentEvaluation = initialEvaluation
    }
    return Result(
      transform: currentTransform,
      initialEvaluation: initialEvaluation,
      finalEvaluation: currentEvaluation,
      triedTransformationCount: triedTransformationCount
    )
  }

  private static func merit(
    _ evaluation: BorgVRRegistrationMetricEvaluation,
    initialOverlap: Double,
    minimumOverlap: Double
  ) -> Double {
    guard evaluation.nmi.isFinite,
          evaluation.overlap >= minimumOverlap else {
      return -Double.infinity
    }
    let overlapLoss = max(0, initialOverlap - evaluation.overlap)
      / max(initialOverlap, 0.05)
    // Overlap is a weak regularizer; it must not outweigh anatomical agreement.
    return evaluation.nmi - 0.02 * overlapLoss
  }

  private static func candidateTransform(
    from transform: BorgVRRigidTransform,
    parameter: Int,
    direction: Float,
    translationSteps: Vec3<Float>,
    rotationStep: Float,
    referenceCenter: Vec3<Float>
  ) -> BorgVRRigidTransform {
    switch parameter {
      case 0:
        return transform.translated(
          by: Vec3<Float>(x: direction * translationSteps.x, y: 0, z: 0)
        )
      case 1:
        return transform.translated(
          by: Vec3<Float>(x: 0, y: direction * translationSteps.y, z: 0)
        )
      case 2:
        return transform.translated(
          by: Vec3<Float>(x: 0, y: 0, z: direction * translationSteps.z)
        )
      case 3:
        return transform.rotated(
          around: Vec3<Float>(x: 1, y: 0, z: 0),
          angle: direction * rotationStep,
          pivot: referenceCenter
        )
      case 4:
        return transform.rotated(
          around: Vec3<Float>(x: 0, y: 1, z: 0),
          angle: direction * rotationStep,
          pivot: referenceCenter
        )
      default:
        return transform.rotated(
          around: Vec3<Float>(x: 0, y: 0, z: 1),
          angle: direction * rotationStep,
          pivot: referenceCenter
        )
    }
  }

  private static func maximumSpacing(
    _ reference: BorgVRRegistrationLevel,
    _ moving: BorgVRRegistrationLevel
  ) -> Float {
    max(
      reference.source.voxelSpacing.x,
      reference.source.voxelSpacing.y,
      reference.source.voxelSpacing.z,
      moving.source.voxelSpacing.x,
      moving.source.voxelSpacing.y,
      moving.source.voxelSpacing.z
    )
  }
}

enum BorgVRVolumeRigidRegistration {
  private static let minimumAxisLength = 16

  private struct Level: Sendable {
    let reference: BorgVRRegistrationLevel
    let moving: BorgVRRegistrationLevel
  }

  static func register(
    reference: BorgVRUnbrickedVolume,
    moving: BorgVRUnbrickedVolume,
    logger: LoggerBase?,
    cancellationToken: BorgVRVolumeConversionCancellationToken? = nil
  ) throws -> BorgVRVoxelTransform {
    guard reference.source.componentCount == 1,
          moving.source.componentCount == 1,
          reference.source.bytesPerComponent == moving.source.bytesPerComponent else {
      throw BorgVRVolumeConversionError.incompatibleFusionSampleFormats
    }

    let sharedFrameTransform = reference.dicomTransform(to: moving)
    let initialTransform = sharedFrameTransform
      ?? centeredInitialTransform(reference: reference, moving: moving)
    if sharedFrameTransform != nil {
      logger?.info(String(localized: "Initializing volume registration from the shared frame of reference.", table: "ImportMessages"))
    } else {
      logger?.info(
        String(localized: "Volumes do not share a usable coordinate frame; aligning their physical centers.", table: "ImportMessages")
      )
    }
    let initialVoxelTransform = BorgVRVoxelTransform(
      metricTransform: initialTransform,
      referenceSpacing: reference.source.voxelSpacing,
      movingSpacing: moving.source.voxelSpacing
    )
    logger?.info(String(format: String(localized: "Initial volume voxel transform:\n%@", table: "ImportMessages"),
      initialVoxelTransform.description))
    logger?.info(String(localized: "Starting recursive rigid volume registration.", table: "ImportMessages"))
    let result = try register(
      level: Level(
        reference: registrationLevel(from: reference),
        moving: registrationLevel(from: moving)
      ),
      dicomInitialTransform: initialTransform,
      logger: logger,
      cancellationToken: cancellationToken
    )
    let voxelTransform = BorgVRVoxelTransform(
      metricTransform: result,
      referenceSpacing: reference.source.voxelSpacing,
      movingSpacing: moving.source.voxelSpacing
    )
    logger?.info(String(format: String(localized: "Final volume voxel transform:\n%@", table: "ImportMessages"),
      voxelTransform.description))
    return voxelTransform
  }

  private static func register(
    level: Level,
    dicomInitialTransform: BorgVRRigidTransform,
    logger: LoggerBase?,
    cancellationToken: BorgVRVolumeConversionCancellationToken?
  ) throws -> BorgVRRigidTransform {
    try cancellationToken?.checkCancellation()

    let referenceFactors = downsamplingFactors(for: level.reference.size)
    let movingFactors = downsamplingFactors(for: level.moving.size)
    let initialTransform: BorgVRRigidTransform
    if referenceFactors != nil || movingFactors != nil {
      let smallerLevel = Level(
        reference: try downsample(
          level.reference,
          factors: referenceFactors,
          cancellationToken: cancellationToken
        ),
        moving: try downsample(
          level.moving,
          factors: movingFactors,
          cancellationToken: cancellationToken
        )
      )
      initialTransform = try register(
        level: smallerLevel,
        dicomInitialTransform: dicomInitialTransform,
        logger: logger,
        cancellationToken: cancellationToken
      )
    } else {
      initialTransform = dicomInitialTransform
    }

    logger?.info(String(format: String(localized:
      "Optimizing volume registration level %ld x %ld x %ld / %ld x %ld x %ld.", table: "ImportMessages"),
      level.reference.size.x, level.reference.size.y, level.reference.size.z,
      level.moving.size.x, level.moving.size.y, level.moving.size.z))
    return try optimize(
      level: level,
      initialTransform: initialTransform,
      logger: logger,
      cancellationToken: cancellationToken
    )
  }

  private static func optimize(
    level: Level,
    initialTransform: BorgVRRigidTransform,
    logger: LoggerBase?,
    cancellationToken: BorgVRVolumeConversionCancellationToken?
  ) throws -> BorgVRRigidTransform {
    try cancellationToken?.checkCancellation()
    let evaluator = try makeMetricEvaluator(
      level: level,
      cancellationToken: cancellationToken
    )
    let result = try BorgVRRigidRegistrationOptimizer.optimize(
      initialTransform: initialTransform,
      reference: level.reference,
      moving: level.moving,
      evaluator: evaluator
    )
    if result.finalEvaluation.nmi.isFinite {
      logger?.info(String(format: String(localized:
        "Volume registration level optimized using %ld samples, %ld x %ld histogram bins and %ld tried transformations (NMI %.6f -> %.6f, overlap %.1f%% -> %.1f%%).",
        table: "ImportMessages"), evaluator.sampleCount, evaluator.binCount, evaluator.binCount,
        result.triedTransformationCount, result.initialEvaluation.nmi, result.finalEvaluation.nmi,
        result.initialEvaluation.overlap * 100, result.finalEvaluation.overlap * 100))
    } else {
      logger?.warning(
        String(localized: "Volume registration level contains insufficient intensity information or overlap; keeping its initial transform.",
          table: "ImportMessages")
      )
    }
    return result.transform
  }

  private static func makeMetricEvaluator(
    level: Level,
    cancellationToken: BorgVRVolumeConversionCancellationToken?
  ) throws -> BorgVRRegistrationMetricEvaluator {
    switch (
      level.reference.source.bytesPerComponent,
      level.reference.isSigned,
      level.moving.isSigned
    ) {
      case (1, false, false):
        return try makeMetricEvaluator(
          level: level,
          referenceType: UInt8.self,
          movingType: UInt8.self,
          cancellationToken: cancellationToken
        )
      case (1, false, true):
        return try makeMetricEvaluator(
          level: level,
          referenceType: UInt8.self,
          movingType: Int8.self,
          cancellationToken: cancellationToken
        )
      case (1, true, false):
        return try makeMetricEvaluator(
          level: level,
          referenceType: Int8.self,
          movingType: UInt8.self,
          cancellationToken: cancellationToken
        )
      case (1, true, true):
        return try makeMetricEvaluator(
          level: level,
          referenceType: Int8.self,
          movingType: Int8.self,
          cancellationToken: cancellationToken
        )
      case (2, false, false):
        return try makeMetricEvaluator(
          level: level,
          referenceType: UInt16.self,
          movingType: UInt16.self,
          cancellationToken: cancellationToken
        )
      case (2, false, true):
        return try makeMetricEvaluator(
          level: level,
          referenceType: UInt16.self,
          movingType: Int16.self,
          cancellationToken: cancellationToken
        )
      case (2, true, false):
        return try makeMetricEvaluator(
          level: level,
          referenceType: Int16.self,
          movingType: UInt16.self,
          cancellationToken: cancellationToken
        )
      case (2, true, true):
        return try makeMetricEvaluator(
          level: level,
          referenceType: Int16.self,
          movingType: Int16.self,
          cancellationToken: cancellationToken
        )
      case (4, false, false):
        return try makeMetricEvaluator(
          level: level,
          referenceType: UInt32.self,
          movingType: UInt32.self,
          cancellationToken: cancellationToken
        )
      case (4, false, true):
        return try makeMetricEvaluator(
          level: level,
          referenceType: UInt32.self,
          movingType: Int32.self,
          cancellationToken: cancellationToken
        )
      case (4, true, false):
        return try makeMetricEvaluator(
          level: level,
          referenceType: Int32.self,
          movingType: UInt32.self,
          cancellationToken: cancellationToken
        )
      case (4, true, true):
        return try makeMetricEvaluator(
          level: level,
          referenceType: Int32.self,
          movingType: Int32.self,
          cancellationToken: cancellationToken
        )
      default:
        throw BorgVRVolumeConversionError.incompatibleFusionSampleFormats
    }
  }

  private static func makeMetricEvaluator<
    ReferenceValue: FixedWidthInteger,
    MovingValue: FixedWidthInteger
  >(
    level: Level,
    referenceType: ReferenceValue.Type,
    movingType: MovingValue.Type,
    cancellationToken: BorgVRVolumeConversionCancellationToken?
  ) throws -> BorgVRRegistrationMetricEvaluator {
    _ = referenceType
    _ = movingType
    return try BorgVRNormalizedMutualInformation<ReferenceValue, MovingValue>(
      reference: level.reference,
      moving: level.moving,
      cancellationToken: cancellationToken
    ).evaluator
  }

  private static func downsamplingFactors(for size: Vec3<Int>) -> Vec3<Int>? {
    let factors = Vec3<Int>(
      x: canDownsample(size.x) ? 2 : 1,
      y: canDownsample(size.y) ? 2 : 1,
      z: canDownsample(size.z) ? 2 : 1
    )
    return factors == Vec3<Int>(repeating: 1) ? nil : factors
  }

  private static func canDownsample(_ size: Int) -> Bool {
    size > 1 && (size + 1) / 2 >= minimumAxisLength
  }

  private static func downsample(
    _ level: BorgVRRegistrationLevel,
    factors: Vec3<Int>?,
    cancellationToken: BorgVRVolumeConversionCancellationToken?
  ) throws -> BorgVRRegistrationLevel {
    guard let factors else { return level }
    return try BorgVRRegistrationDownsampler.downsample(
      level,
      factors: factors,
      cancellationToken: cancellationToken
    )
  }

  private static func registrationLevel(
    from volume: BorgVRUnbrickedVolume
  ) -> BorgVRRegistrationLevel {
    BorgVRRegistrationLevel(
      source: volume.source,
      isSigned: volume.channels.first?.isSigned ?? false,
      pixelPaddingValue: volume.channels.first?.pixelPaddingValue,
      temporaryURL: nil
    )
  }

  private static func centeredInitialTransform(
    reference: BorgVRUnbrickedVolume,
    moving: BorgVRUnbrickedVolume
  ) -> BorgVRRigidTransform {
    let rotation = reference.orientationTransform(to: moving) ?? .identity
    return BorgVRRigidTransform(
      xAxis: rotation.xAxis,
      yAxis: rotation.yAxis,
      zAxis: rotation.zAxis,
      translation: moving.metricCenter - rotation.applying(to: reference.metricCenter)
    )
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
