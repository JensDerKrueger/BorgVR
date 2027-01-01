#ifndef VolumeAtlas_h
#define VolumeAtlas_h

#include "GPUHashtable.h"

using namespace metal;

uint getBrickIndex(uint4 brickCoords, device const LevelData *levelArray) {
  LevelData level  = levelArray[brickCoords.w];
  return level.prevBricks +
         brickCoords.x +
         brickCoords.y * level.bricksX +
         brickCoords.z * level.bricksXTimesBricksY;
}

// Use the same grid-space tolerance at entry, after a checkpoint and at ties.
bool3 onBrickPlane(float3 scaled, float3 plane) {
  return abs(scaled - plane) <= max(float3(1e-5f), FLT_EPSILON * abs(scaled));
}

uint4 computeBrickCoords(float3 normEntryCoords,
                         device const LevelData *levelArray,
                         uint LOD,
                         float3 direction) {
  LevelData level = levelArray[LOD];
  float3 scaledCoords = clamp(normEntryCoords, float3(0), float3(1)) *
                        level.fractionalBrickLayout;
  uint3 maxCoords = max(uint3(ceil(level.fractionalBrickLayout)), uint3(1)) -
                    uint3(1);
  float3 nearestBoundary = round(scaledCoords);

  // Only seed on ray entry, resume or a change of grid. At large indices
  // a fixed bias can be smaller than one ULP, so choose the cell explicitly.
  scaledCoords = select(scaledCoords, nearestBoundary - float3(direction < 0),
                        onBrickPlane(scaledCoords, nearestBoundary));

  return uint4(min(uint3(max(scaledCoords, float3(0))), maxCoords), LOD);
}

struct BrickCorners {
  float3 values[2];
};

BrickCorners getBrickCorners(uint4 brickCoords, device const LevelData *levelArray) {
  BrickCorners c;
  c.values[0] = float3(brickCoords.xyz)   / levelArray[brickCoords.w].fractionalBrickLayout;
  c.values[1] = float3(brickCoords.xyz+1) / levelArray[brickCoords.w].fractionalBrickLayout;
  return c;
}

float3 inverseBrickRayDirection(float3 direction) {
  bool3 parallel = abs(direction) < 1e-8;
  return select(1.0 / select(direction, float3(1.0), parallel), float3(0), parallel);
}

// Grid traversal is in integer cells. Reconstruct the outgoing planes from
// their indices instead of accumulating floating-point crossing times.
struct BrickDDA {
  uint4 next = uint4(0, 0, 0, LEVEL_COUNT);
  bool finished = false;

  uint4 lookup(float3 position, device const LevelData *levels, uint lod, float3 direction) const {
    if (next.w == lod) return next;
    return computeBrickCoords(position, levels, lod, direction);
  }

  float advance(uint4 cell, float3 layout, BrickCorners corners, float3 position,
                float3 direction, float3 inverseDirection, float3 bounds[2]) {
    bool3 negative = direction < 0;
    float3 plane = select(corners.values[1], corners.values[0], negative);
    float3 boundary = select(min(plane, bounds[1]), max(plane, bounds[0]), negative);
    float3 crossings = select(max((boundary - position) * inverseDirection, 0.0f),
                              float3(INFINITY), inverseDirection == 0);
    float delta = min(crossings.x, min(crossings.y, crossings.z));
    // Match the lookup tolerance at nearly simultaneous edge / corner hits.
    // Only the actual first crossing can terminate a ray on a clipped face.
    float3 face = float3(cell.xyz) + float3(!negative);
    bool3 interior = (face > 0) & (face < layout);
    bool3 hit = crossings == delta;
    finished = any(hit & (!interior | (plane != boundary)));

    float3 exit = saturate(position + delta * direction) * layout;
    float3 nearest = round(exit);
    bool3 tied = (nearest == face) & onBrickPlane(exit, nearest) & interior;
    bool3 crossed = hit | (tied & (inverseDirection != 0));
    int3 step = select(int3(1), int3(-1), negative);
    next = uint4(uint3(int3(cell.xyz) + select(int3(0), step, crossed & interior)), cell.w);
    return delta;
  }
};

uint3 infoToCoords(uint brickInfo) {
  uint brickID = brickInfo-BI_FLAG_COUNT;
  uint3 vBrickCoords;
  vBrickCoords.x = brickID % POOL_CAPACITY.x;
  vBrickCoords.y = (brickID / POOL_CAPACITY.x) % POOL_CAPACITY.y;
  vBrickCoords.z = brickID / (POOL_CAPACITY.x*POOL_CAPACITY.y);
  return vBrickCoords;
}

struct PoolBrickInformation {
  float3 poolEntryCoords;   // pool-local coordinates of the brick entry point
  float3 poolExitCoords;    // pool-local coordinates of the brick exit point
};

PoolBrickInformation normCoordsToPoolCoords(float3 normEntryCoords,
                                            float3 normExitCoords,
                                            BrickCorners corners,
                                            float3 fractionalBrickLayout,
                                            uint brickInfo) {
  PoolBrickInformation info;
  float3 poolMin = float3(infoToCoords(brickInfo) * BRICK_SIZE) / POOL_SIZE + OVERLAP_STEP;
  float3 scale = fractionalBrickLayout * (float(BRICK_INNER_SIZE) / POOL_SIZE);
  info.poolEntryCoords = (normEntryCoords - corners.values[0]) * scale + poolMin;
  info.poolExitCoords = (normExitCoords - corners.values[0]) * scale + poolMin;
  return info;
}

struct BrickInformation {
  uint LOD;
  uint brickIndex;
  uint4 resolvedCoords;
#if VOLUME_SUBBRICK_SKIPPING
  uint pageIndex;
#endif
  bool empty;
  bool substitute;
  float rayExitDelta;       // increment of the original entry-to-exit ray parameter
  float3 normExitCoords;
  PoolBrickInformation poolBrickInfo;
};

BrickInformation getBrick(thread BrickDDA &traversal, float3 normEntryCoords, uint iLOD,
                          float3 direction,
                          float3 inverseDirection,
                          float3 cubeBounds[2],
                          device const uint *brickMeta,
                          device const LevelData *levelArray,
                          device atomic_uint* hashBuffer,
                          bool dontRequest,
                          bool useResidentFallback = false) {

  BrickInformation info;
  info.LOD = iLOD;

  normEntryCoords = clamp(normEntryCoords,float3(0),float3(1));

  uint4 brickCoords = traversal.lookup(normEntryCoords, levelArray, info.LOD, direction);
  uint  brickIndex  = getBrickIndex(brickCoords, levelArray);
  uint  brickInfo   = brickMeta[brickIndex];

  info.brickIndex = brickIndex;
  info.substitute = brickInfo == BI_MISSING;

  // cache miss
  if ((!dontRequest || useResidentFallback) && brickInfo == BI_MISSING) {
    if (!dontRequest) reportMissingBrick(brickIndex, hashBuffer);

    // look for lower res
    uint startLOD = info.LOD;
    int lastBrickIndex = brickIndex;
    while (brickInfo == BI_MISSING && info.LOD + 1 < LEVEL_COUNT) {
      lastBrickIndex = brickIndex;
      info.LOD++;
      brickCoords = traversal.lookup(normEntryCoords, levelArray, info.LOD, direction);
      brickIndex  = getBrickIndex(brickCoords, levelArray);
      brickInfo   = brickMeta[brickIndex];
    }

#if REQUEST_LOWRES_LOD == 1
    if(!dontRequest && startLOD < info.LOD) {
      reportMissingBrick(lastBrickIndex,hashBuffer);
    }
#endif
  }

  // Missing data also skips sampling when no resident fallback is available.
  info.empty = (brickInfo <= BI_EMPTY);
  if (info.empty) {
    // when we find an empty brick check if the lower resolutions are also empty
    // this allows us to potentially skip a larger region
    for (uint lowResLOD = info.LOD+1; lowResLOD<LEVEL_COUNT;++lowResLOD) {
      uint4 lowResBrickCoords = traversal.lookup(normEntryCoords, levelArray, lowResLOD, direction);
      uint lowResBrickIndex  = getBrickIndex(lowResBrickCoords, levelArray);
      uint lowResBrickInfo = brickMeta[lowResBrickIndex];
      if (lowResBrickInfo == BI_CHILD_EMPTY) {
        brickCoords = lowResBrickCoords;
        brickInfo = lowResBrickInfo;
        info.LOD = lowResLOD;
      } else {
        break;
      }
    }
  }

  BrickCorners corners = getBrickCorners(brickCoords, levelArray);
  info.resolvedCoords = brickCoords;
  info.rayExitDelta = traversal.advance(brickCoords, levelArray[info.LOD].fractionalBrickLayout,
                                        corners, normEntryCoords, direction, inverseDirection, cubeBounds);
  info.normExitCoords = normEntryCoords + info.rayExitDelta * direction;
  if (info.empty) return info;

#if VOLUME_SUBBRICK_SKIPPING
  info.pageIndex = brickInfo - BI_FLAG_COUNT;
#endif

  info.poolBrickInfo = normCoordsToPoolCoords(normEntryCoords,
                                              info.normExitCoords,
                                              corners,
                                              levelArray[info.LOD].fractionalBrickLayout,
                                              brickInfo);

  return info;
}

uint computeLOD(float dist) {
  return min(uint(LEVEL_COUNT-1),
             uint(log2(LOD_FACTOR*(dist)/LEVEL_ZERO_WORLD_SPACE_ERROR)));
}

float3 getSampleDelta() {
  return 1.0/POOL_SIZE;
}

float3 transformToPoolSpace(float3 direction, float sampleRateModifier) {
  // normalize the direction
  direction *= VOLUME_SIZE;
  // Keep ceil(segmentLength / stepSize) stable when specializing away the
  // jitter hash, which also normalizes the ray in voxel space.
  direction = precise::normalize(direction);
  // scale to volume pool's norm coordinates
  direction /= POOL_SIZE;
  // do (roughly) two samples per voxel and apply user defined sample density
  return direction / (2.0*sampleRateModifier);
}


#endif
