//
//  Shaders.metal
//
//  visionOS volume renderer shader entry points.
//

#define VOLUME_VERTEX_SHADER_NAME vertexShader
#if VOLUME_COLOR_MODE != 0
#define VOLUME_FRAGMENT_SHADER_TF_NAME fragmentShaderColor
#else
#define VOLUME_FRAGMENT_SHADER_TF_NAME fragmentShaderTF
#endif
#define VOLUME_FRAGMENT_SHADER_TF_LIGHTING_NAME fragmentShaderTFLighting
#define VOLUME_FRAGMENT_SHADER_ISO_NAME fragmentShaderIso
#define VOLUME_FRAGMENT_SHADER_BRICK_VIS_NAME fragmentShaderBrickVis
#define VOLUME_SHADER_USES_AMPLIFICATION 1
#define VOLUME_VISION_SAMPLING 1
#ifndef VOLUME_SHADER_USES_RATE_MAP
#define VOLUME_SHADER_USES_RATE_MAP 1
#endif
#ifndef VOLUME_SHADER_USES_MARKER_TEXTURES
#define VOLUME_SHADER_USES_MARKER_TEXTURES 1
#endif
#define VOLUME_SHADER_WRITES_REPROJECTION_DEPTH 1

#include "../AppSupport/Rendering/Shaders/VolumeRaycaster.metal"
#include "../AppSupport/Rendering/Shaders/VisionInteractionShaders.metal"

#if VOLUME_SHADER_USES_RATE_MAP
fragment half4 fragmentPeripheralFilter(
    MarkerCompositeVaryings in [[stage_in]], ushort eye [[amplification_id]],
    texture2d_array<half> source [[texture(0)]],
    constant float4* bounds [[buffer(0)]],
    constant rasterization_rate_map_data& rateMap [[buffer(FragmentBufferIndexRateMap)]]) {
  float span = rasterPixelSpan(in.position.xy, eye, rateMap);
  half strength = half(smoothstep(1.0f, 1.5f, span));
  half4 center = source.read(uint2(in.position.xy), eye);
  if (strength == 0.0h) return center;

  // [1 6 15 20 15 6 1] / 64 on each axis. Split the center and combine
  // adjacent weights into bilinear samples, including premultiplied alpha.
  constexpr sampler linearSampler(address::clamp_to_edge, filter::linear);
  constexpr float offsets[] = {-15.0f / 7.0f, -0.6f, 0.6f, 15.0f / 7.0f};
  constexpr half weights[] = {7.0h / 64, 25.0h / 64, 25.0h / 64, 7.0h / 64};
  float2 texel = 1.0f / float2(source.get_width(), source.get_height());
  half4 sum = 0.0h;
  for (int y = 0; y < 4; ++y) {
    for (int x = 0; x < 4; ++x) {
      float2 p = in.position.xy + float2(offsets[x], offsets[y]);
      float2 uv = clamp(p, bounds[eye].xy, bounds[eye].zw) * texel;
      sum += source.sample(linearSampler, uv, eye, level(0)) * (weights[x] * weights[y]);
    }
  }
  return mix(center, sum, strength);
}
#endif

// Reduce distortions in low-FPS scenarios by keeping rasterized bounding-box depth.
fragment void fragmentShaderBoundingBoxDepth() {}
