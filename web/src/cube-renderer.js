import { BrickAtlas } from "./brick-atlas.js?v=dda4";
import { subbrickVisibility } from "./subbrick-cache.js?v=dda4";
import { TransferFunction2D } from "./transfer-function-2d.js?v=20261214-probe";
import { ASTC_SLICED_3D_FEATURE, colorInterpretation } from "./astc.js?v=20261213-native-astc";
import { buildMarkerRenderGeometry } from "./marker-tube-mesh.js?v=20260922-marker-direction";
import { createDefaultTransferFunction } from "./transfer-function.js?v=20261101-filter-footprint";

const VOLUME_DISPLAY_HALF_EXTENT = 0.68;
const MAX_VOLUME_PIPELINES = 16;

const shaderSource = `
struct Uniforms {
  mvp: mat4x4<f32>,
  clipMatrix: mat4x4<f32>,
  cameraTexture: vec4<f32>,
  level0BrickCount: vec4<f32>,
  atlasInfo: vec4<f32>,
  level0Size: vec4<f32>,
  cubeMin: vec4<f32>,
  cubeMax: vec4<f32>,
  lodInfo: vec4<f32>,
  dataInfo: vec4<f32>,
  transferBias: vec4<f32>,
  volumeInfo: vec4<f32>,
  lightDirection: vec4<f32>,
  ambientLightColor: vec4<f32>,
  diffuseLightColor: vec4<f32>,
  specularLightColor: vec4<f32>,
  optimizations: vec4<f32>,
  probe: vec4<f32>, // Pixel x/y, selected channel, enabled
  tfMin: vec4<f32>,
  tfMax: vec4<f32>,
};

@group(0) @binding(0) var<uniform> uniforms: Uniforms;

// The generic pipeline reads the same layout from uniforms while the
// device compiles a variant for the current atlas and render mode.
override specialized: bool = false;
override blendLOD: bool = false;
override atlasAxisCount: f32 = 1.0;
override brickSide: f32 = 1.0;
override brickOverlap: f32 = 0.0;
override atlasSide: f32 = 1.0;
override channelCount: u32 = 1u;
override channelBytes: u32 = 1u;
override volumeColorMode: u32 = 0u;
override volumeRenderMode: u32 = 0u;
override cellDivisions: u32 = 1u;
override maskStride: u32 = 1u;

fn atlasLayout() -> vec4<f32> {
  if (specialized) { return vec4<f32>(atlasAxisCount, brickSide, brickOverlap, atlasSide); }
  return uniforms.atlasInfo;
}

fn volumeChannelCount() -> u32 {
  if (specialized) { return channelCount; }
  return max(u32(uniforms.dataInfo.w + 0.5), 1u);
}

fn volumeChannelBytes() -> u32 {
  if (specialized) { return channelBytes; }
  return u32(uniforms.lodInfo.w + 0.5);
}

fn subbrickDivisions() -> u32 {
  if (specialized) { return cellDivisions; }
  return u32(uniforms.optimizations.z);
}

struct BrickRequestBits {
  words: array<atomic<u32>>,
};

struct BrickRequestList {
  count: atomic<u32>,
  ids: array<u32>,
};

@group(0) @binding(1) var<storage, read_write> brickRequestBits: BrickRequestBits;
@group(0) @binding(2) var<storage, read_write> brickRequestList: BrickRequestList;
@group(0) @binding(3) var volumeAtlas: texture_3d<f32>;
@group(0) @binding(4) var volumeSampler: sampler;
@group(0) @binding(5) var transferFunction1: texture_2d<f32>;
@group(0) @binding(6) var transferSampler: sampler;

struct BrickMeta {
  values: array<u32>,
};

@group(0) @binding(7) var<storage, read> brickMeta: BrickMeta;

struct LevelData {
  bricksX: u32,
  bricksXTimesBricksY: u32,
  prevBricks: u32,
  pad0: u32,
  fractionalBrickLayout: vec4<f32>,
};

struct LevelTable {
  levels: array<LevelData>,
};

@group(0) @binding(8) var<storage, read> levelTable: LevelTable;
@group(0) @binding(9) var markerDepthTexture: texture_depth_2d;
@group(0) @binding(10) var transferFunction2: texture_2d<f32>;
@group(0) @binding(11) var transferFunction3: texture_2d<f32>;
@group(0) @binding(12) var transferFunction4: texture_2d<f32>;
@group(0) @binding(13) var secondaryVolumeAtlas: texture_3d<f32>;
@group(0) @binding(14) var<storage, read> subbrickMasks: BrickMeta;
@group(0) @binding(15) var<storage, read_write> probeResult: vec2<f32>;

const BI_MISSING: u32 = 0u;
const BI_CHILD_EMPTY: u32 = 1u;
const BI_EMPTY: u32 = 2u;
const BI_FLAG_COUNT: u32 = 3u;
const MAX_RAY_SAMPLE_COUNT: u32 = 2048u;
const RENDER_MODE_TF: u32 = 0u;
const RENDER_MODE_TF_LIGHTING: u32 = 1u;
const RENDER_MODE_ISO: u32 = 2u;
const RENDER_MODE_TF2D: u32 = 3u;
const RENDER_MODE_TF2D_LIGHTING: u32 = 4u;

struct VertexIn {
  @location(0) position: vec3<f32>,
  @location(1) coord: vec3<f32>,
};

struct VertexOut {
  @builtin(position) position: vec4<f32>,
  @location(0) coord: vec3<f32>,
};

@vertex
fn vertexMain(input: VertexIn) -> VertexOut {
  var output: VertexOut;
  let clippedCoord = (uniforms.clipMatrix * vec4<f32>(input.coord - vec3<f32>(0.5), 1.0)).xyz + vec3<f32>(0.5);
  let halfExtent = abs(input.position);
  let clippedPosition = (clippedCoord * 2.0 - vec3<f32>(1.0)) * halfExtent;
  output.position = uniforms.mvp * vec4<f32>(clippedPosition, 1.0);
  output.coord = clippedCoord;
  return output;
}

fn cubeMin() -> vec3<f32> {
  return vec3<f32>(uniforms.cubeMin.x, uniforms.cubeMin.y, uniforms.cubeMin.z);
}

fn cubeMax() -> vec3<f32> {
  return vec3<f32>(uniforms.cubeMax.x, uniforms.cubeMax.y, uniforms.cubeMax.z);
}

fn axisEntryT(origin: f32, direction: f32, minBound: f32, maxBound: f32) -> f32 {
  if (abs(direction) < 0.000001) {
    return -10000000000.0;
  }
  return min((minBound - origin) / direction, (maxBound - origin) / direction);
}

fn axisExitT(origin: f32, direction: f32, minBound: f32, maxBound: f32) -> f32 {
  if (abs(direction) < 0.000001) {
    return 10000000000.0;
  }
  return max((minBound - origin) / direction, (maxBound - origin) / direction);
}

fn pointInsideCubeBounds(point: vec3<f32>) -> bool {
  return all(point >= cubeMin()) && all(point <= cubeMax());
}

fn computeEntryPoint(origin: vec3<f32>, exitPoint: vec3<f32>) -> vec3<f32> {
  if (pointInsideCubeBounds(origin)) {
    return origin;
  }

  let direction = exitPoint - origin;
  let tEntry = max(
    max(axisEntryT(origin.x, direction.x, uniforms.cubeMin.x, uniforms.cubeMax.x),
        axisEntryT(origin.y, direction.y, uniforms.cubeMin.y, uniforms.cubeMax.y)),
    axisEntryT(origin.z, direction.z, uniforms.cubeMin.z, uniforms.cubeMax.z)
  );
  let tExit = min(
    min(axisExitT(origin.x, direction.x, uniforms.cubeMin.x, uniforms.cubeMax.x),
        axisExitT(origin.y, direction.y, uniforms.cubeMin.y, uniforms.cubeMax.y)),
    axisExitT(origin.z, direction.z, uniforms.cubeMin.z, uniforms.cubeMax.z)
  );

  if (tEntry <= tExit && tExit >= 0.0) {
    return origin + direction * clamp(tEntry, 0.0, 1.0);
  }
  return origin;
}

fn reportBrickRequest(brickIndex: u32) {
  let wordIndex = brickIndex / 32u;
  if (wordIndex < arrayLength(&brickRequestBits.words)) {
    let bit = 1u << (brickIndex & 31u);
    let oldWord = atomicOr(&brickRequestBits.words[wordIndex], bit);
    if ((oldWord & bit) == 0u) {
      let slot = atomicAdd(&brickRequestList.count, 1u);
      if (slot < arrayLength(&brickRequestList.ids)) {
        brickRequestList.ids[slot] = brickIndex;
      }
    }
  }
}

fn effectiveBrickSize() -> f32 {
  return max(atlasLayout().y - 2.0 * atlasLayout().z, 1.0);
}

fn availableLevelCount() -> u32 {
  return max(arrayLength(&levelTable.levels), 1u);
}

fn clampedLOD(lod: u32) -> u32 {
  return min(lod, availableLevelCount() - 1u);
}

fn levelFractionalBrickLayout(lod: u32) -> vec3<f32> {
  return max(levelTable.levels[clampedLOD(lod)].fractionalBrickLayout.xyz, vec3<f32>(0.000001));
}

fn levelVoxelSize(lod: u32) -> vec3<f32> {
  return levelFractionalBrickLayout(lod) * effectiveBrickSize();
}

fn level0VoxelSize() -> vec3<f32> {
  return max(vec3<f32>(
    uniforms.level0Size.x,
    uniforms.level0Size.y,
    uniforms.level0Size.z
  ), vec3<f32>(1.0));
}

// Split the ray at both edges of each 0.3-level transition. Recompute the
// interval from absolute depth so a brick face on an edge cannot stall the DDA.
const LOD_RADIUS = 0.15;
struct BlendBand {
  lod: u32,
  transition: bool,
  limit: f32,
}
fn blendSegment(depths: vec2<f32>, t: f32) -> BlendBand {
  let last = availableLevelCount() - 1u;
  var lod = min(last, u32(max(0.0, log2(max(1.0, mix(depths.x, depths.y, t))) - LOD_RADIUS)));
  let slope = depths.y - depths.x;
  while (lod < last) {
    let center = f32(lod + 1u);
    let lo = exp2(center - LOD_RADIUS);
    if (slope <= 0.0) { return BlendBand(lod, depths.x >= lo, 1.0); }
    let end = (exp2(center + LOD_RADIUS) - depths.x) / slope;
    if (end <= t) { lod += 1u; continue; }
    let begin = (lo - depths.x) / slope;
    return BlendBand(lod, t >= begin, min(1.0, select(begin, end, t >= begin)));
  }
  return BlendBand(lod, false, 1.0);
}

fn blendWeight(depths: vec2<f32>, t: f32, lod: u32) -> f32 {
  return smoothstep(-LOD_RADIUS, LOD_RADIUS, log2(mix(depths.x, depths.y, t)) - f32(lod + 1u));
}

fn computeLOD(distance: f32) -> u32 {
  let levelCount = availableLevelCount();
  let lodFactor = max(uniforms.lodInfo.y, 0.0);
  let levelZeroError = max(uniforms.lodInfo.z, 0.000001);
  let ratio = max((lodFactor * max(distance, 0.0)) / levelZeroError, 1.0);
  return min(levelCount - 1u, u32(log2(ratio)));
}

fn brickCoordsAt(point: vec3<f32>, direction: vec3<f32>, lod: u32) -> vec3<u32> {
  let fractionalLayout = levelFractionalBrickLayout(lod);
  var scaledCoords = clamp(point, vec3<f32>(0.0), vec3<f32>(1.0)) * fractionalLayout;
  let nearestBoundary = round(scaledCoords);
  let boundaryDistance = abs(scaledCoords - nearestBoundary);

  if (boundaryDistance.x <= 0.00001 && direction.x < 0.0) {
    scaledCoords.x = nearestBoundary.x - 0.00001;
  }
  if (boundaryDistance.y <= 0.00001 && direction.y < 0.0) {
    scaledCoords.y = nearestBoundary.y - 0.00001;
  }
  if (boundaryDistance.z <= 0.00001 && direction.z < 0.0) {
    scaledCoords.z = nearestBoundary.z - 0.00001;
  }

  let maxCoords = max(vec3<u32>(
    u32(ceil(fractionalLayout.x)),
    u32(ceil(fractionalLayout.y)),
    u32(ceil(fractionalLayout.z))
  ), vec3<u32>(1u)) - vec3<u32>(1u);
  let brickPosition = max(scaledCoords, vec3<f32>(0.0));
  return min(vec3<u32>(
    u32(brickPosition.x),
    u32(brickPosition.y),
    u32(brickPosition.z)
  ), maxCoords);
}

fn brickIndexForCoords(coords: vec3<u32>, lod: u32) -> u32 {
  let level = levelTable.levels[clampedLOD(lod)];
  return level.prevBricks + coords.x + coords.y * level.bricksX + coords.z * level.bricksXTimesBricksY;
}

fn brickBoundsMin(brickCoords: vec3<u32>, lod: u32) -> vec3<f32> {
  return vec3<f32>(
    f32(brickCoords.x),
    f32(brickCoords.y),
    f32(brickCoords.z)
  ) / levelFractionalBrickLayout(lod);
}

fn brickBoundsMax(brickCoords: vec3<u32>, lod: u32) -> vec3<f32> {
  return vec3<f32>(
    f32(brickCoords.x + 1u),
    f32(brickCoords.y + 1u),
    f32(brickCoords.z + 1u)
  ) / levelFractionalBrickLayout(lod);
}

fn brickAxisExitT(origin: f32, direction: f32, minBound: f32, maxBound: f32) -> f32 {
  if (abs(direction) < 0.000001) {
    return 10000000000.0;
  }
  if (direction > 0.0) {
    return (maxBound - origin) / direction;
  }
  return (minBound - origin) / direction;
}


fn brickExitTimes(origin: vec3<f32>, ray: vec3<f32>, coords: vec3<u32>, lod: u32) -> vec3<f32> {
  let lo = max(brickBoundsMin(coords, lod), cubeMin());
  let hi = min(brickBoundsMax(coords, lod), cubeMax());
  return vec3<f32>(brickAxisExitT(origin.x, ray.x, lo.x, hi.x),
                   brickAxisExitT(origin.y, ray.y, lo.y, hi.y),
                   brickAxisExitT(origin.z, ray.z, lo.z, hi.z));
}

fn brickInfoFor(brickIndex: u32) -> u32 {
  if (brickIndex >= arrayLength(&brickMeta.values)) {
    return BI_EMPTY;
  }
  return brickMeta.values[brickIndex];
}

struct BrickLookup {
  lod: u32,
  index: u32,
  info: u32,
  empty: bool,
  coords: vec3<u32>,
};

fn lookupBrick(point: vec3<f32>, direction: vec3<f32>, requestedLOD: u32, coords: vec3<u32>) -> BrickLookup {
  var result: BrickLookup;
  result.lod = clampedLOD(requestedLOD);
  result.coords = coords;
  result.index = brickIndexForCoords(result.coords, result.lod);
  result.info = brickInfoFor(result.index);
  result.empty = false;

  if (result.info == BI_MISSING) {
    reportBrickRequest(result.index);
    let startLOD = result.lod;
    var lastMissingIndex = result.index;
    for (var lowerLOD = result.lod + 1u; lowerLOD < availableLevelCount(); lowerLOD = lowerLOD + 1u) {
      let lowerCoords = brickCoordsAt(point, direction, lowerLOD);
      let lowerIndex = brickIndexForCoords(lowerCoords, lowerLOD);
      let lowerInfo = brickInfoFor(lowerIndex);
      if (lowerInfo != BI_MISSING) {
        result.lod = lowerLOD;
        result.coords = lowerCoords;
        result.index = lowerIndex;
        result.info = lowerInfo;
        break;
      }
      lastMissingIndex = lowerIndex;
    }
    if (startLOD < result.lod) {
      reportBrickRequest(lastMissingIndex);
    }
  }

  result.empty = result.info <= BI_EMPTY;
  if (result.empty && result.info != BI_MISSING) {
    for (var lowerLOD = result.lod + 1u; lowerLOD < availableLevelCount(); lowerLOD = lowerLOD + 1u) {
      let lowerCoords = brickCoordsAt(point, direction, lowerLOD);
      let lowerIndex = brickIndexForCoords(lowerCoords, lowerLOD);
      let lowerInfo = brickInfoFor(lowerIndex);
      if (lowerInfo == BI_CHILD_EMPTY) {
        result.lod = lowerLOD;
        result.coords = lowerCoords;
        result.index = lowerIndex;
        result.info = lowerInfo;
      } else {
        break;
      }
    }
  }

  return result;
}

fn atlasCoordinates(brickInfo: u32, brickCoords: vec3<u32>, lod: u32, point: vec3<f32>) -> vec3<f32> {

  let slot = brickInfo - BI_FLAG_COUNT;
  let atlas = atlasLayout();
  let atlasAxis = max(u32(atlas.x), 1u);
  let brickSize = max(atlas.y, 1.0);
  let overlap = min(max(atlas.z, 0.0), floor((brickSize - 1.0) * 0.5));
  let atlasSize = max(atlas.w, 1.0);
  let slotCoord = vec3<u32>(
    slot % atlasAxis,
    (slot / atlasAxis) % atlasAxis,
    slot / (atlasAxis * atlasAxis)
  );

  let levelSize = levelVoxelSize(lod);
  let clampedPoint = clamp(point, vec3<f32>(0.0), vec3<f32>(0.999999));
  let interiorSize = max(brickSize - 2.0 * overlap, 1.0);
  let brickStartVoxel = vec3<f32>(
    f32(brickCoords.x),
    f32(brickCoords.y),
    f32(brickCoords.z)
  ) * interiorSize;
  // Volume coordinates already measure from voxel edges. Clamp to texel
  // centers only at the slot boundaries so filtering cannot bleed between bricks.
  let localVoxel = clamp(overlap + clampedPoint * levelSize - brickStartVoxel,
                         vec3<f32>(0.5), vec3<f32>(brickSize - 0.5));
  let atlasVoxel = vec3<f32>(
    f32(slotCoord.x),
    f32(slotCoord.y),
    f32(slotCoord.z)
  ) * brickSize + localVoxel;
  return atlasVoxel / atlasSize;
}

fn sampleAtlasComponents(brickIndex: u32, brickCoords: vec3<u32>, lod: u32, point: vec3<f32>) -> vec4<f32> {
  let brickInfo = brickInfoFor(brickIndex);
  if (brickInfo < BI_FLAG_COUNT) { return vec4<f32>(0.0); }
  let atlasCoords = atlasCoordinates(brickInfo, brickCoords, lod, point);
  let primary = textureSampleLevel(volumeAtlas, volumeSampler, atlasCoords, 0.0);
  let componentCount = volumeChannelCount();
  let bytesPerComponent = volumeChannelBytes();
  if (bytesPerComponent == 4u) {
    // A little-endian UInt32 occupies RGBA. The weighted sum is linear and
    // therefore preserves the texture unit's trilinear interpolation.
    return vec4<f32>(
      dot(primary, vec4<f32>(1.0, 256.0, 65536.0, 16777216.0)) / 16843009.0,
      0.0,
      0.0,
      0.0
    );
  }
  if (bytesPerComponent == 2u) {
    var components = vec4<f32>(
      dot(primary.rg, vec2<f32>(1.0, 256.0)) / 257.0,
      0.0,
      0.0,
      0.0
    );
    if (componentCount >= 2u) {
      components.y = dot(primary.ba, vec2<f32>(1.0, 256.0)) / 257.0;
    }
    if (componentCount >= 3u) {
      let secondary = textureSampleLevel(secondaryVolumeAtlas, volumeSampler, atlasCoords, 0.0);
      components.z = dot(secondary.rg, vec2<f32>(1.0, 256.0)) / 257.0;
      if (componentCount >= 4u) {
        components.w = dot(secondary.ba, vec2<f32>(1.0, 256.0)) / 257.0;
      }
    }
    return components;
  }
  return primary;
}

fn sampleAtlasBrick(brickIndex: u32, brickCoords: vec3<u32>, lod: u32, point: vec3<f32>) -> f32 {
  return scalarValue(sampleAtlasComponents(brickIndex, brickCoords, lod, point));
}

fn scalarValue(components: vec4<f32>) -> f32 {
  let componentCount = volumeChannelCount();
  var value = components.x;
  if (componentCount >= 2u) { value = min(value, components.y); }
  if (componentCount >= 3u) { value = min(value, components.z); }
  if (componentCount >= 4u) { value = min(value, components.w); }
  return value;
}

struct TransferFunctionSamples {
  values: array<vec4<f32>, 4>,
};

fn sampleTransferFunctions(u: vec4<f32>, v: vec4<f32>) -> TransferFunctionSamples {
  let componentCount = volumeChannelCount();
  var samples: TransferFunctionSamples;
  samples.values[0] = textureSampleLevel(
    transferFunction1,
    transferSampler,
    vec2<f32>(u.x, v.x),
    0.0
  );
  samples.values[1] = vec4<f32>(0.0);
  samples.values[2] = vec4<f32>(0.0);
  samples.values[3] = vec4<f32>(0.0);
  if (componentCount >= 2u) {
    samples.values[1] = textureSampleLevel(transferFunction2, transferSampler, vec2<f32>(u.y, v.y), 0.0);
  }
  if (componentCount >= 3u) {
    samples.values[2] = textureSampleLevel(transferFunction3, transferSampler, vec2<f32>(u.z, v.z), 0.0);
  }
  if (componentCount >= 4u) {
    samples.values[3] = textureSampleLevel(transferFunction4, transferSampler, vec2<f32>(u.w, v.w), 0.0);
  }
  return samples;
}

fn safeNormalize(vector: vec3<f32>) -> vec3<f32> {
  let vectorLength = length(vector);
  if (vectorLength <= 0.000001) {
    return vec3<f32>(0.0, 0.0, 0.0);
  }
  return vector / vectorLength;
}

fn scalarGradientForBrick(brickIndex: u32, brickCoords: vec3<u32>, lod: u32, point: vec3<f32>) -> vec3<f32> {
  let delta = vec3<f32>(1.0) / levelVoxelSize(lod);
  let xp = sampleAtlasBrick(brickIndex, brickCoords, lod, point + vec3<f32>(delta.x, 0.0, 0.0));
  let xm = sampleAtlasBrick(brickIndex, brickCoords, lod, point - vec3<f32>(delta.x, 0.0, 0.0));
  let yp = sampleAtlasBrick(brickIndex, brickCoords, lod, point + vec3<f32>(0.0, delta.y, 0.0));
  let ym = sampleAtlasBrick(brickIndex, brickCoords, lod, point - vec3<f32>(0.0, delta.y, 0.0));
  let zp = sampleAtlasBrick(brickIndex, brickCoords, lod, point + vec3<f32>(0.0, 0.0, delta.z));
  let zm = sampleAtlasBrick(brickIndex, brickCoords, lod, point - vec3<f32>(0.0, 0.0, delta.z));
  return vec3<f32>(xp - xm, yp - ym, zp - zm);
}

struct ComponentGradients {
  x: vec4<f32>,
  y: vec4<f32>,
  z: vec4<f32>,
};

fn computeComponentGradientsForBrick(
  brickIndex: u32,
  brickCoords: vec3<u32>,
  lod: u32,
  point: vec3<f32>
) -> ComponentGradients {
  let size = levelVoxelSize(lod);
  let delta = vec3<f32>(1.0) / size;
  // Direct UNORM channels share a filtered center. At edges and for packed
  // channels retain the clamping and decoding in sampleAtlasComponents.
  let side = atlasLayout().y;
  let border = atlasLayout().z;
  let local = border + point * size - vec3<f32>(brickCoords) * (side - 2.0 * border);
  if (volumeChannelBytes() == 1u && all(point >= delta) && all(point + delta <= vec3<f32>(0.999999)) &&
      all(local >= vec3<f32>(1.5)) && all(local <= vec3<f32>(side - 1.5))) {
    let uv = atlasCoordinates(brickInfoFor(brickIndex), brickCoords, lod, point);
    return ComponentGradients(
      (textureSampleLevel(volumeAtlas, volumeSampler, uv, 0.0, vec3<i32>(1,0,0)) -
       textureSampleLevel(volumeAtlas, volumeSampler, uv, 0.0, vec3<i32>(-1,0,0))) * 0.5,
      (textureSampleLevel(volumeAtlas, volumeSampler, uv, 0.0, vec3<i32>(0,1,0)) -
       textureSampleLevel(volumeAtlas, volumeSampler, uv, 0.0, vec3<i32>(0,-1,0))) * 0.5,
      (textureSampleLevel(volumeAtlas, volumeSampler, uv, 0.0, vec3<i32>(0,0,1)) -
       textureSampleLevel(volumeAtlas, volumeSampler, uv, 0.0, vec3<i32>(0,0,-1))) * 0.5);
  }
  let xp = sampleAtlasComponents(brickIndex, brickCoords, lod, point + vec3<f32>(delta.x, 0.0, 0.0));
  let xm = sampleAtlasComponents(brickIndex, brickCoords, lod, point - vec3<f32>(delta.x, 0.0, 0.0));
  let yp = sampleAtlasComponents(brickIndex, brickCoords, lod, point + vec3<f32>(0.0, delta.y, 0.0));
  let ym = sampleAtlasComponents(brickIndex, brickCoords, lod, point - vec3<f32>(0.0, delta.y, 0.0));
  let zp = sampleAtlasComponents(brickIndex, brickCoords, lod, point + vec3<f32>(0.0, 0.0, delta.z));
  let zm = sampleAtlasComponents(brickIndex, brickCoords, lod, point - vec3<f32>(0.0, 0.0, delta.z));
  var gradients: ComponentGradients;
  gradients.x = (xp - xm) * 0.5;
  gradients.y = (yp - ym) * 0.5;
  gradients.z = (zp - zm) * 0.5;
  return gradients;
}

fn componentNormal(gradients: ComponentGradients, component: u32) -> vec3<f32> {
  return safeNormalize(vec3<f32>(
    gradients.x[component],
    gradients.y[component],
    gradients.z[component]
  ));
}

fn refineIsosurfaceForBrick(
  brickIndex: u32,
  brickCoords: vec3<u32>,
  lod: u32,
  samplePoint: vec3<f32>,
  rayStep: vec3<f32>,
  isoValue: f32
) -> vec3<f32> {
  var stepVector = rayStep / 2.0;
  var refinedPoint = samplePoint - stepVector;
  for (var index = 0u; index < 5u; index = index + 1u) {
    stepVector = stepVector / 2.0;
    let value = sampleAtlasBrick(brickIndex, brickCoords, lod, refinedPoint);
    if (value >= isoValue) {
      refinedPoint = refinedPoint - stepVector;
    } else {
      refinedPoint = refinedPoint + stepVector;
    }
    if (abs(value - isoValue) < 0.001) {
      break;
    }
  }
  return refinedPoint;
}

fn lighting(samplePoint: vec3<f32>, normal: vec3<f32>, color: vec3<f32>) -> vec3<f32> {
  let viewDir = safeNormalize(uniforms.cameraTexture.xyz - samplePoint);
  let lightDir = safeNormalize(uniforms.lightDirection.xyz);
  let reflection = reflect(-lightDir, normal);
  let diffuse = max(abs(dot(normal, lightDir)), 0.0);
  var specular = max(dot(viewDir, reflection), 0.0);
  specular *= specular;
  specular *= specular;
  specular *= specular;
  return clamp(
    color * uniforms.ambientLightColor.xyz +
      color * uniforms.diffuseLightColor.xyz * diffuse +
      uniforms.specularLightColor.xyz * specular,
    vec3<f32>(0.0),
    vec3<f32>(1.0)
  );
}

fn volumeLocalPoint(texturePoint: vec3<f32>) -> vec3<f32> {
  return (texturePoint * 2.0 - vec3<f32>(1.0)) * uniforms.volumeInfo.xyz;
}

fn distanceFromCameraInNormalizedVolumeSpace(texturePoint: vec3<f32>) -> f32 {
  return length(volumeLocalPoint(uniforms.cameraTexture.xyz) - volumeLocalPoint(texturePoint));
}

fn markerOccludesPoint(point: vec3<f32>, markerDepth: f32) -> bool {
  if (markerDepth >= 0.999999) {
    return false;
  }
  let localPoint = volumeLocalPoint(point);
  let clipPoint = uniforms.mvp * vec4<f32>(localPoint, 1.0);
  if (clipPoint.w <= 0.0) {
    return false;
  }
  return clipPoint.z / clipPoint.w >= markerDepth - 0.00001;
}

struct SubbrickTraversal {
  cell: vec3<i32>,
  direction: vec3<i32>,
  start: vec3<f32>,
  delta: vec3<f32>,
};

fn prepareSubbrickTraversal(startPoint: vec3<f32>, endPoint: vec3<f32>, brick: BrickLookup) -> SubbrickTraversal {
  let divisions = subbrickDivisions();
  let interior = u32(effectiveBrickSize());
  let start = startPoint * levelVoxelSize(brick.lod) - vec3<f32>(brick.coords) * f32(interior);
  let delta = (endPoint - startPoint) * levelVoxelSize(brick.lod);
  let changing = abs(delta) > vec3<f32>(0.0000001);
  let voxel = vec3<u32>(max(start, vec3<f32>(0)));
  let cell = min(((voxel + vec3<u32>(1)) * divisions - vec3<u32>(1)) / interior, vec3<u32>(divisions - 1u));
  return SubbrickTraversal(vec3<i32>(cell), select(vec3<i32>(0), vec3<i32>(sign(delta)), changing),
                           start, select(vec3<f32>(1), delta, changing));
}

// Advance across tied sample cuts together, including cells with zero samples.
fn subbrickSampleEnd(grid: ptr<function, SubbrickTraversal>, index: u32, steps: u32) -> vec2<u32> {
  let divisions = i32(subbrickDivisions());
  let interior = i32(effectiveBrickSize());
  let dir = (*grid).direction;
  loop {
    let c = (*grid).cell;
    let plane = c + select(vec3<i32>(0), vec3<i32>(1), dir > vec3<i32>(0));
    let inside = (dir != vec3<i32>(0)) & (plane > vec3<i32>(0)) & (plane < vec3<i32>(divisions));
    let boundary = vec3<f32>(plane * interior / divisions);
    let cut = ceil((boundary - (*grid).start) / (*grid).delta * f32(steps) - vec3<f32>(0.5));
    let ends = select(vec3<f32>(f32(steps)), cut, inside);
    let end = min(f32(steps), min(ends.x, min(ends.y, ends.z)));
    (*grid).cell += select(vec3<i32>(0), dir, inside & (ends == vec3<f32>(end)));
    if (end > f32(index)) {
      return vec2<u32>(u32(c.x + divisions * (c.y + divisions * c.z)), u32(end));
    }
  }
}

fn blendedGradients(brick: BrickLookup, other: BrickLookup, p: vec3<f32>, weight: f32) -> ComponentGradients {
  let a = computeComponentGradientsForBrick(brick.index, brick.coords, brick.lod, p);
  if (weight == 0.0) { return a; }
  // Express derivatives in fine voxels, then restore the interpolated scale for TF2D.
  let b = computeComponentGradientsForBrick(other.index, other.coords, other.lod, p);
  return ComponentGradients(mix(a.x, b.x * 0.5, weight) * (1.0 + weight),
                            mix(a.y, b.y * 0.5, weight) * (1.0 + weight),
                            mix(a.z, b.z * 0.5, weight) * (1.0 + weight));
}

@fragment
fn fragmentMain(input: VertexOut) -> @location(0) vec4<f32> {
  let exitPoint = input.coord;
  let entryPoint = computeEntryPoint(uniforms.cameraTexture.xyz, exitPoint);
  let ray = exitPoint - entryPoint;
  let rayLength = length(ray);
  if (rayLength < 0.000001) {
    return vec4<f32>(0.0);
  }
  let entryDepth = distanceFromCameraInNormalizedVolumeSpace(entryPoint);
  let exitDepth = distanceFromCameraInNormalizedVolumeSpace(exitPoint);

  var accumulatedColor = vec3<f32>(0.0);
  var accumulatedAlpha = 0.0;
  let picking = uniforms.probe.w != 0.0 && all(floor(input.position.xy) == uniforms.probe.xy);
  var strongest = 0.0;
  var picked = vec2<f32>(0.0);
  let renderMode = select(u32(uniforms.dataInfo.y + 0.5), volumeRenderMode, specialized);
  let colorMode = select(u32(uniforms.dataInfo.x + 0.5), volumeColorMode, specialized);
  let isoValue = uniforms.dataInfo.z;
  let markerDepth = textureLoad(markerDepthTexture, vec2<i32>(input.position.xy), 0);

  let blending = select(uniforms.cameraTexture.w != 0.0, blendLOD, specialized);
  let depths = vec2<f32>(entryDepth, exitDepth) * (uniforms.lodInfo.y / max(uniforms.lodInfo.z, 0.000001));
  var currentRayT = 0.0;
  var gridLOD = availableLevelCount();
  var coords = vec3<u32>(0);
  while (currentRayT < 1.0) {

    let currentPos = entryPoint + ray * currentRayT;
    if (markerOccludesPoint(currentPos, markerDepth)) {
      break;
    }
    let currentDepth = mix(entryDepth, exitDepth, currentRayT);
    var band = BlendBand(clampedLOD(computeLOD(currentDepth)), false, 1.0);
    if (blending) { band = blendSegment(depths, currentRayT); }
    let requested = band.lod;
    if (gridLOD != requested) { coords = brickCoordsAt(currentPos, ray, requested); }
    var brick = lookupBrick(currentPos, ray, requested, coords);
    var exits = brickExitTimes(entryPoint, ray, brick.coords, brick.lod);
    var nextRayT = min(1.0, min(exits.x, min(exits.y, exits.z)));
    gridLOD = brick.lod;
    var empty = brick.empty;
    if (gridLOD != requested && nextRayT <= currentRayT) {
      // A stale parent behind the entry plane cannot supply this segment.
      // Step the missing or empty fine cell instead of nudging the ray.
      gridLOD = requested;
      empty = true;
      exits = brickExitTimes(entryPoint, ray, coords, requested);
      nextRayT = min(1.0, min(exits.x, min(exits.y, exits.z)));
    }
    var other = brick;
    var dual = false;
    var fadeFine = false;
    var coarseOnly = false;
    if (blending) {
      nextRayT = min(nextRayT, band.limit);
      // A missing page is not transparent: keep the available LOD at full
      // strength while paging. Only a known empty page fades to transparency.
      if (band.transition && brick.lod == requested && brick.info != BI_MISSING && nextRayT > currentRayT) {
        let coarse = requested + 1u;
        let cell = brickCoordsAt(currentPos, ray, coarse);
        let index = brickIndexForCoords(cell, coarse);
        let info = brickInfoFor(index);
        let faces = brickExitTimes(entryPoint, ray, cell, coarse);
        let end = min(faces.x, min(faces.y, faces.z));
        if (info == BI_MISSING) {
          reportBrickRequest(index);
        } else if (end > currentRayT) {
          nextRayT = min(nextRayT, end);
          other = BrickLookup(coarse, index, info, info <= BI_EMPTY, cell);
          dual = !empty && !other.empty;
          fadeFine = !empty && other.empty;
          coarseOnly = empty && !other.empty;
          if (coarseOnly) { brick = other; empty = false; }
        }
      }
    }
    if (gridLOD == requested) {
      let next = vec3<i32>(coords) + select(vec3<i32>(0), vec3<i32>(sign(ray)), exits == vec3<f32>(nextRayT));
      let size = vec3<i32>(ceil(levelFractionalBrickLayout(gridLOD)));
      if (any(next < vec3<i32>(0)) || any(next >= size)) { nextRayT = 1.0; }
      coords = vec3<u32>(next);
      if (nextRayT <= currentRayT) { continue; }
    } else {
      // Abandon the coarse grid after a fallback and retry the requested LOD.
      gridLOD = availableLevelCount();
    }

    if (!empty && brick.info >= BI_FLAG_COUNT) {
      let segmentVoxelLength = length((ray * (nextRayT - currentRayT)) * levelVoxelSize(brick.lod));
      var spacing = 1.0;
      if (dual) { spacing += blendWeight(depths, (currentRayT + nextRayT) * 0.5, requested); }
      let segmentSampleCount = min(max(u32(ceil(segmentVoxelLength * 2.0 / spacing)), 1u), MAX_RAY_SAMPLE_COUNT);
      let sampleStep = ray * ((nextRayT - currentRayT) / f32(segmentSampleCount));
      let sampleStepVoxelLength = segmentVoxelLength / f32(segmentSampleCount);
      let lodScale = f32(1u << brick.lod);
      let ocFactor = max(lodScale * 2.0 * sampleStepVoxelLength, 0.000001);

      let slot = brick.info - BI_FLAG_COUNT;
      let maskBase = slot * select(u32(uniforms.optimizations.w), maskStride, specialized);
      var visibility = 2u;
      if (!dual && uniforms.optimizations.x != 0.0) { visibility = subbrickMasks.values[maskBase]; }
      var traversal: SubbrickTraversal;
      if (visibility == 1u) {
        traversal = prepareSubbrickTraversal(currentPos, entryPoint + ray * nextRayT, brick);
      }
      var sampleIndex = select(0u, segmentSampleCount, visibility == 0u);
      var segmentEnd = select(segmentSampleCount, 0u, visibility == 1u);
      var cursor = 0u;
      while (sampleIndex < segmentSampleCount) {
        if (sampleIndex >= segmentEnd) {
          // Coalesce occupied neighbors without crossing a gap in the sample lattice.
          sampleIndex = segmentSampleCount;
          while (cursor < segmentSampleCount) {
            let begin = cursor;
            let cellEnd = subbrickSampleEnd(&traversal, cursor, segmentSampleCount);
            cursor = cellEnd.y;
            let bits = subbrickMasks.values[maskBase + 1u + cellEnd.x / 32u];
            if ((bits & (1u << (cellEnd.x & 31u))) != 0u) {
              sampleIndex = min(sampleIndex, begin);
              segmentEnd = cursor;
            } else if (sampleIndex < segmentSampleCount) { break; }
          }
          if (sampleIndex == segmentSampleCount) { break; }
        }
        var span = 1u;
        if (uniforms.optimizations.y != 0.0 && renderMode != RENDER_MODE_ISO) {
          span = min(select(select(1u, 2u, accumulatedAlpha >= 0.5), 4u, accumulatedAlpha >= 0.85), segmentEnd - sampleIndex);
        }
        let localT = (f32(sampleIndex) + 0.5 * f32(span)) / f32(segmentSampleCount);
        sampleIndex += span;
        let sampleRayT = mix(currentRayT, nextRayT, localT);
        let samplePoint = entryPoint + ray * sampleRayT;
        if (markerOccludesPoint(samplePoint, markerDepth)) {
          break;
        }
        var components = sampleAtlasComponents(brick.index, brick.coords, brick.lod, samplePoint);
        var weight = 0.0;
        var coverage = 1.0;
        if (dual || fadeFine || coarseOnly) {
          let w = blendWeight(depths, sampleRayT, requested);
          if (dual) {
            weight = w;
            components = mix(components, sampleAtlasComponents(other.index, other.coords, other.lod, samplePoint), w);
          } else {
            coverage = select(1.0 - w, w, coarseOnly);
          }
        }
        if (colorMode != 0u) {
          let sourceAlpha = select(components.a, 1.0, colorMode == 1u);
          let alpha = (1.0 - pow(1.0 - sourceAlpha, ocFactor * f32(span))) * coverage;
          accumulatedColor += (1.0 - accumulatedAlpha) * components.rgb * alpha;
          accumulatedAlpha += (1.0 - accumulatedAlpha) * alpha;
          if (accumulatedAlpha > 0.99) { break; }
          continue;
        }
        let componentCount = volumeChannelCount();
        if (renderMode == RENDER_MODE_ISO) {
          if (scalarValue(components) >= isoValue) {
            var refinedPoint: vec3<f32>;
            var normal: vec3<f32>;
            if (dual) {
              var lo = max(currentRayT, sampleRayT - (nextRayT - currentRayT) / f32(segmentSampleCount));
              var hi = sampleRayT;
              for (var k = 0; k < 5; k++) {
                let mid = 0.5 * (lo + hi);
                let p = entryPoint + ray * mid;
                let values = mix(sampleAtlasComponents(brick.index, brick.coords, brick.lod, p),
                                 sampleAtlasComponents(other.index, other.coords, other.lod, p),
                                 blendWeight(depths, mid, requested));
                if (scalarValue(values) >= isoValue) { hi = mid; } else { lo = mid; }
              }
              refinedPoint = entryPoint + ray * hi;
              normal = mix(scalarGradientForBrick(brick.index, brick.coords, brick.lod, refinedPoint),
                           scalarGradientForBrick(other.index, other.coords, other.lod, refinedPoint) * 0.5,
                           blendWeight(depths, hi, requested));
            } else {
              refinedPoint = refineIsosurfaceForBrick(brick.index, brick.coords, brick.lod, samplePoint, sampleStep, isoValue);
              normal = scalarGradientForBrick(brick.index, brick.coords, brick.lod, refinedPoint);
            }
            let color = lighting(refinedPoint, safeNormalize(normal), vec3<f32>(0.5));
            return vec4<f32>(color * coverage, coverage);
          }
          continue;
        }

        let is2D = renderMode == RENDER_MODE_TF2D || renderMode == RENDER_MODE_TF2D_LIGHTING;
        let lit = renderMode == RENDER_MODE_TF_LIGHTING || renderMode == RENDER_MODE_TF2D_LIGHTING;
        if (!is2D && !any((components >= uniforms.tfMin) & (components <= uniforms.tfMax))) { continue; }
        var u = components * uniforms.transferBias;
        var v = vec4<f32>(0.5);
        var componentGradients: ComponentGradients;
        if (is2D) {
          let g = blendedGradients(brick, other, samplePoint, weight);
          componentGradients = g;
          let magnitude = sqrt(g.x*g.x + g.y*g.y + g.z*g.z) * (2.0 / sqrt(3.0));
          // Map both axes to texel centers, matching the native 256 x 256 LUT.
          u = (saturate(u) * 255.0 + 0.5) / 256.0;
          v = (saturate(magnitude * uniforms.transferBias) * 255.0 + 0.5) / 256.0;
        }
        let transferSamples = sampleTransferFunctions(u, v);
        var correctedAlphas = vec4<f32>(0.0);
        var needsLighting = false;
        for (var channel = 0u; channel < 4u; channel = channel + 1u) {
          if (channel >= componentCount) {
            break;
          }
          let alpha = (1.0 - pow(1.0 - transferSamples.values[channel].a, ocFactor * f32(span))) * coverage;
          correctedAlphas[channel] = alpha;
          needsLighting = needsLighting || alpha > 0.0;
        }

        if (lit && !is2D && needsLighting) {
          componentGradients = blendedGradients(brick, other, samplePoint, weight);
        }
        for (var channel = 0u; channel < 4u; channel = channel + 1u) {
          if (channel >= componentCount) {
            break;
          }
          let transferSample = transferSamples.values[channel];
          let alpha = correctedAlphas[channel];
          var sampleColor = transferSample.rgb;
          if (lit && alpha > 0.0) {
            sampleColor = lighting(
              samplePoint,
              componentNormal(componentGradients, channel),
              sampleColor
            );
          }
          let contribution = (1.0 - accumulatedAlpha) * alpha;
          if (picking && contribution > strongest) {
            // Same interaction depth as Metal: strongest visible contribution
            // across all channels. Read the selected channel at that location.
            strongest = contribution;
            let i = u32(uniforms.probe.z);
            picked = (vec2<f32>(u[i], v[i]) * 256.0 - 0.5) / 255.0;
          }
          accumulatedColor = accumulatedColor + (1.0 - accumulatedAlpha) * sampleColor * alpha;
          accumulatedAlpha = accumulatedAlpha + contribution;
        }
        if (accumulatedAlpha > 0.99) {
          break;
        }
      }
    }

    if (accumulatedAlpha > 0.99) {
      break;
    }
    currentRayT = nextRayT;
  }

  if (picking && strongest > 0.0) { probeResult = picked; }
  return vec4<f32>(accumulatedColor, accumulatedAlpha);
}
`;

const markerShaderSource = `
struct MarkerUniforms {
  mvp: mat4x4<f32>,
  modelView: mat4x4<f32>,
};

@group(0) @binding(0) var<uniform> uniforms: MarkerUniforms;

struct MarkerVertexIn {
  @location(0) position: vec3<f32>,
  @location(1) normal: vec3<f32>,
  @location(2) centerRadius: vec4<f32>,
  @location(3) color: vec4<f32>,
};

struct MarkerVertexOut {
  @builtin(position) position: vec4<f32>,
  @location(0) normalView: vec3<f32>,
  @location(1) color: vec3<f32>,
};

@vertex
fn markerVertexMain(input: MarkerVertexIn) -> MarkerVertexOut {
  var output: MarkerVertexOut;
  let localPosition = input.centerRadius.xyz + input.position * input.centerRadius.w;
  output.position = uniforms.mvp * vec4<f32>(localPosition, 1.0);
  output.normalView = normalize((uniforms.modelView * vec4<f32>(input.normal, 0.0)).xyz);
  output.color = input.color.rgb;
  return output;
}

@fragment
fn markerFragmentMain(input: MarkerVertexOut) -> @location(0) vec4<f32> {
  let normal = normalize(input.normalView);
  let lightDirection = vec3<f32>(0.0, 0.0, 1.0);
  let diffuse = max(dot(normal, lightDirection), 0.0);
  let specular = pow(max(normal.z, 0.0), 24.0);
  let color = input.color * (0.28 + 0.72 * diffuse) + vec3<f32>(0.32) * specular;
  return vec4<f32>(clamp(color, vec3<f32>(0.0), vec3<f32>(1.0)), 1.0);
}
`;

const sceneMeshShaderSource = `
struct MarkerUniforms {
  mvp: mat4x4<f32>,
  modelView: mat4x4<f32>,
};

struct MaterialUniforms {
  baseColorAlpha: vec4<f32>,
};

@group(0) @binding(0) var<uniform> uniforms: MarkerUniforms;
@group(1) @binding(0) var colorTexture: texture_2d<f32>;
@group(1) @binding(1) var colorSampler: sampler;
@group(1) @binding(2) var<uniform> material: MaterialUniforms;

struct MeshVertexIn {
  @location(0) position: vec3<f32>,
  @location(1) normal: vec3<f32>,
  @location(2) texcoord: vec2<f32>,
  @location(3) color: vec3<f32>,
  @location(4) model0: vec4<f32>,
  @location(5) model1: vec4<f32>,
  @location(6) model2: vec4<f32>,
  @location(7) model3: vec4<f32>,
  @location(8) normal0: vec4<f32>,
  @location(9) normal1: vec4<f32>,
  @location(10) normal2: vec4<f32>,
};

struct MeshVertexOut {
  @builtin(position) position: vec4<f32>,
  @location(0) normalView: vec3<f32>,
  @location(1) texcoord: vec2<f32>,
  @location(2) color: vec4<f32>,
};

@vertex
fn meshVertexMain(input: MeshVertexIn) -> MeshVertexOut {
  var output: MeshVertexOut;
  let instanceModel = mat4x4<f32>(input.model0, input.model1, input.model2, input.model3);
  let instanceNormal = mat3x3<f32>(input.normal0.xyz, input.normal1.xyz, input.normal2.xyz);
  let localPosition = instanceModel * vec4<f32>(input.position, 1.0);
  output.position = uniforms.mvp * localPosition;
  output.normalView = normalize((uniforms.modelView * vec4<f32>(instanceNormal * input.normal, 0.0)).xyz);
  output.texcoord = input.texcoord;
  output.color = vec4<f32>(input.color * material.baseColorAlpha.rgb, material.baseColorAlpha.a);
  return output;
}

@fragment
fn meshFragmentMain(input: MeshVertexOut) -> @location(0) vec4<f32> {
  let normal = normalize(input.normalView);
  let diffuse = max(dot(normal, vec3<f32>(0.0, 0.0, 1.0)), 0.0);
  let textureColor = textureSample(colorTexture, colorSampler, input.texcoord);
  let color = input.color.rgb * textureColor.rgb * (0.22 + 0.78 * diffuse);
  return vec4<f32>(clamp(color, vec3<f32>(0.0), vec3<f32>(1.0)), input.color.a);
}
`;

const MAX_BRICK_REQUEST_LIST_IDS = 65536;
const BRICK_REQUEST_READBACK_INTERVAL = 1;
const UNIFORM_BUFFER_BYTE_LENGTH = 416;
const MARKER_UNIFORM_BUFFER_BYTE_LENGTH = 128;
const MARKER_INSTANCE_STRIDE = 32;
const MESH_VERTEX_STRIDE = 44;
const MESH_INSTANCE_STRIDE = 112;
const LEVEL_DATA_STRIDE = 32;
const DEFAULT_SCREEN_SPACE_ERROR = 1.0;
const APPLE_MOBILE_RENDER_PIXEL_RATIO = 1.0;
const RENDER_MODES = new Map([
  ["tf", 0],
  ["tf-lighting", 1],
  ["iso", 2],
  ["tf2d", 3],
  ["tf2d-lighting", 4]
]);

export class CoordinateCubeRenderer {
  constructor(canvas) {
    this.canvas = canvas;
    this.device = null;
    this.context = null;
    this.format = null;
    this.pipeline = null;
    this.genericVolumePipeline = null;
    this.volumeVariants = new Map();
    this.activeVolumeVariant = null;
    this.markerPipeline = null;
    this.sceneMeshPipeline = null;
    this.uniformBuffer = null;
    this.markerUniformBuffer = null;
    this.markerBindGroup = null;
    this.bindGroup = null;
    this.lodBlending = true;
    this.blendLOD = false;
    this.subbrickSkipping = true;
    this.alphaEpsilon = 0;
    this.colorMode = 0;
    this.opacityAdaptiveSampling = true;
    this.brickAtlas = null;
    this.transferFunctions = [];
    this.transferFunctionTextures = [];
    this.selectedTransferFunctionChannel = 0;
    this.transferFunction = null;
    this.transferFunctionTexture = null;
    this.transferFunctionSampler = null;
    this.fallbackVolumeTexture = null;
    this.fallbackBrickMetaBuffer = null;
    this.fallbackLevelDataBuffer = null;
    this.levelDataBuffer = null;
    this.volumeSampler = null;
    this.brickRequestBitsetBuffer = null;
    this.brickRequestListBuffer = null;
    this.brickRequestReadbackBuffer = null;
    this.brickRequestBitsetClearData = new Uint32Array(1);
    this.brickRequestListClearData = new Uint32Array(2);
    this.brickRequestBitsetWordCount = 1;
    this.brickRequestListCapacity = 1;
    this.brickRequestListByteLength = 8;
    this.brickRequestReadbackInFlight = false;
    this.frameIndex = 0;
    this.vertexBuffer = null;
    this.indexBuffer = null;
    this.depthTexture = null;
    this.markerDepthTexture = null;
    this.depthWidth = 0;
    this.depthHeight = 0;
    this.indexCount = 0;
    this.markerVertexBuffer = null;
    this.markerIndexBuffer = null;
    this.markerInstanceBuffer = null;
    this.markerTubeVertexBuffer = null;
    this.markerTubeIndexBuffer = null;
    this.markerIndexCount = 0;
    this.markerSphereInstanceCount = 0;
    this.markerInstanceCount = 0;
    this.markerTubeDraws = [];
    this.markers = [];
    this.meshInstances = [];
    this.meshAssets = new Map();
    this.measurements = [];
    this.measurementLabelLayoutCallback = null;
    this.currentMVP = null;
    this.meshGPUResources = new Map();
    this.meshDraws = [];
    this.measurementSurfaceResources = [];
    this.meshSampler = null;
    this.whiteMeshTexture = null;
    this.meshGlobalBindGroup = null;
    this.annotationUploadGeneration = 0;
    this.datasetMaximumExtentMeters = 1;
    this.volumeHalfExtent = [
      VOLUME_DISPLAY_HALF_EXTENT,
      VOLUME_DISPLAY_HALF_EXTENT,
      VOLUME_DISPLAY_HALF_EXTENT
    ];
    this.level0BrickCount = [1, 1, 1];
    this.level0Size = [1, 1, 1];
    this.levelCount = 1;
    this.levelZeroWorldSpaceError = 1;
    this.screenSpaceError = DEFAULT_SCREEN_SPACE_ERROR;
    this.transferBiases = [1, 1, 1, 1];
    this.renderMode = RENDER_MODES.get("tf");
    this.normIsoValue = 0.1;
    this.isoRawValue = 0.1;
    this.isoValue = 0.1;
    this.dataRange = [0, 1];
    this.valueRange = [0, 1];
    this.componentRanges = [[0, 1]];
    this.componentCount = 1;
    this.bytesPerComponent = 1;
    this.clipMin = [0, 0, 0];
    this.clipMax = [1, 1, 1];
    this.lightDirection = [0, 0, 1];
    this.ambientLightColor = [0.15, 0.15, 0.15];
    this.diffuseLightColor = [0.8, 0.8, 0.8];
    this.specularLightColor = [1, 1, 1];
    this.totalBrickCount = 1;
    this.lastPointer = null;
    this.activePointers = new Map();
    this.pinchGesture = null;
    this.dragStartVector = null;
    this.dragStartOrientation = null;
    this.hasScene = false;
    this.statusCallback = null;
    this.statusReporting = true;
    this.profilingEnabled = false;
    this.persistentBrickCacheEnabled = true;
    this.profile = createRendererProfile();
    this.animationFrame = 0;
    this.needsRender = false;
    this.readbackSkippedWhileInFlight = false;
    this.resizeObserver = null;
    this.pendingManifest = null;
    this.ready = false;
    this.resetView();
  }

  setStatusReporting(enabled) {
    this.statusReporting = enabled;
  }

  setProfiling(enabled) {
    this.profilingEnabled = enabled;
    this.profile = createRendererProfile();
    this.brickAtlas?.setProfiling(enabled);
  }

  setPersistentBrickCacheEnabled(enabled) {
    this.persistentBrickCacheEnabled = enabled;
    this.brickAtlas?.setPersistentCacheEnabled(enabled);
  }

  getPersistentBrickCacheConfiguration() {
    return this.brickAtlas?.persistentCacheConfiguration();
  }

  setRenderOptimizations({ lodBlending = this.lodBlending, subbrickSkipping = this.subbrickSkipping, opacityAdaptiveSampling = this.opacityAdaptiveSampling,
    alphaEpsilon = this.alphaEpsilon }) {
    this.lodBlending = Boolean(lodBlending);
    this.subbrickSkipping = Boolean(subbrickSkipping);
    this.alphaEpsilon = Number.isFinite(alphaEpsilon) ? Math.min(1, Math.max(0, alphaEpsilon)) : 0;
    this.reclassifyCurrentDataset();
    this.opacityAdaptiveSampling = Boolean(opacityAdaptiveSampling);
    this.drawNow();
  }

  clearPersistentBrickCache() {
    return this.brickAtlas?.clearPersistentCache() ?? Promise.resolve();
  }

  setAnnotations({ markers = [], meshInstances = [], meshAssets = new Map(), measurements = [] } = {}) {
    this.markers = Array.isArray(markers) ? markers : [];
    this.meshInstances = Array.isArray(meshInstances) ? meshInstances : [];
    this.meshAssets = meshAssets instanceof Map ? meshAssets : new Map();
    this.measurements = Array.isArray(measurements) ? measurements : [];
    this.uploadMarkerInstances();
    const generation = ++this.annotationUploadGeneration;
    this.uploadSceneGeometry(generation).catch((error) => {
      if (generation === this.annotationUploadGeneration) {
        this.reportStatus(`Object rendering failed: ${error.message ?? String(error)}`);
      }
    });
    this.drawNow();
  }

  setMeasurementLabelLayoutCallback(callback) {
    this.measurementLabelLayoutCallback = typeof callback === "function" ? callback : null;
    this.drawNow();
  }

  setMarkers(markers) {
    this.setAnnotations({
      markers,
      meshInstances: this.meshInstances,
      meshAssets: this.meshAssets,
      measurements: this.measurements
    });
  }

  profileSnapshot() {
    const frameCount = Math.max(1, this.profile.frames);
    const readbacks = Math.max(1, this.profile.readbacks);
    const atlas = this.brickAtlas?.profileSnapshot() ?? null;
    return {
      renderer: {
        frames: this.profile.frames,
        drawCpuMs: this.profile.drawCpuMs,
        avgDrawCpuMs: this.profile.drawCpuMs / frameCount,
        readbacks: this.profile.readbacks,
        readbackMapMs: this.profile.readbackMapMs,
        readbackProcessMs: this.profile.readbackProcessMs,
        avgReadbackMapMs: this.profile.readbackMapMs / readbacks,
        avgReadbackProcessMs: this.profile.readbackProcessMs / readbacks,
        requestedBricks: this.profile.requestedBricks,
        avgRequestedBricks: this.profile.requestedBricks / readbacks,
        readbackOverflows: this.profile.readbackOverflows,
        skippedReadbacks: this.profile.skippedReadbacks
      },
      atlas
    };
  }

  profileSummaryText() {
    const snapshot = this.profileSnapshot();
    const atlas = snapshot.atlas;
    if (!atlas) {
      return "Profile: no atlas";
    }
    return [
      `Profile: ${atlas.loads} bricks`,
      `server ${atlas.serverBricks ?? 0} bricks / ${(atlas.fetchHeaderMs + atlas.fetchBodyMs).toFixed(0)} ms`,
      `cache ${atlas.cacheHits ?? 0} hits`,
      `lz4 ${atlas.lz4DecodeMs.toFixed(0)} ms`,
      `prep ${atlas.uploadPrepareMs.toFixed(0)} ms`,
      `upload ${atlas.uploadSubmitMs.toFixed(0)} ms`,
      `draw avg ${snapshot.renderer.avgDrawCpuMs.toFixed(2)} ms`
    ].join(" · ");
  }

  reportStatus(message) {
    this.statusCallback?.(message);
  }

  async initialize(statusCallback, { allowASTC = true } = {}) {
    this.statusCallback = statusCallback;
    if (!navigator.gpu) {
      if (isAppleMobileDevice()) {
        throw new Error("WebGPU requires iOS/iPadOS 26 or newer on Apple mobile devices.");
      }
      throw new Error("WebGPU is not available in this browser.");
    }

    const adapter = await navigator.gpu.requestAdapter();
    if (!adapter) {
      if (isAppleMobileDevice()) {
        throw new Error("WebGPU requires iOS/iPadOS 26 or newer on Apple mobile devices.");
      }
      throw new Error("No WebGPU adapter is available.");
    }

    const requiredLimits = preferredDeviceLimits(adapter.limits);
    if (allowASTC && adapter.features.has(ASTC_SLICED_3D_FEATURE)) {
      try {
        this.device = await adapter.requestDevice({
          requiredLimits, requiredFeatures: ["texture-compression-astc", ASTC_SLICED_3D_FEATURE]
        });
      } catch (error) {
        console.warn("BorgVR could not enable native 3D ASTC; using the software decoder.", error);
      }
    }
    this.device ??= await adapter.requestDevice({ requiredLimits });
    this.reportStatus(webGPULimitSummary("WebGPU limits", this.device.limits));
    console.info("BorgVR WebGPU limits", {
      adapter: limitSnapshot(adapter.limits),
      requested: requiredLimits,
      device: limitSnapshot(this.device.limits)
    });
    this.device.addEventListener("uncapturederror", (event) => {
      this.reportStatus(`WebGPU error: ${event.error.message}`);
    });
    this.brickAtlas = new BrickAtlas(this.device, (message) => {
      if (this.statusReporting) {
        this.reportStatus(message);
      }
    }, () => {
      this.requestRender();
    });
    this.brickAtlas.setProfiling(this.profilingEnabled);
    this.brickAtlas.setPersistentCacheEnabled(this.persistentBrickCacheEnabled);
    this.context = this.canvas.getContext("webgpu");
    this.format = navigator.gpu.getPreferredCanvasFormat();
    this.configureContext();

    await this.createPipeline();
    this.installInteraction();
    this.installResizeObserver();
    this.resize();
    this.requestRender();
    this.ready = true;
    this.reportStatus("WebGPU ready. Select a dataset to start rendering.");
    if (this.pendingManifest) {
      const manifest = this.pendingManifest;
      this.pendingManifest = null;
      this.setDataset(manifest);
    }
  }

  setDataset(manifest) {
    if (!this.ready) {
      this.pendingManifest = manifest;
      return;
    }

    manifest = normalizeManifestForRenderer(manifest);
    this.setTransferPreview(null);
    const physicalSize = manifest.volume.size.map(
      (value, index) => value * manifest.volume.voxelSpacing[index]
    );
    const maxSize = Math.max(...physicalSize);
    this.datasetMaximumExtentMeters = Math.max(Number.MIN_VALUE, maxSize);
    const extent = physicalSize.map((value) => value / maxSize);
    this.resetView();
    this.level0BrickCount = manifest.levels?.[0]?.brickCount ?? [1, 1, 1];
    this.level0Size = manifest.levels?.[0]?.size ?? manifest.volume?.size ?? [1, 1, 1];
    this.levelCount = Math.max(1, manifest.levels?.length ?? 1);
    this.levelZeroWorldSpaceError = 2 * VOLUME_DISPLAY_HALF_EXTENT * Math.max(
      manifest.volume.voxelSpacing?.[0] ?? 1,
      manifest.volume.voxelSpacing?.[1] ?? 1,
      manifest.volume.voxelSpacing?.[2] ?? 1
    ) / Math.max(
      Number.MIN_VALUE,
      maxSize
    );
    if ((manifest.volume?.valueType ?? "uint") !== "uint") {
      throw new Error("Signed and floating-point datasets are not yet supported by the renderer.");
    }
    const interpretation = colorInterpretation(manifest.volume?.channelInterpretation);
    this.colorMode = { independentChannels: 0, rgb: 1, rgba: 2 }[interpretation];
    if (this.colorMode === undefined || (this.colorMode !== 0 &&
        (manifest.volume.bytesPerComponent !== 1 || manifest.volume.componentCount !== (this.colorMode === 1 ? 3 : 4)))) {
      throw new Error("Invalid RGB/RGBA volume layout.");
    }
    const byteRangeMax = (2 ** (8 * (manifest.volume?.bytesPerComponent ?? 1))) - 1;
    this.dataRange = manifest.volume?.dataRange ?? [0, byteRangeMax];
    this.valueRange = manifest.volume?.valueRange ?? this.dataRange;
    this.componentRanges = manifest.volume?.componentRanges ?? [this.valueRange];
    this.componentCount = manifest.volume?.componentCount ?? 1;
    this.bytesPerComponent = manifest.volume?.bytesPerComponent ?? 1;
    if (this.componentCount < 1 || this.componentCount > 4) {
      throw new Error(`WebGPU supports one to four volume channels, not ${this.componentCount}.`);
    }
    if (this.componentCount > 1 && this.bytesPerComponent > 2) {
      throw new Error("Multi-channel volumes with more than 16 bits per channel are not supported.");
    }
    this.selectTransferFunctionChannel(
      Math.min(this.selectedTransferFunctionChannel, this.componentCount - 1),
      false
    );
    const dataRangeMax = this.dataRange[1] ?? byteRangeMax;
    this.transferBiases = [0, 1, 2, 3].map((channel) => {
      const range = this.componentRanges[channel] ?? this.valueRange;
      return dataRangeMax / Math.max(1, range?.[1] ?? dataRangeMax);
    });
    this.updateIsoValue();
    this.totalBrickCount = manifest.bricks?.length ?? this.level0BrickCount[0] * this.level0BrickCount[1] * this.level0BrickCount[2];
    this.createLevelDataBuffer(manifest);
    this.createBrickRequestBuffers(this.totalBrickCount);
    this.brickAtlas?.reset(manifest, this.activeTransferFunctions(), {
      renderMode: this.renderMode,
      isoRawValue: this.isoRawValue, alphaEpsilon: this.alphaEpsilon
    });
    this.selectVolumePipeline();
    this.frameIndex = 0;
    this.createCubeGeometry(extent);
    this.uploadSceneGeometry(++this.annotationUploadGeneration).catch((error) => {
      this.reportStatus(`Object rendering failed: ${error.message ?? String(error)}`);
    });
    this.hasScene = true;
    this.drawNow();
    this.reportStatus(
      `Rendering ${manifest.name} · normalized extent ${extent.map((value) => value.toFixed(3)).join(" x ")}`
    );
  }

  setRenderMode(modeName) {
    const mode = RENDER_MODES.get(modeName);
    if (mode === undefined || this.renderMode === mode) {
      return;
    }
    const previous = this.is2D;
    this.renderMode = mode;
    if (previous !== this.is2D && this.device) {
      this.previewTables = null;
      if (this.is2D) this.transferFunctions2D ??= Array.from({length: 4}, () => new TransferFunction2D());
      this.transferFunctions = this.is2D ? this.transferFunctions2D : this.transferFunctions1D;
      for (let channel = 0; channel < this.transferFunctions.length; channel++) {
        this.recreateTransferFunctionTexture(channel);
        this.updateTransferFunctionTexture(channel);
      }
    }
    this.reclassifyCurrentDataset();
    if (this.hasScene) this.selectVolumePipeline();
    this.drawNow();
    this.reportStatus(`Render mode: ${modeName}`);
  }

  setIsoValue(value) {
    const nextValue = clamp(value, 0, 1);
    if (Math.abs(this.normIsoValue - nextValue) < 0.000001) {
      return;
    }
    this.normIsoValue = nextValue;
    this.updateIsoValue();
    if (this.renderMode === RENDER_MODES.get("iso")) {
      this.reclassifyCurrentDataset();
    }
    this.drawNow();
  }

  updateIsoValue() {
    const dataRangeMax = Math.max(1, this.dataRange?.[1] ?? 1);
    const valueRangeMax = this.valueRange?.[1] ?? dataRangeMax;
    this.isoRawValue = this.normIsoValue * valueRangeMax;
    this.isoValue = clamp(this.isoRawValue / dataRangeMax, 0, 1);
  }

  getNormalizedIsoValue() {
    return this.normIsoValue;
  }

  get is2D() {
    return this.renderMode === RENDER_MODES.get("tf2d") || this.renderMode === RENDER_MODES.get("tf2d-lighting");
  }

  activeTransferFunctions() {
    return this.previewTables ?? this.transferFunctions.slice(0, Math.max(1, this.componentCount));
  }

  // Keep the editable tables (including their undo stacks and exports) untouched.
  setTransferPreview(region, isolated = false) {
    if (!this.is2D || (!region && !this.previewTables)) return;
    const previous = this.activeTransferFunctions();
    this.previewTables = null;
    if (region) {
      this.blankTable ??= new TransferFunction2D([]);
      this.previewTable ??= new TransferFunction2D([]);
      this.previewTables = this.activeTransferFunctions();
      if (isolated) this.previewTables.fill(this.blankTable);
      this.previewTable.preview(this.previewTables[this.selectedTransferFunctionChannel], region);
      this.previewTables[this.selectedTransferFunctionChannel] = this.previewTable;
    }
    this.activeTransferFunctions().forEach((table, i) => {
      if (table !== previous[i] || table === this.previewTable) this.updateTransferFunctionTexture(i);
    });
    this.reclassifyCurrentDataset();
    this.drawNow();
  }

  selectTransferFunctionChannel(channel, redraw = true) {
    const nextChannel = Math.min(
      Math.max(0, Math.trunc(channel)),
      Math.max(0, this.componentCount - 1)
    );
    if (this.selectedTransferFunctionChannel !== nextChannel) this.setTransferPreview(null);
    this.selectedTransferFunctionChannel = nextChannel;
    this.transferFunction = this.transferFunctions[nextChannel] ?? null;
    this.transferFunctionTexture = this.transferFunctionTextures[nextChannel] ?? null;
    if (redraw) {
      this.drawNow();
    }
  }

  getTransferFunctionChannelCount() {
    return Math.max(1, this.componentCount);
  }

  setLighting({ direction, ambientColor, diffuseColor, specularColor }) {
    this.lightDirection = normalizeVector(direction ?? this.lightDirection);
    this.ambientLightColor = sanitizeColor(ambientColor, this.ambientLightColor);
    this.diffuseLightColor = sanitizeColor(diffuseColor, this.diffuseLightColor);
    this.specularLightColor = sanitizeColor(specularColor, this.specularLightColor);
    this.drawNow();
  }

  getLighting() {
    return {
      direction: [...this.lightDirection],
      ambientColor: [...this.ambientLightColor],
      diffuseColor: [...this.diffuseLightColor],
      specularColor: [...this.specularLightColor]
    };
  }

  setTransferFunctionSmoothStep({ start, shift, channels }) {
    if (this.is2D || !this.transferFunction || !this.transferFunctionTexture) {
      return;
    }
    this.transferFunction.setSmoothStep(
      clamp(start, 0, 1),
      Math.max(0.001, shift),
      channels
    );
    this.updateTransferFunctionTexture();
    if (this.renderMode !== RENDER_MODES.get("iso")) {
      this.reclassifyCurrentDataset();
    }
    this.drawNow();
  }

  paintTransferFunction(previousPoint, point, channels) {
    if (this.is2D || !this.transferFunction || !this.transferFunctionTexture) {
      return;
    }
    this.transferFunction.paintLine(
      previousPoint.x,
      previousPoint.y,
      point.x,
      point.y,
      channels,
      1
    );
    this.finishTransferFunctionEdit();
  }

  resetTransferFunction() {
    if (!this.transferFunction || !this.transferFunctionTexture) {
      return;
    }
    this.transferFunction.reset();
    this.finishTransferFunctionEdit();
  }

  getTransferFunctionData() {
    return this.transferFunction?.data ?? new Uint8Array(0);
  }

  serializeTransferFunction(channel = this.selectedTransferFunctionChannel) {
    const transferFunction = this.transferFunctions[channel];
    if (!transferFunction) {
      return new ArrayBuffer(0);
    }
    return transferFunction.serializeNative();
  }

  loadTransferFunction(buffer, channel = this.selectedTransferFunctionChannel) {
    const transferFunction = this.transferFunctions[channel];
    if (!transferFunction || !this.device) {
      return;
    }
    transferFunction.loadNative(buffer);
    this.setTransferPreview(null);
    this.recreateTransferFunctionTexture(channel);
    this.updateTransferFunctionTexture(channel);
    if (this.renderMode !== RENDER_MODES.get("iso")) {
      this.reclassifyCurrentDataset();
    }
    this.drawNow();
  }

  finishTransferFunctionEdit() {
    this.setTransferPreview(null);
    this.updateTransferFunctionTexture();
    if (this.renderMode !== RENDER_MODES.get("iso")) {
      this.reclassifyCurrentDataset();
    }
    this.drawNow();
  }

  setClipBound(axis, bound, value) {
    if (axis < 0 || axis > 2) {
      return;
    }
    const clampedValue = clamp(value, 0, 1);
    if (bound === "min") {
      this.clipMin[axis] = Math.min(clampedValue, this.clipMax[axis] - 0.001);
    } else if (bound === "max") {
      this.clipMax[axis] = Math.max(clampedValue, this.clipMin[axis] + 0.001);
    }
    this.drawNow();
  }

  resetClipping() {
    this.clipMin = [0, 0, 0];
    this.clipMax = [1, 1, 1];
    this.drawNow();
  }

  reclassifyCurrentDataset() {
    if (!this.hasScene || !this.brickAtlas?.manifest) {
      return;
    }
    this.brickAtlas.reclassify(this.activeTransferFunctions(), {
      renderMode: this.renderMode,
      isoRawValue: this.isoRawValue, alphaEpsilon: this.alphaEpsilon
    });
  }

  resetView() {
    this.orientation = normalizeQuaternion(multiplyQuaternions(
      quaternionFromAxisAngle([1, 0, 0], -0.35),
      quaternionFromAxisAngle([0, 1, 0], 0.65)
    ));
    this.panX = 0;
    this.panY = 0;
    this.distance = 3.2;
  }

  resize() {
    const rect = this.canvas.getBoundingClientRect();
    const scale = renderPixelRatio();
    const width = Math.max(1, Math.round(rect.width * scale));
    const height = Math.max(1, Math.round(rect.height * scale));
    if (
      this.canvas.width !== width ||
      this.canvas.height !== height ||
      this.depthWidth !== width ||
      this.depthHeight !== height ||
      !this.depthTexture ||
      !this.markerDepthTexture
    ) {
      this.canvas.width = width;
      this.canvas.height = height;
      this.configureContext();
      this.depthTexture?.destroy();
      this.markerDepthTexture?.destroy();
      this.depthTexture = this.device?.createTexture({
        size: [width, height],
        format: "depth24plus",
        usage: GPUTextureUsage.RENDER_ATTACHMENT
      }) ?? null;
      this.markerDepthTexture = this.device?.createTexture({
        size: [width, height],
        format: "depth32float",
        usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.TEXTURE_BINDING
      }) ?? null;
      this.depthWidth = this.depthTexture ? width : 0;
      this.depthHeight = this.depthTexture ? height : 0;
      this.rebuildBindGroup();
      this.reportStatus(this.hasScene
        ? `Rendering resized canvas · ${width} x ${height}`
        : `WebGPU canvas ready · ${width} x ${height}`);
    }
  }

  recreateTransferFunctionTexture(channel = this.selectedTransferFunctionChannel) {
    if (!this.device) {
      return;
    }
    const transferFunction = this.transferFunctions[channel];
    if (!transferFunction) {
      return;
    }
    this.transferFunctionTextures[channel]?.destroy();
    this.transferFunctionTextures[channel] = this.device.createTexture({
      size: [transferFunction.width, transferFunction.height ?? 1, 1],
      format: "rgba8unorm",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST
    });
    this.selectTransferFunctionChannel(this.selectedTransferFunctionChannel, false);
    this.rebuildBindGroup();
  }

  configureContext() {
    if (!this.context || !this.device || !this.format) {
      return;
    }
    this.context.configure({
      device: this.device,
      format: this.format,
      usage: GPUTextureUsage.RENDER_ATTACHMENT,
      alphaMode: "opaque"
    });
  }

  async createPipeline() {
    this.activeVolumeVariant = null;
    this.volumeVariants.clear();
    const shaderModule = this.device.createShaderModule({
      label: "BorgVR WebGPU volume shader",
      code: shaderSource
    });
    const compilationInfo = await shaderModule.getCompilationInfo();
    const shaderMessages = compilationInfo.messages.map((message) => {
      const location = message.lineNum ? `${message.lineNum}:${message.linePos}` : "unknown";
      return `${message.type.toUpperCase()} ${location} ${message.message}`;
    });
    if (shaderMessages.length > 0) {
      this.reportStatus(shaderMessages.join("\n"));
    }
    const shaderErrors = compilationInfo.messages.filter((message) => message.type === "error");
    if (shaderErrors.length > 0) {
      throw new Error(`Shader compilation failed:\n${shaderMessages.join("\n")}`);
    }
    this.createTextureResources();
    this.uniformBuffer = this.device.createBuffer({
      size: UNIFORM_BUFFER_BYTE_LENGTH,
      usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST
    });
    this.probeResult = this.device.createBuffer({
      size: 8,
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC | GPUBufferUsage.COPY_DST
    });

    this.volumePipelineDescriptor = {
      layout: "auto",
      vertex: {
        module: shaderModule,
        entryPoint: "vertexMain",
        buffers: [{
          arrayStride: 24,
          attributes: [
            { shaderLocation: 0, offset: 0, format: "float32x3" },
            { shaderLocation: 1, offset: 12, format: "float32x3" }
          ]
        }]
      },
      fragment: {
        module: shaderModule,
        entryPoint: "fragmentMain",
        targets: [{
          format: this.format,
          blend: {
            color: {
              operation: "add",
              srcFactor: "one",
              dstFactor: "one-minus-src-alpha"
            },
            alpha: {
              operation: "add",
              srcFactor: "one",
              dstFactor: "one-minus-src-alpha"
            }
          }
        }]
      },
      primitive: {
        topology: "triangle-list",
        cullMode: "front"
      },
      depthStencil: {
        depthWriteEnabled: true,
        depthCompare: "less",
        format: "depth24plus"
      }
    };
    this.genericVolumePipeline = await this.device.createRenderPipelineAsync(this.volumePipelineDescriptor);
    this.pipeline = this.genericVolumePipeline;

    await this.createMarkerPipeline();
    await this.createSceneMeshPipeline();

    this.createBrickRequestBuffers(this.totalBrickCount);
  }

  selectVolumePipeline() {
    const atlas = this.brickAtlas;
    const constants = {
      specialized: 1,
      blendLOD: Number(this.blendLOD),
      atlasAxisCount: atlas.atlasBricksPerAxis,
      brickSide: atlas.brickSize,
      brickOverlap: atlas.manifest.bricking.overlap ?? 0,
      atlasSide: atlas.textureSize,
      channelCount: this.componentCount,
      channelBytes: this.bytesPerComponent,
      volumeColorMode: this.colorMode,
      volumeRenderMode: this.colorMode ? 0 : this.renderMode,
      cellDivisions: atlas.subbrickCache?.divisions ?? 1,
      maskStride: atlas.subbrickCache?.maskStride ?? 1
    };
    const key = JSON.stringify(constants);
    let variant = this.volumeVariants.get(key);
    if (variant) {
      this.volumeVariants.delete(key); // Refresh recency, including pending compilations.
    } else {
      if (this.volumeVariants.size >= MAX_VOLUME_PIPELINES) {
        this.volumeVariants.delete(this.volumeVariants.keys().next().value);
      }
      variant = { constants, pipeline: null };
      variant.ready = this.compileVolumeVariant(variant);
    }
    this.volumeVariants.set(key, variant);
    this.activeVolumeVariant = variant;
    this.pipeline = variant.pipeline ?? this.genericVolumePipeline;
    // Auto layouts are pipeline-specific; a cache hit may also refer to a new atlas.
    this.rebuildBindGroup();
  }

  async compileVolumeVariant(variant) {
    const descriptor = this.volumePipelineDescriptor;
    try {
      variant.pipeline = await this.device.createRenderPipelineAsync({
        ...descriptor,
        fragment: { ...descriptor.fragment, constants: variant.constants }
      });
    } catch (error) {
      console.warn("WebGPU volume specialization failed; using generic pipeline.", error);
      return;
    }
    if (this.activeVolumeVariant !== variant) return;
    this.pipeline = variant.pipeline;
    this.rebuildBindGroup();
    this.requestRender();
  }

  async createMarkerPipeline() {
    const shaderModule = this.device.createShaderModule({
      label: "BorgVR WebGPU marker shader",
      code: markerShaderSource
    });
    const compilationInfo = await shaderModule.getCompilationInfo();
    const shaderErrors = compilationInfo.messages.filter((message) => message.type === "error");
    if (shaderErrors.length > 0) {
      throw new Error(`Marker shader compilation failed:\n${shaderErrors.map((message) => message.message).join("\n")}`);
    }

    this.markerUniformBuffer = this.device.createBuffer({
      size: MARKER_UNIFORM_BUFFER_BYTE_LENGTH,
      usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST
    });
    this.markerPipeline = await this.device.createRenderPipelineAsync({
      layout: "auto",
      vertex: {
        module: shaderModule,
        entryPoint: "markerVertexMain",
        buffers: [
          {
            arrayStride: 24,
            attributes: [
              { shaderLocation: 0, offset: 0, format: "float32x3" },
              { shaderLocation: 1, offset: 12, format: "float32x3" }
            ]
          },
          {
            arrayStride: MARKER_INSTANCE_STRIDE,
            stepMode: "instance",
            attributes: [
              { shaderLocation: 2, offset: 0, format: "float32x4" },
              { shaderLocation: 3, offset: 16, format: "float32x4" }
            ]
          }
        ]
      },
      fragment: {
        module: shaderModule,
        entryPoint: "markerFragmentMain",
        targets: [{ format: this.format }]
      },
      primitive: {
        topology: "triangle-list",
        cullMode: "back"
      },
      depthStencil: {
        depthWriteEnabled: true,
        depthCompare: "less",
        format: "depth32float"
      }
    });
    this.markerBindGroup = this.device.createBindGroup({
      layout: this.markerPipeline.getBindGroupLayout(0),
      entries: [{ binding: 0, resource: { buffer: this.markerUniformBuffer } }]
    });
    this.createMarkerGeometry();
    this.uploadMarkerInstances();
  }

  async createSceneMeshPipeline() {
    const shaderModule = this.device.createShaderModule({
      label: "BorgVR WebGPU object shader",
      code: sceneMeshShaderSource
    });
    const compilationInfo = await shaderModule.getCompilationInfo();
    const shaderErrors = compilationInfo.messages.filter((message) => message.type === "error");
    if (shaderErrors.length > 0) {
      throw new Error(`Object shader compilation failed:\n${shaderErrors.map((message) => message.message).join("\n")}`);
    }
    this.sceneMeshPipeline = await this.device.createRenderPipelineAsync({
      layout: "auto",
      vertex: {
        module: shaderModule,
        entryPoint: "meshVertexMain",
        buffers: [
          {
            arrayStride: MESH_VERTEX_STRIDE,
            attributes: [
              { shaderLocation: 0, offset: 0, format: "float32x3" },
              { shaderLocation: 1, offset: 12, format: "float32x3" },
              { shaderLocation: 2, offset: 24, format: "float32x2" },
              { shaderLocation: 3, offset: 32, format: "float32x3" }
            ]
          },
          {
            arrayStride: MESH_INSTANCE_STRIDE,
            stepMode: "instance",
            attributes: [
              { shaderLocation: 4, offset: 0, format: "float32x4" },
              { shaderLocation: 5, offset: 16, format: "float32x4" },
              { shaderLocation: 6, offset: 32, format: "float32x4" },
              { shaderLocation: 7, offset: 48, format: "float32x4" },
              { shaderLocation: 8, offset: 64, format: "float32x4" },
              { shaderLocation: 9, offset: 80, format: "float32x4" },
              { shaderLocation: 10, offset: 96, format: "float32x4" }
            ]
          }
        ]
      },
      fragment: {
        module: shaderModule,
        entryPoint: "meshFragmentMain",
        targets: [{
          format: this.format,
          blend: {
            color: { operation: "add", srcFactor: "src-alpha", dstFactor: "one-minus-src-alpha" },
            alpha: { operation: "add", srcFactor: "one", dstFactor: "one-minus-src-alpha" }
          }
        }]
      },
      primitive: { topology: "triangle-list", cullMode: "none" },
      depthStencil: {
        depthWriteEnabled: true,
        depthCompare: "less",
        format: "depth32float"
      }
    });
    this.meshSampler = this.device.createSampler({
      addressModeU: "repeat",
      addressModeV: "repeat",
      magFilter: "linear",
      minFilter: "linear",
      mipmapFilter: "linear"
    });
    this.whiteMeshTexture = this.device.createTexture({
      size: [1, 1],
      format: "rgba8unorm",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST
    });
    this.device.queue.writeTexture(
      { texture: this.whiteMeshTexture },
      new Uint8Array([255, 255, 255, 255]),
      { bytesPerRow: 4 },
      [1, 1]
    );
    this.meshGlobalBindGroup = this.device.createBindGroup({
      layout: this.sceneMeshPipeline.getBindGroupLayout(0),
      entries: [{ binding: 0, resource: { buffer: this.markerUniformBuffer } }]
    });
    await this.uploadSceneGeometry(++this.annotationUploadGeneration);
  }

  createTextureResources() {
    this.transferFunctions1D = Array.from(
      { length: 4 },
      () => createDefaultTransferFunction()
    );
    this.transferFunctions = this.is2D ? this.transferFunctions2D : this.transferFunctions1D;
    this.transferFunctionTextures = Array(4).fill(null);
    this.selectTransferFunctionChannel(0, false);
    this.transferFunctionSampler = this.device.createSampler({
      addressModeU: "clamp-to-edge",
      addressModeV: "clamp-to-edge",
      magFilter: "linear",
      minFilter: "linear"
    });
    this.volumeSampler = this.device.createSampler({
      addressModeU: "clamp-to-edge",
      addressModeV: "clamp-to-edge",
      addressModeW: "clamp-to-edge",
      magFilter: "linear",
      minFilter: "linear"
    });
    this.fallbackVolumeTexture = this.device.createTexture({
      size: [1, 1, 1],
      dimension: "3d",
      format: "rgba8unorm",
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST
    });
    this.fallbackBrickMetaBuffer = this.device.createBuffer({
      size: Uint32Array.BYTES_PER_ELEMENT,
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST
    });
    this.device.queue.writeBuffer(this.fallbackBrickMetaBuffer, 0, new Uint32Array([0]));
    this.fallbackLevelDataBuffer = this.device.createBuffer({
      size: LEVEL_DATA_STRIDE,
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST
    });
    this.device.queue.writeBuffer(this.fallbackLevelDataBuffer, 0, createLevelDataArrayBuffer({
      volumeSize: [1, 1, 1],
      brickSize: 1,
      overlap: 0,
      levels: [{ level: 0, brickCount: [1, 1, 1], firstBrick: 0, size: [1, 1, 1] }]
    }));
    for (let channel = 0; channel < this.transferFunctions.length; channel += 1) {
      this.recreateTransferFunctionTexture(channel);
      this.updateTransferFunctionTexture(channel);
    }
  }

  updateTransferFunctionTexture(channel = this.selectedTransferFunctionChannel) {
    const transferFunction = this.previewTables?.[channel] ?? this.transferFunctions[channel];
    const transferFunctionTexture = this.transferFunctionTextures[channel];
    if (!transferFunction || !transferFunctionTexture) {
      return;
    }
    this.device.queue.writeTexture(
      { texture: transferFunctionTexture },
      transferFunction.data,
      { bytesPerRow: transferFunction.width * 4, rowsPerImage: transferFunction.height ?? 1 },
      [transferFunction.width, transferFunction.height ?? 1, 1]
    );
  }

  createLevelDataBuffer(manifest) {
    if (!this.device) {
      return;
    }

    this.levelDataBuffer?.destroy();
    const bufferData = createLevelDataArrayBuffer({
      volumeSize: manifest.volume?.size ?? [1, 1, 1],
      brickSize: manifest.bricking?.brickSize ?? 1,
      overlap: manifest.bricking?.overlap ?? 0,
      levels: manifest.levels ?? []
    });
    this.levelDataBuffer = this.device.createBuffer({
      size: bufferData.byteLength,
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST
    });
    this.device.queue.writeBuffer(this.levelDataBuffer, 0, bufferData);
  }

  createBrickRequestBuffers(totalBrickCount) {
    if (!this.device || !this.pipeline) {
      return;
    }

    const bitsetWordCount = Math.max(1, Math.ceil(Math.max(1, totalBrickCount) / 32));
    const maxStorageBufferBindingSize = this.device.limits.maxStorageBufferBindingSize ?? this.device.limits.maxBufferSize;
    const maxListCapacityByLimit = Math.max(1, Math.floor(maxStorageBufferBindingSize / Uint32Array.BYTES_PER_ELEMENT) - 1);
    const listCapacity = Math.max(1, Math.min(MAX_BRICK_REQUEST_LIST_IDS, Math.max(1, totalBrickCount), maxListCapacityByLimit));
    const bitsetByteLength = bitsetWordCount * Uint32Array.BYTES_PER_ELEMENT;
    const listByteLength = (listCapacity + 1) * Uint32Array.BYTES_PER_ELEMENT;
    if (bitsetByteLength > maxStorageBufferBindingSize) {
      throw new Error(`Brick request bitset needs ${formatMiB(bitsetByteLength)}, but WebGPU only allows ${formatMiB(maxStorageBufferBindingSize)} storage-buffer bindings.`);
    }
    if (listCapacity < Math.min(MAX_BRICK_REQUEST_LIST_IDS, Math.max(1, totalBrickCount))) {
      this.reportStatus(`Brick request readback list capped at ${listCapacity} entries by WebGPU storage-buffer limit ${formatMiB(maxStorageBufferBindingSize)}.`);
    }

    this.brickRequestBitsetBuffer?.destroy();
    this.brickRequestListBuffer?.destroy();
    this.brickRequestReadbackBuffer?.destroy();

    this.brickRequestBitsetBuffer = this.device.createBuffer({
      size: bitsetByteLength,
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST
    });
    this.brickRequestListBuffer = this.device.createBuffer({
      size: listByteLength,
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_SRC | GPUBufferUsage.COPY_DST
    });
    this.brickRequestReadbackBuffer = this.device.createBuffer({
      size: listByteLength,
      usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST
    });
    this.brickRequestBitsetClearData = new Uint32Array(bitsetWordCount);
    this.brickRequestListClearData = new Uint32Array(listCapacity + 1);
    this.brickRequestBitsetWordCount = bitsetWordCount;
    this.brickRequestListCapacity = listCapacity;
    this.brickRequestListByteLength = listByteLength;
    this.brickRequestReadbackInFlight = false;

    this.rebuildBindGroup();
  }

  rebuildBindGroup() {
    if (!this.device ||
        !this.pipeline ||
        !this.uniformBuffer ||
        !this.brickRequestBitsetBuffer ||
        !this.brickRequestListBuffer ||
        this.transferFunctionTextures.length < 4 ||
        this.transferFunctionTextures.some((texture) => !texture) ||
        !this.transferFunctionSampler ||
        !this.volumeSampler ||
        !this.fallbackVolumeTexture ||
        !this.fallbackBrickMetaBuffer ||
        !this.fallbackLevelDataBuffer ||
        !this.markerDepthTexture) {
      return;
    }

    const volumeTexture = this.brickAtlas?.texture ?? this.fallbackVolumeTexture;
    const secondaryVolumeTexture = this.brickAtlas?.secondaryTexture ?? this.fallbackVolumeTexture;
    const brickMetaBuffer = this.brickAtlas?.brickMetaBuffer ?? this.fallbackBrickMetaBuffer;
    const levelDataBuffer = this.levelDataBuffer ?? this.fallbackLevelDataBuffer;
    this.bindGroup = this.device.createBindGroup({
      layout: this.pipeline.getBindGroupLayout(0),
      entries: [
        { binding: 0, resource: { buffer: this.uniformBuffer } },
        { binding: 1, resource: { buffer: this.brickRequestBitsetBuffer } },
        { binding: 2, resource: { buffer: this.brickRequestListBuffer } },
        { binding: 3, resource: volumeTexture.createView() },
        { binding: 4, resource: this.volumeSampler },
        { binding: 5, resource: this.transferFunctionTextures[0].createView() },
        { binding: 6, resource: this.transferFunctionSampler },
        { binding: 7, resource: { buffer: brickMetaBuffer } },
        { binding: 8, resource: { buffer: levelDataBuffer } },
        { binding: 9, resource: this.markerDepthTexture.createView() },
        { binding: 10, resource: this.transferFunctionTextures[1].createView() },
        { binding: 11, resource: this.transferFunctionTextures[2].createView() },
        { binding: 12, resource: this.transferFunctionTextures[3].createView() },
        { binding: 13, resource: secondaryVolumeTexture.createView() },
        { binding: 14, resource: { buffer: this.brickAtlas?.subbrickCache?.masks ?? this.fallbackBrickMetaBuffer } },
        { binding: 15, resource: { buffer: this.probeResult } }
      ]
    });
  }

  createCubeGeometry(extent) {
    const [sx, sy, sz] = extent.map((value) => value * VOLUME_DISPLAY_HALF_EXTENT);
    this.volumeHalfExtent = [sx, sy, sz];
    const x0 = -sx;
    const x1 = sx;
    const y0 = -sy;
    const y1 = sy;
    const z0 = -sz;
    const z1 = sz;
    const vertexData = new Float32Array([
      x0, y0, z0, 0, 0, 0,
      x1, y0, z0, 1, 0, 0,
      x1, y1, z0, 1, 1, 0,
      x0, y1, z0, 0, 1, 0,
      x0, y0, z1, 0, 0, 1,
      x1, y0, z1, 1, 0, 1,
      x1, y1, z1, 1, 1, 1,
      x0, y1, z1, 0, 1, 1
    ]);

    const indexData = new Uint16Array([
      0, 2, 1, 0, 3, 2,
      4, 5, 6, 4, 6, 7,
      0, 1, 5, 0, 5, 4,
      3, 6, 2, 3, 7, 6,
      1, 2, 6, 1, 6, 5,
      0, 4, 7, 0, 7, 3
    ]);

    this.vertexBuffer?.destroy();
    this.indexBuffer?.destroy();
    this.vertexBuffer = this.device.createBuffer({
      size: vertexData.byteLength,
      usage: GPUBufferUsage.VERTEX | GPUBufferUsage.COPY_DST
    });
    this.indexBuffer = this.device.createBuffer({
      size: indexData.byteLength,
      usage: GPUBufferUsage.INDEX | GPUBufferUsage.COPY_DST
    });
    this.device.queue.writeBuffer(this.vertexBuffer, 0, vertexData);
    this.device.queue.writeBuffer(this.indexBuffer, 0, indexData);
    this.indexCount = indexData.length;
    this.uploadMarkerInstances();
  }

  createMarkerGeometry() {
    if (!this.device) {
      return;
    }
    const latitudeSegments = 20;
    const longitudeSegments = 32;
    const vertices = [];
    const indices = [];
    for (let latitude = 0; latitude <= latitudeSegments; latitude += 1) {
      const theta = latitude * Math.PI / latitudeSegments;
      const radial = Math.sin(theta);
      const y = Math.cos(theta);
      for (let longitude = 0; longitude <= longitudeSegments; longitude += 1) {
        const phi = longitude * 2 * Math.PI / longitudeSegments;
        const x = radial * Math.cos(phi);
        const z = radial * Math.sin(phi);
        vertices.push(x, y, z, x, y, z);
      }
    }
    const rowLength = longitudeSegments + 1;
    for (let latitude = 0; latitude < latitudeSegments; latitude += 1) {
      for (let longitude = 0; longitude < longitudeSegments; longitude += 1) {
        const topLeft = latitude * rowLength + longitude;
        const bottomLeft = topLeft + rowLength;
        indices.push(topLeft, topLeft + 1, bottomLeft);
        indices.push(bottomLeft, topLeft + 1, bottomLeft + 1);
      }
    }

    const vertexData = new Float32Array(vertices);
    const indexData = new Uint16Array(indices);
    this.markerVertexBuffer?.destroy();
    this.markerIndexBuffer?.destroy();
    this.markerVertexBuffer = this.device.createBuffer({
      size: vertexData.byteLength,
      usage: GPUBufferUsage.VERTEX | GPUBufferUsage.COPY_DST
    });
    this.markerIndexBuffer = this.device.createBuffer({
      size: indexData.byteLength,
      usage: GPUBufferUsage.INDEX | GPUBufferUsage.COPY_DST
    });
    this.device.queue.writeBuffer(this.markerVertexBuffer, 0, vertexData);
    this.device.queue.writeBuffer(this.markerIndexBuffer, 0, indexData);
    this.markerIndexCount = indexData.length;
  }

  uploadMarkerInstances() {
    if (!this.device) {
      return;
    }
    const measurementMarkers = [];
    for (const measurement of this.measurements) {
      for (const point of measurement.points ?? []) {
        measurementMarkers.push({
          type: "sphere",
          color: measurement.color,
          points: [{ position: point.position, radius: 0.005 }]
        });
      }
      for (const edge of measurement.edges ?? []) {
        measurementMarkers.push({
          type: "stroke",
          color: measurement.color,
          points: [
            { position: edge.start, radius: 0.0015 },
            { position: edge.end, radius: 0.0015 }
          ]
        });
      }
    }
    const geometry = buildMarkerRenderGeometry(
      [...this.markers, ...measurementMarkers],
      this.volumeHalfExtent
    );
    const instances = [
      ...geometry.sphereInstances,
      ...geometry.tubeDraws.map((tube) => ({
        centerRadius: [0, 0, 0, 1],
        color: tube.color
      }))
    ];
    const instanceData = new Float32Array(instances.length * 8);
    instances.forEach((instance, index) => {
      const offset = index * 8;
      instanceData.set(instance.centerRadius, offset);
      instanceData.set(instance.color, offset + 4);
    });

    this.markerInstanceBuffer?.destroy();
    this.markerInstanceBuffer = this.device.createBuffer({
      size: Math.max(MARKER_INSTANCE_STRIDE, instanceData.byteLength),
      usage: GPUBufferUsage.VERTEX | GPUBufferUsage.COPY_DST
    });
    if (instanceData.byteLength > 0) {
      this.device.queue.writeBuffer(this.markerInstanceBuffer, 0, instanceData);
    }
    this.markerSphereInstanceCount = geometry.sphereInstances.length;
    this.markerInstanceCount = instances.length;
    this.markerTubeDraws = geometry.tubeDraws.map((tube, index) => ({
      firstIndex: tube.firstIndex,
      indexCount: tube.indexCount,
      instanceIndex: this.markerSphereInstanceCount + index
    }));

    this.markerTubeVertexBuffer?.destroy();
    this.markerTubeIndexBuffer?.destroy();
    this.markerTubeVertexBuffer = null;
    this.markerTubeIndexBuffer = null;
    if (geometry.tubeVertices.byteLength > 0 && geometry.tubeIndices.byteLength > 0) {
      this.markerTubeVertexBuffer = this.device.createBuffer({
        size: geometry.tubeVertices.byteLength,
        usage: GPUBufferUsage.VERTEX | GPUBufferUsage.COPY_DST
      });
      this.markerTubeIndexBuffer = this.device.createBuffer({
        size: geometry.tubeIndices.byteLength,
        usage: GPUBufferUsage.INDEX | GPUBufferUsage.COPY_DST
      });
      this.device.queue.writeBuffer(this.markerTubeVertexBuffer, 0, geometry.tubeVertices);
      this.device.queue.writeBuffer(this.markerTubeIndexBuffer, 0, geometry.tubeIndices);
    }
  }

  async uploadSceneGeometry(generation) {
    if (!this.device || !this.sceneMeshPipeline || !this.meshGlobalBindGroup || !this.whiteMeshTexture) {
      return;
    }

    for (const draw of this.meshDraws) {
      draw.instanceBuffer?.destroy();
    }
    this.meshDraws = [];
    for (const resource of this.measurementSurfaceResources) {
      destroyMeshGPUResource(resource);
    }
    this.measurementSurfaceResources = [];

    const groupedInstances = new Map();
    for (const instance of this.meshInstances) {
      if (!instance.visible) continue;
      const assetID = instance.assetID.toLowerCase();
      if (!this.meshAssets.has(assetID)) continue;
      const group = groupedInstances.get(assetID) ?? [];
      group.push(instance);
      groupedInstances.set(assetID, group);
    }

    for (const [assetID, instances] of groupedInstances) {
      const asset = this.meshAssets.get(assetID);
      const resource = await this.meshGPUResource(asset);
      if (generation !== this.annotationUploadGeneration) return;
      const instanceData = createMeshInstanceData(instances, this.datasetMaximumExtentMeters);
      const instanceBuffer = this.device.createBuffer({
        size: Math.max(MESH_INSTANCE_STRIDE, instanceData.byteLength),
        usage: GPUBufferUsage.VERTEX | GPUBufferUsage.COPY_DST
      });
      this.device.queue.writeBuffer(instanceBuffer, 0, instanceData);
      this.meshDraws.push({ resource, instanceBuffer, instanceCount: instances.length });
    }

    const surfaceAssets = createMeasurementSurfaceAssets(this.measurements, this.volumeHalfExtent);
    for (const asset of surfaceAssets) {
      const resource = await this.createMeshGPUResource(asset, asset.alpha);
      if (generation !== this.annotationUploadGeneration) {
        destroyMeshGPUResource(resource);
        return;
      }
      this.measurementSurfaceResources.push(resource);
      const instanceData = identityMeshInstanceData();
      const instanceBuffer = this.device.createBuffer({
        size: MESH_INSTANCE_STRIDE,
        usage: GPUBufferUsage.VERTEX | GPUBufferUsage.COPY_DST
      });
      this.device.queue.writeBuffer(instanceBuffer, 0, instanceData);
      this.meshDraws.push({ resource, instanceBuffer, instanceCount: 1, measurementSurface: true });
    }
    this.drawNow();
  }

  async meshGPUResource(asset) {
    const key = asset.id.toLowerCase();
    const existing = this.meshGPUResources.get(key);
    if (existing?.sourceAsset === asset) {
      return existing;
    }
    if (existing) {
      destroyMeshGPUResource(existing);
      this.meshGPUResources.delete(key);
    }
    const resource = await this.createMeshGPUResource(asset, 1);
    resource.sourceAsset = asset;
    this.meshGPUResources.set(key, resource);
    return resource;
  }

  async createMeshGPUResource(asset, alpha) {
    const vertexBuffer = this.device.createBuffer({
      size: Math.max(MESH_VERTEX_STRIDE, asset.vertices.byteLength),
      usage: GPUBufferUsage.VERTEX | GPUBufferUsage.COPY_DST
    });
    const indexBuffer = this.device.createBuffer({
      size: Math.max(4, asset.indices.byteLength),
      usage: GPUBufferUsage.INDEX | GPUBufferUsage.COPY_DST
    });
    this.device.queue.writeBuffer(vertexBuffer, 0, asset.vertices);
    this.device.queue.writeBuffer(indexBuffer, 0, asset.indices);

    let texture = this.whiteMeshTexture;
    let ownsTexture = false;
    if (asset.textureEncoding && asset.textureData?.byteLength > 0) {
      const mimeType = asset.textureEncoding === 1 ? "image/png" : "image/jpeg";
      const bitmap = await createImageBitmap(new Blob([asset.textureData], { type: mimeType }));
      texture = this.device.createTexture({
        size: [bitmap.width, bitmap.height],
        format: "rgba8unorm",
        usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST | GPUTextureUsage.RENDER_ATTACHMENT
      });
      this.device.queue.copyExternalImageToTexture(
        { source: bitmap, flipY: true },
        { texture },
        [bitmap.width, bitmap.height]
      );
      bitmap.close();
      ownsTexture = true;
    }
    const materialBuffer = this.device.createBuffer({
      size: 16,
      usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST
    });
    this.device.queue.writeBuffer(
      materialBuffer,
      0,
      new Float32Array([...(asset.baseColor ?? [1, 1, 1]), alpha])
    );
    const materialBindGroup = this.device.createBindGroup({
      layout: this.sceneMeshPipeline.getBindGroupLayout(1),
      entries: [
        { binding: 0, resource: texture.createView() },
        { binding: 1, resource: this.meshSampler },
        { binding: 2, resource: { buffer: materialBuffer } }
      ]
    });
    return {
      vertexBuffer,
      indexBuffer,
      indexCount: asset.indices.length,
      texture,
      ownsTexture,
      materialBuffer,
      materialBindGroup
    };
  }

  installInteraction() {
    this.canvas.addEventListener("pointerdown", (event) => {
      event.preventDefault();
      this.canvas.setPointerCapture(event.pointerId);
      this.activePointers.set(event.pointerId, {
        x: event.clientX,
        y: event.clientY
      });
      if (this.activePointers.size >= 2) {
        this.beginPinchGesture();
        return;
      }
      this.lastPointer = {
        x: event.clientX,
        y: event.clientY,
        mode: event.shiftKey || event.button === 2 ? "pan" : "rotate"
      };
      if (this.lastPointer.mode === "rotate") {
        this.dragStartVector = this.projectPointerToArcball(event.clientX, event.clientY);
        this.dragStartOrientation = this.orientation;
      }
    });

    this.canvas.addEventListener("pointermove", (event) => {
      if (this.activePointers.has(event.pointerId)) {
        this.activePointers.set(event.pointerId, {
          x: event.clientX,
          y: event.clientY
        });
      }
      if (this.pinchGesture && this.activePointers.size >= 2) {
        event.preventDefault();
        this.updatePinchGesture();
        this.requestRender();
        return;
      }
      if (!this.lastPointer) {
        return;
      }
      event.preventDefault();
      const dx = event.clientX - this.lastPointer.x;
      const dy = event.clientY - this.lastPointer.y;
      this.lastPointer.x = event.clientX;
      this.lastPointer.y = event.clientY;

      if (this.lastPointer.mode === "pan") {
        this.panX += dx * 0.003;
        this.panY -= dy * 0.003;
      } else {
        this.applyArcballRotation(event.clientX, event.clientY);
      }
      this.requestRender();
    });

    this.canvas.addEventListener("pointerup", (event) => {
      this.endPointerInteraction(event.pointerId);
    });
    this.canvas.addEventListener("pointercancel", (event) => {
      this.endPointerInteraction(event.pointerId);
    });
    this.canvas.addEventListener("lostpointercapture", (event) => {
      this.endPointerInteraction(event.pointerId);
    });
    this.canvas.addEventListener("contextmenu", (event) => event.preventDefault());
    this.canvas.addEventListener("wheel", (event) => {
      event.preventDefault();
      this.distance *= Math.exp(event.deltaY * 0.001);
      this.distance = Math.max(0.2, Math.min(500.0, this.distance));
      this.requestRender();
    }, { passive: false });
  }

  beginPinchGesture() {
    const points = Array.from(this.activePointers.values()).slice(0, 2);
    if (points.length < 2) {
      return;
    }
    const center = midpoint(points[0], points[1]);
    this.pinchGesture = {
      distance: Math.max(1, pointDistance(points[0], points[1])),
      centerX: center.x,
      centerY: center.y,
      viewDistance: this.distance
    };
    this.lastPointer = null;
    this.dragStartVector = null;
    this.dragStartOrientation = null;
  }

  updatePinchGesture() {
    const points = Array.from(this.activePointers.values()).slice(0, 2);
    if (points.length < 2 || !this.pinchGesture) {
      return;
    }
    const center = midpoint(points[0], points[1]);
    const nextDistance = Math.max(1, pointDistance(points[0], points[1]));
    const scale = this.pinchGesture.distance / nextDistance;
    const dx = center.x - this.pinchGesture.centerX;
    const dy = center.y - this.pinchGesture.centerY;
    this.distance = clamp(this.pinchGesture.viewDistance * scale, 0.2, 500.0);
    this.panX += dx * 0.003;
    this.panY -= dy * 0.003;
    this.pinchGesture.distance = nextDistance;
    this.pinchGesture.centerX = center.x;
    this.pinchGesture.centerY = center.y;
    this.pinchGesture.viewDistance = this.distance;
  }

  endPointerInteraction(pointerId) {
    this.activePointers.delete(pointerId);
    if (this.activePointers.size >= 2) {
      this.beginPinchGesture();
      return;
    }
    this.pinchGesture = null;
    this.lastPointer = null;
    this.dragStartVector = null;
    this.dragStartOrientation = null;
  }

  installResizeObserver() {
    window.addEventListener("resize", () => this.requestRender());
    if (typeof ResizeObserver === "undefined") {
      return;
    }
    this.resizeObserver?.disconnect();
    this.resizeObserver = new ResizeObserver(() => {
      this.requestRender();
    });
    this.resizeObserver.observe(this.canvas);
  }

  requestRender() {
    this.needsRender = true;
    if (this.animationFrame !== 0) {
      return;
    }
    this.animationFrame = requestAnimationFrame(() => {
      this.animationFrame = 0;
      if (!this.needsRender) {
        return;
      }
      this.needsRender = false;
      this.resize();
      this.draw();
    });
  }

  drawNow() {
    this.requestRender();
  }

  async pickTransferPoint(x, y) {
    if (!this.is2D || this.colorMode || !this.hasScene || !(x >= 0 && x < 1 && y >= 0 && y < 1)) return null;
    this.resize();
    const readback = this.device.createBuffer({ size: 8, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
    try {
      this.device.queue.writeBuffer(this.probeResult, 0, new Float32Array([-1, -1]));
      if (!this.draw({ x: Math.floor(x * this.canvas.width), y: Math.floor(y * this.canvas.height), readback })) {
        return null;
      }
      await readback.mapAsync(GPUMapMode.READ);
      const [value, gradient] = new Float32Array(readback.getMappedRange());
      return value < 0 ? null : [value, gradient];
    } finally {
      readback.destroy();
    }
  }

  draw(probe = null) {
    const drawStart = performance.now();
    if (!this.device ||
        !this.depthTexture ||
        !this.markerDepthTexture ||
        !this.markerPipeline ||
        !this.markerBindGroup ||
        !this.bindGroup ||
        !this.brickRequestBitsetBuffer ||
        !this.brickRequestListBuffer ||
        !this.brickRequestReadbackBuffer) {
      return;
    }

    this.brickAtlas?.beginFrame(this.frameIndex);
    this.device.queue.writeBuffer(this.brickRequestBitsetBuffer, 0, this.brickRequestBitsetClearData);
    this.device.queue.writeBuffer(this.brickRequestListBuffer, 0, this.brickRequestListClearData);
    const encoder = this.device.createCommandEncoder();
    if (this.hasScene && this.subbrickSkipping) {
      this.brickAtlas?.subbrickCache?.prepare(encoder, this.brickAtlas, this.activeTransferFunctions(),
        this.transferBiases, this.renderMode, this.isoValue, this.alphaEpsilon);
    }
    const colorView = this.context.getCurrentTexture().createView();
    if (this.hasScene) {
      this.updateUniforms(probe);
      this.updateMeasurementLabelLayout();
    } else {
      this.measurementLabelLayoutCallback?.([]);
    }

    const markerPass = encoder.beginRenderPass({
      colorAttachments: [{
        view: colorView,
        clearValue: { r: 0.05, g: 0.13, b: 0.21, a: 1 },
        loadOp: "clear",
        storeOp: "store"
      }],
      depthStencilAttachment: {
        view: this.markerDepthTexture.createView(),
        depthClearValue: 1,
        depthLoadOp: "clear",
        depthStoreOp: "store"
      }
    });
    if (this.hasScene &&
        this.sceneMeshPipeline &&
        this.meshGlobalBindGroup &&
        this.meshDraws.length > 0) {
      markerPass.setPipeline(this.sceneMeshPipeline);
      markerPass.setBindGroup(0, this.meshGlobalBindGroup);
      for (const draw of this.meshDraws) {
        markerPass.setBindGroup(1, draw.resource.materialBindGroup);
        markerPass.setVertexBuffer(0, draw.resource.vertexBuffer);
        markerPass.setVertexBuffer(1, draw.instanceBuffer);
        markerPass.setIndexBuffer(draw.resource.indexBuffer, "uint32");
        markerPass.drawIndexed(draw.resource.indexCount, draw.instanceCount);
      }
    }
    if (this.hasScene &&
        this.markerInstanceCount > 0 &&
        this.markerInstanceBuffer) {
      markerPass.setPipeline(this.markerPipeline);
      markerPass.setBindGroup(0, this.markerBindGroup);
      markerPass.setVertexBuffer(1, this.markerInstanceBuffer);
      if (this.markerSphereInstanceCount > 0 &&
          this.markerVertexBuffer &&
          this.markerIndexBuffer) {
        markerPass.setVertexBuffer(0, this.markerVertexBuffer);
        markerPass.setIndexBuffer(this.markerIndexBuffer, "uint16");
        markerPass.drawIndexed(this.markerIndexCount, this.markerSphereInstanceCount);
      }
      if (this.markerTubeVertexBuffer && this.markerTubeIndexBuffer) {
        markerPass.setVertexBuffer(0, this.markerTubeVertexBuffer);
        markerPass.setIndexBuffer(this.markerTubeIndexBuffer, "uint32");
        for (const tube of this.markerTubeDraws) {
          markerPass.drawIndexed(
            tube.indexCount,
            1,
            tube.firstIndex,
            0,
            tube.instanceIndex
          );
        }
      }
    }
    markerPass.end();

    const volumePass = encoder.beginRenderPass({
      colorAttachments: [{
        view: colorView,
        loadOp: "load",
        storeOp: "store"
      }],
      depthStencilAttachment: {
        view: this.depthTexture.createView(),
        depthClearValue: 1,
        depthLoadOp: "clear",
        depthStoreOp: "store"
      }
    });

    if (this.hasScene) {
      volumePass.setPipeline(this.pipeline);
      volumePass.setBindGroup(0, this.bindGroup);
      volumePass.setVertexBuffer(0, this.vertexBuffer);
      volumePass.setIndexBuffer(this.indexBuffer, "uint16");
      volumePass.drawIndexed(this.indexCount);
    }

    volumePass.end();
    if (probe) encoder.copyBufferToBuffer(this.probeResult, 0, probe.readback, 0, 8);
    const shouldReadBack = this.hasScene &&
      !this.brickRequestReadbackInFlight &&
      this.frameIndex % BRICK_REQUEST_READBACK_INTERVAL === 0;
    if (this.hasScene && this.brickRequestReadbackInFlight) {
      this.readbackSkippedWhileInFlight = true;
      this.profile.skippedReadbacks += 1;
    }
    if (shouldReadBack) {
      encoder.copyBufferToBuffer(
        this.brickRequestListBuffer,
        0,
        this.brickRequestReadbackBuffer,
        0,
        this.brickRequestListByteLength
      );
      this.brickRequestReadbackInFlight = true;
    }
    this.device.queue.submit([encoder.finish()]);
    this.recordProfile("drawCpuMs", performance.now() - drawStart);
    this.profile.frames += 1;
    this.frameIndex += 1;

    if (shouldReadBack) {
      this.readBackBrickRequests();
    }
    return true;
  }

  updateUniforms(probe) {
    const aspect = this.canvas.width / Math.max(1, this.canvas.height);
    const projection = perspectiveWebGPU(45 * Math.PI / 180, aspect, 0.05, 1000);
    const view = translation(this.panX, this.panY, -this.distance);
    const model = matrixFromQuaternion(this.orientation);
    const modelView = multiply(view, model);
    const mvp = multiply(projection, modelView);
    this.currentMVP = mvp;
    const cameraTexture = this.cameraPositionInTextureSpace();
    const atlasAxis = this.brickAtlas?.atlasBricksPerAxis || 1;
    const brickSize = this.brickAtlas?.brickSize || 1;
    const overlap = this.brickAtlas?.manifest?.bricking?.overlap ?? 0;
    const textureSize = this.brickAtlas?.textureSize || 1;
    const borderSize = this.level0Size.map((size) => (overlap + 1) / Math.max(1, size));
    const cubeMin = this.clipMin.map((value, index) => value + borderSize[index]);
    const cubeMax = this.clipMax.map((value, index) => value - borderSize[index]);
    for (let index = 0; index < 3; index += 1) {
      if (cubeMax[index] <= cubeMin[index]) {
        const center = (cubeMin[index] + cubeMax[index]) * 0.5;
        cubeMin[index] = Math.max(borderSize[index], center - 0.0005);
        cubeMax[index] = Math.min(1 - borderSize[index], center + 0.0005);
      }
    }
    const clipScale = cubeMax.map((value, index) => value - cubeMin[index]);
    const clipTranslation = cubeMax.map((value, index) => 0.5 * (value + cubeMin[index] - 1));
    const clipMatrix = scaleTranslation(clipScale[0], clipScale[1], clipScale[2], clipTranslation[0], clipTranslation[1], clipTranslation[2]);
    const lodFactor = 2.0 * Math.tan(0.75 / 2.0) * this.screenSpaceError / Math.max(this.canvas.width, 1);
    // Specialize away both atlas lookups and band traversal when even the
    // farthest corner of the clipped volume is below the first blend band.
    const far = Math.hypot(...cubeMin.map((v, i) => 2 * this.volumeHalfExtent[i] *
      Math.max(Math.abs(cameraTexture[i] - v), Math.abs(cameraTexture[i] - cubeMax[i]))));
    const blend = this.lodBlending && this.levelCount > 1 &&
      far * lodFactor >= 2 ** 0.85 * 0.9999 * Math.max(this.levelZeroWorldSpaceError, 0.000001);
    if (this.blendLOD !== blend) {
      this.blendLOD = blend;
      if (this.hasScene) this.selectVolumePipeline();
    }
    const textureLightDirection = normalizeVector(rotateVectorByQuaternion(
      this.lightDirection,
      conjugateQuaternion(this.orientation)
    ));
    const ranges = subbrickVisibility(this.activeTransferFunctions(), this.transferBiases, this.renderMode, this.isoValue);
    this.device.queue.writeBuffer(this.uniformBuffer, 0, new Float32Array([
      ...mvp,
      ...clipMatrix,
      cameraTexture[0], cameraTexture[1], cameraTexture[2], Number(blend),
      this.level0BrickCount[0], this.level0BrickCount[1], this.level0BrickCount[2], 0,
      atlasAxis, brickSize, overlap, textureSize,
      this.level0Size[0], this.level0Size[1], this.level0Size[2], 0,
      cubeMin[0], cubeMin[1], cubeMin[2], 0,
      cubeMax[0], cubeMax[1], cubeMax[2], 0,
      this.levelCount, lodFactor, this.levelZeroWorldSpaceError, this.bytesPerComponent,
      this.colorMode, this.colorMode ? 0 : this.renderMode, this.isoValue, this.componentCount,
      ...this.transferBiases,
      this.volumeHalfExtent[0], this.volumeHalfExtent[1], this.volumeHalfExtent[2], 0,
      textureLightDirection[0], textureLightDirection[1], textureLightDirection[2], 0,
      this.ambientLightColor[0], this.ambientLightColor[1], this.ambientLightColor[2], 0,
      this.diffuseLightColor[0], this.diffuseLightColor[1], this.diffuseLightColor[2], 0,
      this.specularLightColor[0], this.specularLightColor[1], this.specularLightColor[2], 0,
      this.subbrickSkipping && this.brickAtlas?.subbrickCache ? 1 : 0,
      this.opacityAdaptiveSampling ? 1 : 0,
      this.brickAtlas?.subbrickCache?.divisions ?? 1,
      this.brickAtlas?.subbrickCache?.maskStride ?? 1,
      probe?.x ?? 0, probe?.y ?? 0, this.selectedTransferFunctionChannel, probe ? 1 : 0,
      ...ranges.subarray(0, 8)
    ]));
    if (this.markerUniformBuffer) {
      this.device.queue.writeBuffer(
        this.markerUniformBuffer,
        0,
        new Float32Array([...mvp, ...modelView])
      );
    }
  }

  async readBackBrickRequests() {
    const readbackBuffer = this.brickRequestReadbackBuffer;
    const listCapacity = this.brickRequestListCapacity;
    const totalBrickCount = this.totalBrickCount;
    const atlas = this.brickAtlas;
    const atlasGeneration = atlas?.generation ?? 0;
    try {
      const mapStart = performance.now();
      await readbackBuffer.mapAsync(GPUMapMode.READ);
      this.recordProfile("readbackMapMs", performance.now() - mapStart);
      if (readbackBuffer !== this.brickRequestReadbackBuffer ||
          atlasGeneration !== (this.brickAtlas?.generation ?? 0)) {
        readbackBuffer.unmap();
        return;
      }
      const values = new Uint32Array(readbackBuffer.getMappedRange());
      const processStart = performance.now();
      const rawCount = values[0];
      const readableCount = Math.min(rawCount, listCapacity);
      const requests = Array.from(values.slice(1, readableCount + 1))
        .filter((brickIndex) => brickIndex < totalBrickCount);
      const overflowText = rawCount > listCapacity
        ? `, overflow ${rawCount - listCapacity}`
        : "";
      this.profile.readbacks += 1;
      this.profile.requestedBricks += requests.length;
      if (rawCount > listCapacity) {
        this.profile.readbackOverflows += 1;
      }
      atlas?.requestBricks(requests);
      this.recordProfile("readbackProcessMs", performance.now() - processStart);
      if (this.statusReporting) {
        const atlasSummary = atlas ? `; ${atlas.summary()}` : "";
        this.reportStatus(
          `GPU readback: ${requests.length} requests${overflowText}${atlasSummary}`
        );
      }
      readbackBuffer.unmap();
    } catch (error) {
      if (readbackBuffer === this.brickRequestReadbackBuffer &&
          atlasGeneration === (this.brickAtlas?.generation ?? 0)) {
        this.reportStatus(`GPU compact readback failed: ${error.message ?? String(error)}`);
      }
    } finally {
      if (readbackBuffer === this.brickRequestReadbackBuffer) {
        this.brickRequestReadbackInFlight = false;
        if (this.readbackSkippedWhileInFlight) {
          this.readbackSkippedWhileInFlight = false;
          this.requestRender();
        }
      }
    }
  }

  cameraPositionInTextureSpace() {
    const cameraWorld = [-this.panX, -this.panY, this.distance];
    const inverseOrientation = conjugateQuaternion(this.orientation);
    const cameraLocal = rotateVectorByQuaternion(cameraWorld, inverseOrientation);
    return [
      cameraLocal[0] / Math.max(1e-6, 2 * this.volumeHalfExtent[0]) + 0.5,
      cameraLocal[1] / Math.max(1e-6, 2 * this.volumeHalfExtent[1]) + 0.5,
      cameraLocal[2] / Math.max(1e-6, 2 * this.volumeHalfExtent[2]) + 0.5
    ];
  }

  updateMeasurementLabelLayout() {
    if (!this.measurementLabelLayoutCallback || !this.currentMVP) return;
    const rect = this.canvas.getBoundingClientRect();
    const layout = [];

    this.measurements.forEach((measurement, index) => {
      const point = measurement.points?.[0]?.position;
      if (!Array.isArray(point) || point.length < 3 || !Number.isFinite(measurement.value)) {
        return;
      }
      const localPoint = [
        (point[0] - 0.5) * 2 * this.volumeHalfExtent[0],
        (point[1] - 0.5) * 2 * this.volumeHalfExtent[1],
        (point[2] - 0.5) * 2 * this.volumeHalfExtent[2],
        1
      ];
      const clip = transformVector4(this.currentMVP, localPoint);
      const w = clip[3];
      const ndcX = w !== 0 ? clip[0] / w : 0;
      const ndcY = w !== 0 ? clip[1] / w : 0;
      const ndcZ = w !== 0 ? clip[2] / w : 0;
      layout.push({
        key: `${measurement.id ?? "measurement"}-${index}`,
        kind: measurement.kind,
        value: measurement.value,
        x: (ndcX * 0.5 + 0.5) * rect.width,
        y: (0.5 - ndcY * 0.5) * rect.height,
        visible: w > 0 && ndcZ >= 0 && ndcZ <= 1 &&
          ndcX >= -1 && ndcX <= 1 && ndcY >= -1 && ndcY <= 1
      });
    });
    this.measurementLabelLayoutCallback(layout);
  }

  applyArcballRotation(clientX, clientY) {
    if (!this.dragStartVector || !this.dragStartOrientation) {
      return;
    }
    const currentVector = this.projectPointerToArcball(clientX, clientY);
    const axis = cross(this.dragStartVector, currentVector);
    const axisLength = Math.hypot(axis[0], axis[1], axis[2]);
    if (axisLength < 1e-6) {
      this.orientation = this.dragStartOrientation;
      return;
    }
    const dotValue = clamp(dot(this.dragStartVector, currentVector), -1, 1);
    const angle = Math.atan2(axisLength, dotValue);
    const delta = quaternionFromAxisAngle(axis.map((value) => value / axisLength), angle);
    this.orientation = normalizeQuaternion(multiplyQuaternions(delta, this.dragStartOrientation));
  }

  projectPointerToArcball(clientX, clientY) {
    const rect = this.canvas.getBoundingClientRect();
    const diameter = Math.max(1, Math.min(rect.width, rect.height));
    const x = (2 * (clientX - rect.left) - rect.width) / diameter;
    const y = (rect.height - 2 * (clientY - rect.top)) / diameter;
    const lengthSquared = x * x + y * y;
    if (lengthSquared <= 1) {
      return [x, y, Math.sqrt(1 - lengthSquared)];
    }
    const length = Math.sqrt(lengthSquared);
    return [x / length, y / length, 0];
  }

  recordProfile(key, value) {
    if (this.profilingEnabled) {
      this.profile[key] += value;
    }
  }
}

function createRendererProfile() {
  return {
    frames: 0,
    drawCpuMs: 0,
    readbacks: 0,
    readbackMapMs: 0,
    readbackProcessMs: 0,
    requestedBricks: 0,
    readbackOverflows: 0,
    skippedReadbacks: 0
  };
}

function perspectiveWebGPU(fovy, aspect, near, far) {
  const f = 1 / Math.tan(fovy / 2);
  return [
    f / aspect, 0, 0, 0,
    0, f, 0, 0,
    0, 0, far / (near - far), -1,
    0, 0, (far * near) / (near - far), 0
  ];
}

function translation(x, y, z) {
  return [
    1, 0, 0, 0,
    0, 1, 0, 0,
    0, 0, 1, 0,
    x, y, z, 1
  ];
}

function scaleTranslation(xScale, yScale, zScale, xTranslation, yTranslation, zTranslation) {
  return [
    xScale, 0, 0, 0,
    0, yScale, 0, 0,
    0, 0, zScale, 0,
    xTranslation, yTranslation, zTranslation, 1
  ];
}

function multiply(a, b) {
  const out = new Array(16).fill(0);
  for (let column = 0; column < 4; column += 1) {
    for (let row = 0; row < 4; row += 1) {
      for (let index = 0; index < 4; index += 1) {
        out[column * 4 + row] += a[index * 4 + row] * b[column * 4 + index];
      }
    }
  }
  return out;
}

function transformVector4(matrix, vector) {
  return [0, 1, 2, 3].map((row) =>
    matrix[row] * vector[0] +
    matrix[4 + row] * vector[1] +
    matrix[8 + row] * vector[2] +
    matrix[12 + row] * vector[3]
  );
}

function quaternionFromAxisAngle(axis, angle) {
  const halfAngle = angle * 0.5;
  const s = Math.sin(halfAngle);
  return [axis[0] * s, axis[1] * s, axis[2] * s, Math.cos(halfAngle)];
}

function multiplyQuaternions(a, b) {
  return [
    a[3] * b[0] + a[0] * b[3] + a[1] * b[2] - a[2] * b[1],
    a[3] * b[1] - a[0] * b[2] + a[1] * b[3] + a[2] * b[0],
    a[3] * b[2] + a[0] * b[1] - a[1] * b[0] + a[2] * b[3],
    a[3] * b[3] - a[0] * b[0] - a[1] * b[1] - a[2] * b[2]
  ];
}

function conjugateQuaternion(quaternion) {
  return [-quaternion[0], -quaternion[1], -quaternion[2], quaternion[3]];
}

function rotateVectorByQuaternion(vector, quaternion) {
  const rotated = multiplyQuaternions(
    multiplyQuaternions(quaternion, [vector[0], vector[1], vector[2], 0]),
    conjugateQuaternion(quaternion)
  );
  return [rotated[0], rotated[1], rotated[2]];
}

function normalizeQuaternion(quaternion) {
  const length = Math.hypot(quaternion[0], quaternion[1], quaternion[2], quaternion[3]);
  if (length === 0) {
    return [0, 0, 0, 1];
  }
  return quaternion.map((value) => value / length);
}

function normalizeVector(vector) {
  const length = Math.hypot(vector[0], vector[1], vector[2]);
  if (length === 0) {
    return [0, 0, 1];
  }
  return vector.map((value) => value / length);
}

function sanitizeColor(color, fallback) {
  if (!Array.isArray(color) || color.length < 3 || color.slice(0, 3).some((value) => !Number.isFinite(value))) {
    return [...fallback];
  }
  return color.slice(0, 3).map((value) => clamp(value, 0, 1));
}

function dot(a, b) {
  return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

function cross(a, b) {
  return [
    a[1] * b[2] - a[2] * b[1],
    a[2] * b[0] - a[0] * b[2],
    a[0] * b[1] - a[1] * b[0]
  ];
}

function clamp(value, min, max) {
  return Math.min(max, Math.max(min, value));
}

function midpoint(a, b) {
  return {
    x: (a.x + b.x) * 0.5,
    y: (a.y + b.y) * 0.5
  };
}

function pointDistance(a, b) {
  return Math.hypot(a.x - b.x, a.y - b.y);
}

function preferredDeviceLimits(adapterLimits) {
  const requiredLimits = {};
  const maxBufferSize = adapterLimits.maxBufferSize ?? 0;
  if (maxBufferSize > 0) {
    requiredLimits.maxBufferSize = maxBufferSize;
  }

  const maxStorageBufferBindingSize = Math.min(
    adapterLimits.maxStorageBufferBindingSize ?? maxBufferSize,
    maxBufferSize || Number.MAX_SAFE_INTEGER
  );
  if (maxStorageBufferBindingSize > 0) {
    requiredLimits.maxStorageBufferBindingSize = maxStorageBufferBindingSize;
  }
  return requiredLimits;
}

function isAppleMobileDevice() {
  const userAgent = navigator.userAgent || "";
  const platform = navigator.platform || "";
  return /iPhone|iPad|iPod/.test(userAgent) ||
    (platform === "MacIntel" && navigator.maxTouchPoints > 1);
}

function renderPixelRatio() {
  const ratio = window.devicePixelRatio || 1;
  return isAppleMobileDevice() ? Math.min(ratio, APPLE_MOBILE_RENDER_PIXEL_RATIO) : ratio;
}

function limitSnapshot(limits) {
  return {
    maxBufferSize: limits.maxBufferSize,
    maxStorageBufferBindingSize: limits.maxStorageBufferBindingSize,
    maxTextureDimension3D: limits.maxTextureDimension3D,
    maxTextureArrayLayers: limits.maxTextureArrayLayers
  };
}

function webGPULimitSummary(prefix, limits) {
  return `${prefix}: buffer ${formatMiB(limits.maxBufferSize)}, storage binding ${formatMiB(limits.maxStorageBufferBindingSize)}, 3D texture ${limits.maxTextureDimension3D}`;
}

function formatMiB(byteCount) {
  if (!Number.isFinite(byteCount)) {
    return "unknown";
  }
  return `${(byteCount / (1024 * 1024)).toFixed(1)} MiB`;
}

function normalizeManifestRanges(manifest) {
  const volume = manifest.volume ?? {};
  const bytesPerComponent = Math.max(1, volume.bytesPerComponent ?? 1);
  const byteRangeMax = (2 ** (8 * bytesPerComponent)) - 1;
  const valueRange = Array.isArray(volume.valueRange)
    ? volume.valueRange
    : (Array.isArray(volume.dataRange) ? volume.dataRange : [0, byteRangeMax]);
  const dataRange = Array.isArray(volume.dataRange) ? volume.dataRange : [0, byteRangeMax];
  const dataRangeMax = Math.max(byteRangeMax, dataRange[1] ?? 0, valueRange[1] ?? 0);
  const componentCount = Math.max(1, volume.componentCount ?? 1);
  const interpretation = colorInterpretation(volume.channelInterpretation);
  const rangeCount = interpretation === "rgb" ? 0 : interpretation === "rgba" ? 1 : componentCount;
  const componentRanges = Array.isArray(volume.componentRanges) &&
    volume.componentRanges.length >= rangeCount
    ? volume.componentRanges.slice(0, rangeCount)
    : Array.from({ length: rangeCount }, () => valueRange);

  return {
    ...manifest,
    volume: {
      ...volume,
      valueRange,
      componentRanges,
      dataRange: [0, dataRangeMax]
    }
  };
}

function normalizeManifestForRenderer(manifest) {
  return normalizeManifestBricks(normalizeManifestLevels(normalizeManifestRanges(manifest)));
}

function normalizeManifestBricks(manifest) {
  if (Array.isArray(manifest.bricks)) {
    return manifest;
  }

  const values = manifest.brickMetadata?.values;
  if (!Array.isArray(values)) {
    return manifest;
  }

  const componentCount = Math.max(1, manifest.volume?.componentCount ?? 1);
  const interpretation = colorInterpretation(manifest.volume?.channelInterpretation);
  const rangeCount = interpretation === "rgb" ? 0 : interpretation === "rgba" ? 1 : componentCount;
  const stride = 3 + 2 * rangeCount;
  const brickCount = Math.floor(values.length / stride);
  const bricks = new Array(brickCount);
  for (let index = 0; index < brickCount; index += 1) {
    const offset = index * stride;
    const componentRanges = new Array(rangeCount);
    for (let component = 0; component < rangeCount; component += 1) {
      const rangeOffset = offset + 3 + 2 * component;
      componentRanges[component] = [
        values[rangeOffset] ?? values[offset] ?? 0,
        values[rangeOffset + 1] ?? values[offset + 1] ?? values[offset] ?? 0
      ];
    }
    bricks[index] = {
      index,
      min: values[offset] ?? 0,
      max: values[offset + 1] ?? values[offset] ?? 0,
      byteLength: values[offset + 2] ?? 0,
      componentRanges
    };
  }

  return {
    ...manifest,
    bricks
  };
}

function normalizeManifestLevels(manifest) {
  const volumeSize = manifest.volume?.size;
  const brickSize = manifest.bricking?.brickSize;
  const overlap = manifest.bricking?.overlap ?? 0;
  if (!Array.isArray(volumeSize) || volumeSize.length < 3 || !Number.isFinite(brickSize)) {
    return manifest;
  }

  const computedLevels = computeBorgVRLevels(volumeSize, brickSize, overlap);
  const computedBrickTotal = computedLevels.reduce((sum, level) => sum + level.brickTotal, 0);
  const manifestBrickTotal = Array.isArray(manifest.bricks)
    ? manifest.bricks.length
    : (manifest.levels ?? []).reduce((sum, level) => sum + (level.brickTotal ?? brickTotal(level.brickCount)), 0);

  if (computedBrickTotal !== manifestBrickTotal) {
    return manifest;
  }

  return {
    ...manifest,
    levels: computedLevels
  };
}

function computeBorgVRLevels(volumeSize, brickSize, overlap) {
  let levelSize = volumeSize.map((value) => Math.max(1, Math.floor(value)));
  const level0BrickCount = calculateOutputBrickCount(levelSize, brickSize, overlap);
  const maxBrickCount = Math.max(...level0BrickCount);
  const levelCount = maxBrickCount <= 1 ? 1 : 1 + Math.ceil(Math.log2(maxBrickCount));
  const levels = [];
  let firstBrick = 0;

  for (let level = 0; level < levelCount; level += 1) {
    const brickCount = calculateOutputBrickCount(levelSize, brickSize, overlap);
    const brickTotalValue = brickTotal(brickCount);
    levels.push({
      level,
      size: levelSize,
      brickCount,
      firstBrick,
      brickTotal: brickTotalValue
    });
    firstBrick += brickTotalValue;
    levelSize = levelSize.map((value) => Math.max(1, Math.floor((value + 1) / 2)));
  }

  return levels;
}

function calculateOutputBrickCount(size, brickSize, overlap) {
  const effectiveBrickSize = Math.max(1, brickSize - 2 * overlap);
  return size.map((value) => Math.max(1, Math.ceil(value / effectiveBrickSize)));
}

function brickTotal(brickCount) {
  if (!Array.isArray(brickCount) || brickCount.length < 3) {
    return 0;
  }
  return Math.max(1, brickCount[0] ?? 1) *
    Math.max(1, brickCount[1] ?? 1) *
    Math.max(1, brickCount[2] ?? 1);
}

function createLevelDataArrayBuffer({ volumeSize, brickSize, overlap, levels }) {
  const normalizedLevels = [...(levels?.length ? levels : [{
    level: 0,
    brickCount: [1, 1, 1],
    firstBrick: 0,
    size: volumeSize
  }])].sort((a, b) => (a.level ?? 0) - (b.level ?? 0));
  const buffer = new ArrayBuffer(Math.max(1, normalizedLevels.length) * LEVEL_DATA_STRIDE);
  const view = new DataView(buffer);
  const effectiveBrickSizeValue = Math.max(1, brickSize - 2 * overlap);

  for (let index = 0; index < normalizedLevels.length; index += 1) {
    const level = normalizedLevels[index];
    const offset = index * LEVEL_DATA_STRIDE;
    const brickCount = level.brickCount ?? [1, 1, 1];
    const levelSize = level.size ?? volumeSize.map((value) => Math.max(1, Math.ceil(value / (2 ** index))));
    view.setUint32(offset + 0, Math.max(1, brickCount[0] ?? 1), true);
    view.setUint32(offset + 4, Math.max(1, (brickCount[0] ?? 1) * (brickCount[1] ?? 1)), true);
    view.setUint32(offset + 8, Math.max(0, level.firstBrick ?? 0), true);
    view.setUint32(offset + 12, 0, true);
    view.setFloat32(offset + 16, Math.max(1, levelSize[0] ?? 1) / effectiveBrickSizeValue, true);
    view.setFloat32(offset + 20, Math.max(1, levelSize[1] ?? 1) / effectiveBrickSizeValue, true);
    view.setFloat32(offset + 24, Math.max(1, levelSize[2] ?? 1) / effectiveBrickSizeValue, true);
    view.setFloat32(offset + 28, 0, true);
  }

  return buffer;
}

function matrixFromQuaternion(quaternion) {
  const [x, y, z, w] = quaternion;
  const xx = x * x;
  const yy = y * y;
  const zz = z * z;
  const xy = x * y;
  const xz = x * z;
  const yz = y * z;
  const wx = w * x;
  const wy = w * y;
  const wz = w * z;

  return [
    1 - 2 * (yy + zz), 2 * (xy + wz), 2 * (xz - wy), 0,
    2 * (xy - wz), 1 - 2 * (xx + zz), 2 * (yz + wx), 0,
    2 * (xz + wy), 2 * (yz - wx), 1 - 2 * (xx + yy), 0,
    0, 0, 0, 1
  ];
}

function createMeshInstanceData(instances, datasetMaximumExtentMeters) {
  const result = new Float32Array(instances.length * (MESH_INSTANCE_STRIDE / 4));
  const meterScale = 2 * VOLUME_DISPLAY_HALF_EXTENT / Math.max(datasetMaximumExtentMeters, 1e-12);
  instances.forEach((instance, index) => {
    const rotation = matrixFromQuaternion(normalizeQuaternion(instance.rotation));
    const scaleValues = instance.scale.map((value) => Math.max(Math.abs(value), 0.000001));
    const model = multiply(
      scaleTranslation(meterScale, meterScale, meterScale, 0, 0, 0),
      multiply(
        translation(...instance.translationMeters),
        multiply(rotation, scaleTranslation(scaleValues[0], scaleValues[1], scaleValues[2], 0, 0, 0))
      )
    );
    const normal = multiply(
      rotation,
      scaleTranslation(1 / scaleValues[0], 1 / scaleValues[1], 1 / scaleValues[2], 0, 0, 0)
    );
    const offset = index * (MESH_INSTANCE_STRIDE / 4);
    result.set(model, offset);
    result.set([
      normal[0], normal[1], normal[2], 0,
      normal[4], normal[5], normal[6], 0,
      normal[8], normal[9], normal[10], 0
    ], offset + 16);
  });
  return result;
}

function identityMeshInstanceData() {
  const result = new Float32Array(MESH_INSTANCE_STRIDE / 4);
  result.set([
    1, 0, 0, 0,
    0, 1, 0, 0,
    0, 0, 1, 0,
    0, 0, 0, 1,
    1, 0, 0, 0,
    0, 1, 0, 0,
    0, 0, 1, 0
  ]);
  return result;
}

function createMeasurementSurfaceAssets(measurements, volumeHalfExtent) {
  const groups = new Map();
  for (const measurement of measurements) {
    if (!Array.isArray(measurement.triangles) || measurement.triangles.length < 3) continue;
    const alpha = measurement.kind === "volume" ? 0.24 : 0.34;
    const key = `${measurement.kind}:${alpha}`;
    const group = groups.get(key) ?? { vertices: [], indices: [], alpha };
    for (let offset = 0; offset + 2 < measurement.triangles.length; offset += 3) {
      const positions = measurement.triangles.slice(offset, offset + 3).map((point) => [
        (point[0] - 0.5) * 2 * volumeHalfExtent[0],
        (point[1] - 0.5) * 2 * volumeHalfExtent[1],
        (point[2] - 0.5) * 2 * volumeHalfExtent[2]
      ]);
      const normal = normalizeVector(cross(
        positions[1].map((value, axis) => value - positions[0][axis]),
        positions[2].map((value, axis) => value - positions[0][axis])
      ));
      if (!normal.every(Number.isFinite)) continue;
      for (const position of positions) {
        group.indices.push(group.indices.length);
        group.vertices.push(
          ...position,
          ...normal,
          0, 0,
          measurement.color[0], measurement.color[1], measurement.color[2]
        );
      }
    }
    groups.set(key, group);
  }
  return [...groups.values()]
    .filter((group) => group.indices.length >= 3)
    .map((group, index) => ({
      id: `measurement-surface-${index}`,
      vertices: new Float32Array(group.vertices),
      indices: new Uint32Array(group.indices),
      baseColor: [1, 1, 1],
      textureEncoding: 0,
      textureData: new Uint8Array(0),
      alpha: group.alpha
    }));
}

function destroyMeshGPUResource(resource) {
  resource?.vertexBuffer?.destroy();
  resource?.indexBuffer?.destroy();
  resource?.materialBuffer?.destroy();
  if (resource?.ownsTexture) resource.texture?.destroy();
}

/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of Duisburg-Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of this
 software and associated documentation files (the "Software"), to deal in the Software
 without restriction, including without limitation the rights to use, copy, modify,
 merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
 permit persons to whom the Software is furnished to do so, subject to the following
 conditions:

 The above copyright notice and this permission notice shall be included in all copies or
 substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
 INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
 PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS
 BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
 OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
 IN THE SOFTWARE.
 */
