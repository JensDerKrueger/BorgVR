import assert from "node:assert/strict";
import { test } from "node:test";
import { exportNRRD } from "../../web/src/nrrd-export.js";

const manifest = {
  volume: { size: [5, 3, 5], voxelSpacing: [0.001, 0.002, 0.003], componentCount: 2, bytesPerComponent: 2 },
  bricking: { brickSize: 4, overlap: 1 },
  levels: [
    { level: 0, size: [5, 3, 5], brickCount: [3, 2, 3], firstBrick: 0 },
    { level: 1, size: [3, 2, 3], brickCount: [2, 1, 2], firstBrick: 18 }
  ]
};

async function splitNRRD(blob) {
  const bytes = Buffer.from(await blob.arrayBuffer());
  const end = bytes.indexOf("\n\n");
  assert.ok(end > 0);
  return { header: bytes.toString("ascii", 0, end), payload: bytes.subarray(end + 2) };
}

test("NRRD stitches only LoD 0 and preserves both channels without halos or padding", async () => {
  const read = [];
  const progress = [];
  const blob = await exportNRRD(manifest, 0, async (ids) => {
    read.push(...ids);
    return new Map(ids.map((id) => {
      const brick = Buffer.alloc(4 ** 3 * 4, 255);
      const originX = id % 3 * 2;
      const originY = Math.floor(id / 3) % 2 * 2;
      const originZ = Math.floor(id / 6) * 2;
      for (let z = 0; z < 2; z++) for (let y = 0; y < 2; y++) for (let x = 0; x < 2; x++) {
        const index = (((z + 1) * 4 + y + 1) * 4 + x + 1) * 4;
        const value = (originZ + z) * 100 + (originY + y) * 10 + originX + x;
        brick.writeUInt16LE(value, index);
        brick.writeUInt16LE(value + 1000, index + 2);
      }
      return [id, brick];
    }));
  }, (value) => progress.push(value));

  assert.deepEqual(read, Array.from({ length: 18 }, (_, i) => i));
  assert.deepEqual(progress, [1 / 3, 2 / 3, 1]);
  const { header, payload } = await splitNRRD(blob);
  assert.match(header, /^NRRD0005\n/);
  assert.match(header, /\ntype: uint16\nencoding: raw\nendian: little\n/);
  assert.match(header, /\ndimension: 4\nsizes: 2 5 3 5\nspacings: nan 0.001 0.002 0.003\nkinds: vector domain domain domain$/);
  assert.doesNotMatch(header, /data file:/i);
  const expected = Buffer.alloc(5 * 3 * 5 * 4);
  let offset = 0;
  for (let z = 0; z < 5; z++) for (let y = 0; y < 3; y++) for (let x = 0; x < 5; x++) {
    const value = z * 100 + y * 10 + x;
    expected.writeUInt16LE(value, offset);
    expected.writeUInt16LE(value + 1000, offset + 2);
    offset += 4;
  }
  assert.deepEqual(payload, expected);
});

test("Coarser LoD uses its own brick IDs and dimensions and scales the voxel spacing", async () => {
  const fetched = [];
  const blob = await exportNRRD(manifest, 1, async (ids) => {
    fetched.push(...ids);
    return new Map(ids.map((id) => [id, Buffer.alloc(4 ** 3 * 4, id)]));
  }, () => {});
  assert.deepEqual(fetched, [18, 19, 20, 21]);
  const { header, payload } = await splitNRRD(blob);
  assert.match(header, /# Exported by BorgVR WebGPU from LoD 1/);
  assert.match(header, /\nsizes: 2 3 2 3\nspacings: nan 0.002 0.004 0.006\n/);
  const expected = [18, 18, 19, 18, 18, 19, 18, 18, 19, 18, 18, 19, 20, 20, 21, 20, 20, 21];
  assert.deepEqual(payload, Buffer.from(expected.flatMap((id) => [id, id, id, id])));
});

test("NRRD preserves the RGB/RGBA channel layout after decoding", async () => {
  for (const [kind, count] of [["rgb", 3], ["rgba", 4]]) {
    const volume = { ...manifest.volume, size: [1, 1, 1], componentCount: count, bytesPerComponent: 1, channelInterpretation: `${kind}ASTC4x4` };
    const sample = Buffer.from([32, 96, 224, 8].slice(0, count));
    const brick = Buffer.concat(Array.from({ length: 4 ** 3 }, () => sample));
    const blob = await exportNRRD({ ...manifest, volume, levels: [{ level: 0, size: volume.size, brickCount: [1, 1, 1], firstBrick: 0 }] }, 0,
      async () => new Map([[0, brick]]), () => {});
    const { header, payload } = await splitNRRD(blob);
    assert.match(header, new RegExp(`kinds: ${kind.toUpperCase()}-color domain domain domain`));
    assert.deepEqual(payload, sample);
  }
});

test("NRRD rejects an incomplete brick batch and inconsistent manifest layout", async () => {
  await assert.rejects(exportNRRD(manifest, 0, async () => new Map(), () => {}), /Missing or incomplete brick 0/);
  await assert.rejects(exportNRRD(manifest, 2, () => assert.fail("Unavailable LoD should not fetch"), () => {}), /level of detail is not available/);
  const broken = { ...manifest, levels: [{ ...manifest.levels[0], brickCount: [4, 2, 3] }] };
  await assert.rejects(exportNRRD(broken, 0, () => assert.fail("Invalid layout should not fetch"), () => {}), /Invalid dataset dimensions or brick layout/);
});
