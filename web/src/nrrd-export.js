import { colorInterpretation } from "./astc.js?v=20261102";

const MAX_BATCH_BYTES = 16 * 1024 * 1024;
const MAX_BATCH_BRICKS = 32;

export async function exportNRRD(manifest, lod, readBricks, reportProgress) {
  const { size: fullSize, voxelSpacing, componentCount, bytesPerComponent, valueType = "uint", endianness = "little" } = manifest.volume;
  const { brickSize, overlap } = manifest.bricking;
  const level = manifest.levels.find(({ level }) => level === lod);
  if (!level || !Number.isSafeInteger(lod) || lod < 0) throw new Error("This level of detail is not available.");
  const size = level.size;
  const strideAtFullResolution = 2 ** lod;
  const spacing = voxelSpacing.map((value) => value * strideAtFullResolution);
  const positiveInteger = (value) => Number.isSafeInteger(value) && value > 0;
  const stride = brickSize - 2 * overlap;
  const bytesPerVoxel = componentCount * bytesPerComponent;
  const brickBytes = brickSize ** 3 * bytesPerVoxel;
  if (size.length !== 3 || !size.every(positiveInteger) || fullSize.length !== 3 || !fullSize.every(positiveInteger) ||
      !positiveInteger(strideAtFullResolution) || spacing.length !== 3 ||
      !spacing.every((value) => Number.isFinite(value) && value > 0) ||
      !positiveInteger(brickSize) || !Number.isSafeInteger(overlap) || overlap < 0 || !positiveInteger(stride) ||
      !positiveInteger(componentCount) || !positiveInteger(brickBytes) ||
      level.brickCount.length !== 3 ||
      !size.every((value, axis) => value === Math.ceil(fullSize[axis] / strideAtFullResolution)) ||
      !level.brickCount.every((value, axis) => value === Math.ceil(size[axis] / stride)) ||
      !Number.isSafeInteger(level.firstBrick) || level.firstBrick < 0 ||
      !positiveInteger(size[0] * size[1] * size[2] * bytesPerVoxel)) {
    throw new Error("Invalid dataset dimensions or brick layout.");
  }

  const type = nrrdType(valueType, bytesPerComponent);
  if (!type || endianness !== "little") throw new Error("Unsupported NRRD component format.");
  const color = colorInterpretation(manifest.volume.channelInterpretation);
  const kind = color === "rgb" ? "RGB-color" : color === "rgba" ? "RGBA-color" : "vector";
  const multichannel = componentCount > 1;
  const header = [
    "NRRD0005", `# Exported by BorgVR WebGPU from LoD ${lod}`, `type: ${type}`, "encoding: raw", "endian: little",
    `dimension: ${multichannel ? 4 : 3}`,
    `sizes: ${(multichannel ? [componentCount, ...size] : size).join(" ")}`,
    `spacings: ${multichannel ? "nan " : ""}${spacing.join(" ")}`,
    `kinds: ${multichannel ? `${kind} ` : ""}domain domain domain`, "", ""
  ].join("\n");

  const [width, height, depth] = size;
  const [bricksX, bricksY, bricksZ] = level.brickCount;
  const bricksPerLayer = bricksX * bricksY;
  const totalBricks = bricksPerLayer * bricksZ;
  if (!Number.isSafeInteger(level.firstBrick + totalBricks - 1)) throw new Error("Invalid brick indices.");
  const batchSize = Math.max(1, Math.min(MAX_BATCH_BRICKS, Math.floor(MAX_BATCH_BYTES / brickBytes)));
  const parts = [header];
  for (let bz = 0; bz < bricksZ; bz++) {
    const copyDepth = Math.min(stride, depth - bz * stride);
    const layer = new Uint8Array(width * height * copyDepth * bytesPerVoxel);
    for (let start = 0; start < bricksPerLayer; start += batchSize) {
      const count = Math.min(batchSize, bricksPerLayer - start);
      const firstID = level.firstBrick + bz * bricksPerLayer + start;
      const ids = Array.from({ length: count }, (_, i) => firstID + i);
      const bricks = await readBricks(ids);
      for (let i = 0; i < count; i++) {
        const brick = bricks.get(ids[i]);
        if (brick?.byteLength !== brickBytes) throw new Error(`Missing or incomplete brick ${ids[i]}.`);
        const x = ((start + i) % bricksX) * stride;
        const y = Math.floor((start + i) / bricksX) * stride;
        const copyWidth = Math.min(stride, width - x) * bytesPerVoxel;
        const copyHeight = Math.min(stride, height - y);
        // Skip the halo and trim the final bricks to the actual volume extent.
        for (let dz = 0; dz < copyDepth; dz++) for (let dy = 0; dy < copyHeight; dy++) {
          const source = (((dz + overlap) * brickSize + dy + overlap) * brickSize + overlap) * bytesPerVoxel;
          const target = ((dz * height + y + dy) * width + x) * bytesPerVoxel;
          layer.set(brick.subarray(source, source + copyWidth), target);
        }
      }
      reportProgress((bz * bricksPerLayer + start + count) / totalBricks);
    }
    parts.push(new Blob([layer]));
  }
  return new Blob(parts, { type: "application/octet-stream" });
}

function nrrdType(valueType, bytesPerComponent) {
  if (valueType === "float") return bytesPerComponent === 4 ? "float" : bytesPerComponent === 8 ? "double" : null;
  if (!["uint", "int"].includes(valueType) || ![1, 2, 4, 8].includes(bytesPerComponent)) return null;
  return `${valueType}${bytesPerComponent * 8}`;
}
