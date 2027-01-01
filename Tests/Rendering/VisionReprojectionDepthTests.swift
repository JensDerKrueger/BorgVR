import Foundation
import Metal
import simd

private struct DepthTestFailure: Error { let message: String }

private struct MarkerDepthCase {
  var textureToClip: simd_float4x4
  var entry: SIMD4<Float>
  var exit: SIMD4<Float>
  // Opaque depth, brick entry/exit parameters, sample phase within the brick.
  var parameters: SIMD4<Float>
}

@main
private enum VisionReprojectionDepthTests {
  private static func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw DepthTestFailure(message: message) }
  }

  private static func source(_ url: URL) throws -> String {
    var result = ""
    for line in try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines) {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if (trimmed.hasPrefix("#include") || trimmed.hasPrefix("#import")),
         let first = line.firstIndex(of: "\""), let last = line.lastIndex(of: "\""), first < last {
        let name = String(line[line.index(after: first)..<last])
        result += try source(url.deletingLastPathComponent().appendingPathComponent(name).standardizedFileURL)
      } else {
        result += line + "\n"
      }
    }
    return result
  }

  private static func testLODSelection() throws {
    let selector = VolumeLODSelection(extent: SIMD3(1, 0.5, 0.25), depthScale: 2, levelCount: 3)
    var views = FragmentUniformsArray()
    views.uniforms.0.cubeBounds = (.zero, SIMD3(repeating: 1))
    views.uniforms.0.cameraPosInTextureSpaceVoxelScaled = SIMD3(repeating: 0.5)
    views.uniforms.1 = views.uniforms.0
    func width(_ enabled: Bool = true, stereo: Bool = true) -> Float {
      selector.width(enabled: enabled, views: views, stereo: stereo)
    }
    try require(width() == 0, "Both views are entirely at full resolution")
    views.uniforms.1.cameraPosInTextureSpaceVoxelScaled.x = 0.9
    try require(width() == 0.3 && width(stereo: false) == 0, "Right eye needs the blend band")
    try require(width(false) == 0, "Manual override must disable blending")
    views.uniforms.0.oversampling = 0.4
    views.uniforms.1.oversampling = 0.4
    try require(width() == 0.3, "Reduced sampling must preserve the requested blend")
    views.uniforms.1.cubeBounds.0.x = 0.25
    try require(width() == 0, "Clipping removes the distant corner")
    views.uniforms.0.cubeBounds = (SIMD3(0, 0.5, 0.5), SIMD3(1, 0.5, 0.5))
    views.uniforms.0.cameraPosInTextureSpaceVoxelScaled.x = exp2(Float(0.85)) / 2
    try require(width() == 0.3, "Keep blending at the first band edge")
    views.uniforms.0.cameraPosInTextureSpaceVoxelScaled.x -= 0.001
    try require(width() == 0, "Switch to hard below the band")
    views.uniforms.0.projectionLODScale = 2
    try require(width(stereo: false) == 0.3, "Projection scale must affect perspective LOD")
    views.uniforms.0.parallelRayDirection.w = 0.4
    try require(width(stereo: false) == 0, "Parallel LOD uses constant depth, not the box")
    views.uniforms.0.parallelRayDirection.w = 0.5
    try require(width(stereo: false) == 0.3, "Parallel depth must include the projection scale")
    print("LOD selection: perspective, parallel, stereo, clipping, band edge and reduced sampling passed")
  }

  private static func testLODTransitions(device: MTLDevice, queue: MTLCommandQueue, source: String,
                                         screen: Bool) throws {
    // All bricks in each level share a constant-valued atlas page. The two
    // finest grids deliberately have different internal crossing positions.
    let options = MTLCompileOptions()
    options.preprocessorMacros = [
      "VOLUME_SHADER_USES_RATE_MAP": "0", "OVERRIDE_DUMMY": "1", "LEVEL_COUNT": "3",
      "VOLUME_SAMPLING_CONSTANTS": "1",
      "VOLUME_RAY_CONTINUATION": screen ? "1" : "0",
      "BRICK_SIZE": "8", "BRICK_INNER_SIZE": "6", "OVERLAP_STEP": "float3(1./24,1./8,1./8)",
      "POOL_CAPACITY": "uint3(3,1,1)", "POOL_SIZE": "float3(24,8,8)",
      "VOLUME_SIZE": "float3(23,6,6)", "VOLUME_SCALE": "float3(1)",
      "LEVEL_ZERO_WORLD_SPACE_ERROR": "1", "LOD_FACTOR": "1", "HASHTABLE_SIZE": "128",
      "MAX_PROBING_ATTEMPTS": "10", "REQUEST_LOWRES_LOD": "1", "STOP_ON_MISS": "0"
    ].mapValues { $0 as NSString }
    if #available(macOS 15.0, *) { options.mathMode = .fast }
    let shader = source + """
      kernel void testLOD(device const LevelData *levels, device const uint *pages,
                          device atomic_uint *requests, device uint *errors,
                          texture3d<float> atlas, uint id [[thread_position_in_grid]]) {
        constexpr sampler s(filter::linear);
        FragmentUniforms u = {};
        u.cubeBounds[1] = 1;
        u.lodBlendWidth = id == 0 ? 0 : 0.3;
        float width = u.lodBlendWidth;
        if (is_function_constant_defined(volumeLODBlendWidth)) {
          if (width != volumeLODBlendWidth) return;
          u.lodBlendWidth = 0.75; // Prove the specialization overrides the fallback.
        }
        bool reverse = (id & 1) != 0;
        float3 pos = float3(reverse ? 1 : 0, 0.5, 0.5);
        float3 dir = float3(reverse ? -1 : 1, 0, 0);
        float entryDepth = id < 3 ? 1 : 2;
        float exitDepth = id < 3 ? 5 : 2;
      #if VOLUME_SHADER_USES_SCREEN_PROJECTION
        u.projectionLODScale = 4;
        u.cameraPosInTextureSpaceVoxelScaled = pos - dir * 0.25;
        if (id >= 2) u.parallelRayDirection.w = 0.5;
        entryDepth = distanceFromCameraInNormalizedVolumeSpace(u, pos);
        exitDepth = distanceFromCameraInNormalizedVolumeSpace(u, pos + dir);
      #endif
        BrickDDA dda;
        float t = 0;
        uint error = 0;
        for (uint step = 0; step < 32 && !dda.finished && t < 0.99999; ++step) {
          LODSegment seg;
          BrickInformation brick = volumeBrick(dda, seg, t, entryDepth, exitDepth,
            pos, dir, dir, u, pages + 7 * uint(max(int(id) - 2, 0)), levels, requests);
          if (brick.empty || seg.exitT <= t || seg.exitT > 1.00001) { error |= 1; break; }
          for (int j = 0; j < 5; ++j) {
            float p = (float(j) + 0.5) / 5;
            LODSample samplePoint(brick.poolBrickInfo, seg, p);
            float actual = samplePoint.values(atlas, atlas, s).x;
            float expected;
            if (id == 0) {
              expected = float(computeLOD(1 + 4 * t)) * 0.5;
            } else if (id < 3) {
              float lod = log2(1 + 4 * mix(t, seg.exitT, p));
            #if VOLUME_SHADER_USES_SCREEN_PROJECTION
              if (id == 2) lod = 1;
            #endif
              float r = width / 2;
              expected = (smoothstep(1-r, 1+r, lod) + smoothstep(2-r, 2+r, lod)) * 0.5;
            } else {
              expected = id == 3 || id == 5 ? 0.5 : 0;
              if (brick.substitute != (id < 5)) error |= 2;
            }
            if (abs(actual - expected) > 0.0001) error |= 4;
            if (abs(seg.coverage(p) - (id >= 5 ? 0.5 : 1.0)) > 0.0001) error |= 8;
          }
          t = seg.exitT;
          pos = brick.normExitCoords;
        }
        errors[id] = error | (t < 0.99999 ? 16u : 0u);
      }
      """
    let library = try device.makeLibrary(source: shader, options: options)
    let descriptor = MTLTextureDescriptor()
    descriptor.textureType = .type3D
    descriptor.pixelFormat = .r16Float
    descriptor.width = 24
    descriptor.height = 8
    descriptor.depth = 8
    descriptor.storageMode = .shared
    let texture = device.makeTexture(descriptor: descriptor)!
    let voxels = (0..<(24 * 8 * 8)).map { Float16(($0 % 24) / 8) * 0.5 }
    voxels.withUnsafeBytes {
      texture.replace(region: MTLRegionMake3D(0, 0, 0, 24, 8, 8), mipmapLevel: 0, slice: 0,
                      withBytes: $0.baseAddress!, bytesPerRow: 48, bytesPerImage: 384)
    }
    let levels: [UInt32] = [(4, 0, 23), (2, 4, 12), (1, 6, 6)].flatMap { x, offset, size in
      [UInt32(x), UInt32(x), UInt32(offset), 0, (Float(size)/6).bitPattern,
       Float(1).bitPattern, Float(1).bitPattern, 0]
    }
    let pairs: [(UInt32, UInt32)] = [(3, 4), (0, 4), (3, 0), (2, 4), (3, 2)]
    let pages = pairs.flatMap { a, b -> [UInt32] in [a, a, a, a, b, b, 5] }
    let requests = device.makeBuffer(length: 128 * 4, options: .storageModeShared)!
    memset(requests.contents(), 0xff, requests.length)
    let errors = device.makeBuffer(length: 7 * 4, options: .storageModeShared)!
    for specialized in [false, true] {
      memset(errors.contents(), 0xff, errors.length)
      let command = queue.makeCommandBuffer()!
      let encoder = command.makeComputeCommandEncoder()!
      encoder.setBytes(levels, length: levels.count * 4, index: 0)
      encoder.setBytes(pages, length: pages.count * 4, index: 1)
      encoder.setBuffer(requests, offset: 0, index: 2)
      encoder.setBuffer(errors, offset: 0, index: 3)
      encoder.setTexture(texture, index: 0)
      for var width: Float in specialized ? [0, VolumeLODSelection.blendWidth] : [0] {
        let constants = MTLFunctionConstantValues()
        if specialized { constants.setConstantValue(&width, type: .float, withName: "volumeLODBlendWidth") }
        let function = try library.makeFunction(name: "testLOD", constantValues: constants)
        encoder.setComputePipelineState(try device.makeComputePipelineState(function: function))
        encoder.dispatchThreads(MTLSize(width: 7, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 7, height: 1, depth: 1))
      }
      encoder.endEncoding()
      command.commit()
      command.waitUntilCompleted()
      if let error = command.error { throw error }
      for i in 0..<7 {
        let flags = errors.contents().assumingMemoryBound(to: UInt32.self)[i]
        try require(flags == 0, "LOD case \(i) (specialized: \(specialized)) failed: \(flags)")
      }
    }
    let ids = UnsafeBufferPointer(start: requests.contents().assumingMemoryBound(to: UInt32.self), count: 128)
    try require(ids.contains(3) && ids.contains(4), "Missing fine or coarse page was not requested")
    print("\(screen ? "Screen" : "Vision") LOD: hard, 0.3, missing and empty pages passed")
  }

  private static let depthComparisonShader = """
    struct MarkerDepthCase {
      float4x4 textureToClip;
      float4 entry;
      float4 exit;
      float4 parameters;
    };
    kernel void testMarkerDepth(
      device const MarkerDepthCase *cases [[buffer(0)]],
      device float4 *results [[buffer(1)]],
      uint index [[thread_position_in_grid]]) {
      MarkerDepthCase c = cases[index];
      FragmentUniforms uniforms = {};
      uniforms.textureToClip = c.textureToClip;
      float3 start = mix(c.entry.xyz, c.exit.xyz, c.parameters.y);
      float3 end = mix(c.entry.xyz, c.exit.xyz, c.parameters.z);
      float3 position = mix(start, end, c.parameters.w);
      float rayLength = length(c.exit.xyz - c.entry.xyz);
      float startT = length(start - c.entry.xyz) / rayLength;
      float endT = length(end - c.entry.xyz) / rayLength;
      float4 clip = uniforms.textureToClip * float4(position, 1.0);
      float referenceDepth = clip.z / clip.w;
      bool reference = false;
    #if VOLUME_SHADER_USES_MARKER_TEXTURES
      reference = c.parameters.x > 0 && referenceDepth <= c.parameters.x + 0.00001;
    #endif
      float4 depthTest = prepareMarkerDepthTest(
        uniforms, c.entry.xyz, c.exit.xyz, c.parameters.x
      );
      bool actual = sampleReachedMarker(depthTest, mix(startT, endT, c.parameters.w));
      results[index] = float4(float(reference), float(actual), referenceDepth, c.parameters.x);
    }
    """

  private static func testMarkerDepth(
    device: MTLDevice, queue: MTLCommandQueue, library: MTLLibrary
  ) throws {
    var cases: [MarkerDepthCase] = []
    func add(_ matrix: simd_float4x4, _ entry: SIMD3<Float>, _ exit: SIMD3<Float>,
             _ parameters: SIMD4<Float>) {
      cases.append(MarkerDepthCase(textureToClip: matrix,
        entry: SIMD4(entry, 1), exit: SIMD4(exit, 1), parameters: parameters))
    }
    let reverseZ = simd_float4x4(columns: (
      SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0),
      SIMD4(0, 0, 0, -1), SIMD4(0, 0, 0.1, 0)
    ))
    for matrix in [matrix_identity_float4x4, reverseZ] {
      for (entry, exit) in [
        (SIMD3<Float>(0, 0, 1), SIMD3<Float>(0, 0, -1)),
        (SIMD3<Float>(0, 0, 0), SIMD3<Float>(0, 0, -1)),
        (SIMD3<Float>(0, 0, -1), SIMD3<Float>(0, 0, -2)),
        (SIMD3<Float>(0, 0, 1), SIMD3<Float>(0, 0, 2))
      ] {
        for depth: Float in [-1, 0, 0.1, 0.5, 1] {
          for sample: Float in [0, 0.01, 0.25, 0.4999, 0.5, 0.5001, 0.75, 0.99, 1] {
            add(matrix, entry, exit, SIMD4(depth, 0, 1, sample))
          }
        }
      }
    }
    // Zero clip w: +/-infinity and 0/0 must keep their original comparison result.
    for z: Float in [-0.1, 0, 0.1] {
      var matrix = matrix_identity_float4x4
      matrix.columns.2 = .zero
      matrix.columns.3 = SIMD4(0, 0, z, 0)
      add(matrix, SIMD3(0, 0, 0), SIMD3(0, 0, 1), SIMD4(0.5, 0, 1, 0.5))
    }
    var seed: UInt64 = 42
    func random() -> Float {
      seed = seed &* 6364136223846793005 &+ 1
      return Float(seed >> 40) / Float(1 << 24)
    }
    for _ in 0..<32768 {
      let entry = SIMD3(random(), random(), random())
      let exit = SIMD3(random(), random(), random())
      let start = random(), end = start + (1 - start) * random()
      // Include eye offsets, skewed/rotated projections and large/small scales,
      // with positive or negative clip w throughout the ray.
      let scale = pow(Float(10), random() * 6 - 3)
      let sign: Float = random() < 0.5 ? -1 : 1
      let matrix = simd_float4x4(columns: (
        SIMD4(1, 0, (random() - 0.5) * scale, random() * 0.1 * sign),
        SIMD4(0, 1, (random() - 0.5) * scale, random() * 0.1 * sign),
        SIMD4(0, 0, (random() - 0.5) * scale, random() * 0.1 * sign),
        SIMD4(random() - 0.5, 0, random() * scale, sign)
      ))
      add(matrix, entry, exit, SIMD4(random(), start, end, random()))
    }
    let input = device.makeBuffer(bytes: cases,
      length: cases.count * MemoryLayout<MarkerDepthCase>.stride, options: .storageModeShared)!
    let output = device.makeBuffer(length: cases.count * MemoryLayout<SIMD4<Float>>.stride,
                                  options: .storageModeShared)!
    let function = library.makeFunction(name: "testMarkerDepth")!
    let pipeline = try device.makeComputePipelineState(function: function)
    let command = queue.makeCommandBuffer()!
    let encoder = command.makeComputeCommandEncoder()!
    encoder.setComputePipelineState(pipeline)
    encoder.setBuffer(input, offset: 0, index: 0)
    encoder.setBuffer(output, offset: 0, index: 1)
    encoder.dispatchThreads(MTLSize(width: cases.count, height: 1, depth: 1),
      threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1))
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    if let error = command.error { throw error }
    let results = output.contents().bindMemory(to: SIMD4<Float>.self, capacity: cases.count)
    var boundaryRoundoff = 0
    for index in cases.indices {
      let result = results[index]
      guard result.x != result.y else { continue }
      // Reordering affine arithmetic may move the cutoff by a few Float ulps.
      try require(result.z.isFinite && abs(result.z - (result.w + 1e-5)) < 2e-6,
        "Opaque depth comparison differs in case \(index): \(result), \(cases[index])")
      boundaryRoundoff += 1
    }
    print("Opaque ray-depth comparison passed (\(cases.count) GPU cases; \(boundaryRoundoff) within cutoff roundoff)")
  }

  private static func testRayReuseMeasurement() throws {
    var measurement = VisionRayReuseMeasurement<Int>()
    let viewport = SIMD4<Float>(0, 0, 1024, 512)
    func record(_ frame: Int, scene: Int = 0, behind: Bool = false) {
      var right = matrix_identity_float4x4
      // Only the far corners in the right eye drift by 1/8 pixel per frame.
      right.columns.2.x = Float(frame) / 4096
      if behind { right.columns.3.w = -1 }
      measurement.record(scene: scene, matrices: [matrix_identity_float4x4, right],
                         viewports: [viewport, viewport], low: .zero, high: SIMD3(repeating: 1),
                         time: Double(frame) / 90, missing: frame == 0 || frame == 2)
    }
    for frame in 0...4 { record(frame) }
    let rows = measurement.results
    try require(rows.map(\.reused) == [0, 3, 4, 4, 4], "Stereo drift must use independent reference poses")
    try require(rows[1].mean == 2.5 && rows[1].longest == 3 && rows[1].afterMiss == 1,
                "Incorrect run lengths or paging opportunities")
    record(5, scene: 1)
    record(6, scene: 1, behind: true)
    record(7, scene: 1)
    record(18, scene: 1)
    try require(measurement.frames == 8 && measurement.skipped == 1 &&
                measurement.results.map(\.reused) == rows.map(\.reused),
                "Scene change, invalid projection and time gap must break sequences")
    print("Vision ray reuse measurement passed")
  }

  private static func testPeripheralFilter(device: MTLDevice, queue: MTLCommandQueue, source: String) throws {
    let library = try device.makeLibrary(source: source, options: nil)
    guard device.supportsRasterizationRateMap(layerCount: 2) else {
      print("Stereo rasterization rate map unavailable; peripheral shader compiled only")
      return
    }
    let size = MTLSize(width: 1024, height: 256, depth: 1)
    func makeMap(shift: Int, outerRate: Float = 0.5) -> MTLRasterizationRateMap {
      let descriptor = MTLRasterizationRateMapDescriptor(screenSize: size)
      for eye in 0..<2 {
        let start = 2 + (eye == 0 ? shift : -shift)
        let rates: [Float] = (0..<8).map { (start..<(start + 4)).contains($0) ? 1 : outerRate }
        descriptor.setLayer(MTLRasterizationRateLayerDescriptor(horizontal: rates, vertical: [1]), at: eye)
      }
      return device.makeRasterizationRateMap(descriptor: descriptor)!
    }
    // Keep room for every rate map, as in a drawable allocated at the quality ceiling.
    let width = size.width, height = size.height
    let texture = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
      width: width, height: height, mipmapped: false)
    texture.textureType = .type2DArray
    texture.arrayLength = 2
    texture.usage = [.renderTarget, .shaderRead]
    texture.storageMode = .shared
    let input = device.makeTexture(descriptor: texture)!, output = device.makeTexture(descriptor: texture)!
    let region = MTLRegionMake2D(0, 0, width, height)
    let edgeX = 32, edgeY = height / 2
    for eye in 0..<2 {
      let pixels = (0..<(width * height)).map { i -> SIMD4<UInt8> in
        let x = i % width, y = i / width
        guard y >= edgeY else { return .zero }
        let level: UInt8 = x >= edgeX ? 255 : 0
        return eye == 0 ? SIMD4(level, 0, 0, 255) : SIMD4(0, 0, level, 255)
      }
      input.replace(region: region, mipmapLevel: 0, slice: eye, withBytes: pixels,
                    bytesPerRow: width * 4, bytesPerImage: width * height * 4)
    }
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "vertexShaderMarkerComposite")
    descriptor.colorAttachments[0].pixelFormat = input.pixelFormat
    descriptor.maxVertexAmplificationCount = 2
    let filter = try VisionPeripheralFilter(device: device, library: library, descriptor: descriptor)
    let maps = [makeMap(shift: 0), makeMap(shift: -2), makeMap(shift: 2), makeMap(shift: 0, outerRate: 0.75)]
    // Independent full seven-tap reference for the two perpendicular edges.
    let weights: [Float] = [1, 6, 15, 20, 15, 6, 1]
    func step(_ distance: Int) -> Float {
      weights.prefix(max(0, 4 + distance)).reduce(0, +) / 64
    }
    func linear(_ byte: UInt8) -> Float {
      let s = Float(byte) / 255
      return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
    }
    let length = maps.map { $0.parameterDataSizeAndAlign.size }.max()!
    let parameters = device.makeBuffer(length: length, options: .storageModeShared)!
    func check(_ map: MTLRasterizationRateMap, frame: Int) throws {
      map.copyParameterData(buffer: parameters, offset: 0)
      let pass = MTLRenderPassDescriptor()
      pass.colorAttachments[0].texture = output
      pass.colorAttachments[0].storeAction = .store
      pass.renderTargetArrayLength = 2
      pass.rasterizationRateMap = map
      let command = queue.makeCommandBuffer()!
      let viewport = MTLViewport(originX: 0, originY: 0, width: Double(size.width),
                                 height: Double(size.height), znear: 0, zfar: 1)
      let viewports = [viewport, viewport]
      let encoder = filter.encode(command: command, pass: pass, source: input,
                                  viewports: viewports, parameters: parameters) { encoder in
        encoder.setViewports(viewports)
        var mappings = [MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: 0, renderTargetArrayIndexOffset: 0),
                        MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: 1, renderTargetArrayIndexOffset: 1)]
        encoder.setVertexAmplificationCount(2, viewMappings: &mappings)
      }
      try require(encoder != nil, "Failed to encode peripheral filter")
      encoder?.endEncoding()
      command.commit()
      command.waitUntilCompleted()
      if let error = command.error { throw error }
      for eye in 0..<2 {
        var pixels = [SIMD4<UInt8>](repeating: .zero, count: width * height)
        output.getBytes(&pixels, bytesPerRow: width * 4, bytesPerImage: width * height * 4,
                        from: region, mipmapLevel: 0, slice: eye)
        func screenX(_ pixel: Int) -> Float {
          let point = MTLCoordinate2D(x: Float(pixel) + 0.5, y: Float(edgeY) + 0.5)
          return map.screenCoordinates(physicalCoordinates: point, layer: eye).x
        }
        let right = map.physicalCoordinates(screenCoordinates: MTLCoordinate2D(x: Float(size.width), y: 64),
                                            layer: eye)
        let end = Int(right.x)
        try require(end <= width, "Rate map exceeds test texture")
        for x in [0, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, end / 2, end - 18, end - 2] {
          let span = screenX(x + 1) - screenX(x)
          let t = min(1, max(0, (span - 1) / 0.5))
          let strength = t * t * (3 - 2 * t)
          for dy in -5...5 {
            let p = pixels[(edgeY + dy) * width + x]
            let context = "frame \(frame), eye \(eye), x \(x), dy \(dy), strength \(strength), pixel \(p)"
            let alpha: Float = dy >= 0 ? 1 : 0
            let color: Float = x >= edgeX ? alpha : 0
            let expectedAlpha = alpha + strength * (step(dy) - alpha)
            let expectedColor = color + strength * (step(x - edgeX) * step(dy) - color)
            try require(abs(Float(p.w) / 255 - expectedAlpha) < 0.006 &&
                        abs(linear(p[eye * 2]) - expectedColor) < 0.01 &&
                        p.y == 0 && p[2 - 2 * eye] == 0, "Gaussian RGBA: " + context)
            if strength == 0 {
              try require(p.w == UInt8(alpha * 255) && p[eye * 2] == UInt8(color * 255),
                          "Changed unfiltered center: " + context)
            }
          }
        }
      }
    }
    for (frame, map) in maps.enumerated() {
      try check(map, frame: frame)
    }
    print("Stereo 7x7 Gaussian: RGBA edges, unfiltered center and shifted maps passed")
  }

  static func main() throws {
    try testRayReuseMeasurement()
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
      throw DepthTestFailure(message: "Metal device is required for reprojection depth tests")
    }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let visionSource = try source(root.appendingPathComponent("VisionApp/Shaders.metal"))
    try testLODSelection()
    try testLODTransitions(device: device, queue: queue, source: visionSource, screen: false)
    let screenSource = try source(root.appendingPathComponent("AppSupport/Rendering/Shaders/RuntimeVolumeShaders.metal"))
    try testLODTransitions(device: device, queue: queue, source: screenSource, screen: true)
    try testPeripheralFilter(device: device, queue: queue, source: visionSource)
    let options = MTLCompileOptions()
    options.preprocessorMacros = ["VOLUME_SHADER_USES_RATE_MAP": NSNumber(value: 0)]
    if #available(macOS 15.0, *) { options.mathMode = .fast }
    let shaderSource = visionSource + """
      fragment VolumeFragmentOutput testVolumeDepth(
        ushort ampId [[amplification_id]],
        constant float4 *values [[buffer(0)]]) {
        float4 value = values[ampId];
        FragmentUniforms uniforms = {};
        uniforms.textureToClip = float4x4(1.0);
        float4 color = float4(value.z, 0, 0, value.z);
        return visibleVolumeOutput(value.w > 0, color, color, uniforms, value.x >= 0,
                                   float3(0, 0, value.x), float3(0, 0, value.y));
      }
      """ + depthComparisonShader
    let library = try device.makeLibrary(source: shaderSource, options: options)
    try VisionHandMeshTests.run(device: device, queue: queue, library: library)
    try testMarkerDepth(device: device, queue: queue, library: library)
    // Runtime compilation covers geometry, volume-only and non-subdivided paths.
    for (channels, divisions, variant) in [(2, 4, "geometry"), (2, 4, "volumeOnly"), (4, 1, "standard")] {
      let multichannelOptions = MTLCompileOptions()
      var macros = [
        "VOLUME_SHADER_USES_RATE_MAP": NSNumber(value: 0),
        "VOLUME_COMPONENT_COUNT": NSNumber(value: channels),
        "VOLUME_BYTES_PER_COMPONENT": NSNumber(value: 2),
        "VOLUME_SUBBRICK_SKIPPING": NSNumber(value: divisions > 1 ? 1 : 0),
        "VOLUME_SUBBRICK_DIVISIONS": NSNumber(value: divisions)
      ]
      if variant == "volumeOnly" { macros["VOLUME_SHADER_USES_MARKER_TEXTURES"] = NSNumber(value: 0) }
      multichannelOptions.preprocessorMacros = macros
      if #available(macOS 15.0, *) { multichannelOptions.mathMode = .fast }
      let multichannelLibrary = try device.makeLibrary(source: shaderSource, options: multichannelOptions)
      try testMarkerDepth(device: device, queue: queue, library: multichannelLibrary)
      print("Shared TF/TF-lighting/ISO shaders compiled (\(channels) x 16-bit components, \(divisions)^3, \(variant))")
    }
    let plainSource = try source(root.appendingPathComponent(
      "AppSupport/Rendering/Shaders/VolumeRaycaster.metal")) + depthComparisonShader
    let plainLibrary = try device.makeLibrary(source: plainSource, options: options)
    try testMarkerDepth(device: device, queue: queue, library: plainLibrary)

    for samples in [1, 4] where device.supportsTextureSampleCount(samples) {
      func pipeline(_ fragment: String) -> MTLRenderPipelineDescriptor {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "vertexShaderMarkerComposite")
        d.fragmentFunction = library.makeFunction(name: fragment)
        d.colorAttachments[0].pixelFormat = .rgba32Float
        d.colorAttachments[1].pixelFormat = .r32Float
        d.depthAttachmentPixelFormat = .depth32Float
        d.rasterSampleCount = samples
        d.maxVertexAmplificationCount = 2
        return d
      }
      let volumePipeline = try device.makeRenderPipelineState(descriptor: pipeline("testVolumeDepth"))
      let compositeDescriptor = pipeline("fragmentShaderMarkerComposite")
      compositeDescriptor.colorAttachments[1].writeMask = []
      let blend = compositeDescriptor.colorAttachments[0]!
      blend.isBlendingEnabled = true
      blend.sourceRGBBlendFactor = .oneMinusDestinationAlpha
      blend.destinationRGBBlendFactor = .one
      blend.sourceAlphaBlendFactor = .oneMinusDestinationAlpha
      blend.destinationAlphaBlendFactor = .one
      let compositePipeline = try device.makeRenderPipelineState(descriptor: compositeDescriptor)
      let depthDescriptor = compositeDescriptor.copy() as! MTLRenderPipelineDescriptor
      depthDescriptor.colorAttachments[0].writeMask = []
      depthDescriptor.colorAttachments[0].isBlendingEnabled = false
      let compositeDepthPipeline = try device.makeRenderPipelineState(descriptor: depthDescriptor)
      let boundingBoxDescriptor = pipeline("fragmentShaderBoundingBoxDepth")
      boundingBoxDescriptor.colorAttachments[0].writeMask = []
      boundingBoxDescriptor.colorAttachments[1].writeMask = []
      let boundingBoxPipeline = try device.makeRenderPipelineState(descriptor: boundingBoxDescriptor)
      func state(_ compare: MTLCompareFunction, writes: Bool) -> MTLDepthStencilState {
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = compare
        d.isDepthWriteEnabled = writes
        return device.makeDepthStencilState(descriptor: d)!
      }
      let volumeDepthState = state(.always, writes: true)
      let compositeColorState = state(.always, writes: false)
      let compositeDepthState = state(.greater, writes: true)

      func texture(_ format: MTLPixelFormat, multisample: Bool = false) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 2, height: 2, mipmapped: false)
        d.textureType = multisample ? .type2DMultisampleArray : .type2DArray
        d.arrayLength = 2
        d.sampleCount = multisample ? samples : 1
        d.storageMode = format == .depth32Float || multisample ? .private : .shared
        d.usage = [.renderTarget, .shaderRead]
        return device.makeTexture(descriptor: d)!
      }
      let color = texture(.rgba32Float), interaction = texture(.r32Float), depth = texture(.depth32Float)
      let opaqueColor = texture(.rgba32Float), opaqueDepth = texture(.depth32Float)
      let msColor = samples > 1 ? texture(.rgba32Float, multisample: true) : color
      let msInteraction = samples > 1 ? texture(.r32Float, multisample: true) : interaction
      let msDepth = samples > 1 ? texture(.depth32Float, multisample: true) : depth

      // independent picking depth, visible TF depth, volume opacity, stopped-at-geometry
      let cases: [(SIMD4<Float>, Float)] = [
        (SIMD4(0.8, 0.8, 1, 0), 0.3),
        (SIMD4(0.8, 0.8, 0.25, 0), 0.3),
        (SIMD4(0.2, 0.8, 0.25, 1), 0.5),
        (SIMD4(0.2, 0, 0, 1), 0.9),
        (SIMD4(-1, 0, 0, 0), 0),
        (SIMD4(-1, 0, 0, 0), 0.6),
        (SIMD4(0.65, 0.65, 1, 0), 0)
      ]
      for (value, markerDepth, maskOnly, overrideBoundingBoxDepth) in cases.flatMap({ value, depth in
        [false, true].flatMap { mask in [false, true].map { (value, depth, mask, $0) } }
      }) {
        let command = queue.makeCommandBuffer()!
        // A distant hand stops the volume ray but supplies no virtual color or compositor depth.
        let coloredDepth: Float = maskOnly ? 0 : markerDepth
        let opaquePass = MTLRenderPassDescriptor()
        opaquePass.renderTargetArrayLength = 2
        opaquePass.colorAttachments[0].texture = opaqueColor
        opaquePass.colorAttachments[0].loadAction = .clear
        opaquePass.colorAttachments[0].storeAction = .store
        let opacity: Double = coloredDepth > 0 ? 1 : 0
        opaquePass.colorAttachments[0].clearColor = MTLClearColorMake(0, opacity, 0, opacity)
        opaquePass.depthAttachment.texture = opaqueDepth
        opaquePass.depthAttachment.loadAction = .clear
        opaquePass.depthAttachment.storeAction = .store
        opaquePass.depthAttachment.clearDepth = Double(markerDepth)
        command.makeRenderCommandEncoder(descriptor: opaquePass)!.endEncoding()

        let pass = MTLRenderPassDescriptor()
        pass.renderTargetArrayLength = 2
        for (index, target, resolved) in [(0, msColor, color), (1, msInteraction, interaction)] {
          pass.colorAttachments[index].texture = target
          pass.colorAttachments[index].loadAction = .clear
          pass.colorAttachments[index].storeAction = samples > 1 ? .multisampleResolve : .store
          if samples > 1 { pass.colorAttachments[index].resolveTexture = resolved }
        }
        pass.colorAttachments[1].clearColor = MTLClearColorMake(-1, 0, 0, 0)
        pass.depthAttachment.texture = msDepth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 0
        pass.depthAttachment.storeAction = samples > 1 ? .multisampleResolve : .store
        if samples > 1 {
          pass.depthAttachment.resolveTexture = depth
          pass.depthAttachment.depthResolveFilter = .max
        }
        let encoder = command.makeRenderCommandEncoder(descriptor: pass)!
        encoder.setViewports([MTLViewport(originX: 0, originY: 0, width: 2, height: 2, znear: 0, zfar: 1),
                              MTLViewport(originX: 0, originY: 0, width: 2, height: 2, znear: 0, zfar: 1)])
        var mappings = [MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: 0, renderTargetArrayIndexOffset: 0),
                        MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: 1, renderTargetArrayIndexOffset: 1)]
        encoder.setVertexAmplificationCount(2, viewMappings: &mappings)
        var values = [value, value]
        encoder.setFragmentBytes(&values, length: MemoryLayout<SIMD4<Float>>.stride * values.count, index: 0)
        encoder.setRenderPipelineState(volumePipeline)
        encoder.setDepthStencilState(volumeDepthState)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.setFragmentTexture(opaqueColor, index: 2)
        encoder.setFragmentTexture(opaqueDepth, index: 3)
        encoder.setRenderPipelineState(compositePipeline)
        encoder.setDepthStencilState(compositeColorState)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.setRenderPipelineState(compositeDepthPipeline)
        encoder.setDepthStencilState(compositeDepthState)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        if overrideBoundingBoxDepth {
          encoder.setRenderPipelineState(boundingBoxPipeline)
          encoder.setDepthStencilState(volumeDepthState)
          encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
        encoder.endEncoding()
        let depthReadback = device.makeBuffer(length: 1024, options: .storageModeShared)!
        let blit = command.makeBlitCommandEncoder()!
        for eye in 0..<2 {
          blit.copy(from: depth, sourceSlice: eye, sourceLevel: 0, sourceOrigin: MTLOrigin(),
            sourceSize: MTLSize(width: 2, height: 2, depth: 1), to: depthReadback,
            destinationOffset: eye * 512, destinationBytesPerRow: 256, destinationBytesPerImage: 512)
        }
        blit.endEncoding()
        command.commit(); command.waitUntilCompleted()
        if let error = command.error { throw error }
        let visibleDepth = value.z > 0 ? (value.w > 0 ? value.y : value.x) : 0
        let expectedDepth: Float = overrideBoundingBoxDepth ? 0.5 : max(visibleDepth, coloredDepth)
        for eye in 0..<2 {
          let actualDepth = depthReadback.contents().load(fromByteOffset: eye * 512, as: Float.self)
          var pixel = SIMD4<Float>.zero, pickingDepth: Float = 0
          color.getBytes(&pixel, bytesPerRow: 16, bytesPerImage: 16,
            from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: eye)
          interaction.getBytes(&pickingDepth, bytesPerRow: 4, bytesPerImage: 4,
            from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: eye)
          let green = coloredDepth > 0 ? 1 - value.z : 0
          try require(abs(pixel.w - (value.z + green)) < 1e-5,
            "Passthrough alpha changed during compositing, mask only: \(maskOnly), eye \(eye)")
          try require(abs(actualDepth - expectedDepth) < 1e-5,
            "Incorrect compositor depth: \(value), opaque \(markerDepth), bbox override \(overrideBoundingBoxDepth), depth \(actualDepth), eye \(eye)")
          try require(abs(pixel.x - value.z) < 1e-5 && abs(pixel.y - green) < 1e-5,
            "Depth merging changed transparent-volume compositing")
          try require(abs(pickingDepth - value.x) < 1e-5,
            "Compositor depth overwrote independent volume picking depth")
        }
      }
      print("Vision reprojection/bbox depth, unchanged color, and independent picking passed (stereo, \(samples)x MSAA)")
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
