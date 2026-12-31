#ifndef SubbrickTraversal_h
#define SubbrickTraversal_h

#if VOLUME_SUBBRICK_SKIPPING
#ifndef VOLUME_SUBBRICK_DIVISIONS
#define VOLUME_SUBBRICK_DIVISIONS 4
#endif
#define SUBBRICK_CELL_COUNT (VOLUME_SUBBRICK_DIVISIONS * VOLUME_SUBBRICK_DIVISIONS * VOLUME_SUBBRICK_DIVISIONS)
#define SUBBRICK_MASK_STRIDE (1 + (SUBBRICK_CELL_COUNT + 31) / 32)

bool subbrickCellVisible(device const uint *page, uint cell) {
  return (page[1 + cell / 32] & (1u << (cell & 31))) != 0;
}

// One grid walk for continuous brick visualization and discrete ray samples.
struct SubbrickDDA {
  int3 coordinate;
  int3 direction;
  float3 start;
  float3 delta;
  float limit;
  float samplePhase;

  void reset(float3 localStart, float3 localDelta, float extent = 1.0f) {
    start = localStart;
    limit = extent;
    bool3 moving = abs(localDelta) > 1e-7;
    direction = select(int3(0), select(int3(1), int3(-1), localDelta < 0), moving);
    delta = select(float3(1), localDelta, moving);

    // Invert the integer plane layout used by the occupancy mask.
    float overlap = float((BRICK_SIZE - BRICK_INNER_SIZE) / 2);
    uint3 voxel = uint3(max(start - overlap, float3(0)));
    coordinate = int3(min(((voxel + 1) * VOLUME_SUBBRICK_DIVISIONS - 1) / BRICK_INNER_SIZE,
                          uint3(VOLUME_SUBBRICK_DIVISIONS - 1)));
  }

  void resetForSamples(PoolBrickInformation pool, uint page, int steps, float phase) {
    samplePhase = phase;
    float3 origin = float3(infoToCoords(page + BI_FLAG_COUNT) * BRICK_SIZE);
    reset(pool.poolEntryCoords * POOL_SIZE - origin,
          (pool.poolExitCoords - pool.poolEntryCoords) * POOL_SIZE, float(steps));
  }

  // Cross tied axes together. For samples, round each cut before comparing:
  // multiple planes can fall between two consecutive sample positions.
  template<bool Sampled>
  float advance(float position, float phase, thread uint &cell) {
    while (position < limit) {
      int3 plane = coordinate + int3(direction > 0);
      bool3 active = (direction != 0) & (plane > 0) & (plane < VOLUME_SUBBRICK_DIVISIONS);
      // Mask cells need not have equal widths. Use the actual integer plane.
      int3 boundary = (BRICK_SIZE - BRICK_INNER_SIZE) / 2 +
                      plane * BRICK_INNER_SIZE / VOLUME_SUBBRICK_DIVISIONS;
      float3 cuts = (float3(boundary) - start) / delta * limit;
      if constexpr (Sampled) cuts = ceil(cuts - phase);
      cuts = select(float3(limit), cuts, active);
      float end = min(limit, min(cuts.x, min(cuts.y, cuts.z)));
      int3 current = coordinate;
      coordinate += int3(active & (cuts == end)) * direction;
      if (end > position) {
        cell = uint(current.x + VOLUME_SUBBRICK_DIVISIONS *
                    (current.y + VOLUME_SUBBRICK_DIVISIONS * current.z));
        return end;
      }
    }
    return limit;
  }

  bool nextCell(thread float &t, thread uint &cell) {
    if (t >= limit) return false;
    t = advance<false>(t, 0, cell);
    return true;
  }

  int sampleEnd(int index, thread uint &cell) {
    return int(advance<true>(float(index), samplePhase, cell));
  }
};
#endif

// Yield maximal half-open runs of visible samples within one brick.
// Adaptive steps may cross a cell boundary, but never a skipped sample.
struct BrickSampleSpans {
  int cursor;
  int count;
#if VOLUME_SUBBRICK_SKIPPING
  device const uint *mask;
  SubbrickDDA grid;
#endif

  BrickSampleSpans(BrickInformation brick, int steps, float samplePhase
#if VOLUME_SUBBRICK_SKIPPING
                   , device const uint *masks, uint enabled
#endif
                   ) : cursor(0), count(steps) {
#if VOLUME_SUBBRICK_SKIPPING
    mask = nullptr;
    if (!enabled) return;
    device const uint *page = masks + brick.pageIndex * SUBBRICK_MASK_STRIDE;
    if (page[0] == 0u) count = 0;
    if (page[0] == 1u) {
      mask = page;
      grid.resetForSamples(brick.poolBrickInfo, brick.pageIndex, steps, samplePhase);
    }
#endif
  }

  bool next(thread int &begin, thread int &end) {
    if (cursor >= count) return false;
#if VOLUME_SUBBRICK_SKIPPING
    if (mask) {
      begin = -1;
      while (cursor < count) {
        int start = cursor;
        uint cell;
        cursor = grid.sampleEnd(start, cell);
        if (subbrickCellVisible(mask, cell)) {
          if (begin < 0) begin = start;
        } else if (begin >= 0) {
          // The first empty cell is already consumed by the grid walk.
          end = start;
          return true;
        }
      }
      end = cursor;
      return begin >= 0;
    }
#endif
    begin = cursor;
    cursor = end = count;
    return true;
  }
};

#endif
