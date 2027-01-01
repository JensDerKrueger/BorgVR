//
//  VolumeRaycaster.metal
//
//  Shared volume raycaster implementation for iOS, macOS, and visionOS.
//

#include <metal_stdlib>
#include <simd/simd.h>

// Local includes are expanded by RuntimeMetalShaderLoader before runtime compilation.
// Xcode resolves the same includes when this file is included by the visionOS shader.
#import "ShaderTypes.h"
#include "VolumeAtlas.h"
#include "SubbrickTraversal.h"
#include "Helper.h"

using namespace metal;

#ifndef VOLUME_SHADER_USES_AMPLIFICATION
#define VOLUME_SHADER_USES_AMPLIFICATION 0
#endif

#ifndef VOLUME_SHADER_USES_RATE_MAP
#define VOLUME_SHADER_USES_RATE_MAP 0
#endif

#ifndef VOLUME_SHADER_USES_MARKER_TEXTURES
#define VOLUME_SHADER_USES_MARKER_TEXTURES 0
#endif

#ifndef VOLUME_SHADER_WRITES_REPROJECTION_DEPTH
#define VOLUME_SHADER_WRITES_REPROJECTION_DEPTH 0
#endif

#ifndef VOLUME_SHADER_USES_SCREEN_PROJECTION
#define VOLUME_SHADER_USES_SCREEN_PROJECTION 0
#endif

#if VOLUME_SHADER_USES_AMPLIFICATION
#define VOLUME_SHADER_AMP_PARAMETER , ushort amp_id [[amplification_id]]
#define VOLUME_SHADER_UNIFORM_INDEX amp_id
#else
#define VOLUME_SHADER_AMP_PARAMETER
#define VOLUME_SHADER_UNIFORM_INDEX 0
#endif

#if VOLUME_SHADER_USES_RATE_MAP
#define VOLUME_SHADER_RATE_MAP_PARAMETER , constant rasterization_rate_map_data& rateMapData [[buffer(FragmentBufferIndexRateMap)]]
#define VOLUME_SHADER_RATE_MAP_ARGUMENT , rateMapData
#else
#define VOLUME_SHADER_RATE_MAP_PARAMETER
#define VOLUME_SHADER_RATE_MAP_ARGUMENT
#endif

#if VOLUME_SHADER_USES_MARKER_TEXTURES
#if VOLUME_SHADER_USES_AMPLIFICATION
#define VOLUME_SHADER_MARKER_TEXTURE depth2d_array<float>
#else
#define VOLUME_SHADER_MARKER_TEXTURE depth2d<float>
#endif
#define VOLUME_SHADER_MARKER_PARAMETER , VOLUME_SHADER_MARKER_TEXTURE markerDepthTexture [[texture(TextureIndexMarkerDepth)]]
#define VOLUME_SHADER_MARKER_ARGUMENT , markerDepthTexture
#else
#define VOLUME_SHADER_MARKER_PARAMETER
#define VOLUME_SHADER_MARKER_ARGUMENT
#endif

#if VOLUME_SUBBRICK_SKIPPING
#define VOLUME_SHADER_SUBBRICK_PARAMETER , device const uint *subbrickMasks [[buffer(FragmentBufferIndexSubbrickMasks)]], constant uint &subbrickEnabled [[buffer(FragmentBufferIndexSubbrickEnabled)]]
#define VOLUME_SHADER_SUBBRICK_ARGUMENT , subbrickMasks, subbrickEnabled
// A single page's mask cannot rule out newly visible interpolated values.
#define VOLUME_LOD_SUBBRICKS , subbrickMasks, segment.dual ? 0u : subbrickEnabled
#else
#define VOLUME_SHADER_SUBBRICK_PARAMETER
#define VOLUME_SHADER_SUBBRICK_ARGUMENT
#define VOLUME_LOD_SUBBRICKS
#endif

#ifndef VOLUME_OPACITY_ADAPTIVE_SAMPLING
#define VOLUME_OPACITY_ADAPTIVE_SAMPLING 0
#endif
#ifndef VOLUME_SAMPLING_CONSTANTS
#define VOLUME_SAMPLING_CONSTANTS 0
#endif
#ifndef VOLUME_VISION_SAMPLING
#define VOLUME_VISION_SAMPLING 0
#endif

#ifndef VOLUME_VERTEX_SHADER_NAME
#define VOLUME_VERTEX_SHADER_NAME volumeVertexShader
#endif
#ifndef VOLUME_FRAGMENT_SHADER_TF_NAME
#define VOLUME_FRAGMENT_SHADER_TF_NAME volumeFragmentShaderTF
#endif
#ifndef VOLUME_FRAGMENT_SHADER_TF_LIGHTING_NAME
#define VOLUME_FRAGMENT_SHADER_TF_LIGHTING_NAME volumeFragmentShaderTFLighting
#endif
#ifndef VOLUME_FRAGMENT_SHADER_ISO_NAME
#define VOLUME_FRAGMENT_SHADER_ISO_NAME volumeFragmentShaderIso
#endif
#ifndef VOLUME_FRAGMENT_SHADER_BRICK_VIS_NAME
#define VOLUME_FRAGMENT_SHADER_BRICK_VIS_NAME volumeFragmentShaderBrickVis
#endif

typedef struct {
  /// Clip-space position of the vertex.
  simd_float4 position [[position]];
  /// Exit point of the ray in texture coordinate space (0–1 range).
  simd_float3 exitPoint;
} VertexToFragment;

typedef struct {
  half4 color [[color(0)]];
  float interactionDepth [[color(1)]];
#if VOLUME_SHADER_WRITES_REPROJECTION_DEPTH
  float depth [[depth(any)]];
#endif
} VolumeFragmentOutput;

inline VolumeFragmentOutput volumeFragmentOutput(half4 color) {
  VolumeFragmentOutput out;
  out.color = color;
  out.interactionDepth = -1.0;
#if VOLUME_SHADER_WRITES_REPROJECTION_DEPTH
  out.depth = 0.0;
#endif
  return out;
}

inline float volumePositionDepth(FragmentUniforms uniforms, float3 position) {
  float4 clip = uniforms.textureToClip * float4(position, 1.0);
  return all(isfinite(clip)) && clip.w > 1e-6 ? clip.z / clip.w : -1.0;
}

inline VolumeFragmentOutput volumeFragmentOutput(half4 color,
                                                 FragmentUniforms uniforms,
                                                 float3 interactionPosition) {
  VolumeFragmentOutput out = volumeFragmentOutput(color);
  out.interactionDepth = volumePositionDepth(uniforms, interactionPosition);
#if VOLUME_SHADER_WRITES_REPROJECTION_DEPTH
  // The compositor needs the raycast hit, not the rasterized bounding-box exit.
  out.depth = color.a > 0 ? clamp(out.interactionDepth, 0.0, 1.0) : 0.0;
#endif
  return out;
}

inline VolumeFragmentOutput visibleVolumeOutput(bool stoppedAtOpaqueGeometry,
                                                float4 colorAtOpaqueGeometry,
                                                float4 accumulatedColor,
                                                FragmentUniforms uniforms,
                                                bool hasInteraction,
                                                float3 interactionPosition,
                                                float3 positionAtOpaqueGeometry) {
  half4 color = half4(stoppedAtOpaqueGeometry ? colorAtOpaqueGeometry : accumulatedColor);
  VolumeFragmentOutput out = hasInteraction
    ? volumeFragmentOutput(color, uniforms, interactionPosition)
    : volumeFragmentOutput(color);
#if VOLUME_SHADER_WRITES_REPROJECTION_DEPTH
  // Picking continues behind geometry, but reprojection must follow visible color.
  if (stoppedAtOpaqueGeometry && color.a > 0) {
    out.depth = clamp(volumePositionDepth(uniforms, positionAtOpaqueGeometry), 0.0, 1.0);
  }
#endif
  return out;
}

inline float foveatedOversampling(float baseOversampling, float rateScale, float strength) {
  if (strength <= 0.0) return baseOversampling;
  // Preserve the old floor at strength 1; amplify only the relative peripheral reduction.
  float reference = min(baseOversampling, max(baseOversampling * clamp(rateScale, 0.5, 1.0), 0.25));
  if (strength == 1.0) return reference;
  return baseOversampling * pow(reference / baseOversampling, clamp(strength, 0.0, 4.0));
}

#if VOLUME_SHADER_USES_RATE_MAP
inline float rasterPixelSpan(float2 physicalPosition, uint layerIndex,
                             constant rasterization_rate_map_data& rateMapData) {
  rasterization_rate_map_decoder rateMap(rateMapData);
  float2 screenPosition = rateMap.map_physical_to_screen_coordinates(physicalPosition, layerIndex);
  float2 screenPositionX = rateMap.map_physical_to_screen_coordinates(physicalPosition + float2(1.0, 0.0), layerIndex);
  float2 screenPositionY = rateMap.map_physical_to_screen_coordinates(physicalPosition + float2(0.0, 1.0), layerIndex);
  return max(length(screenPositionX - screenPosition), length(screenPositionY - screenPosition));
}
#endif

inline float hash13(float3 seed) {
  float3 p = fract(seed * 0.1031);
  p += dot(p, p.yzx + 33.33);
  return fract((p.x + p.y) * p.z);
}

inline float raySamplePhase(float3 entryPoint, float3 direction, uint layerIndex) {
  float3 voxelEntry = entryPoint * VOLUME_SIZE;
  float3 voxelDirection = normalize(direction * VOLUME_SIZE);
  return hash13(voxelEntry + voxelDirection * 97.0 + float3(float(layerIndex) * 31.0));
}

#if VOLUME_SAMPLING_CONSTANTS
constant float volumeJitterMode [[function_constant(0)]];
constant bool volumeAdaptiveSampling [[function_constant(1)]];
constant float volumeLODBlendWidth [[function_constant(2)]];
#endif

inline float jitterMode(FragmentUniforms uniforms) {
#if VOLUME_SAMPLING_CONSTANTS
  if (is_function_constant_defined(volumeJitterMode)) return volumeJitterMode;
#endif
  return uniforms.sampleJitter;
}

inline bool adaptiveSamplingEnabled(FragmentUniforms uniforms) {
#if VOLUME_SAMPLING_CONSTANTS
  if (is_function_constant_defined(volumeAdaptiveSampling)) return volumeAdaptiveSampling;
#endif
  return uniforms.opacityAdaptiveSampling != 0;
}

inline float jitterPhase(FragmentUniforms uniforms, float4 position,
                         texture2d<float, access::read> noise) {
  if (jitterMode(uniforms) < 1.5 || noise.get_width() != 128) return 0.5;
  // Same rank centers and shift relative to measurement coverage as in raycast.comp.
  uint2 pixel = (uint2(position.xy) + uint2(47, 83)) & 127u;
  return (round(noise.read(pixel).r * 255.0) + 0.5) / 256.0;
}

struct RaySampling {
  float oversampling;
  float phase;
};

inline RaySampling samplingForPixel(FragmentUniforms uniforms, float phase, float screenPixelSpan) {
  float rate = uniforms.oversampling;
  if (screenPixelSpan > 1.0) {
    rate = foveatedOversampling(rate, sqrt(1.0 / screenPixelSpan), uniforms.foveationSamplingStrength);
  }
#if VOLUME_VISION_SAMPLING
  float pixels = uniforms.projectedVoxelPixels / max(screenPixelSpan, 1.0);
  if (pixels > 0) {
    float small = 1.0 - smoothstep(0.5, 2.0, pixels);
    rate = max(rate, min(uniforms.oversampling, 0.5) * small);
  }
#endif
  return {rate, phase};
}

inline RaySampling raySampling(FragmentUniforms uniforms, float4 position, uint layerIndex,
                               texture2d<float, access::read> noise
#if VOLUME_SHADER_USES_RATE_MAP
                               , constant rasterization_rate_map_data& rateMapData
#endif
                               ) {
  float span = 1.0;
#if VOLUME_SHADER_USES_RATE_MAP
  if (uniforms.foveationSamplingStrength > 0.0) {
    span = rasterPixelSpan(position.xy, layerIndex, rateMapData);
  }
#endif
  return samplingForPixel(uniforms, jitterPhase(uniforms, position, noise), span);
}

inline float samplingPhase(FragmentUniforms uniforms,
                           float3 entryPoint,
                           float3 direction,
                           uint layerIndex,
                           float defaultPhase) {
  return jitterMode(uniforms) == 1.0 ? raySamplePhase(entryPoint, direction, layerIndex) : defaultPhase;
}

inline bool usesParallelProjection(FragmentUniforms uniforms) {
#if VOLUME_SHADER_USES_SCREEN_PROJECTION
  return uniforms.parallelRayDirection.w > 0;
#else
  return false;
#endif
}

inline bool outsideTransferSupport(float4 values, FragmentUniforms uniforms) {
  float4 uv = values * uniforms.transferBias;
  for (int c = 0; c < VOLUME_COMPONENT_COUNT; ++c) {
    if (uv[c] >= uniforms.transferMinimum[c] && uv[c] <= uniforms.transferMaximum[c]) return false;
  }
  return true;
}

inline float distanceFromCameraInNormalizedVolumeSpace(FragmentUniforms uniforms,
                                                       float3 texturePoint) {
  float lodScale = 1;
#if VOLUME_SHADER_USES_SCREEN_PROJECTION
  lodScale = uniforms.projectionLODScale > 0 ? uniforms.projectionLODScale : 1;
  if (usesParallelProjection(uniforms)) {
    return uniforms.parallelRayDirection.w * lodScale;
  }
#endif
  float3 cameraPoint = uniforms.cameraPosInTextureSpaceVoxelScaled - 0.5;
  float3 volumePoint = (texturePoint - 0.5) * VOLUME_SCALE;
  return length(cameraPoint - volumePoint) * lodScale;
}

// A segment ends at the first brick face in either grid or at a blend-band edge.
// Keep the original single-grid traversal for width zero and on screen renderers.
struct LODSegment {
  uint level;
  float exitT;
  bool dual = false;
  bool fadeFine = false;
  bool fadeCoarse = false;
  PoolBrickInformation coarse;
  float2 depths;
  float halfWidth;
  float boundary;

  float weight(float u) const {
    float offset = log2(mix(depths.x, depths.y, u)) - boundary;
    return smoothstep(-halfWidth, halfWidth, offset);
  }

  float stepScale() const {
    return dual ? 1.0f + weight(0.5f) : 1.0f;
  }

  // Empty pages have no voxel data. Fade their counterpart after classification
  // rather than inventing a scalar value for a transparent brick.
  float coverage(float u) const {
    if (fadeFine) return 1.0f - weight(u);
    if (fadeCoarse) return weight(u);
    return 1.0f;
  }

  float3 coarseCoords(float u) const {
    return mix(coarse.poolEntryCoords, coarse.poolExitCoords, u);
  }
};

inline void trimLODBrick(thread BrickInformation &brick, float delta, float3 start, float3 direction) {
  if (delta >= brick.rayExitDelta) return;
  if (!brick.empty) {
    thread PoolBrickInformation &pool = brick.poolBrickInfo;
    pool.poolExitCoords = mix(pool.poolEntryCoords, pool.poolExitCoords, delta / brick.rayExitDelta);
  }
  brick.rayExitDelta = delta;
  brick.normExitCoords = start + delta * direction;
}

inline BrickInformation volumeBrick(thread BrickDDA &traversal, thread LODSegment &segment,
                                    float t, float entryDepth, float exitDepth, float3 position,
                                    float3 direction, float3 inverseDirection, FragmentUniforms uniforms,
                                    device const uint *meta, device const LevelData *levels,
                                    device atomic_uint *hashBuffer) {
  float depth = mix(entryDepth, exitDepth, t);
#if LEVEL_COUNT > 1
  float width = uniforms.lodBlendWidth;
#if VOLUME_SAMPLING_CONSTANTS
  if (is_function_constant_defined(volumeLODBlendWidth)) width = volumeLODBlendWidth;
#endif
  if (width > 0 && LOD_FACTOR > 0) {
    float radius = width * 0.5f;
    float scale = float(LOD_FACTOR) / float(LEVEL_ZERO_WORLD_SPACE_ERROR);
    float start = entryDepth * scale;
    float slope = max(0.0f, (exitDepth - entryDepth) * scale);
    // Perspective rays run away from the eye. Use absolute ray parameters so
    // rounding a split position back onto its plane cannot stall the DDA.
    uint fine = uint(clamp(log2(max(1.0f, start + t * slope)) - radius,
                           0.0f, float(LEVEL_COUNT - 1)));
    float limit = 1.0f;
    bool transition = false;
    while (fine + 1 < LEVEL_COUNT) {
      float center = float(fine + 1);
      float lo = exp2(center - radius);
      float hi = exp2(center + radius);
      if (slope == 0) {
        transition = start >= lo;
        break;
      }
      float endT = (hi - start) / slope;
      if (endT <= t) {
        ++fine;
        continue;
      }
      float beginT = (lo - start) / slope;
      transition = t >= beginT;
      limit = min(1.0f, transition ? endT : beginT);
      break;
    }

    BrickDDA other = traversal;
    BrickInformation primary = getBrick(traversal, position, fine, direction, inverseDirection,
                                        uniforms.cubeBounds, meta, levels, hashBuffer, false);
    float delta = primary.rayExitDelta;
    BrickInformation secondary;
    if (transition) {
      secondary = getBrick(other, position, fine + 1, direction, inverseDirection,
                           uniforms.cubeBounds, meta, levels, hashBuffer, false);
      if (secondary.rayExitDelta < delta) {
        delta = secondary.rayExitDelta;
        traversal = other;
      }
    }
    segment.exitT = t + delta;
    if (limit < segment.exitT) {
      segment.exitT = limit;
      delta = limit - t;
      traversal = BrickDDA{};
    }
    trimLODBrick(primary, delta, position, direction);
    if (transition) {
      trimLODBrick(secondary, delta, position, direction);
      bool missing = primary.substitute || secondary.substitute;
      if (!missing) {
        segment.depths = start + float2(t, segment.exitT) * slope;
        segment.halfWidth = radius;
        segment.boundary = float(fine + 1);
        segment.dual = !primary.empty && !secondary.empty;
        segment.fadeFine = !primary.empty && secondary.empty;
        segment.fadeCoarse = primary.empty && !secondary.empty;
        if (segment.dual) segment.coarse = secondary.poolBrickInfo;
      }
      // Never interpolate with an unrelated fallback level. Request both pages,
      // but prefer either exact resident page while streaming.
      if (primary.substitute || (primary.empty && !secondary.substitute)) primary = secondary;
      primary.substitute = missing;
    }
    segment.level = primary.LOD;
    return primary;
  }
#endif
  segment.level = computeLOD(depth);
  BrickInformation brick = getBrick(traversal, position, segment.level, direction, inverseDirection,
                                     uniforms.cubeBounds, meta, levels, hashBuffer, false);
  segment.exitT = t + brick.rayExitDelta;
  return brick;
}

struct LODSample {
  float3 coords;
  float3 other;
  float weight;

  LODSample(PoolBrickInformation pool, thread const LODSegment &segment, float u) {
    coords = mix(pool.poolEntryCoords, pool.poolExitCoords, u);
    weight = 0;
    if (segment.dual) {
      other = segment.coarseCoords(u);
      weight = segment.weight(u);
    }
  }

  float4 values(texture3d<float> volume, texture3d<float> secondary, sampler s) const {
    float4 v = sampleVolumeComponents(volume, secondary, s, coords);
    if (weight > 0) v = mix(v, sampleVolumeComponents(volume, secondary, s, other), weight);
    return v;
  }

  float scalar(texture3d<float> volume, texture3d<float> secondary, sampler s) const {
    float v = sampleVolumeScalar(volume, secondary, s, coords);
    if (weight > 0) v = mix(v, sampleVolumeScalar(volume, secondary, s, other), weight);
    return v;
  }

  ComponentGradients gradients(texture3d<float> volume, texture3d<float> secondary, sampler s) const {
    ComponentGradients g = computeComponentGradients(coords, volume, secondary, s);
    if (weight > 0) {
      ComponentGradients b = computeComponentGradients(other, volume, secondary, s);
      // The coarse differences span twice the distance. Convert to fine-voxel
      // units, then back to the effective spacing for the 2D transfer function.
      float spacing = 1.0f + weight;
      g.x = mix(g.x, b.x * 0.5f, weight) * spacing;
      g.y = mix(g.y, b.y * 0.5f, weight) * spacing;
      g.z = mix(g.z, b.z * 0.5f, weight) * spacing;
    }
    return g;
  }
};

inline float3 volumeRayEntryPoint(FragmentUniforms uniforms, float3 exitPoint) {
  // Two texture-space units place the parallel origin outside the unit-volume bounds.
  float3 origin = usesParallelProjection(uniforms)
    ? exitPoint - normalize(uniforms.parallelRayDirection.xyz) * 2
    : uniforms.cameraPosInTextureSpace;
  return computeEntryPoint(origin, exitPoint, uniforms);
}

#if VOLUME_SHADER_USES_MARKER_TEXTURES
inline float markerDepthAtFragment(float4 fragmentPosition,
                                   uint layerIndex,
                                   VOLUME_SHADER_MARKER_TEXTURE markerDepthTexture) {
#if VOLUME_SHADER_USES_SCREEN_PROJECTION
  if (is_null_texture(markerDepthTexture)) return 0.0;
#endif
  uint2 pixel = uint2(fragmentPosition.xy);
  if (pixel.x >= markerDepthTexture.get_width() ||
      pixel.y >= markerDepthTexture.get_height()) {
    return 0.0;
  }
#if VOLUME_SHADER_USES_AMPLIFICATION
  if (layerIndex >= markerDepthTexture.get_array_size()) {
    return 0.0;
  }
  return markerDepthTexture.read(pixel, layerIndex);
#else
  return markerDepthTexture.read(pixel);
#endif
}

#else
inline float markerDepthAtFragment(float4 fragmentPosition, uint layerIndex) {
  return 0.0;
}
#endif

// Clip z and w are affine along the ray. Prepare z - depth * w once,
// leaving only scalar interpolation and a sign-aware comparison per sample.
inline float4 prepareMarkerDepthTest(FragmentUniforms uniforms,
                                     float3 entryPoint,
                                     float3 exitPoint,
                                     float markerDepth) {
#if VOLUME_SHADER_USES_MARKER_TEXTURES
  if (markerDepth > 0.0) {
    float2 entry = (uniforms.textureToClip * float4(entryPoint, 1.0)).zw;
    float2 exit = (uniforms.textureToClip * float4(exitPoint, 1.0)).zw;
    float limit = markerDepth + 0.00001;
    return float4(entry.x - limit * entry.y, exit.x - limit * exit.y,
                  entry.y, exit.y);
  }
#endif
  return float4(1.0);
}

inline bool sampleReachedMarker(float4 depthTest, float sampleT) {
#if VOLUME_SHADER_USES_MARKER_TEXTURES
  float planeDistance = mix(depthTest.x, depthTest.y, sampleT);
  float clipW = mix(depthTest.z, depthTest.w, sampleT);
  if (clipW > 0.0) return planeDistance <= 0.0;
  if (clipW < 0.0) return planeDistance >= 0.0;
  // At the camera plane, preserve the original infinity/NaN comparison.
  return clipW == 0.0 && (signbit(clipW) ? planeDistance > 0.0 : planeDistance < 0.0);
#else
  return false;
#endif
}

// MARK: - Vertex Shader

/**
 Transforms mesh vertex positions and computes the ray exit point.

 - Parameters:
 - vertexId: Index of the current vertex.
 - amp_id: Amplification ID for multithreaded draws.
 - in: Buffer of input vertex positions.
 - uniformsArray: Double-buffered vertex uniforms containing view/projection matrices.
 - Returns: A `VertexToFragment` struct with transformed position and exit point.
 */
vertex VertexToFragment VOLUME_VERTEX_SHADER_NAME(
                                     uint vertexId [[vertex_id]] VOLUME_SHADER_AMP_PARAMETER,
                                     device const Vertex* in [[buffer(VertexBufferIndexMeshPositions)]],
                                     constant VertexUniformsArray& uniformsArray [[buffer(VertexBufferIndexUniforms)]]
                                     ) {
  VertexUniforms uniforms = uniformsArray.uniforms[VOLUME_SHADER_UNIFORM_INDEX];
  float4 pos4 = float4(in[vertexId].position, 1);

  VertexToFragment out;
  out.position = uniforms.modelViewProjectionMatrix * pos4;
  // Clip the volume, then map to [0,1] for exit point
  out.exitPoint = (uniforms.clipMatrix * pos4).xyz + 0.5;
  return out;
}


// One slot per covered screen pixel. Only the exact prefix up to the first
// miss may survive a pass; coarser substitutes still contribute to the preview.
struct RayProgress {
  device uint4 *slot;
  bool resume;

  bool begin(thread float3 &position, thread float &t, thread VolumeFragmentOutput &out) {
    if (!slot || !resume) return false;
    uint4 header = slot[0];
    if (header.w == 0xffffffffu) {
      out = volumeFragmentOutput(as_type<half4>(header.xy));
      out.interactionDepth = as_type<float>(header.z);
      return true;
    }
    if (header.w != 0u) {
      position = as_type<float3>(header.xyz);
      t = as_type<float>(header.w);
    }
    return false;
  }

  void restore(float t, thread float4 &acc, thread float &opacity,
               thread float3 &hit, thread float &strongest) {
    if (t == 0) return;
    acc = as_type<float4>(slot[1]);
    // Only rays without geometry are resumed, so visible and picking opacity coincide.
    opacity = acc.a;
    float4 interaction = as_type<float4>(slot[2]);
    hit = interaction.xyz;
    strongest = interaction.w;
  }

  void suspend(float3 position, float t) {
    if (!slot) return;
    slot[0] = as_type<uint4>(float4(position,t));
    slot = nullptr; // Do not overwrite this checkpoint with a preview result.
  }

  void suspend(float3 position, float t, float4 acc, float3 hit, float strongest) {
    if (!slot) return;
    slot[1] = as_type<uint4>(acc);
    slot[2] = as_type<uint4>(float4(hit,strongest));
    suspend(position,t);
  }

  VolumeFragmentOutput finish(VolumeFragmentOutput out) {
    if (slot) slot[0] = uint4(as_type<uint2>(out.color),as_type<uint>(out.interactionDepth),0xffffffffu);
    return out;
  }
};

#if VOLUME_RAY_CONTINUATION
#define VOLUME_RAY_PARAMETERS , device uint4 *rayState [[buffer(FragmentBufferIndexRayState)]], constant uint2 &rayLayout [[buffer(FragmentBufferIndexRayLayout)]]
inline RayProgress rayProgress(device uint4 *state, uint2 layout, float4 pixel, float markerDepth, uint stride) {
  if (!layout.x) return {nullptr, false};
  device uint4 *slot = state + (uint(pixel.y) * layout.x + uint(pixel.x)) * stride;
  // Geometry can move between frames. Recast its pixels, including picking behind it.
  if (markerDepth > 0) {
    slot[0] = uint4(0);
    return {nullptr, false};
  }
  return {slot, layout.y != 0};
}
#define VOLUME_PROGRESS(STRIDE) rayProgress(rayState, rayLayout, in.position, markerDepth, STRIDE)
#define VOLUME_TF_PROGRESS , VOLUME_PROGRESS(3)
#else
#define VOLUME_RAY_PARAMETERS
#define VOLUME_PROGRESS(STRIDE) RayProgress{nullptr, false}
#define VOLUME_TF_PROGRESS
#endif

// MARK: - Transfer Function Fragment Shader

// Two samples per voxel at unit oversampling, even across the full interior diagonal.
inline int brickSampleLimit(float oversampling) {
  return int(ceil(2.0f * sqrt(3.0f) * float(BRICK_INNER_SIZE) * oversampling));
}

// Integer spans stay on the base sampling lattice and stop at the current cell boundary.
inline int opacitySamplingSpan(float accumulatedOpacity, int remaining) {
  int span = accumulatedOpacity >= 0.85 ? 4 : (accumulatedOpacity >= 0.5 ? 2 : 1);
  return min(span, remaining);
}

/**
 Performs unlit raymarching with either a 1D transfer function or stored RGB(A).

 - Parameters:
 - in: Interpolated vertex-to-fragment data (position + exit).
 - viewIndex: Eye index for the per-view uniforms and sampling phase.
 - markerDepth: Opaque geometry depth, or zero for the geometry-free specialization.
 - oversampling: Effective sample density, including the rasterization rate map.
 - volumeAtlas: 3D texture atlas containing volume bricks.
 - transferFunc: 1D transfer function texture.
 - uniformsArray: Double-buffered fragment uniforms for camera and rendering parameters.
 - levelData: Buffer containing LOD level metadata.
 - brickMeta: Buffer containing per-brick metadata.
 - hashBuffer: Atomic hash table buffer for missing-brick tracking.
 - Returns: The accumulated RGBA color after compositing along the ray.
 */
template<bool OpaqueGeometry, bool AdaptiveSampling = false>
inline VolumeFragmentOutput raycastTransferFunction(
                                VertexToFragment in, uint viewIndex,
                                float markerDepth, float oversampling,
                                texture3d<float> volumeAtlas,
                                texture3d<float> secondaryVolumeAtlas,
                                texture1d<half> transferFunc,
                                texture1d<half> transferFunc2,
                                texture1d<half> transferFunc3,
                                texture1d<half> transferFunc4,
                                device const FragmentUniformsArray& uniformsArray,
                                device const LevelData* levelData,
                                device const uint* brickMeta,
                                device atomic_uint* hashBuffer
#if VOLUME_SUBBRICK_SKIPPING
                                , device const uint *subbrickMasks, uint subbrickEnabled
#endif
                                , float defaultPhase = 0.5, RayProgress progress = {nullptr, false}) {
  FragmentUniforms uniforms = uniformsArray.uniforms[viewIndex];
  constexpr sampler s(address::clamp_to_border, filter::linear);

  // Compute ray entry and exit in texture space
  float3 exitPoint  = in.exitPoint;
  float3 entryPoint = volumeRayEntryPoint(uniforms, exitPoint);

  float3 direction = exitPoint - entryPoint;
  float rayLength = length(direction);

  // If ray is too short, return transparent
  if (rayLength < 1e-6) return volumeFragmentOutput(half4(0));

  float3 inverseDirection = inverseBrickRayDirection(direction);
  float4 markerDepthTest = prepareMarkerDepthTest(uniforms, entryPoint, exitPoint, markerDepth);

  // Compute distances for LOD selection
  float entryDepth = distanceFromCameraInNormalizedVolumeSpace(uniforms, entryPoint);
  float exitDepth  = distanceFromCameraInNormalizedVolumeSpace(uniforms, exitPoint);

  float3 voxelSpaceDirection = transformToPoolSpace(direction, oversampling);
  float  stepSize            = length(voxelSpaceDirection);
  float  samplePhase         = samplingPhase(uniforms, entryPoint, direction, viewIndex, defaultPhase);

  // Initialize ray marching
  float3 currentPos = entryPoint;
  float4 accColor   = float4(0);
  float4 colorAtOpaqueGeometry = float4(0);
  float interactionOpacity = 0;
  bool stoppedAtOpaqueGeometry = false;
  float3 interactionPosition = float3(0);
  float3 positionAtOpaqueGeometry = float3(0);
  float strongestContribution = 0;
  float t           = 0;
  BrickDDA traversal;

  VolumeFragmentOutput cached;
  if (progress.begin(currentPos, t, cached)) return cached;
  progress.restore(t, accColor, interactionOpacity, interactionPosition, strongestContribution);

  // March until exit or full opacity
  while (t < 0.9999 && !traversal.finished) {
    LODSegment segment;
    BrickInformation brickResult = volumeBrick(
      traversal, segment, t, entryDepth, exitDepth, currentPos, direction, inverseDirection,
      uniforms, brickMeta, levelData, hashBuffer);

#if VOLUME_RAY_CONTINUATION
    if (brickResult.substitute) progress.suspend(currentPos, t, accColor, interactionPosition, strongestContribution);
#endif
#if STOP_ON_MISS == 1
    if (brickResult.substitute) {
      return progress.finish(visibleVolumeOutput(stoppedAtOpaqueGeometry, colorAtOpaqueGeometry, accColor,
                                 uniforms, strongestContribution > 0, interactionPosition,
                                 positionAtOpaqueGeometry));
    }
#endif

    float brickExitT = segment.exitT;
    if (!brickResult.empty) {
      // Number of samples within this brick
      float segmentLength = length(brickResult.poolBrickInfo.poolExitCoords
                                   - brickResult.poolBrickInfo.poolEntryCoords);
      int iSteps = int(ceil(segmentLength / (stepSize * segment.stepScale())));
      iSteps = min(brickSampleLimit(oversampling), iSteps);
      float actualStepScale = segmentLength / max(float(iSteps) * stepSize, 1e-6);
      float ocFactor = float(1 << segment.level) * actualStepScale / oversampling;

      BrickSampleSpans spans(brickResult, iSteps, samplePhase VOLUME_LOD_SUBBRICKS);
      int segmentStart, segmentEnd;
      while (spans.next(segmentStart, segmentEnd)) {
        for (int i = segmentStart; i < segmentEnd;) {
          int span = AdaptiveSampling ? opacitySamplingSpan(interactionOpacity, segmentEnd - i) : 1;
          float sampleOcFactor = ocFactor * float(span);
          float sampleT = (float(i) + samplePhase * float(span)) / float(iSteps);
          float3 sampleNormCoords = mix(
                                        currentPos,
                                        brickResult.normExitCoords,
                                        sampleT
                                        );
          if (OpaqueGeometry && !stoppedAtOpaqueGeometry && markerDepth > 0.0 &&
              sampleReachedMarker(markerDepthTest, mix(t, brickExitT, sampleT))) {
            colorAtOpaqueGeometry = accColor;
            positionAtOpaqueGeometry = interactionPosition;
            stoppedAtOpaqueGeometry = true;
          }
          LODSample lodSample(brickResult.poolBrickInfo, segment, sampleT);
          float4 volumeValues = lodSample.values(volumeAtlas, secondaryVolumeAtlas, s);
          #if VOLUME_COLOR_MODE != 0
          // Color volumes contain straight RGB(A), with no transfer-function lookup.
          float4 current = float4(volumeValues.rgb, VOLUME_COLOR_MODE == 1 ? 1.0 : volumeValues.a);
          {
          #else
          if (outsideTransferSupport(volumeValues, uniforms)) {
            i += span;
            continue;
          }
          TransferFunctionSamples transferSamples = sampleTransferFunctions(
            volumeValues,
            uniforms.transferBias,
            s,
            transferFunc,
            transferFunc2,
            transferFunc3,
            transferFunc4
          );
          for (int channel = 0; channel < VOLUME_COMPONENT_COUNT; ++channel) {
            float4 current = transferSamples.values[channel];
          #endif
            current.a = (1.0 - pow(1.0 - current.a, sampleOcFactor)) * segment.coverage(sampleT);
            float contribution = (1.0 - interactionOpacity) * current.a;
            if (contribution > strongestContribution) {
              strongestContribution = contribution;
              interactionPosition = sampleNormCoords;
            }
            interactionOpacity += contribution;
            if (!stoppedAtOpaqueGeometry) {
              accColor = underFloat(current, accColor);
            }
          }

          // The visible color may stop at opaque geometry, while interaction depth
          // keeps searching the volume independently.
          if (interactionOpacity > 0.99) {
            return progress.finish(visibleVolumeOutput(stoppedAtOpaqueGeometry, colorAtOpaqueGeometry, accColor,
                                       uniforms, true, interactionPosition, positionAtOpaqueGeometry));
          }
          i += span;
        }
      }
    }
    // Advance to the next brick
    currentPos = brickResult.normExitCoords;
    t = brickExitT;
  }

  return progress.finish(visibleVolumeOutput(stoppedAtOpaqueGeometry, colorAtOpaqueGeometry, accColor,
                             uniforms, strongestContribution > 0, interactionPosition,
                             positionAtOpaqueGeometry));
}

fragment VolumeFragmentOutput VOLUME_FRAGMENT_SHADER_TF_NAME(
                                VertexToFragment in [[stage_in]] VOLUME_SHADER_AMP_PARAMETER,
                                texture2d<float, access::read> noise [[texture(TextureIndexBlueNoise)]],
                                texture3d<float> volumeAtlas [[texture(TextureIndexVolumeAtlas)]],
                                texture3d<float> secondaryVolumeAtlas [[texture(TextureIndexVolumeAtlasSecondary)]],
                                texture1d<half> transferFunc [[texture(TextureIndexTransferFunction)]],
                                texture1d<half> transferFunc2 [[texture(TextureIndexTransferFunction2)]],
                                texture1d<half> transferFunc3 [[texture(TextureIndexTransferFunction3)]],
                                texture1d<half> transferFunc4 [[texture(TextureIndexTransferFunction4)]],
                                device const FragmentUniformsArray& uniformsArray [[buffer(FragmentBufferIndexUniforms)]],
                                device const LevelData* levelData [[buffer(FragmentBufferIndexLevelTable)]],
                                device const uint* brickMeta [[buffer(FragmentBufferIndexBrickMeta)]],
                                device atomic_uint* hashBuffer [[buffer(FragmentBufferIndexHashTable)]]
                                VOLUME_SHADER_RATE_MAP_PARAMETER
                                VOLUME_SHADER_MARKER_PARAMETER
                                VOLUME_SHADER_SUBBRICK_PARAMETER VOLUME_RAY_PARAMETERS) {
  float markerDepth = markerDepthAtFragment(in.position,
                                            uint(VOLUME_SHADER_UNIFORM_INDEX)
                                            VOLUME_SHADER_MARKER_ARGUMENT);
  RaySampling sampling = raySampling(uniformsArray.uniforms[VOLUME_SHADER_UNIFORM_INDEX], in.position,
                                     uint(VOLUME_SHADER_UNIFORM_INDEX), noise VOLUME_SHADER_RATE_MAP_ARGUMENT);
  float oversampling = sampling.oversampling;
  #if VOLUME_OPACITY_ADAPTIVE_SAMPLING
  if (adaptiveSamplingEnabled(uniformsArray.uniforms[VOLUME_SHADER_UNIFORM_INDEX])) {
    if (markerDepth > 0.0) {
      return raycastTransferFunction<true, true>(
        in, uint(VOLUME_SHADER_UNIFORM_INDEX), markerDepth, oversampling,
        volumeAtlas, secondaryVolumeAtlas, transferFunc, transferFunc2, transferFunc3, transferFunc4,
        uniformsArray, levelData, brickMeta, hashBuffer VOLUME_SHADER_SUBBRICK_ARGUMENT, sampling.phase VOLUME_TF_PROGRESS);
    }
    return raycastTransferFunction<false, true>(
      in, uint(VOLUME_SHADER_UNIFORM_INDEX), 0.0, oversampling,
      volumeAtlas, secondaryVolumeAtlas, transferFunc, transferFunc2, transferFunc3, transferFunc4,
      uniformsArray, levelData, brickMeta, hashBuffer VOLUME_SHADER_SUBBRICK_ARGUMENT, sampling.phase VOLUME_TF_PROGRESS);
  }
  #endif
  if (markerDepth > 0.0) {
    return raycastTransferFunction<true>(
      in, uint(VOLUME_SHADER_UNIFORM_INDEX), markerDepth, oversampling,
      volumeAtlas, secondaryVolumeAtlas, transferFunc, transferFunc2, transferFunc3, transferFunc4,
      uniformsArray, levelData, brickMeta, hashBuffer VOLUME_SHADER_SUBBRICK_ARGUMENT, sampling.phase VOLUME_TF_PROGRESS);
  }
  return raycastTransferFunction<false>(
    in, uint(VOLUME_SHADER_UNIFORM_INDEX), 0.0, oversampling,
    volumeAtlas, secondaryVolumeAtlas, transferFunc, transferFunc2, transferFunc3, transferFunc4,
    uniformsArray, levelData, brickMeta, hashBuffer VOLUME_SHADER_SUBBRICK_ARGUMENT, sampling.phase VOLUME_TF_PROGRESS);
}

/**
 Performs volume raymarching with a 1D transfer function an Lighting

 - Parameters:
 - in: Interpolated vertex-to-fragment data (position + exit).
 - amp_id: Amplification ID for multithreaded draws.
 - volumeAtlas: 3D texture atlas containing volume bricks.
 - transferFunc: 1D transfer function texture.
 - uniformsArray: Double-buffered fragment uniforms for camera and rendering parameters.
 - levelData: Buffer containing LOD level metadata.
 - brickMeta: Buffer containing per-brick metadata.
 - hashBuffer: Atomic hash table buffer for missing-brick tracking.
 - Returns: The accumulated RGBA color after compositing along the ray.
 */
template<bool AdaptiveSampling, bool TwoDimensions, bool Lit, typename TFTexture>
inline VolumeFragmentOutput raycastClassifiedVolume(
                                VertexToFragment in, uint viewIndex,
                                float markerDepth, float oversampling,
                                texture3d<float> volumeAtlas,
                                texture3d<float> secondaryVolumeAtlas,
                                TFTexture transferFunc,
                                TFTexture transferFunc2,
                                TFTexture transferFunc3,
                                TFTexture transferFunc4,
                                device const FragmentUniformsArray& uniformsArray,
                                device const LevelData* levelData,
                                device const uint* brickMeta,
                                device atomic_uint* hashBuffer
#if VOLUME_SUBBRICK_SKIPPING
                                , device const uint *subbrickMasks, uint subbrickEnabled
#endif
                                , float defaultPhase = 0.5, RayProgress progress = {nullptr, false}) {
  FragmentUniforms uniforms = uniformsArray.uniforms[viewIndex];
  constexpr sampler s(address::clamp_to_border, filter::linear);

  // Compute ray entry and exit in texture space
  float3 exitPoint  = in.exitPoint;
  float3 entryPoint = volumeRayEntryPoint(uniforms, exitPoint);

  float3 direction = exitPoint - entryPoint;
  float rayLength = length(direction);

  // If ray is too short, return transparent
  if (rayLength < 1e-6) return volumeFragmentOutput(half4(0));

  // Light and eye directions are constant along a straight ray.
  half3 viewDir = usesParallelProjection(uniforms) ? half3(0, 0, 1)
    : half3(safeNormalize((uniforms.modelView * float4(-direction, 0)).xyz));
  half3 lightDir = normalize(half3(uniforms.lightDirection.xyz));

  float3 inverseDirection = inverseBrickRayDirection(direction);
  float4 markerDepthTest = prepareMarkerDepthTest(uniforms, entryPoint, exitPoint, markerDepth);

  // Compute distances for LOD selection
  float entryDepth = distanceFromCameraInNormalizedVolumeSpace(uniforms, entryPoint);
  float exitDepth  = distanceFromCameraInNormalizedVolumeSpace(uniforms, exitPoint);

  float3 voxelSpaceDirection = transformToPoolSpace(direction, oversampling);
  float  stepSize            = length(voxelSpaceDirection);
  float  samplePhase         = samplingPhase(uniforms, entryPoint, direction, viewIndex, defaultPhase);

  // Initialize ray marching
  float3 currentPos = entryPoint;
  float4 accColor   = float4(0);
  float4 colorAtOpaqueGeometry = float4(0);
  float interactionOpacity = 0;
  bool stoppedAtOpaqueGeometry = false;
  float3 interactionPosition = float3(0);
  float3 positionAtOpaqueGeometry = float3(0);
  float strongestContribution = 0;
  float t           = 0;
  BrickDDA traversal;

  VolumeFragmentOutput cached;
  if (progress.begin(currentPos, t, cached)) return cached;
  progress.restore(t, accColor, interactionOpacity, interactionPosition, strongestContribution);

  // March until exit or full opacity
  while (t < 0.9999 && !traversal.finished) {
    LODSegment segment;
    BrickInformation brickResult = volumeBrick(
      traversal, segment, t, entryDepth, exitDepth, currentPos, direction, inverseDirection,
      uniforms, brickMeta, levelData, hashBuffer);

#if VOLUME_RAY_CONTINUATION
    if (brickResult.substitute) progress.suspend(currentPos, t, accColor, interactionPosition, strongestContribution);
#endif
#if STOP_ON_MISS == 1
    if (brickResult.substitute) {
      return progress.finish(visibleVolumeOutput(stoppedAtOpaqueGeometry, colorAtOpaqueGeometry, accColor,
                                 uniforms, strongestContribution > 0, interactionPosition,
                                 positionAtOpaqueGeometry));
    }
#endif

    float brickExitT = segment.exitT;
    if (!brickResult.empty) {
      // Number of samples within this brick
      float segmentLength = length(brickResult.poolBrickInfo.poolExitCoords
                                   - brickResult.poolBrickInfo.poolEntryCoords);
      int iSteps = int(ceil(segmentLength / (stepSize * segment.stepScale())));
      iSteps = min(brickSampleLimit(oversampling), iSteps);
      float actualStepScale = segmentLength / max(float(iSteps) * stepSize, 1e-6);
      float ocFactor = float(1 << segment.level) * actualStepScale / oversampling;

      BrickSampleSpans spans(brickResult, iSteps, samplePhase VOLUME_LOD_SUBBRICKS);
      int segmentStart, segmentEnd;
      while (spans.next(segmentStart, segmentEnd)) {
        for (int i = segmentStart; i < segmentEnd;) {
          int span = AdaptiveSampling ? opacitySamplingSpan(interactionOpacity, segmentEnd - i) : 1;
          float sampleOcFactor = ocFactor * float(span);
          float sampleT = (float(i) + samplePhase * float(span)) / float(iSteps);
          float3 sampleNormCoords = mix(
                                        currentPos,
                                        brickResult.normExitCoords,
                                        sampleT
                                        );
          if (!stoppedAtOpaqueGeometry && markerDepth > 0.0 &&
              sampleReachedMarker(markerDepthTest, mix(t, brickExitT, sampleT))) {
            colorAtOpaqueGeometry = accColor;
            positionAtOpaqueGeometry = interactionPosition;
            stoppedAtOpaqueGeometry = true;
          }
          LODSample lodSample(brickResult.poolBrickInfo, segment, sampleT);
          float4 volumeValues = lodSample.values(volumeAtlas, secondaryVolumeAtlas, s);
          ComponentGradients componentGradients;
          TransferFunctionSamples transferSamples;
          if constexpr (TwoDimensions) {
            componentGradients = lodSample.gradients(volumeAtlas, secondaryVolumeAtlas, s);
            transferSamples = sampleTransferFunctions2D(
              volumeValues, componentGradients, uniforms.transferBias,
              transferFunc, transferFunc2, transferFunc3, transferFunc4
            );
          } else {
            if (outsideTransferSupport(volumeValues, uniforms)) {
              i += span;
              continue;
            }
            transferSamples = sampleTransferFunctions(
              volumeValues, uniforms.transferBias, s, transferFunc, transferFunc2, transferFunc3, transferFunc4
            );
          }
          // Visibility for shading must not depend on the step length used for compositing.
          bool needsLighting = false;
          for (int channel = 0; channel < VOLUME_COMPONENT_COUNT; ++channel) {
            needsLighting = needsLighting || transferSamples.values[channel].a > 0.0f;
          }

          if (Lit && needsLighting) {
            if constexpr (!TwoDimensions) {
              componentGradients = lodSample.gradients(volumeAtlas, secondaryVolumeAtlas, s);
            }
          }

          for (int channel = 0; channel < VOLUME_COMPONENT_COUNT; ++channel) {
            float4 current = transferSamples.values[channel];
            if (current.a <= 0.0f) continue;
            current.a = (1.0 - pow(1.0 - current.a, sampleOcFactor)) * segment.coverage(sampleT);
            float contribution = (1.0 - interactionOpacity) * current.a;
            if (contribution > strongestContribution) {
              strongestContribution = contribution;
              interactionPosition = sampleNormCoords;
            }
            interactionOpacity += contribution;

            if constexpr (Lit) {
              // Normalize only after transforming the gradient, including for anisotropic volumes.
              float3 normal = componentGradient(componentGradients, channel);
              half3 normalInView = half3(safeNormalize(
                (uniforms.modelViewIT * float4(normal, 0)).xyz
              ));
              current.rgb = float3(lighting(
                viewDir, normalInView, half3(current.rgb), lightDir,
                half3(uniforms.ambientLightColor.xyz),
                half3(uniforms.diffuseLightColor.xyz),
                half3(uniforms.specularLightColor.xyz)
              ));
            }

            if (!stoppedAtOpaqueGeometry) {
              accColor = underFloat(current, accColor);
            }
          }

          // The visible color may stop at opaque geometry, while interaction depth
          // keeps searching the volume independently.
          if (interactionOpacity > 0.99) {
            return progress.finish(visibleVolumeOutput(stoppedAtOpaqueGeometry, colorAtOpaqueGeometry, accColor,
                                       uniforms, true, interactionPosition, positionAtOpaqueGeometry));
          }
          i += span;
        }
      }
    }

    // Advance to the next brick
    currentPos = brickResult.normExitCoords;
    t = brickExitT;
  }

  return progress.finish(visibleVolumeOutput(stoppedAtOpaqueGeometry, colorAtOpaqueGeometry, accColor,
                             uniforms, strongestContribution > 0, interactionPosition,
                             positionAtOpaqueGeometry));
}

#define CLASSIFIED_FRAGMENT(NAME, TEXTURE, TWO_D, LIT) \
fragment VolumeFragmentOutput NAME( \
    VertexToFragment in [[stage_in]] VOLUME_SHADER_AMP_PARAMETER, \
    texture2d<float, access::read> noise [[texture(TextureIndexBlueNoise)]], \
    texture3d<float> volumeAtlas [[texture(TextureIndexVolumeAtlas)]], \
    texture3d<float> secondaryVolumeAtlas [[texture(TextureIndexVolumeAtlasSecondary)]], \
                                TEXTURE<half> transferFunc [[texture(TextureIndexTransferFunction)]], \
                                TEXTURE<half> transferFunc2 [[texture(TextureIndexTransferFunction2)]], \
                                TEXTURE<half> transferFunc3 [[texture(TextureIndexTransferFunction3)]], \
                                TEXTURE<half> transferFunc4 [[texture(TextureIndexTransferFunction4)]], \
    device const FragmentUniformsArray& uniformsArray [[buffer(FragmentBufferIndexUniforms)]], \
    device const LevelData* levelData [[buffer(FragmentBufferIndexLevelTable)]], \
    device const uint* brickMeta [[buffer(FragmentBufferIndexBrickMeta)]], \
    device atomic_uint* hashBuffer [[buffer(FragmentBufferIndexHashTable)]] \
    VOLUME_SHADER_RATE_MAP_PARAMETER \
    VOLUME_SHADER_MARKER_PARAMETER \
    VOLUME_SHADER_SUBBRICK_PARAMETER VOLUME_RAY_PARAMETERS) { \
  float markerDepth = markerDepthAtFragment(in.position, uint(VOLUME_SHADER_UNIFORM_INDEX) \
                                            VOLUME_SHADER_MARKER_ARGUMENT); \
  RaySampling sampling = raySampling(uniformsArray.uniforms[VOLUME_SHADER_UNIFORM_INDEX], in.position, \
                                     uint(VOLUME_SHADER_UNIFORM_INDEX), noise VOLUME_SHADER_RATE_MAP_ARGUMENT); \
  float oversampling = sampling.oversampling; \
  if (VOLUME_OPACITY_ADAPTIVE_SAMPLING && adaptiveSamplingEnabled(uniformsArray.uniforms[VOLUME_SHADER_UNIFORM_INDEX])) { \
    return raycastClassifiedVolume<true, TWO_D, LIT>( \
      in, uint(VOLUME_SHADER_UNIFORM_INDEX), markerDepth, oversampling, \
      volumeAtlas, secondaryVolumeAtlas, transferFunc, transferFunc2, transferFunc3, transferFunc4, \
      uniformsArray, levelData, brickMeta, hashBuffer VOLUME_SHADER_SUBBRICK_ARGUMENT, sampling.phase VOLUME_TF_PROGRESS); \
  } \
  return raycastClassifiedVolume<false, TWO_D, LIT>( \
    in, uint(VOLUME_SHADER_UNIFORM_INDEX), markerDepth, oversampling, \
    volumeAtlas, secondaryVolumeAtlas, transferFunc, transferFunc2, transferFunc3, transferFunc4, \
    uniformsArray, levelData, brickMeta, hashBuffer VOLUME_SHADER_SUBBRICK_ARGUMENT, sampling.phase VOLUME_TF_PROGRESS); \
}

CLASSIFIED_FRAGMENT(VOLUME_FRAGMENT_SHADER_TF_LIGHTING_NAME, texture1d, false, true)
CLASSIFIED_FRAGMENT(volumeFragmentShaderTF2D, texture2d, true, false)
CLASSIFIED_FRAGMENT(volumeFragmentShaderTF2DLighting, texture2d, true, true)
#undef CLASSIFIED_FRAGMENT

// MARK: - Isosurface Fragment Shader

/**
 Performs volume raymarching for isosurface rendering.

 - Parameters: Similar to `fragmentShaderTF`, but uses a fixed isoValue threshold.
 - Returns: The shaded color at the isosurface intersection, or transparent if none found.
 */
fragment VolumeFragmentOutput VOLUME_FRAGMENT_SHADER_ISO_NAME(
                                 VertexToFragment in [[stage_in]] VOLUME_SHADER_AMP_PARAMETER,
                                 texture2d<float, access::read> noise [[texture(TextureIndexBlueNoise)]],
                                 texture3d<float> volumeAtlas                     [[texture(TextureIndexVolumeAtlas)]],
                                 texture3d<float> secondaryVolumeAtlas            [[texture(TextureIndexVolumeAtlasSecondary)]],
                                 device const FragmentUniformsArray& uniformsArray [[buffer(FragmentBufferIndexUniforms)]],
                                 device const LevelData* levelData                 [[buffer(FragmentBufferIndexLevelTable)]],
                                 device const uint* brickMeta                    [[buffer(FragmentBufferIndexBrickMeta)]],
                                 device atomic_uint* hashBuffer                    [[buffer(FragmentBufferIndexHashTable)]]
                                 VOLUME_SHADER_RATE_MAP_PARAMETER
                                 VOLUME_SHADER_MARKER_PARAMETER
                                 VOLUME_SHADER_SUBBRICK_PARAMETER VOLUME_RAY_PARAMETERS
                                 ) {
  FragmentUniforms uniforms = uniformsArray.uniforms[VOLUME_SHADER_UNIFORM_INDEX];
  float markerDepth = markerDepthAtFragment(in.position,
                                            uint(VOLUME_SHADER_UNIFORM_INDEX)
                                            VOLUME_SHADER_MARKER_ARGUMENT);
  RayProgress progress = VOLUME_PROGRESS(1);
  RaySampling sampling = raySampling(uniforms, in.position, uint(VOLUME_SHADER_UNIFORM_INDEX),
                                     noise VOLUME_SHADER_RATE_MAP_ARGUMENT);
  float oversampling = sampling.oversampling;
  constexpr sampler s(address::clamp_to_border, filter::linear);

  float3 exitPoint  = in.exitPoint;
  float3 entryPoint = volumeRayEntryPoint(uniforms, exitPoint);

  float3 direction = exitPoint - entryPoint;
  float rayLength = length(direction);

  if (rayLength < 1e-6) return progress.finish(volumeFragmentOutput(half4(0)));

  float3 inverseDirection = inverseBrickRayDirection(direction);
  float4 markerDepthTest = prepareMarkerDepthTest(uniforms, entryPoint, exitPoint, markerDepth);

  float entryDepth = distanceFromCameraInNormalizedVolumeSpace(uniforms, entryPoint);
  float exitDepth  = distanceFromCameraInNormalizedVolumeSpace(uniforms, exitPoint);

  float3 voxelSpaceDirection = transformToPoolSpace(direction, oversampling);
  float  stepSize            = length(voxelSpaceDirection);
  float  samplePhase         = samplingPhase(uniforms, entryPoint, direction, uint(VOLUME_SHADER_UNIFORM_INDEX),
                                            sampling.phase);

  float3 currentPos = entryPoint;
  bool stoppedAtOpaqueGeometry = false;
  float t           = 0;
  BrickDDA traversal;
  VolumeFragmentOutput cached;
  if (progress.begin(currentPos, t, cached)) return cached;

  while (t < 0.9999 && !traversal.finished) {
    LODSegment segment;
    BrickInformation brickResult = volumeBrick(
      traversal, segment, t, entryDepth, exitDepth, currentPos, direction, inverseDirection,
      uniforms, brickMeta, levelData, hashBuffer);
#if VOLUME_RAY_CONTINUATION
    if (brickResult.substitute) progress.suspend(currentPos, t);
#endif
#if STOP_ON_MISS == 1
    if (brickResult.substitute) return progress.finish(volumeFragmentOutput(half4(0)));
#endif
    
    float brickExitT = segment.exitT;
    if (!brickResult.empty) {
      float segmentLength = length(brickResult.poolBrickInfo.poolExitCoords
                                   - brickResult.poolBrickInfo.poolEntryCoords);
      int iSteps = int(ceil(segmentLength / (stepSize * segment.stepScale())));
      iSteps = min(brickSampleLimit(oversampling), iSteps);
      BrickSampleSpans spans(brickResult, iSteps, samplePhase VOLUME_LOD_SUBBRICKS);
      int segmentStart, segmentEnd;
      while (spans.next(segmentStart, segmentEnd)) {
        for (int i = segmentStart; i < segmentEnd; ++i) {
          float sampleT = (float(i) + samplePhase) / float(iSteps);
          float3 sampleNormCoords = mix(
                                        currentPos,
                                        brickResult.normExitCoords,
                                        sampleT
                                        );
          if (!stoppedAtOpaqueGeometry && markerDepth > 0.0 &&
              sampleReachedMarker(markerDepthTest, mix(t, brickExitT, sampleT))) {
            stoppedAtOpaqueGeometry = true;
          }
          LODSample lodSample(brickResult.poolBrickInfo, segment, sampleT);
          float value = lodSample.scalar(volumeAtlas, secondaryVolumeAtlas, s);
          if (value >= uniforms.isoValue) {
            float3 normal;
            if (segment.dual) {
              // Refine in the common ray interval, never across an atlas page edge.
              float lo = max(0.0f, sampleT - 1.0f / float(iSteps));
              float hi = sampleT;
              for (int j = 0; j < 5; ++j) {
                float mid = (lo + hi) * 0.5f;
                LODSample probe(brickResult.poolBrickInfo, segment, mid);
                if (probe.scalar(volumeAtlas, secondaryVolumeAtlas, s) >= uniforms.isoValue) hi = mid;
                else lo = mid;
              }
              LODSample hit(brickResult.poolBrickInfo, segment, hi);
              sampleNormCoords = mix(currentPos, brickResult.normExitCoords, hi);
              normal = safeNormalize(mix(computeGradient(hit.coords, volumeAtlas, secondaryVolumeAtlas, s),
                                         computeGradient(hit.other, volumeAtlas, secondaryVolumeAtlas, s) * 0.5f,
                                         hit.weight));
            } else {
              float3 p = refineIsosurface(voxelSpaceDirection, lodSample.coords, uniforms.isoValue,
                                          volumeAtlas, secondaryVolumeAtlas, s);
              normal = computeNormal(p, float3(1), volumeAtlas, secondaryVolumeAtlas, s);
            }
            half3 posInView    = half3((uniforms.modelView * float4((sampleNormCoords - 0.5),1)).xyz);
            half3 normalInView = half3(normalize((uniforms.modelViewIT * float4(normal,0)).xyz));
            half3 color = lighting(
                                   usesParallelProjection(uniforms) ? half3(0, 0, 1) : normalize(-posInView),
                                   normalInView,
                                   half3(0.5,0.5,0.5),
                                   normalize(half3(uniforms.lightDirection.xyz)),
                                   half3(uniforms.ambientLightColor.xyz),
                                   half3(uniforms.diffuseLightColor.xyz),
                                   half3(uniforms.specularLightColor.xyz)
                                   );
            return progress.finish(volumeFragmentOutput(
              stoppedAtOpaqueGeometry ? half4(0) : half4(color, 1) * half(segment.coverage(sampleT)),
              uniforms,
              sampleNormCoords
            ));
          }
        }
      }
    }

    currentPos = brickResult.normExitCoords;
    t = brickExitT;
  }

  return progress.finish(volumeFragmentOutput(half4(0)));
}

// MARK: - Brick Visualization Fragment Shader

inline half4 brickVisualizationColor(bool empty, bool substitute, uint visibilityMask) {
  uint type = empty ? 2u : (substitute ? 4u : 1u);
  if ((visibilityMask & type) == 0u) return half4(0);
  return empty ? half4(0, 0.1, 0, 0.1) :
    (substitute ? half4(0, 0, 0.1, 0.1) : half4(0.1, 0, 0, 0.1));
}

/**
 Visualizes the hierarchical traversal, including empty-region leaps and resident fallback.

 - Empty regions are green, resident regions red, and missing/fallback regions blue.
 - Subblocks are shown only for partially visible resident pages.
 - Each enabled traversed unit contributes once; the diagnostic view never requests data.
 - Hiding a type changes only its contribution, not traversal or residency.
 */
fragment VolumeFragmentOutput VOLUME_FRAGMENT_SHADER_BRICK_VIS_NAME(
                                      VertexToFragment in [[stage_in]] VOLUME_SHADER_AMP_PARAMETER,
                                      device const FragmentUniformsArray& uniformsArray [[buffer(FragmentBufferIndexUniforms)]],
                                      device const LevelData* levelData                 [[buffer(FragmentBufferIndexLevelTable)]],
                                      device const uint* brickMeta                    [[buffer(FragmentBufferIndexBrickMeta)]],
                                      device atomic_uint* hashBuffer                    [[buffer(FragmentBufferIndexHashTable)]]
                                      VOLUME_SHADER_SUBBRICK_PARAMETER
                                      ) {
  FragmentUniforms uniforms = uniformsArray.uniforms[VOLUME_SHADER_UNIFORM_INDEX];

  float3 exitPoint  = in.exitPoint;
  float3 entryPoint = volumeRayEntryPoint(uniforms, exitPoint);

  float3 direction = exitPoint - entryPoint;
  float rayLength = length(direction);

  if (rayLength < 1e-6) return volumeFragmentOutput(half4(0));

  float3 inverseDirection = inverseBrickRayDirection(direction);
  float entryDepth = distanceFromCameraInNormalizedVolumeSpace(uniforms, entryPoint);
  float exitDepth  = distanceFromCameraInNormalizedVolumeSpace(uniforms, exitPoint);

  float3 currentPos = entryPoint;
  half4 accColor    = half4(0);
  float t           = 0;
  BrickDDA traversal;

  while (t < 0.9999 && !traversal.finished) {
    float currentDepth = mix(entryDepth, exitDepth, t);
    uint  iLOD         = computeLOD(currentDepth);

    BrickInformation brickResult = getBrick(
      traversal, currentPos, iLOD, direction, inverseDirection, uniforms.cubeBounds,
      brickMeta, levelData, hashBuffer, true, true);

    uint4 coords = brickResult.resolvedCoords;
    uint resolvedState = brickMeta[getBrickIndex(coords, levelData)];
    bool empty = brickResult.empty && resolvedState != BI_MISSING;
    #if VOLUME_SUBBRICK_SKIPPING
    device const uint *page = subbrickEnabled && !brickResult.empty
      ? subbrickMasks + brickResult.pageIndex * SUBBRICK_MASK_STRIDE : nullptr;
    if (page) empty = page[0] == 0u;
    if (page && page[0] == 1u) {
      BrickCorners corners = getBrickCorners(coords, levelData);
      float3 scale = levelData[brickResult.LOD].fractionalBrickLayout * float(BRICK_INNER_SIZE);
      float overlap = float((BRICK_SIZE - BRICK_INNER_SIZE) / 2);
      float3 localStart = (currentPos - corners.values[0]) * scale + overlap;
      float3 localDelta = (brickResult.normExitCoords - currentPos) * scale;
      SubbrickDDA grid;
      grid.reset(localStart, localDelta);
      float cellT = 0;
      uint cell;
      while (grid.nextCell(cellT, cell)) {
        accColor += brickVisualizationColor(!subbrickCellVisible(page, cell), brickResult.substitute,
                                           uniforms.brickVisualizationMask);
      }
    } else
    #endif
    {
      accColor += brickVisualizationColor(empty, brickResult.substitute,
                                         uniforms.brickVisualizationMask);
    }

    currentPos = brickResult.normExitCoords;
    t += brickResult.rayExitDelta;
  }

  return volumeFragmentOutput(accColor);
}

/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of Duisburg-
 Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of this
 software and associated documentation files (the "Software"), to deal in the Software
 without restriction, including without limitation the rights to use, copy, modify,
 merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
 permit persons to whom the Software is furnished to do so, subject to the following
 conditions:

 The above copyright notice and this permission notice shall be included in all copies
 or substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
 INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
 PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
 HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
 CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR
 THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */
