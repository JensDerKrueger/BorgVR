#if canImport(BorgVRTF1DEditor)
import BorgVRTF1DEditor
#endif
import CryptoKit
import Foundation
import Metal

/**
 An enum representing errors that can occur in 1D transfer function operations.

 Currently, it supports an error for mismatched data counts.
 */
enum TransferFunction1DError: Error, LocalizedError {
  case mismatchedDataCount(expected: Int, found: Int)
  case noDeviceSet
  case invalidEntryCount

  var errorDescription: String? {
    switch self {
      case .mismatchedDataCount(let expected, let found):
        return "Mismatched data count: expected \(expected), found \(found)"
      case .noDeviceSet:
        return "No Metal device set for transfer function."
      case .invalidEntryCount:
        return "Transfer functions require 1...65536 entries."
    }
  }
}

/// Summed-area table of visible 2D texels. Built once per LUT revision and
/// threshold, shared by value with the asynchronous brick visibility snapshots.
private struct TransferVisibility2D {
  let revision: UInt64
  let threshold: Float
  private let sums: [Int32]
  private static let width = 257

  init(pixels: [SIMD4<UInt8>], revision: UInt64, threshold: Float) {
    self.revision = revision
    self.threshold = threshold
    let stride = Self.width
    var sums = [Int32](repeating: 0, count: stride * stride)
    for y in 0..<256 {
      var row: Int32 = 0
      for x in 0..<256 {
        let opacity = pixels[y * 256 + x].w
        if opacity > 0 && Float(opacity) / 255 >= threshold { row += 1 }
        let i = (y + 1) * stride + x + 1
        sums[i] = sums[i - stride] + row
      }
    }
    self.sums = sums
  }

  func isEmpty(range: BORGVRComponentRange, maximum: Float, gradient: ClosedRange<UInt8>) -> Bool {
    // Match the Metal LUT's [0,255] center coordinates with a one-texel safety margin.
    let scale = 255 / maximum
    let left = max(0, Int((Float(range.minValue) * scale).rounded(.down)) - 1)
    let right = min(256, Int((Float(range.maxValue) * scale).rounded(.up)) + 2)
    guard left < right else { return false }
    let top = max(0, Int(gradient.lowerBound) - 1) * Self.width
    let bottom = min(256, Int(gradient.upperBound) + 2) * Self.width
    return sums[bottom + right] - sums[bottom + left] == sums[top + right] - sums[top + left]
  }
}

/**
 A 1D transfer function used for volume rendering.

 TransferFunction1D stores an array of color values (as SIMD4<UInt8>) that define the transfer
 function. It supports resampling, smoothing, and updating texture data for rendering.
 */
#if os(visionOS)
@Observable
#endif
class TransferFunction1D: Equatable {
  struct SmoothStepOperation: Sendable {
    let start: Float
    let shift: Float
    let channels: [Int]
    let reverse: Bool

    init(start: Float, shift: Float, channels: [Int], reverse: Bool = false) {
      self.start = start
      self.shift = shift
      self.channels = channels
      self.reverse = reverse
    }
  }

  static let defaultEntryCount = 4096
  static let maximumEntryCount = BorgVRTransferFunctionFormat.maximumEntryCount
  static let maximumDescriptionByteCount = BorgVRTransferFunctionFormat.maximumDescriptionByteCount
  static let maximumFileByteCount = BorgVRTransferFunctionFormat.maximumFileByteCount

  /// The transfer function data represented as an array of RGBA values.
  private(set) var data: [SIMD4<UInt8>]
  private(set) var mixerRecipe: TF1DMix?
  /// Incremented whenever the sample data changes so views can redraw without hashing the array.
  private(set) var revision: UInt64 = 0

  /// The minimum index whose alpha contributes to the brick visibility test.
  private(set) var minIndex: Int = -1
  /// The maximum index whose alpha contributes to the brick visibility test.
  private(set) var maxIndex: Int = -1
  private var alphaEpsilon: Float = 0
  private var visibility2D: TransferVisibility2D?

  /// Raw scalar width of one TF texel, used by the linear-filter support bounds.
  private var bias: Float = 1.0
  /// A factor used for adjusting texture lookup.
  private(set) var textureBias: Float = 1.0

  /// The Metal texture used for rendering the transfer function.
  private var texture: MTLTexture?
  /// Indicates that the existing Metal texture needs new sample data.
  private var textureNeedsUpload = true
  /// The Metal device used to create the texture.
  private var device: MTLDevice?
  /// Serial worker that coalesces expensive interactive TF updates.
  private let smoothStepQueue = DispatchQueue(
    label: "TransferFunction1D.smoothStep",
    qos: .userInitiated
  )
  private let smoothStepGenerationLock = NSLock()
  private var smoothStepGeneration: UInt64 = 0

  /**
   Initializes a new TransferFunction1D with the specified bin count

   The number of entries in the transfer function is count (default is defaultEntryCount).

   - Parameter count: The number of elemtns per entry .
   */
  init(count: Int = TransferFunction1D.defaultEntryCount) {
    self.data = Array(repeating: .init(0, 0, 0, 0), count: count)
    reset()
  }

  /**
   Creates a new TransferFunction1D by copying data from another instance.

   - Parameter other: The TransferFunction1D instance to copy from.
   */
  init(copyFrom other: TransferFunction1D) {
    self.data = other.data
    self.revision = other.revision
    self.mixerRecipe = other.mixerRecipe
    self.minIndex = other.minIndex
    self.maxIndex = other.maxIndex
    self.alphaEpsilon = other.alphaEpsilon
    self.visibility2D = other.visibility2D
    self.texture = nil
    self.textureNeedsUpload = true
    self.device = nil
    self.bias = other.bias
    self.textureBias = other.textureBias
  }

  /// Construct file/preset data without creating or uploading a Metal texture.
  init(samples: [SIMD4<UInt8>]) throws {
    guard (1...Self.maximumEntryCount).contains(samples.count) else {
      throw TransferFunction1DError.invalidEntryCount
    }
    self.data = samples
    updateDataDependencies()
  }

  /**
   Creates a new TransferFunction1D by loading the data from a data object

   - Parameter from: The data object to extract the data from
   - Throws: `mismatchedDataCount` if data extraction fails
   */
  init(from data: Data) throws {
    self.data = try Self.parseTransferFunctionData(data).samples
    updateDataDependencies()
  }

  /**
   Creates a new TransferFunction1D by loading the data from a file

   - Parameter from: The url of the file to loaded
   - Throws: `mismatchedDataCount` if data extraction fails
   */
  convenience init(from url: URL) throws {
    try self.init(from: try Data(contentsOf: url))
    loadMixerRecipe(beside: url)
  }

  /**
   Sets an existing TransferFunction1D to the data from a data object

   - Parameter from: The data object to extract the data from
   - Throws: `mismatchedDataCount` if data extraction fails
   */
  func update(from data: Data) throws {
    self.data = try Self.parseTransferFunctionData(data).samples
    updateDataDependencies()
  }

  /// All channels have already been validated before this non-throwing commit.
  fileprivate func loadValidated(_ file: TransferFunction1D) {
    data = file.data
    updateDataDependencies()
    mixerRecipe = file.mixerRecipe
  }

  func load(from url: URL) throws {
    try load(from: try Data(contentsOf: url))
    loadMixerRecipe(beside: url)
  }

  /**
   Loads data from a Data Object

   - Parameter from: The Data Object to be processed
   - Throws: `mismatchedDataCount` if data extraction fails
   */
  func load(from data: Data) throws {
    self.data = try Self.parseTransferFunctionData(data).samples
    updateDataDependencies()
  }

  static func readSamples(from url: URL) throws -> [SIMD4<UInt8>] {
    if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maximumFileByteCount {
      throw CocoaError(.fileReadTooLarge)
    }
    return try parseTransferFunctionData(Data(contentsOf: url)).samples
  }

  /// extract the transfer function table from a data object
  private static func parseTransferFunctionData(_ data: Data) throws -> (description: String, samples: [SIMD4<UInt8>]) {
    var cursor = 0
    let fileMagic = BorgVRTransferFunctionFormat.magicBytes
    let hasExtendedHeader = data.count >= fileMagic.count &&
      Array(data.prefix(fileMagic.count)) == fileMagic

    let description: String
    if hasExtendedHeader {
      cursor += fileMagic.count
      let version = try readLittleEndianUInt32(from: data, cursor: &cursor)
      guard version == BorgVRTransferFunctionFormat.version else {
        throw TransferFunction1DError.mismatchedDataCount(
          expected: Int(BorgVRTransferFunctionFormat.version),
          found: Int(version)
        )
      }

      let descriptionByteCount = Int(try readLittleEndianUInt32(from: data, cursor: &cursor))
      let count = try readLittleEndianUInt32(from: data, cursor: &cursor)
      guard descriptionByteCount <= maximumDescriptionByteCount else {
        throw TransferFunction1DError.mismatchedDataCount(
          expected: maximumDescriptionByteCount,
          found: descriptionByteCount
        )
      }
      guard data.count >= cursor + descriptionByteCount else {
        throw TransferFunction1DError.mismatchedDataCount(expected: descriptionByteCount, found: data.count - cursor)
      }

      let descriptionData = data.subdata(in: cursor..<(cursor + descriptionByteCount))
      description = String(data: descriptionData, encoding: .utf8) ?? ""
      cursor += descriptionByteCount

      return try parseSamples(data, cursor: cursor, count: count, description: description)
    }

    guard data.count >= MemoryLayout<UInt32>.size else {
      throw TransferFunction1DError.mismatchedDataCount(expected: 0, found: -1)
    }

    let count = try readLittleEndianUInt32(from: data, cursor: &cursor)
    return try parseSamples(data, cursor: cursor, count: count, description: "")
  }

  private static func parseSamples(
    _ data: Data,
    cursor: Int,
    count: UInt32,
    description: String
  ) throws -> (description: String, samples: [SIMD4<UInt8>]) {
    guard count <= UInt32(maximumEntryCount) else {
      throw TransferFunction1DError.mismatchedDataCount(
        expected: maximumEntryCount,
        found: Int(count)
      )
    }
    let expectedSize = Int(count) * MemoryLayout<SIMD4<UInt8>>.size
    guard data.count >= cursor + expectedSize else {
      throw TransferFunction1DError.mismatchedDataCount(expected: Int(count), found: (data.count - cursor) / 4)
    }

    // Read RGBA values
    var result = Array(repeating: SIMD4<UInt8>(0, 0, 0, 0), count: Int(count))
    _ = result.withUnsafeMutableBytes { dst in
      data.copyBytes(to: dst, from: cursor..<(cursor + dst.count))
    }

    return (description, result)
  }

  private static func readLittleEndianUInt32(from data: Data, cursor: inout Int) throws -> UInt32 {
    guard data.count >= cursor + MemoryLayout<UInt32>.size else {
      throw TransferFunction1DError.mismatchedDataCount(expected: 1, found: 0)
    }

    let value = UInt32(data[cursor]) |
      (UInt32(data[cursor + 1]) << 8) |
      (UInt32(data[cursor + 2]) << 16) |
      (UInt32(data[cursor + 3]) << 24)
    cursor += MemoryLayout<UInt32>.size
    return value
  }

  static func fileDescription(from data: Data) throws -> String {
    try parseTransferFunctionData(data).description
  }

  static func identifier(for data: Data) throws -> String {
    let samples = try parseTransferFunctionData(data).samples
    return identifier(forRGBAData: rgbaData(for: samples))
  }

  var identifier: String {
    Self.identifier(forRGBAData: rgbaData())
  }

  /**
   Updates the bias and textureBias based on new range values.

   - Parameters:
   - minValue: The minimum value in the new range.
   - maxValue: The maximum value in the new range.
   - rangeMax: The maximum value of the overall range.
   */
  func updateRanges(minValue: Int, maxValue: Int, rangeMax: Int) {
    let safeMaximum = max(maxValue, 1)
    bias = Float(safeMaximum) / Float(max(data.count, 1))
    textureBias = Float(max(rangeMax, 1)) / Float(safeMaximum)
  }

  /// Resets the transfer function by applying a default smooth step function.
  func reset() {
    smoothStep(start: 0.1, shift: 0.3, channels: [0, 1, 2, 3])
  }

  /**
   Resamples the transfer function data to a new bit depth.

   - Parameter newBytes: The new number of bytes per entry (supported values: 1 or 2).
   */
  func resample(newBytes: Int) {
    guard newBytes >= 1 && newBytes <= 2 else {
      fatalError("Unsupported newBytes value: \(newBytes)")
    }

    // Calculate the new size: 1 << (newBytes * 8) equals 2^(newBytes*8)
    let newSize = 1 << (newBytes * 8)

    // Exit early if the new size is equal to the current size.
    if newSize == data.count {
      return
    }

    var newData: [SIMD4<UInt8>] = Array(repeating: .init(0, 0, 0, 0), count: newSize)
    let oldSize = data.count

    // If there's only one element, replicate it.
    if oldSize == 1 {
      newData = Array(repeating: data[0], count: newSize)
    } else {
      for i in 0..<newSize {
        // Map the new index to a floating point position in the old array.
        let t = Float(i) * Float(oldSize - 1) / Float(newSize - 1)
        let index0 = Int(t)
        let index1 = min(index0 + 1, oldSize - 1)
        let fraction = t - Float(index0)

        let v0 = data[index0]
        let v1 = data[index1]

        // Linear interpolation for each channel.
        let r = UInt8(round((1 - fraction) * Float(v0.x) + fraction * Float(v1.x)))
        let g = UInt8(round((1 - fraction) * Float(v0.y) + fraction * Float(v1.y)))
        let b = UInt8(round((1 - fraction) * Float(v0.z) + fraction * Float(v1.z)))
        let a = UInt8(round((1 - fraction) * Float(v0.w) + fraction * Float(v1.w)))

        newData[i] = SIMD4<UInt8>(r, g, b, a)
      }
    }

    data = newData
    updateDataDependencies()
  }

  /**
   Applies a smooth step function to the transfer function data.

   This function modifies the specified channels of each entry using a smooth step interpolation.

   - Parameters:
   - start: The start value for the interpolation.
   - shift: The shift value determining the interpolation range.
   - channels: An array of channel indices to update.
   - reverse: If true, the smooth step function is reversed. Defaults to false.
   */
  func smoothStep(start: Float, shift: Float, channels: [Int], reverse: Bool = false) {
    let operation = SmoothStepOperation(
      start: start,
      shift: shift,
      channels: channels,
      reverse: reverse
    )
    guard let result = Self.applyingSmoothSteps([operation], to: data) else { return }
    applySmoothStepResult(result)
  }

  /// Calculates interactive smooth-step changes away from the UI thread. Only the newest
  /// queued request is published, preventing stale drag events from building up.
  func scheduleSmoothSteps(
    _ operations: [SmoothStepOperation],
    completion: (() -> Void)? = nil
  ) {
    guard !operations.isEmpty, data.count > 1 else { return }

    let sourceData = data
    let generation = smoothStepGenerationLock.withLock {
      smoothStepGeneration &+= 1
      return smoothStepGeneration
    }

    smoothStepQueue.async { [weak self] in
      guard let self, self.isCurrentSmoothStepGeneration(generation),
            let result = Self.applyingSmoothSteps(operations, to: sourceData) else {
        return
      }
      guard self.isCurrentSmoothStepGeneration(generation) else { return }

      DispatchQueue.main.async { [weak self] in
        guard let self, self.isCurrentSmoothStepGeneration(generation) else { return }
        self.applySmoothStepResult(result, invalidatePendingSmoothSteps: false)
        completion?()
      }
    }
  }

  private static func applyingSmoothSteps(
    _ operations: [SmoothStepOperation],
    to sourceData: [SIMD4<UInt8>]
  ) -> (data: [SIMD4<UInt8>], alphaChanged: Bool)? {
    guard sourceData.count > 1 else { return nil }

    var updatedData = sourceData
    var alphaChanged = false
    let denominator = Float(updatedData.count - 1)

    for operation in operations {
      var channelMask = 0
      for channel in operation.channels where channel >= 0 && channel < 4 {
        channelMask |= 1 << channel
      }
      guard channelMask != 0 else { continue }

      alphaChanged = alphaChanged || channelMask & 8 != 0
      let invFact1: Float = operation.reverse ? -1 : 1
      let invFact2: Float = operation.reverse ? 1 : 0
      for index in updatedData.indices {
        let position = Float(index) / denominator
        let normalized = operation.shift == 0
          ? 1
          : min(max((position - operation.start) / operation.shift, 0), 1)
        let value = UInt8(
          min(max(invFact1 * (
            normalized * normalized * (3 - 2 * normalized) - invFact2
          ), 0), 1) * 255
        )
        if channelMask & 1 != 0 { updatedData[index].x = value }
        if channelMask & 2 != 0 { updatedData[index].y = value }
        if channelMask & 4 != 0 { updatedData[index].z = value }
        if channelMask & 8 != 0 { updatedData[index].w = value }
      }
    }

    return (updatedData, alphaChanged)
  }

  private func applySmoothStepResult(
    _ result: (data: [SIMD4<UInt8>], alphaChanged: Bool),
    invalidatePendingSmoothSteps: Bool = true
  ) {
    data = result.data
    updateDataDependencies(
      recalculateAlphaRange: result.alphaChanged,
      invalidatePendingSmoothSteps: invalidatePendingSmoothSteps
    )
  }

  private func isCurrentSmoothStepGeneration(_ generation: UInt64) -> Bool {
    smoothStepGenerationLock.withLock {
      smoothStepGeneration == generation
    }
  }

  public static func == (lhs: TransferFunction1D, rhs: TransferFunction1D) -> Bool {
    return lhs.data == rhs.data
  }

  /**
   Updates CPU samples and marks any existing texture for upload on the next bind.

   - Parameter newData: An array of SIMD4<UInt8> to replace the current data.
   - Throws: TransferFunction1DError.mismatchedDataCount if the new data count does not match the current data count.
   */
  func updateData(with newData: [SIMD4<UInt8>], mixerRecipe: TF1DMix? = nil) throws {
    guard newData.count == data.count else {
      throw TransferFunction1DError.mismatchedDataCount(expected: data.count, found: newData.count)
    }
    self.data = newData
    updateDataDependencies()
    self.mixerRecipe = mixerRecipe
  }

  /// Updates internal dependencies after data changes, including min/max indices and invalidates texture
  func updateDataDependencies(
    recalculateAlphaRange: Bool = true,
    invalidatePendingSmoothSteps: Bool = true
  ) {
    if mixerRecipe != nil { mixerRecipe = nil }
    if invalidatePendingSmoothSteps {
      smoothStepGenerationLock.withLock {
        smoothStepGeneration &+= 1
      }
    }
    if recalculateAlphaRange {
      updateMinMaxIndices()
    }
    textureNeedsUpload = true
    revision &+= 1
  }

  /**
   Updates the minimum and maximum indices based on the alpha channel values.

   Only nonzero alpha values at or above the emptiness threshold are considered.
   */
  private func updateMinMaxIndices() {
    var newMin: Int? = nil
    var newMax: Int? = nil

    for (index, value) in data.enumerated() {
      if value.w > 0 && Float(value.w) / 255 >= alphaEpsilon {
        if newMin == nil {
          newMin = index
        }
        newMax = index
      }
    }

    self.minIndex = newMin ?? -1
    self.maxIndex = newMax ?? -1
  }

  /// Changes only brick classification; sample data and the GPU texture stay unchanged.
  func updateVisibility2D(pixels: [SIMD4<UInt8>]?, revision: UInt64) {
    guard let pixels, pixels.count == 256 * 256 else {
      visibility2D = nil
      return
    }
    if visibility2D?.revision != revision || visibility2D?.threshold != alphaEpsilon {
      visibility2D = TransferVisibility2D(pixels: pixels, revision: revision, threshold: alphaEpsilon)
    }
  }

  func updateEmptinessThreshold(alphaEpsilon: Float) {
    let epsilon = alphaEpsilon.isFinite ? min(max(alphaEpsilon, 0), 1) : 0
    guard self.alphaEpsilon != epsilon else { return }
    self.alphaEpsilon = epsilon
    updateMinMaxIndices()
  }

  /**
   Creates a Metal texture for the transfer function data.

   This method creates a 1D texture with an RGBA8Unorm pixel format and uploads the current
   transfer function data to the texture.
   */
  private func createTexture() throws {
    guard let device else {
      throw TransferFunction1DError.noDeviceSet
    }
    let descriptor = MTLTextureDescriptor()
    descriptor.textureType = .type1D
    descriptor.pixelFormat = .rgba8Unorm
    descriptor.width = data.count
    descriptor.usage = [.shaderRead]
    descriptor.storageMode = .shared
    texture = device.makeTexture(descriptor: descriptor)
    textureNeedsUpload = true
    try transferDataToTexture()
  }

  /**
   Initializes Metal by setting the device and creating the texture.

   - Parameter device: The MTLDevice to use for texture creation.
   */
  func initMetal(device: MTLDevice) {
    self.device = device
    try? createTexture()
  }

  /**
   Binds the transfer function texture to the specified fragment texture index.

   - Parameters:
   - encoder: The MTLRenderCommandEncoder to bind the texture to.
   - index: The texture index in the fragment shader.
   */
  func bind(to encoder: MTLRenderCommandEncoder, index: Int) throws {
    if texture == nil || texture?.width != data.count {
      try createTexture()
    } else if textureNeedsUpload {
      try transferDataToTexture()
    }
    encoder.setFragmentTexture(texture, index: index)
  }

  /**
   Transfers the current transfer function data to the Metal texture.

   If the texture is not already created, it attempts to create it.
   */
  private func transferDataToTexture() throws {
    if texture == nil || texture?.width != data.count {
      try createTexture()
      return
    }

    guard let texture else {
      throw TransferFunction1DError.noDeviceSet
    }
    let wholeTexture = MTLRegionMake1D(0, data.count)
    data.withUnsafeBytes { bytes in
      guard let baseAddress = bytes.baseAddress else { return }
      texture.replace(
        region: wholeTexture,
        mipmapLevel: 0,
        withBytes: baseAddress,
        bytesPerRow: data.count * MemoryLayout<SIMD4<UInt8>>.stride
      )
    }
    textureNeedsUpload = false
  }

  /**
   Checks whether there is a significant change in emptiness between this transfer function and another.

   Emptiness is considered significant if the data count or min/max indices differ.

   - Parameter other: Another TransferFunction1D instance to compare.
   - Returns: True if a significant change is detected; otherwise, false.
   */
  func emptinessSignificantChange(_ other: TransferFunction1D) -> Bool {
    return other.data.count != data.count ||
      other.minIndex != minIndex ||
      other.maxIndex != maxIndex ||
      other.bias != bias ||
      other.visibility2D?.revision != visibility2D?.revision ||
      other.visibility2D?.threshold != visibility2D?.threshold
  }

  /**
   Determines if a given brick (volume subregion) is empty based on its metadata.

   - Parameter brickMetadata: The metadata for the brick.
   - Returns: True if the brick is considered empty; otherwise, false.
   */
  func isBrickEmpty(brickMetadata: BrickMetadata, component: Int) -> Bool {
    guard minIndex >= 0, maxIndex >= 0 else {
      return true
    }
    guard brickMetadata.componentRanges.indices.contains(component) else {
      return false
    }
    let range = brickMetadata.componentRanges[component]
    if let visibility2D, let gradient = brickMetadata.gradientRange(component: component) {
      return visibility2D.isEmpty(range: range, maximum: bias * Float(data.count), gradient: gradient)
    }
    let minBrickValue = range.minValue
    let maxBrickValue = range.maxValue
    // Normalized texture sampling places texel centers at (index + 0.5) / count.
    // Linear filtering extends each nonzero texel's support by one texel in either direction.
    let minimumVisibleValue = ((Float(minIndex) - 0.5) * bias).nextDown
    let maximumVisibleValue = ((Float(maxIndex) + 1.5) * bias).nextUp
    return Float(minBrickValue) > maximumVisibleValue || Float(maxBrickValue) < minimumVisibleValue
  }

  /// Serializes the transfer function into a Data object.
  func serialize(description: String = "") -> Data {
    var buffer = Data()
    buffer.append(contentsOf: BorgVRTransferFunctionFormat.magicBytes)
    Self.appendLittleEndianUInt32(BorgVRTransferFunctionFormat.version, to: &buffer)

    let descriptionData = Data(description.utf8)
    Self.appendLittleEndianUInt32(UInt32(clamping: descriptionData.count), to: &buffer)
    Self.appendLittleEndianUInt32(UInt32(data.count), to: &buffer)
    buffer.append(descriptionData)
    buffer.append(rgbaData())

    return buffer
  }

  private static func appendLittleEndianUInt32(_ value: UInt32, to data: inout Data) {
    data.append(UInt8(value & 0xff))
    data.append(UInt8((value >> 8) & 0xff))
    data.append(UInt8((value >> 16) & 0xff))
    data.append(UInt8((value >> 24) & 0xff))
  }

  private func rgbaData() -> Data {
    Self.rgbaData(for: data)
  }

  private static func rgbaData(for samples: [SIMD4<UInt8>]) -> Data {
    var buffer = Data(capacity: samples.count * MemoryLayout<SIMD4<UInt8>>.size)
    samples.withUnsafeBytes { rawBuffer in
      buffer.append(rawBuffer.bindMemory(to: UInt8.self))
    }
    return buffer
  }

  private static func identifier(forRGBAData rgbaData: Data) -> String {
    Insecure.MD5.hash(data: rgbaData)
      .map { String(format: "%02x", $0) }
      .joined()
  }

  static func mixerURL(beside url: URL) -> URL {
    url.appendingPathExtension("mixer.json")
  }

  func loadMixerRecipe(beside url: URL) {
    let sidecar = Self.mixerURL(beside: url)
    guard let info = try? sidecar.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
          info.isRegularFile == true, let size = info.fileSize, size <= TF1DMix.maximumFileBytes,
          let bytes = try? Data(contentsOf: sidecar) else { return }
    mixerRecipe = TF1DMix.decode(bytes, rgbaID: identifier, count: data.count)
  }

  func save(to url: URL, description: String = "", overwrite: Bool = true) throws {
    let sidecar = Self.mixerURL(beside: url)
    if !overwrite && FileManager.default.fileExists(atPath: sidecar.path) {
      throw CocoaError(.fileWriteFileExists)
    }
    let options: Data.WritingOptions = overwrite ? .atomic : .withoutOverwriting
    let recipe = try mixerRecipe?.encoded(rgbaID: identifier)
    try serialize(description: description).write(to: url, options: options)
    if let recipe {
      try recipe.write(to: sidecar, options: options)
    } else if overwrite, (try? sidecar.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
      try FileManager.default.removeItem(at: sidecar)
    }
  }

  var debugDescription: String {
    var result = "TransferFunction1D(\n"
    result += "  data.count: \(data.count),\n"
    for (i, value) in data.enumerated() {
      result += "    [\(i)]: \(value),\n"
    }

    result += "  minIndex: \(minIndex),\n"
    result += "  maxIndex: \(maxIndex),\n"
    result += "  bias: \(bias),\n"
    result += "  textureBias: \(textureBias)\n"
    result += ")"
    return result
  }
}

/// Dataset companions are separate from saving a single TF preset in the editor.
enum DatasetTransferFunctionStorage {
  static func fileURLs(baseURL: URL, componentCount: Int) -> [URL] {
    guard componentCount > 0 else { return [] }
    if componentCount == 1 { return [baseURL] }
    return (0..<componentCount).map { channel in
      baseURL.deletingPathExtension()
        .appendingPathExtension("channel-\(channel + 1)")
        .appendingPathExtension("tf1d")
    }
  }

  static func save(_ transferFunctions: [TransferFunction1D], to urls: [URL], description: String = "") throws {
    guard !transferFunctions.isEmpty, transferFunctions.count == urls.count else {
      throw TransferFunction1DError.mismatchedDataCount(expected: transferFunctions.count, found: urls.count)
    }
    for (channel, pair) in zip(transferFunctions, urls).enumerated() {
      let (transferFunction, url) = pair
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      let channelDescription = description.isEmpty || transferFunctions.count == 1 ? description :
        "\(description) - \(String(format: String(localized: "Channel %lld"), Int64(channel + 1)))"
      try transferFunction.save(to: url, description: channelDescription)
    }
  }

  @discardableResult
  static func load(_ transferFunctions: [TransferFunction1D], from urls: [URL]) throws -> Bool {
    guard !transferFunctions.isEmpty, transferFunctions.count == urls.count else {
      throw TransferFunction1DError.mismatchedDataCount(expected: transferFunctions.count, found: urls.count)
    }
    // Validate every available channel before mutating any TF. Missing files do
    // not shift channels or copy one channel's TF into another.
    let files = try urls.enumerated().compactMap { channel, url -> (Int, TransferFunction1D)? in
      guard FileManager.default.fileExists(atPath: url.path) else { return nil }
      return (channel, try TransferFunction1D(from: url))
    }
    for (channel, file) in files {
      transferFunctions[channel].loadValidated(file)
    }
    return !files.isEmpty
  }
}

/// Renderer-owned transfer functions updated from immutable session snapshots.
/// Sample arrays and Metal textures are touched only when a channel revision changes.
final class RenderTransferFunctionSet {
  private static let textureIndices = [
    TextureIndex.transferFunction.rawValue,
    TextureIndex.transferFunction2.rawValue,
    TextureIndex.transferFunction3.rawValue,
    TextureIndex.transferFunction4.rawValue
  ]

  private let device: MTLDevice
  private var transferFunctions: [TransferFunction1D]
  private var revisions: [UInt64?]
  private(set) var activeCount = 1
  private(set) var lookupMinimum = SIMD4<Float>.zero
  private(set) var lookupMaximum = SIMD4<Float>(repeating: .greatestFiniteMagnitude)

  init(device: MTLDevice, maximumChannelCount: Int = 4) {
    self.device = device
    transferFunctions = (0..<maximumChannelCount).map { _ in
      let transferFunction = TransferFunction1D()
      transferFunction.initMetal(device: device)
      return transferFunction
    }
    revisions = Array(repeating: nil, count: maximumChannelCount)
  }

  func synchronize(
    with snapshots: [BorgVRTransferFunctionSnapshot],
    visibility2D: [[SIMD4<UInt8>]] = [],
    componentRanges: [BORGVRComponentRange],
    rangeMax: Int,
    alphaEpsilon: Float = 0
  ) throws {
    activeCount = min(max(snapshots.count, 1), transferFunctions.count)
    for snapshot in snapshots where transferFunctions.indices.contains(snapshot.channel) {
      guard componentRanges.indices.contains(snapshot.channel) else {
        throw TransferFunction1DError.mismatchedDataCount(
          expected: snapshot.channel + 1, found: componentRanges.count
        )
      }
      if revisions[snapshot.channel] != snapshot.revision {
        if transferFunctions[snapshot.channel].data.count != snapshot.samples.count {
          let replacement = TransferFunction1D(count: snapshot.samples.count)
          replacement.initMetal(device: device)
          transferFunctions[snapshot.channel] = replacement
        }
        try transferFunctions[snapshot.channel].updateData(with: snapshot.samples)
        // Unlike brick visibility, a per-sample rejection must preserve every nonzero alpha.
        let samples = snapshot.samples
        let channel = snapshot.channel
        if let first = samples.firstIndex(where: { $0.w != 0 }),
           let last = samples.lastIndex(where: { $0.w != 0 }) {
          // Leave a texel of margin for linear filtering. Clamp-to-edge extends the last texel.
          lookupMinimum[channel] = Float(first - 1) / Float(samples.count)
          lookupMaximum[channel] = last == samples.count - 1
            ? .greatestFiniteMagnitude : Float(last + 2) / Float(samples.count)
        } else {
          lookupMinimum[channel] = 1
          lookupMaximum[channel] = 0
        }
        revisions[snapshot.channel] = snapshot.revision
      }
      transferFunctions[snapshot.channel].updateEmptinessThreshold(alphaEpsilon: alphaEpsilon)
      transferFunctions[snapshot.channel].updateVisibility2D(
        pixels: visibility2D.indices.contains(snapshot.channel) ? visibility2D[snapshot.channel] : nil,
        revision: snapshot.revision)
      let range = componentRanges[snapshot.channel]
      transferFunctions[snapshot.channel].updateRanges(
        minValue: range.minValue,
        maxValue: range.maxValue,
        rangeMax: rangeMax
      )
    }
  }

  func bind(to encoder: MTLRenderCommandEncoder) throws {
    for (transferFunction, textureIndex) in zip(
      transferFunctions,
      Self.textureIndices
    ) {
      try transferFunction.bind(to: encoder, index: textureIndex)
    }
  }

  func bind(channel: Int, to encoder: MTLRenderCommandEncoder, index: Int) throws {
    let channel = min(max(channel, 0), activeCount - 1)
    try transferFunctions[channel].bind(to: encoder, index: index)
  }

  var activeTransferFunctions: [TransferFunction1D] {
    Array(transferFunctions.prefix(activeCount))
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
