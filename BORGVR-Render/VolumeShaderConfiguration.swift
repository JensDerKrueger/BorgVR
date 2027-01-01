import Metal
import os

struct VolumeShaderConfiguration {
  let screenSpaceError: Float
  let maximumProbingAttempts: Int
  let requestsLowResolutionLOD: Bool
  let stopsOnMissingBrick: Bool
  let fieldOfViewRadians: Float
  // Screen renderers supply the reciprocal width with projectionLODScale each frame.
  var drawableWidth: Float? = nil
  var rayContinuation: Bool = false

  var lodFactor: Float {
    2 * tan(fieldOfViewRadians / 2) * screenSpaceError / max(drawableWidth ?? 1, 1)
  }

  func lodSelection(for metadata: BORGVRMetaData) -> VolumeLODSelection {
    VolumeLODSelection(
      extent: VolumeRenderResources.normalizedVolumeExtent(for: metadata),
      depthScale: lodFactor / VolumeRenderResources.levelZeroWorldSpaceError(for: metadata),
      levelCount: metadata.levelMetadata.count
    )
  }
}

enum VolumeShaderCompiler {
  static func compileOptions(
    metadata: BORGVRMetaData,
    atlasTexture: MTLTexture,
    hashTableSize: Int,
    configuration: VolumeShaderConfiguration
  ) -> MTLCompileOptions {
    let levelZeroWorldSpaceError = VolumeRenderResources.levelZeroWorldSpaceError(for: metadata)
    let volumeExtent = VolumeRenderResources.normalizedVolumeExtent(for: metadata)
    // Allocation can fall back to a smaller atlas; shader addressing must match it.
    let atlasWidth = atlasTexture.width
    let atlasHeight = atlasTexture.height
    let atlasDepth = atlasTexture.depth

    let options = MTLCompileOptions()
    options.preprocessorMacros = [
      "OVERRIDE_DUMMY": NSNumber(value: 1),
      "LEVEL_COUNT": NSNumber(value: metadata.levelMetadata.count),
      "BRICK_SIZE": NSNumber(value: metadata.brickSize),
      "BRICK_INNER_SIZE": NSNumber(value: metadata.brickSize - metadata.overlap * 2),
      "VOLUME_OPACITY_ADAPTIVE_SAMPLING": NSNumber(value: 1),
      "VOLUME_SAMPLING_CONSTANTS": NSNumber(value: 1),
      "VOLUME_SUBBRICK_SKIPPING": NSNumber(value:
        VolumeAtlasSubbrickCache.divisions(brickSize: metadata.brickSize, overlap: metadata.overlap) > 1 ? 1 : 0),
      "VOLUME_SUBBRICK_DIVISIONS": NSNumber(value:
        VolumeAtlasSubbrickCache.divisions(brickSize: metadata.brickSize, overlap: metadata.overlap)),
      "OVERLAP_STEP": NSString(
        string: "float3(\(Float(metadata.overlap) / Float(atlasWidth)),\(Float(metadata.overlap) / Float(atlasHeight)),\(Float(metadata.overlap) / Float(atlasDepth)))"
      ),
      "LEVEL_ZERO_WORLD_SPACE_ERROR": NSNumber(value: levelZeroWorldSpaceError),
      "VOLUME_SCALE": NSString(
        string: "float3(\(volumeExtent.x),\(volumeExtent.y),\(volumeExtent.z))"
      ),
      "LOD_FACTOR": NSNumber(value: configuration.lodFactor),
      "POOL_SIZE": NSString(string: "float3(\(atlasWidth),\(atlasHeight),\(atlasDepth))"),
      "VOLUME_SIZE": NSString(
        string: "float3(\(metadata.width),\(metadata.height),\(metadata.depth))"
      ),
      "POOL_CAPACITY": NSString(
        string: "uint3(\(atlasWidth / metadata.brickSize),\(atlasHeight / metadata.brickSize),\(atlasDepth / metadata.brickSize))"
      ),
      "HASHTABLE_SIZE": NSNumber(value: hashTableSize),
      "MAX_PROBING_ATTEMPTS": NSNumber(value: configuration.maximumProbingAttempts),
      "VOLUME_COMPONENT_COUNT": NSNumber(value: metadata.componentCount),
      "VOLUME_COLOR_MODE": NSNumber(value: metadata.channelInterpretation.colorInterpretation.rawValue),
      "VOLUME_BYTES_PER_COMPONENT": NSNumber(value: metadata.bytesPerComponent),
      "VOLUME_SCALAR_UINT32_PACKED": NSNumber(
        value: metadata.bytesPerComponent == 4 && metadata.componentCount == 1 ? 1 : 0
      ),
      "REQUEST_LOWRES_LOD": NSNumber(value: configuration.requestsLowResolutionLOD ? 1 : 0),
      "STOP_ON_MISS": NSNumber(value: configuration.stopsOnMissingBrick ? 1 : 0),
      "VOLUME_RAY_CONTINUATION": NSNumber(value: configuration.rayContinuation && !configuration.stopsOnMissingBrick ? 1 : 0)
    ]
    if #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) {
      options.mathMode = .fast
    }
    return options
  }
}

/// One cache per immutable pipeline configuration. Only the active combinations
/// are compiled, with the uniform-driven pipeline available on the very first frame.
final class VolumeSamplingPipeline: @unchecked Sendable {
  enum Sampling { case fixed, jitter, adaptiveAndJitter }
  private struct Variant: Hashable {
    let jitter: Float
    let adaptive: Bool
    let lodBlendWidth: Float?
  }

  private static let compiler = DispatchQueue(label: "BorgVR.VolumeSamplingPipeline", qos: .userInitiated)
  private let library: MTLLibrary
  private let descriptor: MTLRenderPipelineDescriptor
  private let fragment: String
  private let sampling: Sampling
  private let fallback: MTLRenderPipelineState
  private let variants = OSAllocatedUnfairLock(initialState: [Variant: MTLRenderPipelineState]())

  init(library: MTLLibrary, descriptor: MTLRenderPipelineDescriptor, fragment: String,
       sampling: Sampling = .adaptiveAndJitter) throws {
    self.library = library
    self.fragment = fragment
    self.sampling = sampling
    let template = descriptor.copy() as! MTLRenderPipelineDescriptor
    template.fragmentFunction = try library.makeFunction(name: fragment, constantValues: MTLFunctionConstantValues())
    self.descriptor = template
    fallback = try library.device.makeRenderPipelineState(descriptor: template)
  }

  func state(jitter: Float, adaptive: Bool, lodBlendWidth: Float? = nil) -> MTLRenderPipelineState {
    guard sampling != .fixed else { return fallback }
    let key = Variant(jitter: jitter, adaptive: sampling == .adaptiveAndJitter && adaptive,
                      lodBlendWidth: lodBlendWidth)
    return variants.withLock { cache in
      if let state = cache[key] { return state }
      // A pending or failed specialization must not enqueue work every frame.
      cache[key] = fallback
      Self.compiler.async { [weak self] in self?.compile(key) }
      return fallback
    }
  }

  private func compile(_ key: Variant) {
    let constants = MTLFunctionConstantValues()
    var jitter = key.jitter
    constants.setConstantValue(&jitter, type: .float, withName: "volumeJitterMode")
    if var width = key.lodBlendWidth {
      constants.setConstantValue(&width, type: .float, withName: "volumeLODBlendWidth")
    }
    if sampling == .adaptiveAndJitter {
      var adaptive = key.adaptive
      constants.setConstantValue(&adaptive, type: .bool, withName: "volumeAdaptiveSampling")
    }
    do {
      // The shared template is never mutated after initialization.
      let copy = descriptor.copy() as! MTLRenderPipelineDescriptor
      copy.fragmentFunction = try library.makeFunction(name: fragment, constantValues: constants)
      let pipeline = try library.device.makeRenderPipelineState(descriptor: copy)
      variants.withLock { $0[key] = pipeline }
    } catch {
      print("Metal sampling specialization failed for \(fragment) \(key): \(error)")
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
