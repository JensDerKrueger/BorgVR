import { decodeAppleLZ4 } from "./lz4.js?v=20260911-worker";
import { astcBlockSize, astcBrickLayout, decodeASTCBrick, prepareASTCBrickUpload } from "./astc.js?v=20261213-native-astc";

const BATCH_MAGIC = 0x31425642;
const DEFAULT_CACHE_DATABASE = "borgvr-brick-cache-v1";
const CACHE_STORE = "bricks";
const CACHE_EVICTION_EXTRA_BYTES = 8 * 1024 * 1024;

let config = null;
let exportCacheDisabled = false;

self.addEventListener("message", (event) => {
  const message = event.data;
  if (message?.type === "configure") {
    config = message.config;
    return;
  }
  if (message?.type === "clearCache") {
    clearPersistentBrickCache(message.database)
      .then(() => {
        self.postMessage({
          type: "cacheCleared",
          requestID: message.requestID ?? 0
        });
      })
      .catch((error) => {
        self.postMessage({
          type: "cacheClearFailed",
          requestID: message.requestID ?? 0,
          error: error.message ?? String(error)
        });
      });
    return;
  }
  if (message?.type === "disableExportCache") {
    exportCacheDisabled = true;
    return;
  }
  if (message?.type === "exportNRRD") {
    exportVolume(message.manifest, message.level, message.cache).then((blob) => {
      self.postMessage({ type: "exportComplete", blob });
    }).catch((error) => {
      self.postMessage({ type: "exportFailed", error: error.message ?? String(error) });
    });
    return;
  }
  if (message?.type === "loadBatch") {
    loadBatch(message).catch((error) => {
      self.postMessage({
        type: "batchFailed",
        requestID: message.requestID,
        generation: message.generation,
        error: error.message ?? String(error),
        httpStatus: error.httpStatus ?? 0
      });
    });
  }
});

async function exportVolume(manifest, level, cache) {
  const { exportNRRD } = await import("./nrrd-export.js?v=2");
  const { brickSize, compression } = manifest.bricking;
  const { componentCount, bytesPerComponent, channelInterpretation } = manifest.volume;
  const block = astcBlockSize(channelInterpretation);
  const cfg = {
    ...cache, persistentCacheReadOnly: true,
    baseURL: manifest.baseURL, bricks: [], brickSize, componentCount, astcBlockSize: block,
    datasetCompression: normalizeCompressionName(compression) ?? "none",
    uncompressedBrickByteLength: block ? astcBrickLayout(brickSize, block).byteLength : brickSize ** 3 * componentCount * bytesPerComponent
  };
  // Read existing cached bricks without filling or evicting the renderer's cache.
  const profile = createProfile();
  let lastPercent = -1;
  return exportNRRD(manifest, level, async (ids) => {
    if (exportCacheDisabled) cfg.persistentCacheEnabled = false;
    for (const id of ids) cfg.bricks[id] = manifest.bricks?.[id] ?? { index: id };
    try {
      return await (ids.length === 1 ? fetchSingleBrick(cfg, ids[0], profile) : fetchBatchBricks(cfg, ids, profile));
    } finally {
      cfg.bricks = [];
    }
  }, (progress) => {
    const percent = Math.floor(progress * 100);
    if (percent === lastPercent) return;
    lastPercent = percent;
    self.postMessage({ type: "exportProgress", percent });
  });
}

async function loadBatch(message) {
  if (!config) {
    throw new Error("Brick worker is not configured.");
  }
  const requestConfig = config;

  const profile = createProfile();
  const decodedBricks = message.brickIDs.length === 1
    ? await fetchSingleBrick(requestConfig, message.brickIDs[0], profile)
    : await fetchBatchBricks(requestConfig, message.brickIDs, profile);
  const preparedBricks = [];
  const transferBuffers = new Set();

  for (const brickID of message.brickIDs) {
    const brickData = decodedBricks.get(brickID);
    if (!brickData) {
      continue;
    }
    const prepareStart = now();
    const prepared = prepareBrickUploadData(requestConfig, brickData);
    profile.uploadPrepareMs += now() - prepareStart;
    profile.uploadedBytes += prepared.data.byteLength + (prepared.secondaryData?.byteLength ?? 0);
    preparedBricks.push({
      brickID,
      data: prepared.data,
      bytesPerRow: prepared.bytesPerRow,
      rowsPerImage: prepared.rowsPerImage,
      secondaryData: prepared.secondaryData,
      secondaryBytesPerRow: prepared.secondaryBytesPerRow
    });
    transferBuffers.add(prepared.data.buffer);
    if (prepared.secondaryData) {
      transferBuffers.add(prepared.secondaryData.buffer);
    }
  }

  self.postMessage({
    type: "batchLoaded",
    requestID: message.requestID,
    generation: message.generation,
    cacheEpoch: requestConfig.cacheEpoch,
    bricks: preparedBricks,
    profile
  }, [...transferBuffers]);
}

async function fetchBatchBricks(cfg, brickIDs, profile) {
  const cachedBricks = await readCachedBricks(cfg, brickIDs, profile);
  const missingBrickIDs = brickIDs.filter((brickID) => !cachedBricks.has(brickID));
  if (missingBrickIDs.length === 0) {
    return cachedBricks;
  }

  const url = new URL("bricks.batch", cfg.baseURL);
  url.searchParams.set("ids", missingBrickIDs.join(","));
  const fetchStart = now();
  const response = await fetch(url, { credentials: "same-origin" });
  profile.fetchHeaderMs += now() - fetchStart;

  if (!response.ok) {
    if (response.status === 404) {
      const entries = await Promise.all(missingBrickIDs.map((brickID) => fetchSingleBrick(cfg, brickID, profile)));
      const bricksByID = new Map(cachedBricks);
      for (const entry of entries) {
        for (const [brickID, brickData] of entry) {
          bricksByID.set(brickID, brickData);
        }
      }
      return bricksByID;
    }
    const error = new Error(`HTTP ${response.status} while loading brick batch`);
    error.httpStatus = response.status;
    throw error;
  }

  const bodyStart = now();
  const batchData = new Uint8Array(await response.arrayBuffer());
  profile.fetchBodyMs += now() - bodyStart;
  profile.batchRequests += 1;

  const view = new DataView(batchData.buffer, batchData.byteOffset, batchData.byteLength);
  if (batchData.byteLength < 8 || view.getUint32(0, true) !== BATCH_MAGIC) {
    throw new Error("Invalid BorgVR brick batch header.");
  }

  const count = view.getUint32(4, true);
  const tableByteLength = 8 + count * 12;
  if (batchData.byteLength < tableByteLength) {
    throw new Error("Truncated BorgVR brick batch table.");
  }

  const bricksByID = new Map(cachedBricks);
  const cacheWrites = [];
  for (let index = 0; index < count; index += 1) {
    const entryOffset = 8 + index * 12;
    const brickID = view.getUint32(entryOffset, true);
    const dataOffset = view.getUint32(entryOffset + 4, true);
    const byteLength = view.getUint32(entryOffset + 8, true);
    if (dataOffset < tableByteLength || dataOffset + byteLength > batchData.byteLength) {
      throw new Error("Invalid BorgVR brick batch entry.");
    }

    const brick = cfg.bricks[brickID];
    if (!brick) {
      continue;
    }
    const storedData = batchData.subarray(dataOffset, dataOffset + byteLength);
    cacheWrites.push({ brickID, data: storedData });
    profile.serverBricks += 1;
    profile.serverBytes += storedData.byteLength;
    bricksByID.set(brickID, decodeStoredBrick(cfg, brick, storedData, profile));
  }
  await writeCachedStoredBricks(cfg, cacheWrites, profile);
  return bricksByID;
}

async function fetchSingleBrick(cfg, brickID, profile) {
  const brick = cfg.bricks[brickID];
  if (!brick) {
    return new Map();
  }
  const cachedData = await readCachedStoredBrick(cfg, brickID, profile);
  if (cachedData) {
    try {
      return new Map([[brickID, decodeStoredBrick(cfg, brick, cachedData, profile)]]);
    } catch {
      await removeCachedBrick(cfg, brickID);
    }
  }

  const brickName = String(brick.index).padStart(6, "0");
  const url = new URL(brick.url ?? `bricks/${brickName}`, cfg.baseURL);
  const fetchStart = now();
  let response = await fetch(url, { credentials: "same-origin" });
  let requestedURL = url;
  if (!response.ok && response.status === 404 && !brick.url) {
    const extension = effectiveBrickCompression(cfg, brick) === "lz4" ? "lz4" : "bin";
    requestedURL = new URL(`bricks/${brickName}.${extension}`, cfg.baseURL);
    response = await fetch(requestedURL, { credentials: "same-origin" });
  }
  profile.fetchHeaderMs += now() - fetchStart;
  if (!response.ok) {
    throw new Error(`HTTP ${response.status} while loading ${requestedURL.pathname}`);
  }

  const bodyStart = now();
  const data = new Uint8Array(await response.arrayBuffer());
  profile.fetchBodyMs += now() - bodyStart;
  profile.serverBricks += 1;
  profile.serverBytes += data.byteLength;
  const decoded = decodeStoredBrick(cfg, brick, data, profile);
  await writeCachedStoredBrick(cfg, brickID, data, profile);
  return new Map([[brickID, decoded]]);
}

function decodeStoredBrick(cfg, brick, data, profile) {
  profile.compressedBytes += data.byteLength;
  const uncompressedByteLength = uncompressedByteLengthFor(cfg, brick);
  if (shouldDecompressBrick(cfg, brick, data)) {
    const decodeStart = now();
    const decoded = decodeAppleLZ4(data, uncompressedByteLength);
    profile.lz4DecodeMs += now() - decodeStart;
    profile.decodedBytes += decoded.byteLength;
    profile.lz4Bricks += 1;
    return cfg.uploadASTC ? decoded : decodeASTCBrick(decoded, cfg.brickSize, cfg.componentCount, cfg.astcBlockSize);
  }

  if (data.byteLength !== uncompressedByteLength) {
    throw new Error(`raw brick ${brick.index} has ${data.byteLength} bytes, expected ${uncompressedByteLength}`);
  }
  profile.decodedBytes += data.byteLength;
  profile.rawBricks += 1;
  return cfg.uploadASTC ? data : decodeASTCBrick(data, cfg.brickSize, cfg.componentCount, cfg.astcBlockSize);
}

function shouldDecompressBrick(cfg, brick, data) {
  return effectiveBrickCompression(cfg, brick) === "lz4" &&
    data.byteLength < uncompressedByteLengthFor(cfg, brick);
}

function uncompressedByteLengthFor(cfg, brick) {
  return brick.uncompressedByteLength ?? cfg.uncompressedBrickByteLength;
}

function effectiveBrickCompression(cfg, brick) {
  const brickCompression = normalizeCompressionName(brick.compression);
  if (brickCompression && brickCompression !== "per-brick") {
    return brickCompression;
  }
  return cfg.datasetCompression === "per-brick" ? "lz4" : cfg.datasetCompression;
}

function prepareBrickUploadData(cfg, brickData) {
  if (cfg.uploadASTC) return prepareASTCBrickUpload(brickData, cfg.brickSize, cfg.astcBlockSize);
  const bytesPerRow = align(cfg.brickSize * cfg.textureBytesPerVoxel, 256);
  const rowsPerImage = cfg.brickSize;
  const paddedData = new Uint8Array(bytesPerRow * rowsPerImage * cfg.brickSize);
  const secondaryBytesPerRow = cfg.secondaryTextureBytesPerVoxel > 0
    ? align(cfg.brickSize * cfg.secondaryTextureBytesPerVoxel, 256)
    : 0;
  const secondaryData = secondaryBytesPerRow > 0
    ? new Uint8Array(secondaryBytesPerRow * rowsPerImage * cfg.brickSize)
    : null;
  const sourceBytesPerRow = cfg.brickSize * cfg.bytesPerVoxel;

  for (let z = 0; z < cfg.brickSize; z += 1) {
    for (let y = 0; y < cfg.brickSize; y += 1) {
      const sourceOffset = (z * cfg.brickSize + y) * sourceBytesPerRow;
      const destinationOffset = (z * rowsPerImage + y) * bytesPerRow;
      const secondaryDestinationOffset = (z * rowsPerImage + y) * secondaryBytesPerRow;
      for (let x = 0; x < cfg.brickSize; x += 1) {
        const sourceVoxelOffset = sourceOffset + x * cfg.bytesPerVoxel;
        const primaryVoxelOffset = destinationOffset + x * cfg.textureBytesPerVoxel;
        const primaryComponentCount = Math.min(cfg.componentCount, 2);
        const primaryByteCount = cfg.bytesPerComponent === 1
          ? cfg.componentCount
          : primaryComponentCount * cfg.bytesPerComponent;
        paddedData.set(
          brickData.subarray(sourceVoxelOffset, sourceVoxelOffset + primaryByteCount),
          primaryVoxelOffset
        );
        if (secondaryData) {
          const secondarySourceOffset = sourceVoxelOffset + 2 * cfg.bytesPerComponent;
          const secondaryByteCount = (cfg.componentCount - 2) * cfg.bytesPerComponent;
          secondaryData.set(
            brickData.subarray(secondarySourceOffset, secondarySourceOffset + secondaryByteCount),
            secondaryDestinationOffset + x * cfg.secondaryTextureBytesPerVoxel
          );
        }
      }
    }
  }

  return {
    data: paddedData,
    bytesPerRow,
    rowsPerImage,
    secondaryData,
    secondaryBytesPerRow
  };
}

function createProfile() {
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

async function readCachedBricks(cfg, brickIDs, profile) {
  const result = new Map();
  if (!persistentCacheEnabled(cfg)) {
    return result;
  }
  try {
    const db = await openPersistentCacheDB(cfg.persistentCacheDatabase);
    try {
      const records = await idbGetMany(db, brickIDs.map((brickID) => cacheKey(cfg, brickID)));
      for (let index = 0; index < brickIDs.length; index += 1) {
        const brickID = brickIDs[index];
        const record = records[index];
        if (!record?.data) {
          continue;
        }
        const brick = cfg.bricks[brickID];
        if (!brick) {
          continue;
        }
        profile.cacheHits += 1;
        profile.cacheHitBytes += record.data.byteLength;
        try {
          result.set(brickID, decodeStoredBrick(cfg, brick, new Uint8Array(record.data), profile));
        } catch {
          await removeCachedBrick(cfg, brickID);
        }
      }
    } finally {
      db.close();
    }
  } catch {
  }
  return result;
}

async function readCachedStoredBrick(cfg, brickID, profile) {
  if (!persistentCacheEnabled(cfg)) {
    return null;
  }
  try {
    const db = await openPersistentCacheDB(cfg.persistentCacheDatabase);
    try {
      const record = await idbGet(db, cacheKey(cfg, brickID));
      if (!record?.data) {
        return null;
      }
      profile.cacheHits += 1;
      profile.cacheHitBytes += record.data.byteLength;
      return new Uint8Array(record.data);
    } finally {
      db.close();
    }
  } catch {
    return null;
  }
}

async function removeCachedBrick(cfg, brickID) {
  if (cfg.persistentCacheReadOnly) return;
  try {
    const db = await openPersistentCacheDB(cfg.persistentCacheDatabase);
    try {
      await new Promise((resolve, reject) => {
        const transaction = db.transaction(CACHE_STORE, "readwrite");
        transaction.objectStore(CACHE_STORE).delete(cacheKey(cfg, brickID));
        transaction.oncomplete = () => resolve();
        transaction.onerror = transaction.onabort = () => reject(transaction.error);
      });
    } finally { db.close(); }
  } catch {
    // Refetch still works when browser storage is temporarily unavailable.
  }
}

async function writeCachedStoredBrick(cfg, brickID, data, profile) {
  await writeCachedStoredBricks(cfg, [{ brickID, data }], profile);
}

async function writeCachedStoredBricks(cfg, entries, profile) {
  if (cfg.persistentCacheReadOnly || !persistentCacheEnabled(cfg) || cfg.cacheEpoch !== config?.cacheEpoch) {
    return;
  }
  const validEntries = entries.filter((entry) => entry?.data?.byteLength > 0);
  if (validEntries.length === 0) {
    return;
  }
  const records = validEntries.map(({ brickID, data }) => ({
    key: cacheKey(cfg, brickID),
    namespace: cfg.cacheNamespace,
    brickID,
    byteLength: data.byteLength,
    updatedAt: Date.now(),
    data: data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength)
  }));
  const targetBytes = records.reduce((sum, record) => sum + record.byteLength, 0) + CACHE_EVICTION_EXTRA_BYTES;
  try {
    const db = await openPersistentCacheDB(cfg.persistentCacheDatabase);
    try {
      try {
        await idbPutMany(db, records);
      } catch (error) {
        if (!cacheWriteMayBenefitFromEviction(error)) {
          return;
        }
        await evictCachedBricks(db, cfg.cacheNamespace, targetBytes, false);
        try {
          await idbPutMany(db, records);
        } catch (retryError) {
          if (!cacheWriteMayBenefitFromEviction(retryError)) {
            return;
          }
          await evictCachedBricks(db, cfg.cacheNamespace, targetBytes, true);
          await idbPutMany(db, records);
        }
      }
    } finally {
      db.close();
    }
  } catch {
  }
}

async function clearPersistentBrickCache(databaseName = DEFAULT_CACHE_DATABASE) {
  if (!("indexedDB" in self)) {
    return;
  }
  const db = await openPersistentCacheDB(databaseName);
  try {
    await idbClear(db);
  } finally {
    db.close();
  }
}

function persistentCacheEnabled(cfg) {
  return cfg?.persistentCacheEnabled === true &&
    typeof cfg.cacheNamespace === "string" &&
    cfg.cacheNamespace.length > 0 &&
    "indexedDB" in self;
}

function cacheKey(cfg, brickID) {
  return `${cfg.cacheNamespace}|${brickID}`;
}

function openPersistentCacheDB(databaseName = config?.persistentCacheDatabase || DEFAULT_CACHE_DATABASE) {
  return new Promise((resolve, reject) => {
    const request = indexedDB.open(databaseName, 1);
    request.onupgradeneeded = () => {
      const db = request.result;
      if (!db.objectStoreNames.contains(CACHE_STORE)) {
        db.createObjectStore(CACHE_STORE, { keyPath: "key" });
      }
    };
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error ?? new Error("Could not open persistent brick cache."));
  });
}

function idbGet(db, key) {
  return new Promise((resolve, reject) => {
    const request = db.transaction(CACHE_STORE, "readonly").objectStore(CACHE_STORE).get(key);
    request.onsuccess = () => resolve(request.result ?? null);
    request.onerror = () => reject(request.error ?? new Error("Could not read persistent brick cache."));
  });
}

function idbGetMany(db, keys) {
  return new Promise((resolve, reject) => {
    const transaction = db.transaction(CACHE_STORE, "readonly");
    const store = transaction.objectStore(CACHE_STORE);
    const records = new Array(keys.length).fill(null);
    keys.forEach((key, index) => {
      const request = store.get(key);
      request.onsuccess = () => {
        records[index] = request.result ?? null;
      };
      request.onerror = () => reject(request.error ?? new Error("Could not read persistent brick cache."));
    });
    transaction.oncomplete = () => resolve(records);
    transaction.onerror = () => reject(transaction.error ?? new Error("Could not read persistent brick cache."));
  });
}

function idbPutMany(db, records) {
  return new Promise((resolve, reject) => {
    const transaction = db.transaction(CACHE_STORE, "readwrite");
    const store = transaction.objectStore(CACHE_STORE);
    for (const record of records) {
      store.put(record);
    }
    transaction.oncomplete = () => resolve();
    transaction.onerror = () => reject(transaction.error ?? new Error("Could not write persistent brick cache."));
  });
}

function evictCachedBricks(db, currentNamespace, targetBytes, includeCurrentNamespace) {
  return new Promise((resolve, reject) => {
    const transaction = db.transaction(CACHE_STORE, "readwrite");
    const store = transaction.objectStore(CACHE_STORE);
    const candidates = [];
    const cursorRequest = store.openCursor();
    cursorRequest.onsuccess = () => {
      const cursor = cursorRequest.result;
      if (!cursor) {
        candidates.sort((a, b) => a.updatedAt - b.updatedAt);
        let releasedBytes = 0;
        for (const candidate of candidates) {
          store.delete(candidate.key);
          releasedBytes += candidate.byteLength;
          if (releasedBytes >= targetBytes) {
            break;
          }
        }
        return;
      }

      const record = cursor.value;
      const isCurrentNamespace = record?.namespace === currentNamespace;
      if (record?.key &&
          record?.byteLength > 0 &&
          (!isCurrentNamespace || includeCurrentNamespace)) {
        candidates.push({
          key: record.key,
          byteLength: record.byteLength,
          updatedAt: Number.isFinite(Number(record.updatedAt)) ? Number(record.updatedAt) : 0
        });
      }
      cursor.continue();
    };
    cursorRequest.onerror = () => reject(cursorRequest.error ?? new Error("Could not scan persistent brick cache."));
    transaction.oncomplete = () => resolve();
    transaction.onerror = () => reject(transaction.error ?? new Error("Could not evict persistent brick cache records."));
  });
}

function cacheWriteMayBenefitFromEviction(error) {
  const name = error?.name ?? "";
  const message = String(error?.message ?? "").toLowerCase();
  return name === "QuotaExceededError" ||
    name === "AbortError" ||
    name === "UnknownError" ||
    message.includes("quota") ||
    message.includes("storage");
}

function idbClear(db) {
  return new Promise((resolve, reject) => {
    const transaction = db.transaction(CACHE_STORE, "readwrite");
    transaction.objectStore(CACHE_STORE).clear();
    transaction.oncomplete = () => resolve();
    transaction.onerror = () => reject(transaction.error ?? new Error("Could not clear persistent brick cache."));
  });
}

function normalizeCompressionName(value) {
  if (value === "lz4" || value === "none" || value === "per-brick") {
    return value;
  }
  return null;
}

function align(value, alignment) {
  return Math.ceil(value / alignment) * alignment;
}

function now() {
  return performance.now();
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
