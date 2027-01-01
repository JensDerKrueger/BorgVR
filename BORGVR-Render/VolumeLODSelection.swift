import simd

/// Skip the blend pipeline only when every view stays below the first blend band.
struct VolumeLODSelection {
  let extent: SIMD3<Float>
  let depthScale: Float
  let levelCount: Int

  static let blendWidth: Float = 0.3

  func width(enabled: Bool, views: FragmentUniformsArray, stereo: Bool) -> Float {
    guard enabled, levelCount > 1 else { return 0 }
    guard depthScale.isFinite, depthScale > 0 else { return Self.blendWidth }
    // Match volumeBrick's exp2(center - radius), with slack for Metal fast math.
    let limit = exp2(1 - Self.blendWidth * 0.5) * 0.9999
    func entirelyLevelZero(_ eye: FragmentUniforms) -> Bool {
      // Match distanceFromCameraInNormalizedVolumeSpace. Vision uses a fixed
      // projection at compile time; screen renderers update this per frame.
      let scale = eye.projectionLODScale > 0 ? eye.projectionLODScale : 1
      if eye.parallelRayDirection.w > 0 {
        return eye.parallelRayDirection.w * scale * depthScale < limit
      }
      let camera = eye.cameraPosInTextureSpaceVoxelScaled - 0.5
      let low = (eye.cubeBounds.0 - 0.5) * extent
      let high = (eye.cubeBounds.1 - 0.5) * extent
      guard low.x <= high.x, low.y <= high.y, low.z <= high.z else { return false }
      // The farthest corner chooses the larger absolute displacement per axis.
      let far = simd_max(abs(low - camera), abs(high - camera))
      return simd_length(far) * scale * depthScale < limit
    }
    guard entirelyLevelZero(views.uniforms.0),
          !stereo || entirelyLevelZero(views.uniforms.1) else { return Self.blendWidth }
    return 0
  }
}
