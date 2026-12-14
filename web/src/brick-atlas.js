import { decodeAppleLZ4 } from "./lz4.js?v=20260911-worker";
import {
  ASTC_SLICED_3D_FEATURE, astcBlockSize, astcBrickLayout, colorInterpretation,
  decodeASTCBrick, prepareASTCBrickUpload
} from "./astc.js?v=20261213-native-astc";
import { SubbrickCache, subbrickDivisions } from "./subbrick-cache.js?v=20261214-tf2d";

export const BI_MISSING = 0;
const BI_CHILD_EMPTY = 1;
const BI_EMPTY = 2;
const BI_FLAG_COUNT = 3;

const DESKTOP_MAX_CONCURRENT_BRICK_LOADS = 128;
const APPLE_MOBILE_MAX_CONCURRENT_BRICK_LOADS = 32;
const DESKTOP_MAX_BRICKS_PER_BATCH_REQUEST = 32;
const APPLE_MOBILE_MAX_BRICKS_PER_BATCH_REQUEST = 16;
const MAX_PENDING_REQUEST_AGE_FRAMES = 10;
const DESKTOP_ATLAS_MEMORY_BYTES = 2 * 1024 * 1024 * 1024;
const APPLE_MOBILE_ATLAS_MEMORY_BYTES = 256 * 1024 * 1024;
const BATCH_MAGIC = 0x31425642;
const PERSISTENT_BRICK_CACHE_DATABASE = "borgvr-brick-cache-v1";

export class BrickAtlas {
  constructor(device, statusCallback = null, activityCallback = null) {
    this.device = device;
    this.statusCallback = statusCallback;
    this.activityCallback = activityCallback;
    this.generation = 0;
    this.profilingEnabled = false;
    this.profile = createAtlasProfile();
    this.worker = null;
    this.workerRequests = new Map();
    this.nextWorkerRequestID = 1;
    this.persistentCacheEnabled = true;
    this.cacheEpoch = 1;
    this.resetState();
  }

  setProfiling(enabled) {
    this.profilingEnabled = enabled;
    this.profile = createAtlasProfile();
  }

  setPersistentCacheEnabled(enabled) {
    this.persistentCacheEnabled = enabled;
    this.cacheEpoch += 1;
    this.configureWorker();
  }

  clearPersistentCache() {
    if (!this.worker) {
      return Promise.resolve();
    }
    this.cacheEpoch += 1;
    this.configureWorker();
    const requestID = this.nextWorkerRequestID++;
    return new Promise((resolve, reject) => {
      this.workerRequests.set(requestID, {
        resolve: () => {
          this.resetCacheProfileCounters();
          resolve();
        },
        reject
      });
      this.worker.postMessage({
        type: "clearCache",
        requestID,
        database: PERSISTENT_BRICK_CACHE_DATABASE
      });
    });
  }

  resetCacheProfileCounters() {
    this.profile.cacheHits = 0;
    this.profile.cacheHitBytes = 0;
  }

  profileSnapshot() {
    const profile = this.profile;
    const loadedCount = Math.max(1, profile.loadedBricks);
    return {
      textureFormat: this.textureFormat,
      textureBytes: this.texture ? this.brickTextureBytes * this.atlasBricksPerAxis ** 3 : 0,
      bytesPerBrick: this.brickTextureBytes,
      slotCapacity: this.slotCapacity,
      residentBricks: this.loadedBricks.size,
      evictedBricks: this.evictedBricks,
      loads: profile.loadedBricks,
      failed: profile.failedBricks,
      batchRequests: profile.batchRequests,
      compressedMiB: bytesToMiB(profile.compressedBytes),
      decodedMiB: bytesToMiB(profile.decodedBytes),
      uploadedMiB: bytesToMiB(profile.uploadedBytes),
      fetchHeaderMs: profile.fetchHeaderMs,
      fetchBodyMs: profile.fetchBodyMs,
      lz4DecodeMs: profile.lz4DecodeMs,
      uploadPrepareMs: profile.uploadPrepareMs,
      uploadSubmitMs: profile.uploadSubmitMs,
      totalLoadMs: profile.totalLoadMs,
      avgFetchHeaderMs: profile.fetchHeaderMs / loadedCount,
      avgFetchBodyMs: profile.fetchBodyMs / loadedCount,
      avgFetchHeaderMsPerBatch: profile.fetchHeaderMs / Math.max(1, profile.batchRequests),
      avgFetchBodyMsPerBatch: profile.fetchBodyMs / Math.max(1, profile.batchRequests),
      avgLZ4DecodeMs: profile.lz4DecodeMs / Math.max(1, profile.lz4Bricks),
      avgUploadPrepareMs: profile.uploadPrepareMs / loadedCount,
      avgUploadSubmitMs: profile.uploadSubmitMs / loadedCount,
      avgTotalLoadMs: profile.totalLoadMs / loadedCount,
      lz4Bricks: profile.lz4Bricks,
      rawBricks: profile.rawBricks,
      cacheHits: profile.cacheHits,
      cacheHitMiB: bytesToMiB(profile.cacheHitBytes),
      serverBricks: profile.serverBricks,
      serverMiB: bytesToMiB(profile.serverBytes)
    };
  }

  reset(manifest, transferFunctions = null, options = {}) {
    this.generation += 1;
    this.destroy();
    this.resetState();
    this.manifest = manifest;
    this.baseURL = manifest.baseURL;
    this.brickSize = manifest.bricking.brickSize;
    this.componentCount = manifest.volume.componentCount;
    this.bytesPerComponent = manifest.volume.bytesPerComponent;
    this.bytesPerVoxel = this.componentCount * this.bytesPerComponent;
    this.astcBlockSize = astcBlockSize(manifest.volume.channelInterpretation);
    this.uploadASTC = this.astcBlockSize !== 0 && this.brickSize % this.astcBlockSize === 0 &&
      this.device.features.has(ASTC_SLICED_3D_FEATURE);
    this.uncompressedBrickByteLength = this.astcBlockSize
      ? astcBrickLayout(this.brickSize, this.astcBlockSize).byteLength
      : this.brickSize * this.brickSize * this.brickSize * this.bytesPerVoxel;
    this.datasetCompression = normalizeCompressionName(manifest.bricking?.compression) ?? "none";
    this.dataRangeMax = manifest.volume?.dataRange?.[1] ?? ((2 ** (8 * this.bytesPerComponent)) - 1);
    const textureLayout = volumeTextureLayout(this.componentCount, this.bytesPerComponent);
    this.textureFormat = this.uploadASTC ? `astc-${this.astcBlockSize}x${this.astcBlockSize}-unorm` : textureLayout.primaryFormat;
    this.textureBytesPerVoxel = textureLayout.primaryBytesPerVoxel;
    this.secondaryTextureFormat = textureLayout.secondaryFormat;
    this.secondaryTextureBytesPerVoxel = textureLayout.secondaryBytesPerVoxel;
    this.totalBrickCount = manifest.bricks.length;
    this.brickMeta = new Uint32Array(this.totalBrickCount);
    this.brickMeta.fill(BI_MISSING);
    this.brickClassification = classifyBricks(manifest, transferFunctions, options);
    this.brickMeta.set(this.brickClassification.meta);

    const maxTextureBricks = Math.max(1, Math.floor(this.device.limits.maxTextureDimension3D / this.brickSize));
    this.brickTextureBytes = this.uploadASTC ? this.uncompressedBrickByteLength : this.brickSize ** 3 *
      (this.textureBytesPerVoxel + this.secondaryTextureBytesPerVoxel);
    const maxMemoryBricks = Math.max(1, Math.floor(Math.cbrt(atlasMemoryBudgetBytes() / Math.max(1, this.brickTextureBytes))));
    const maxAtlasBricksPerAxis = Math.min(maxTextureBricks, maxMemoryBricks);
    const targetSlots = Math.min(Math.max(1, this.totalBrickCount), maxAtlasBricksPerAxis ** 3);
    this.atlasBricksPerAxis = Math.max(1, Math.min(maxAtlasBricksPerAxis, Math.ceil(Math.cbrt(targetSlots))));
    this.slotCapacity = targetSlots;
    this.textureSize = this.atlasBricksPerAxis * this.brickSize;

    this.texture = this.device.createTexture({
      size: [this.textureSize, this.textureSize, this.textureSize],
      dimension: "3d",
      format: this.textureFormat,
      usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST
    });
    if (this.secondaryTextureFormat) {
      this.secondaryTexture = this.device.createTexture({
        size: [this.textureSize, this.textureSize, this.textureSize],
        dimension: "3d",
        format: this.secondaryTextureFormat,
        usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST
      });
    }
    if (colorInterpretation(manifest.volume.channelInterpretation) !== "rgb" && subbrickDivisions(this.brickSize, manifest.bricking.overlap) > 1) {
      this.subbrickCache = new SubbrickCache(this.device, this);
    }
    const maxStorageBufferBindingSize = this.device.limits.maxStorageBufferBindingSize ?? this.device.limits.maxBufferSize;
    if (this.brickMeta.byteLength > maxStorageBufferBindingSize) {
      throw new Error(`Brick metadata buffer needs ${formatMiB(this.brickMeta.byteLength)}, but WebGPU only allows ${formatMiB(maxStorageBufferBindingSize)} storage-buffer bindings.`);
    }
    this.brickMetaBuffer = this.device.createBuffer({
      size: this.brickMeta.byteLength,
      usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST
    });
    this.device.queue.writeBuffer(this.brickMetaBuffer, 0, this.brickMeta);

    this.freeSlots = Array.from({ length: this.slotCapacity }, (_, index) => index);
    this.createWorker();
    this.configureWorker();
    this.statusCallback?.(
      `Atlas ready: ${this.textureSize}³ ${this.textureFormat}${this.secondaryTextureFormat ? ` + ${this.secondaryTextureFormat}` : ""} voxels, ${this.slotCapacity} slots for ${this.totalBrickCount} bricks`
    );
    this.prefetchCoarsestLevel();
  }

  reclassify(transferFunctions = null, options = {}) {
    if (!this.manifest || !this.brickMetaBuffer || this.brickMeta.length === 0) {
      return;
    }

    this.brickClassification = classifyBricks(this.manifest, transferFunctions, options);
    const nextMeta = new Uint32Array(this.brickClassification.meta);
    for (const [brickID, slot] of this.loadedBricks) {
      if (nextMeta[brickID] === BI_MISSING) {
        nextMeta[brickID] = slot + BI_FLAG_COUNT;
        continue;
      }
      if (this.protectedBrickIDs.has(brickID)) {
        continue;
      }
      this.loadedBricks.delete(brickID);
      this.freeSlots.unshift(slot);
    }
    this.residentOrder = this.residentOrder.filter((brickID) => this.loadedBricks.has(brickID));

    this.brickMeta = nextMeta;
    this.device.queue.writeBuffer(this.brickMetaBuffer, 0, this.brickMeta);

    this.pendingBrickIDs = this.pendingBrickIDs.filter((brickID) => {
      if (brickID < 0 || brickID >= this.totalBrickCount) {
        this.pendingRequestFrames.delete(brickID);
        this.loadingBricks.delete(brickID);
        return false;
      }
      const isStillVisible = this.brickMeta[brickID] !== BI_EMPTY &&
        this.brickMeta[brickID] !== BI_CHILD_EMPTY &&
        !this.loadedBricks.has(brickID);
      if (!isStillVisible) {
        this.pendingRequestFrames.delete(brickID);
        this.loadingBricks.delete(brickID);
      }
      return isStillVisible;
    });
    this.pumpLoads();
  }

  destroy() {
    this.destroyWorker();
    this.texture?.destroy();
    this.secondaryTexture?.destroy();
    this.brickMetaBuffer?.destroy();
    this.subbrickCache?.destroy();
  }

  createWorker() {
    this.destroyWorker();
    if (typeof Worker === "undefined") {
      return;
    }
    try {
      this.worker = new Worker(new URL("./brick-worker.js?v=20261213-native-astc", import.meta.url), { type: "module" });
      this.worker.onmessage = (event) => this.handleWorkerMessage(event.data);
      this.worker.onerror = (event) => {
        for (const request of this.workerRequests.values()) {
          request.reject(new Error(event.message || "Brick worker failed."));
        }
        this.workerRequests.clear();
        this.worker?.terminate();
        this.worker = null;
      };
    } catch {
      this.worker = null;
    }
  }

  persistentCacheConfiguration() {
    return {
      persistentCacheEnabled: this.persistentCacheEnabled,
      persistentCacheDatabase: PERSISTENT_BRICK_CACHE_DATABASE,
      cacheNamespace: this.manifest ? cacheNamespaceForManifest(this.manifest) : ""
    };
  }

  configureWorker() {
    if (!this.worker) {
      return;
    }
    this.worker.postMessage({
      type: "configure",
      config: {
        baseURL: this.baseURL,
        bricks: this.manifest.bricks.map((brick) => ({
          index: brick.index,
          url: brick.url ?? null,
          compression: brick.compression ?? null,
          uncompressedByteLength: brick.uncompressedByteLength ?? null
        })),
        brickSize: this.brickSize,
        componentCount: this.componentCount,
        bytesPerComponent: this.bytesPerComponent,
        bytesPerVoxel: this.bytesPerVoxel,
        textureBytesPerVoxel: this.textureBytesPerVoxel,
        secondaryTextureBytesPerVoxel: this.secondaryTextureBytesPerVoxel,
        dataRangeMax: this.dataRangeMax,
        uncompressedBrickByteLength: this.uncompressedBrickByteLength,
        astcBlockSize: this.astcBlockSize,
        uploadASTC: this.uploadASTC,
        datasetCompression: this.datasetCompression,
        ...this.persistentCacheConfiguration(),
        cacheEpoch: this.cacheEpoch
      }
    });
  }

  destroyWorker() {
    if (this.worker) {
      this.worker.terminate();
      this.worker = null;
    }
    if (this.workerRequests) {
      for (const request of this.workerRequests.values()) {
        request.reject(new Error("Brick worker was reset."));
      }
      this.workerRequests.clear();
    }
  }

  handleWorkerMessage(message) {
    if (!message || !this.workerRequests.has(message.requestID)) {
      return;
    }
    const request = this.workerRequests.get(message.requestID);
    this.workerRequests.delete(message.requestID);
    if (message.type === "batchLoaded") {
      if (message.cacheEpoch === this.cacheEpoch) {
        this.applyWorkerProfile(message.profile);
      }
      request.resolve(message.bricks ?? []);
    } else if (message.type === "batchFailed") {
      const error = new Error(message.error ?? "Brick worker batch failed.");
      if (message.httpStatus) {
        error.httpStatus = message.httpStatus;
      }
      request.reject(error);
    } else if (message.type === "cacheCleared") {
      request.resolve();
    } else if (message.type === "cacheClearFailed") {
      request.reject(new Error(message.error ?? "Persistent brick cache could not be cleared."));
    }
  }

  requestWorkerBatch(brickIDs, generation) {
    if (!this.worker) {
      return null;
    }
    const requestID = this.nextWorkerRequestID++;
    return new Promise((resolve, reject) => {
      this.workerRequests.set(requestID, { resolve, reject });
      this.worker.postMessage({
        type: "loadBatch",
        requestID,
        generation,
        brickIDs
      });
    });
  }

  beginFrame(frameIndex) {
    this.currentFrame = frameIndex;
    this.pruneStalePendingRequests();
  }

  requestBricks(brickIDs, options = {}) {
    if (!this.texture || !this.brickMetaBuffer || !this.baseURL) {
      return;
    }

    const protect = options.protect === true;
    const queueFront = options.queueFront !== false;
    const enqueuedBrickIDs = [];

    for (const brickID of brickIDs) {
      if (protect && brickID >= 0 && brickID < this.totalBrickCount) {
        this.protectedBrickIDs.add(brickID);
      }
      if (this.pendingRequestFrames.has(brickID)) {
        this.pendingRequestFrames.set(brickID, this.currentFrame);
        continue;
      }
      if (this.shouldLoadBrick(brickID)) {
        this.loadingBricks.add(brickID);
        this.pendingRequestFrames.set(brickID, this.currentFrame);
        enqueuedBrickIDs.push(brickID);
      }
    }

    if (enqueuedBrickIDs.length > 0) {
      if (queueFront) {
        this.pendingBrickIDs = enqueuedBrickIDs.concat(this.pendingBrickIDs);
      } else {
        this.pendingBrickIDs.push(...enqueuedBrickIDs);
      }
      this.pumpLoads();
    }
  }

  prefetchCoarsestLevel() {
    const levels = [...(this.manifest.levels ?? [])].sort((a, b) => a.level - b.level);
    const coarsestLevel = levels[levels.length - 1];
    if (!coarsestLevel) {
      return;
    }

    const count = coarsestLevel.brickCount[0] * coarsestLevel.brickCount[1] * coarsestLevel.brickCount[2];
    const brickIDs = [];
    for (let offset = 0; offset < count; offset += 1) {
      brickIDs.push(coarsestLevel.firstBrick + offset);
    }
    this.requestBricks(brickIDs, { protect: true, queueFront: false });
  }

  summary() {
    const emptyTotal = this.brickClassification.emptyCount + this.brickClassification.childEmptyCount;
    const emptyText = emptyTotal > 0
      ? `, empty ${emptyTotal} (${this.brickClassification.emptyCount} plain, ${this.brickClassification.childEmptyCount} child)`
      : "";
    return `atlas ${this.loadedBricks.size}/${this.slotCapacity} (${this.textureFormat}), active ${this.activeLoads}, queued ${this.pendingBrickIDs.length}, evicted ${this.evictedBricks}, stale ${this.droppedStaleRequests}${emptyText}`;
  }

  resetState() {
    this.manifest = null;
    this.baseURL = "";
    this.brickSize = 0;
    this.componentCount = 0;
    this.bytesPerComponent = 0;
    this.bytesPerVoxel = 0;
    this.uncompressedBrickByteLength = 0;
    this.uploadASTC = false;
    this.brickTextureBytes = 0;
    this.dataRangeMax = 1;
    this.textureFormat = "r8unorm";
    this.textureBytesPerVoxel = 1;
    this.secondaryTextureFormat = null;
    this.secondaryTextureBytesPerVoxel = 0;
    this.totalBrickCount = 0;
    this.atlasBricksPerAxis = 0;
    this.slotCapacity = 0;
    this.textureSize = 0;
    this.texture = null;
    this.secondaryTexture = null;
    this.brickMetaBuffer = null;
    this.subbrickCache = null;
    this.brickMeta = new Uint32Array(0);
    this.freeSlots = [];
    this.loadedBricks = new Map();
    this.loadingBricks = new Set();
    this.protectedBrickIDs = new Set();
    this.residentOrder = [];
    this.pendingBrickIDs = [];
    this.pendingRequestFrames = new Map();
    this.activeLoads = 0;
    this.failedLoads = 0;
    this.evictedBricks = 0;
    this.currentFrame = 0;
    this.droppedStaleRequests = 0;
    this.brickClassification = {
      meta: new Uint32Array(0),
      emptyCount: 0,
      childEmptyCount: 0,
      fullyOpaqueCount: 0
    };
  }

  shouldLoadBrick(brickID) {
    if (brickID < 0 || brickID >= this.totalBrickCount) {
      return false;
    }
    if (this.loadedBricks.has(brickID) || this.loadingBricks.has(brickID)) {
      return false;
    }
    if (this.brickMeta[brickID] === BI_EMPTY || this.brickMeta[brickID] === BI_CHILD_EMPTY) {
      return false;
    }
    return this.freeSlots.length > 0 || this.hasEvictableSlot();
  }

  pumpLoads() {
    const generation = this.generation;
    const maxConcurrentLoads = maxConcurrentBrickLoads();
    const batchRequestLimit = maxBricksPerBatchRequest();
    this.pruneStalePendingRequests();
    while (this.activeLoads < maxConcurrentLoads &&
           this.pendingBrickIDs.length > 0 &&
           (this.freeSlots.length > 0 || this.hasEvictableSlot())) {
      const batchIDs = [];
      const batchLimit = Math.min(
        batchRequestLimit,
        maxConcurrentLoads - this.activeLoads
      );
      while (batchIDs.length < batchLimit && this.pendingBrickIDs.length > 0) {
        const brickID = this.pendingBrickIDs.shift();
        this.pendingRequestFrames.delete(brickID);
        batchIDs.push(brickID);
      }

      if (batchIDs.length === 0) {
        break;
      }

      this.activeLoads += batchIDs.length;
      this.loadBrickBatch(batchIDs, generation)
        .catch((error) => {
          if (generation !== this.generation) {
            return;
          }
          this.profile.failedBricks += batchIDs.length;
          this.failedLoads += batchIDs.length;
          this.statusCallback?.(`Atlas brick batch failed: ${error.message ?? String(error)}`);
        })
        .finally(() => {
          if (generation !== this.generation) {
            return;
          }
          this.activeLoads -= batchIDs.length;
          batchIDs.forEach((brickID) => this.loadingBricks.delete(brickID));
          this.pumpLoads();
        });
    }
  }

  pruneStalePendingRequests() {
    if (this.pendingBrickIDs.length === 0) {
      return;
    }

    const retainedBrickIDs = [];
    for (const brickID of this.pendingBrickIDs) {
      const lastRequestedFrame = this.pendingRequestFrames.get(brickID);
      if (this.protectedBrickIDs.has(brickID) ||
          (lastRequestedFrame !== undefined &&
           this.currentFrame - lastRequestedFrame <= MAX_PENDING_REQUEST_AGE_FRAMES)) {
        retainedBrickIDs.push(brickID);
      } else {
        this.loadingBricks.delete(brickID);
        this.pendingRequestFrames.delete(brickID);
        this.droppedStaleRequests += 1;
      }
    }
    this.pendingBrickIDs = retainedBrickIDs;
  }

  async loadBrickBatch(brickIDs, generation = this.generation) {
    const batchStart = now();
    let preparedBricks;
    try {
      preparedBricks = await this.fetchPreparedBrickBatch(brickIDs, generation);
    } catch (error) {
      if (error?.httpStatus !== 404) {
        throw error;
      }
      await Promise.all(brickIDs.map((brickID) => this.loadBrick(brickID, generation)));
      return;
    }

    if (generation !== this.generation) {
      return;
    }

    for (const preparedBrick of preparedBricks) {
      const brickID = preparedBrick.brickID;
      if (brickID < 0 || brickID >= this.totalBrickCount) {
        continue;
      }
      if (this.brickMeta[brickID] === BI_EMPTY || this.brickMeta[brickID] === BI_CHILD_EMPTY) {
        continue;
      }

      const slot = this.acquireSlot();
      if (slot === undefined) {
        continue;
      }

      try {
        this.uploadPreparedBrick(slot, preparedBrick);
      } catch (error) {
        this.freeSlots.unshift(slot);
        throw error;
      }
      if (generation !== this.generation) {
        this.freeSlots.unshift(slot);
        return;
      }

      this.loadedBricks.set(brickID, slot);
      this.residentOrder.push(brickID);
      this.brickMeta[brickID] = slot + BI_FLAG_COUNT;
      this.device.queue.writeBuffer(
        this.brickMetaBuffer,
        brickID * Uint32Array.BYTES_PER_ELEMENT,
        new Uint32Array([this.brickMeta[brickID]])
      );
      this.profile.loadedBricks += 1;
    }

    this.recordProfile("totalLoadMs", now() - batchStart);
    this.activityCallback?.();

    if (this.loadedBricks.size === 1 || this.loadedBricks.size % 16 === 0) {
      this.statusCallback?.(`Atlas loaded ${this.loadedBricks.size}/${this.slotCapacity} slots`);
    }
  }

  async fetchPreparedBrickBatch(brickIDs, generation) {
    const workerResult = this.requestWorkerBatch(brickIDs, generation);
    if (workerResult) {
      return workerResult;
    }

    const brickDataByID = brickIDs.length === 1
      ? new Map([[brickIDs[0], await this.fetchBrickData(this.manifest.bricks[brickIDs[0]])]])
      : await this.fetchBrickBatchData(brickIDs);
    const preparedBricks = [];
    for (const brickID of brickIDs) {
      const brickData = brickDataByID.get(brickID);
      if (!brickData) {
        continue;
      }
      preparedBricks.push({
        brickID,
        ...this.prepareBrickUploadData(brickData)
      });
    }
    return preparedBricks;
  }

  async loadBrick(brickID, generation = this.generation) {
    const loadStart = now();
    const brick = this.manifest.bricks[brickID];
    if (!brick) {
      return;
    }

    const slot = this.acquireSlot();
    if (slot === undefined) {
      return;
    }

    let brickData;
    try {
      brickData = await this.fetchBrickData(brick);
      if (generation !== this.generation) {
        return;
      }
      if (this.brickMeta[brickID] === BI_EMPTY || this.brickMeta[brickID] === BI_CHILD_EMPTY) {
        this.freeSlots.unshift(slot);
        return;
      }
      this.uploadBrick(slot, brickData);
    } catch (error) {
      if (generation === this.generation) {
        this.freeSlots.unshift(slot);
      }
      throw error;
    }
    if (generation !== this.generation) {
      return;
    }
    this.recordProfile("totalLoadMs", now() - loadStart);
    this.profile.loadedBricks += 1;
    this.loadedBricks.set(brickID, slot);
    this.residentOrder.push(brickID);
    this.brickMeta[brickID] = slot + BI_FLAG_COUNT;
    this.device.queue.writeBuffer(
      this.brickMetaBuffer,
      brickID * Uint32Array.BYTES_PER_ELEMENT,
      new Uint32Array([this.brickMeta[brickID]])
    );
    this.activityCallback?.();

    if (this.loadedBricks.size === 1 || this.loadedBricks.size % 16 === 0) {
      this.statusCallback?.(`Atlas loaded ${this.loadedBricks.size}/${this.slotCapacity} slots`);
    }
  }

  hasEvictableSlot() {
    for (const brickID of this.residentOrder) {
      if (!this.protectedBrickIDs.has(brickID) && this.loadedBricks.has(brickID)) {
        return true;
      }
    }
    return false;
  }

  acquireSlot() {
    const freeSlot = this.freeSlots.shift();
    if (freeSlot !== undefined) {
      return freeSlot;
    }
    return this.evictOldestBrick();
  }

  evictOldestBrick() {
    while (this.residentOrder.length > 0) {
      const brickID = this.residentOrder.shift();
      if (this.protectedBrickIDs.has(brickID)) {
        continue;
      }

      const slot = this.loadedBricks.get(brickID);
      if (slot === undefined) {
        continue;
      }

      this.loadedBricks.delete(brickID);
      this.brickMeta[brickID] = BI_MISSING;
      this.device.queue.writeBuffer(
        this.brickMetaBuffer,
        brickID * Uint32Array.BYTES_PER_ELEMENT,
        new Uint32Array([BI_MISSING])
      );
      this.evictedBricks += 1;
      return slot;
    }
    return undefined;
  }

  async fetchBrickData(brick) {
    const brickName = String(brick.index).padStart(6, "0");
    const url = new URL(brick.url ?? `bricks/${brickName}`, this.baseURL);
    const fetchStart = now();
    let response = await fetch(url, { credentials: "same-origin" });
    let requestedURL = url;
    if (!response.ok && response.status === 404 && !brick.url) {
      const extension = this.effectiveBrickCompression(brick) === "lz4" ? "lz4" : "bin";
      requestedURL = new URL(`bricks/${brickName}.${extension}`, this.baseURL);
      response = await fetch(requestedURL, { credentials: "same-origin" });
    }
    this.recordProfile("fetchHeaderMs", now() - fetchStart);
    if (!response.ok) {
      throw new Error(`HTTP ${response.status} while loading ${requestedURL.pathname}`);
    }
    const bodyStart = now();
    const data = new Uint8Array(await response.arrayBuffer());
    this.recordProfile("fetchBodyMs", now() - bodyStart);
    this.profile.compressedBytes += data.byteLength;
    this.profile.serverBricks += 1;
    this.profile.serverBytes += data.byteLength;
    const uncompressedByteLength = this.uncompressedByteLengthFor(brick);

    if (this.shouldDecompressBrick(brick, data)) {
      const decodeStart = now();
      const decoded = decodeAppleLZ4(data, uncompressedByteLength);
      this.recordProfile("lz4DecodeMs", now() - decodeStart);
      this.profile.decodedBytes += decoded.byteLength;
      this.profile.lz4Bricks += 1;
      return this.uploadASTC ? decoded : decodeASTCBrick(decoded, this.brickSize, this.componentCount, this.astcBlockSize);
    }
    if (data.byteLength !== uncompressedByteLength) {
      throw new Error(`raw brick has ${data.byteLength} bytes, expected ${uncompressedByteLength}`);
    }
    this.profile.decodedBytes += data.byteLength;
    this.profile.rawBricks += 1;
    return this.uploadASTC ? data : decodeASTCBrick(data, this.brickSize, this.componentCount, this.astcBlockSize);
  }

  async fetchBrickBatchData(brickIDs) {
    const url = new URL("bricks.batch", this.baseURL);
    url.searchParams.set("ids", brickIDs.join(","));
    const fetchStart = now();
    const response = await fetch(url, { credentials: "same-origin" });
    this.recordProfile("fetchHeaderMs", now() - fetchStart);
    if (!response.ok) {
      const error = new Error(`HTTP ${response.status} while loading brick batch`);
      error.httpStatus = response.status;
      throw error;
    }

    const bodyStart = now();
    const batchData = new Uint8Array(await response.arrayBuffer());
    this.recordProfile("fetchBodyMs", now() - bodyStart);
    this.profile.batchRequests += 1;

    const view = new DataView(batchData.buffer, batchData.byteOffset, batchData.byteLength);
    if (batchData.byteLength < 8 || view.getUint32(0, true) !== BATCH_MAGIC) {
      throw new Error("Invalid BorgVR brick batch header.");
    }

    const count = view.getUint32(4, true);
    const tableByteLength = 8 + count * 12;
    if (batchData.byteLength < tableByteLength) {
      throw new Error("Truncated BorgVR brick batch table.");
    }

    const bricksByID = new Map();
    for (let index = 0; index < count; index += 1) {
      const entryOffset = 8 + index * 12;
      const brickID = view.getUint32(entryOffset, true);
      const dataOffset = view.getUint32(entryOffset + 4, true);
      const byteLength = view.getUint32(entryOffset + 8, true);
      if (dataOffset < tableByteLength || dataOffset + byteLength > batchData.byteLength) {
        throw new Error("Invalid BorgVR brick batch entry.");
      }

      const brick = this.manifest.bricks[brickID];
      if (!brick) {
        continue;
      }
      const storedData = batchData.subarray(dataOffset, dataOffset + byteLength);
      this.profile.compressedBytes += storedData.byteLength;
      this.profile.serverBricks += 1;
      this.profile.serverBytes += storedData.byteLength;
      const uncompressedByteLength = this.uncompressedByteLengthFor(brick);
      if (this.shouldDecompressBrick(brick, storedData)) {
        const decodeStart = now();
        const decoded = decodeAppleLZ4(storedData, uncompressedByteLength);
        this.recordProfile("lz4DecodeMs", now() - decodeStart);
        this.profile.decodedBytes += decoded.byteLength;
        this.profile.lz4Bricks += 1;
        bricksByID.set(brickID, this.uploadASTC ? decoded : decodeASTCBrick(decoded, this.brickSize, this.componentCount, this.astcBlockSize));
      } else {
        if (storedData.byteLength !== uncompressedByteLength) {
          throw new Error(`raw brick ${brickID} has ${storedData.byteLength} bytes, expected ${uncompressedByteLength}`);
        }
        this.profile.decodedBytes += storedData.byteLength;
        this.profile.rawBricks += 1;
        bricksByID.set(brickID, this.uploadASTC ? storedData : decodeASTCBrick(storedData, this.brickSize, this.componentCount, this.astcBlockSize));
      }
    }
    return bricksByID;
  }

  shouldDecompressBrick(brick, data) {
    return this.effectiveBrickCompression(brick) === "lz4" &&
      data.byteLength < this.uncompressedByteLengthFor(brick);
  }

  uncompressedByteLengthFor(brick) {
    return brick.uncompressedByteLength ?? this.uncompressedBrickByteLength;
  }

  effectiveBrickCompression(brick) {
    const brickCompression = normalizeCompressionName(brick.compression);
    if (brickCompression && brickCompression !== "per-brick") {
      return brickCompression;
    }
    return this.datasetCompression === "per-brick" ? "lz4" : this.datasetCompression;
  }

  uploadBrick(slot, brickData) {
    this.uploadPreparedBrick(slot, this.prepareBrickUploadData(brickData));
  }

  prepareBrickUploadData(brickData) {
    if (this.uploadASTC) {
      const upload = prepareASTCBrickUpload(brickData, this.brickSize, this.astcBlockSize);
      this.profile.uploadedBytes += brickData.byteLength;
      return upload;
    }
    const prepareStart = now();
    const bytesPerRow = align(this.brickSize * this.textureBytesPerVoxel, 256);
    const rowsPerImage = this.brickSize;
    const paddedData = new Uint8Array(bytesPerRow * rowsPerImage * this.brickSize);
    const secondaryBytesPerRow = this.secondaryTexture
      ? align(this.brickSize * this.secondaryTextureBytesPerVoxel, 256)
      : 0;
    const secondaryData = this.secondaryTexture
      ? new Uint8Array(secondaryBytesPerRow * rowsPerImage * this.brickSize)
      : null;
    const sourceBytesPerRow = this.brickSize * this.bytesPerVoxel;

    for (let z = 0; z < this.brickSize; z += 1) {
      for (let y = 0; y < this.brickSize; y += 1) {
        const sourceOffset = (z * this.brickSize + y) * sourceBytesPerRow;
        const destinationOffset = (z * rowsPerImage + y) * bytesPerRow;
        const secondaryDestinationOffset = (z * rowsPerImage + y) * secondaryBytesPerRow;
        for (let x = 0; x < this.brickSize; x += 1) {
          const sourceVoxelOffset = sourceOffset + x * this.bytesPerVoxel;
          const primaryVoxelOffset = destinationOffset + x * this.textureBytesPerVoxel;
          const primaryComponentCount = Math.min(this.componentCount, 2);
          const primaryByteCount = this.bytesPerComponent === 1
            ? this.componentCount
            : primaryComponentCount * this.bytesPerComponent;
          paddedData.set(
            brickData.subarray(sourceVoxelOffset, sourceVoxelOffset + primaryByteCount),
            primaryVoxelOffset
          );
          if (secondaryData) {
            const secondarySourceOffset = sourceVoxelOffset + 2 * this.bytesPerComponent;
            const secondaryByteCount = (this.componentCount - 2) * this.bytesPerComponent;
            secondaryData.set(
              brickData.subarray(secondarySourceOffset, secondarySourceOffset + secondaryByteCount),
              secondaryDestinationOffset + x * this.secondaryTextureBytesPerVoxel
            );
          }
        }
      }
    }
    this.recordProfile("uploadPrepareMs", now() - prepareStart);
    this.profile.uploadedBytes += paddedData.byteLength + (secondaryData?.byteLength ?? 0);
    return {
      data: paddedData,
      bytesPerRow,
      rowsPerImage,
      secondaryData,
      secondaryBytesPerRow
    };
  }

  uploadPreparedBrick(slot, preparedBrick) {
    this.subbrickCache?.invalidate(slot);
    const origin = this.slotOrigin(slot);
    const uploadStart = now();
    this.device.queue.writeTexture(
      { texture: this.texture, origin },
      preparedBrick.data,
      { bytesPerRow: preparedBrick.bytesPerRow, rowsPerImage: preparedBrick.rowsPerImage },
      [this.brickSize, this.brickSize, this.brickSize]
    );
    if (this.secondaryTexture && preparedBrick.secondaryData) {
      this.device.queue.writeTexture(
        { texture: this.secondaryTexture, origin },
        preparedBrick.secondaryData,
        {
          bytesPerRow: preparedBrick.secondaryBytesPerRow,
          rowsPerImage: preparedBrick.rowsPerImage
        },
        [this.brickSize, this.brickSize, this.brickSize]
      );
    }
    this.recordProfile("uploadSubmitMs", now() - uploadStart);
  }

  slotOrigin(slot) {
    const x = slot % this.atlasBricksPerAxis;
    const y = Math.floor(slot / this.atlasBricksPerAxis) % this.atlasBricksPerAxis;
    const z = Math.floor(slot / (this.atlasBricksPerAxis * this.atlasBricksPerAxis));
    return {
      x: x * this.brickSize,
      y: y * this.brickSize,
      z: z * this.brickSize
    };
  }

  recordProfile(key, value) {
    if (this.profilingEnabled) {
      this.profile[key] += value;
    }
  }

  applyWorkerProfile(profile) {
    if (!profile) {
      return;
    }
    for (const key of Object.keys(this.profile)) {
      if (this.profilingEnabled || alwaysCollectedProfileKeys.has(key)) {
        this.profile[key] += profile[key] ?? 0;
      }
    }
  }
}

const alwaysCollectedProfileKeys = new Set([
  "cacheHits",
  "cacheHitBytes",
  "serverBricks",
  "serverBytes",
  "batchRequests",
  "fetchHeaderMs",
  "fetchBodyMs"
]);

function createAtlasProfile() {
  return {
    loadedBricks: 0,
    failedBricks: 0,
    batchRequests: 0,
    lz4Bricks: 0,
    rawBricks: 0,
    compressedBytes: 0,
    decodedBytes: 0,
    uploadedBytes: 0,
    fetchHeaderMs: 0,
    fetchBodyMs: 0,
    lz4DecodeMs: 0,
    uploadPrepareMs: 0,
    uploadSubmitMs: 0,
    totalLoadMs: 0,
    cacheHits: 0,
    cacheHitBytes: 0,
    serverBricks: 0,
    serverBytes: 0
  };
}

function classifyBricks(manifest, transferFunctions, options = {}) {
  const bricks = manifest.bricks ?? [];
  const meta = new Uint32Array(bricks.length);
  meta.fill(BI_MISSING);
  const renderMode = options.renderMode ?? 0;
  const interpretation = colorInterpretation(manifest.volume?.channelInterpretation);
  const color = interpretation === "rgb" || interpretation === "rgba";
  const epsilon = Number.isFinite(options.alphaEpsilon) ? Math.min(1, Math.max(0, options.alphaEpsilon)) : 0;

  const activeTransferFunctions = Array.isArray(transferFunctions)
    ? transferFunctions.filter(Boolean)
    : (transferFunctions ? [transferFunctions] : []);
  if (!color && activeTransferFunctions.length === 0 && renderMode !== 2) {
    return { meta, emptyCount: 0, childEmptyCount: 0, fullyOpaqueCount: 0 };
  }

  const range = manifest.volume?.valueRange ?? manifest.volume?.dataRange ?? [0, 255];
  const rangeMax = Math.max(1, range[1] ?? 255);
  const componentRanges = manifest.volume?.componentRanges ?? [];
  const levels = [...(manifest.levels ?? [])].sort((a, b) => a.level - b.level);
  const childTable = buildChildTable(levels, bricks.length);
  const empty = new Array(bricks.length).fill(false);
  const fullyOpaque = new Array(bricks.length).fill(false);

  for (const brick of bricks) {
    const minValue = brick.min ?? brick.minValue ?? 0;
    const maxValue = brick.max ?? brick.maxValue ?? minValue;
    if (color) {
      const maximum = brick.componentRanges?.[0]?.[1];
      empty[brick.index] = interpretation === "rgba" && maximum !== undefined &&
        (maximum === 0 || maximum / 255 < epsilon);
      fullyOpaque[brick.index] = interpretation === "rgb" || (brick.componentRanges?.[0]?.[0] === 255);
    } else if (renderMode === 2) {
      const isoRawValue = options.isoRawValue ?? clamp(options.isoValue ?? 0.5, 0, 1) * rangeMax;
      const scalarMaximum = Array.isArray(brick.componentRanges) && brick.componentRanges.length > 0
        ? Math.min(...brick.componentRanges.map((channelRange) => channelRange?.[1] ?? maxValue))
        : maxValue;
      empty[brick.index] = scalarMaximum < isoRawValue;
      fullyOpaque[brick.index] = false;
    } else {
      empty[brick.index] = activeTransferFunctions.every(
        (transferFunction, channel) => {
          const channelRange = brick.componentRanges?.[channel];
          const componentRange = componentRanges[channel];
          if (!channelRange || !componentRange) {
            return false;
          }
          const componentRangeMax = Math.max(1, componentRange[1] ?? 1);
          const bounds = manifest.gradientBounds;
          const offset = (brick.index * componentRanges.length + channel) * 2;
          const gradient = transferFunction.height > 1 && bounds?.length === bricks.length * componentRanges.length * 2
            ? [bounds[offset], bounds[offset + 1]] : null;
          return transferFunction.isRangeEmpty(channelRange[0], channelRange[1], componentRangeMax, gradient);
        }
      );
      fullyOpaque[brick.index] = activeTransferFunctions.some(
        (transferFunction, channel) => {
          const channelRange = brick.componentRanges?.[channel];
          const componentRange = componentRanges[channel];
          if (!channelRange || !componentRange) {
            return false;
          }
          const componentRangeMax = Math.max(1, componentRange[1] ?? 1);
          return transferFunction.isRangeFullyOpaque(channelRange[0], channelRange[1], componentRangeMax);
        }
      );
    }
  }

  for (const level of levels) {
    for (let z = 0; z < level.brickCount[2]; z += 1) {
      for (let y = 0; y < level.brickCount[1]; y += 1) {
        for (let x = 0; x < level.brickCount[0]; x += 1) {
          const index = level.firstBrick + x + y * level.brickCount[0] + z * level.brickCount[0] * level.brickCount[1];
          if (!empty[index]) {
            continue;
          }
          const children = childTable[index] ?? [];
          const childrenAreEmpty = children.every((childIndex) => meta[childIndex] === BI_CHILD_EMPTY);
          meta[index] = childrenAreEmpty ? BI_CHILD_EMPTY : BI_EMPTY;
        }
      }
    }
  }

  let emptyCount = 0;
  let childEmptyCount = 0;
  let fullyOpaqueCount = 0;
  for (let index = 0; index < meta.length; index += 1) {
    if (meta[index] === BI_EMPTY) {
      emptyCount += 1;
    } else if (meta[index] === BI_CHILD_EMPTY) {
      childEmptyCount += 1;
    }
    if (fullyOpaque[index]) {
      fullyOpaqueCount += 1;
    }
  }

  return { meta, emptyCount, childEmptyCount, fullyOpaqueCount };
}

function volumeTextureLayout(componentCount, bytesPerComponent) {
  if (componentCount < 1 || componentCount > 4) {
    throw new Error(`WebGPU supports one to four volume channels, not ${componentCount}.`);
  }
  if (bytesPerComponent === 4) {
    if (componentCount !== 1) {
      throw new Error("Multi-channel volumes with more than 16 bits per channel are not supported.");
    }
    return {
      primaryFormat: "rgba8unorm",
      primaryBytesPerVoxel: 4,
      secondaryFormat: null,
      secondaryBytesPerVoxel: 0
    };
  }
  if (bytesPerComponent === 1) {
    return {
      primaryFormat: componentCount === 1
        ? "r8unorm"
        : (componentCount === 2 ? "rg8unorm" : "rgba8unorm"),
      primaryBytesPerVoxel: componentCount === 1 ? 1 : (componentCount === 2 ? 2 : 4),
      secondaryFormat: null,
      secondaryBytesPerVoxel: 0
    };
  }
  if (bytesPerComponent === 2) {
    return {
      primaryFormat: componentCount === 1 ? "rg8unorm" : "rgba8unorm",
      primaryBytesPerVoxel: componentCount === 1 ? 2 : 4,
      secondaryFormat: componentCount >= 3
        ? (componentCount === 3 ? "rg8unorm" : "rgba8unorm")
        : null,
      secondaryBytesPerVoxel: componentCount === 3 ? 2 : (componentCount === 4 ? 4 : 0)
    };
  }
  throw new Error(`Unsupported volume format: ${componentCount} x ${8 * bytesPerComponent}-bit.`);
}

function clamp(value, min, max) {
  return Math.min(max, Math.max(min, value));
}

function normalizeCompressionName(value) {
  if (value === "lz4" || value === "none" || value === "per-brick") {
    return value;
  }
  return null;
}

function cacheNamespaceForManifest(manifest) {
  const volume = manifest.volume ?? {};
  const bricking = manifest.bricking ?? {};
  const datasetID = manifest.id ?? manifest.ID ?? manifest.uniqueID ?? manifest.uniqueId ?? manifest.uuid ?? manifest.datasetID ?? manifest.name ?? "dataset";
  return [
    String(datasetID),
    String(bricking.brickSize ?? ""),
    String(bricking.overlap ?? ""),
    String(bricking.compression ?? ""),
    String(volume.componentCount ?? ""),
    String(volume.bytesPerComponent ?? ""),
    String((manifest.bricks ?? []).length)
  ].join("|");
}

function atlasMemoryBudgetBytes() {
  return isAppleMobileDevice() ? APPLE_MOBILE_ATLAS_MEMORY_BYTES : DESKTOP_ATLAS_MEMORY_BYTES;
}

function maxConcurrentBrickLoads() {
  return isAppleMobileDevice() ? APPLE_MOBILE_MAX_CONCURRENT_BRICK_LOADS : DESKTOP_MAX_CONCURRENT_BRICK_LOADS;
}

function maxBricksPerBatchRequest() {
  return isAppleMobileDevice() ? APPLE_MOBILE_MAX_BRICKS_PER_BATCH_REQUEST : DESKTOP_MAX_BRICKS_PER_BATCH_REQUEST;
}

function isAppleMobileDevice() {
  const nav = globalThis.navigator ?? {};
  const userAgent = nav.userAgent || "";
  const platform = nav.platform || "";
  return /iPhone|iPad|iPod/.test(userAgent) ||
    (platform === "MacIntel" && nav.maxTouchPoints > 1);
}

function formatMiB(byteCount) {
  return `${(byteCount / (1024 * 1024)).toFixed(1)} MiB`;
}

function bytesToMiB(byteCount) {
  return byteCount / (1024 * 1024);
}

function now() {
  return performance.now();
}

function buildChildTable(levels, totalBrickCount) {
  const childTable = Array.from({ length: totalBrickCount }, () => []);
  const childFactor = 2;

  for (let levelIndex = 1; levelIndex < levels.length; levelIndex += 1) {
    const prevLevel = levels[levelIndex - 1];
    const currLevel = levels[levelIndex];
    const prevSizeX = prevLevel.brickCount[0];
    const prevSizeY = prevLevel.brickCount[1];
    const prevSizeZ = prevLevel.brickCount[2];
    const prevBricksPerLayer = prevSizeX * prevSizeY;
    const prevOffset = prevLevel.firstBrick;
    const currSizeX = currLevel.brickCount[0];
    const currSizeY = currLevel.brickCount[1];
    const currSizeZ = currLevel.brickCount[2];
    const currOffset = currLevel.firstBrick;

    for (let z = 0; z < currSizeZ; z += 1) {
      for (let y = 0; y < currSizeY; y += 1) {
        for (let x = 0; x < currSizeX; x += 1) {
          const currBrickIndex = currOffset + z * currSizeX * currSizeY + y * currSizeX + x;
          const maxZ = Math.min((z + 1) * childFactor, prevSizeZ);
          const maxY = Math.min((y + 1) * childFactor, prevSizeY);
          const maxX = Math.min((x + 1) * childFactor, prevSizeX);

          for (let nz = z * childFactor; nz < maxZ; nz += 1) {
            for (let ny = y * childFactor; ny < maxY; ny += 1) {
              for (let nx = x * childFactor; nx < maxX; nx += 1) {
                childTable[currBrickIndex].push(prevOffset + nz * prevBricksPerLayer + ny * prevSizeX + nx);
              }
            }
          }
        }
      }
    }
  }

  return childTable;
}

function align(value, alignment) {
  return Math.ceil(value / alignment) * alignment;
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
