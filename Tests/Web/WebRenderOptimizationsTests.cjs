const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const http = require("node:http");
const { chromium } = require(process.env.PLAYWRIGHT_MODULE || "playwright");
const { PNG } = require("pngjs");

function bluePixelCount(png) {
  const { data } = PNG.sync.read(png);
  let count = 0;
  for (let i = 0; i < data.length; i += 4) {
    if (data[i + 2] > data[i] + 30 && data[i + 2] > data[i + 1] + 35) ++count;
  }
  return count;
}

async function checkModeViewports(page) {
  const canvas = page.locator("#render-canvas");
  const labels = page.locator("#measurement-label-overlay");
  const toggle = page.locator("#controls-collapse-button");
  const expanded = await canvas.boundingBox();
  for (const mode of ["tf", "tf-lighting", "iso", "tf2d-lighting", "tf2d"]) {
    await page.locator(`[data-render-mode="${mode}"]`).click();
    assert.deepEqual(await canvas.boundingBox(), expanded, `${mode} moved or resized the volume`);
    assert.deepEqual(await labels.boundingBox(), expanded, `${mode} misaligned measurement labels`);
  }
  await toggle.click();
  assert.deepEqual(await canvas.boundingBox(), await page.locator(".viewer-panel").boundingBox());
  await toggle.click();
  assert.deepEqual(await canvas.boundingBox(), expanded, "Reopening the controls changed the viewport");
}

async function main() {
  const root = path.resolve(__dirname, "../../web");
  const volume = Buffer.alloc(32 ** 3);
  const exportDetailBrick = Buffer.alloc(32 ** 3, 83);
  const exportOverviewBrick = Buffer.alloc(32 ** 3, 137);
  const colorVolumes = { rgb: Buffer.alloc(32 ** 3 * 3), rgba: Buffer.alloc(32 ** 3 * 4) };
  for (let z = 0; z < 32; z++) for (let y = 0; y < 32; y++) for (let x = 0; x < 32; x++) {
    if ((x - 9) ** 2 + (y - 9) ** 2 + (z - 9) ** 2 < 6 ** 2) volume[x + 32 * (y + 32 * z)] = 255;
  }
  for (let i = 0; i < volume.length; ++i) for (const [kind, channels] of [["rgb", 3], ["rgba", 4]]) {
    colorVolumes[kind][i * channels] = 32;
    colorVolumes[kind][i * channels + 1] = 96;
    colorVolumes[kind][i * channels + 2] = 224;
    if (channels === 4) colorVolumes[kind][i * channels + 3] = volume[i] ? 8 : 0;
  }
  for (const color of ["rgb", "rgba"]) for (const block of [4, 8]) {
    const bytes = Buffer.alloc((32 / block) ** 2 * 32 * 16);
    for (let offset = 0; offset < bytes.length; offset += 16) {
      const z = Math.floor(offset / ((32 / block) ** 2 * 16));
      bytes.writeUInt32LE(0xfffffdfc, offset); bytes.writeUInt32LE(0xffffffff, offset + 4);
      bytes.writeUInt16LE((32 + 2 * z) * 257, offset + 8); bytes.writeUInt16LE(96 * 257, offset + 10);
      bytes.writeUInt16LE(224 * 257, offset + 12); bytes.writeUInt16LE((color === "rgb" ? 255 : 8) * 257, offset + 14);
    }
    colorVolumes[`${color}ASTC${block}x${block}`] = bytes;
  }
  const manifest = {
    id: "A726EA76-CE70-4BFC-9974-9CF3541080D0", name: "Subbrick test", description: "Synthetic sphere", variant: "raw",
    volume: { size: [56, 28, 28], voxelSpacing: [1 / 28, 1 / 28, 1 / 28], componentCount: 1,
      bytesPerComponent: 1, valueType: "uint", dataRange: [0, 255], valueRange: [0, 255], componentRanges: [[0, 255]] },
    bricking: { brickSize: 32, overlap: 2, compression: "none" },
    levels: [
      { level: 0, size: [56, 28, 28], brickCount: [2, 1, 1], firstBrick: 0 },
      { level: 1, size: [28, 14, 14], brickCount: [1, 1, 1], firstBrick: 2 }
    ],
    bricks: [
      { index: 0, min: 0, max: 255, byteLength: 32768, componentRanges: [[0, 255]], url: "/brick.bin" },
      { index: 1, min: 83, max: 83, byteLength: 32768, componentRanges: [[83, 83]], url: "/export-detail.bin" },
      { index: 2, min: 137, max: 137, byteLength: 32768, componentRanges: [[137, 137]], url: "/export-overview.bin" }
    ],
    provenance: [
      { timestampMilliseconds: 1793529045123, text: "Downloaded from https://example.org/" + "long-source-path/".repeat(15) },
      { timestampMilliseconds: 1793532645123, text: "converted by BorgVR Converter 3.5" }
    ]
  };
  let brickReplyMode = "normal";
  let overviewBrickRequests = 0;
  let histogramRequests = 0;
  let forbidOverviewBrick = false;
  const server = http.createServer((request, response) => {
    const name = new URL(request.url, "http://localhost").pathname;
    if (name === "/favicon.ico") { response.writeHead(204); response.end(); return; }
    if (name === "/brick.bin") {
      if (brickReplyMode === "unavailable") { response.writeHead(503); response.end(); return; }
      response.setHeader("Content-Type", "application/octet-stream");
      if (brickReplyMode === "delayed") {
        const timer = setTimeout(() => response.end(volume), 5000);
        response.on("close", () => clearTimeout(timer));
      } else {
        response.end(volume);
      }
      return;
    }
    if (name === "/export-detail.bin") { response.end(exportDetailBrick); return; }
    if (name === "/export-overview.bin") {
      overviewBrickRequests++;
      if (forbidOverviewBrick) { response.writeHead(503); response.end(); return; }
      response.end(exportOverviewBrick);
      return;
    }
    if (name === "/rgb.bin" || name === "/rgba.bin") {
      response.end(colorVolumes[name.slice(1, -4)]); return;
    }
    for (const kind of Object.keys(colorVolumes)) if (name.startsWith(`/${kind}/bricks/`)) {
      response.end(colorVolumes[kind]); return;
    }
    if (name === "/web-data/histogram.bin") {
      histogramRequests++;
      const block = Buffer.alloc(17 + 256*256*8);
      block.writeBigUInt64LE(256n*256n*8n,1);
      block.writeBigUInt64LE(256n*256n*8n,9);
      for (let x=10; x<246; x++) {
        const y = Math.round(Math.sqrt(118**2 - (x-128)**2));
        block.writeBigUInt64LE(70n,17 + (y*256+x)*8);
      }
      response.end(block); return;
    }
    if (name === "/web-data/test.lz4") {
      const json = Buffer.from(JSON.stringify({ ...manifest, hasHistogram: true,
        gradientBounds: [0,255,0,0,0,0] }));
      const header = [0xf0];
      let length = json.length - 15;
      while (length >= 255) { header.push(255); length -= 255; }
      header.push(length);
      response.setHeader("X-BorgVR-Uncompressed-Length", json.length);
      response.end(Buffer.concat([Buffer.from(header), json])); return;
    }
    if (name.startsWith("/web-data/") && name.endsWith(".json")) {
      response.setHeader("Content-Type", "application/json");
      response.end(JSON.stringify(name.endsWith("/datasets.json") ? { datasets: [{
        id: manifest.id, name: manifest.name, description: manifest.description, metadata: "test.lz4",
        size: manifest.volume.size, voxelSpacing: manifest.volume.voxelSpacing
      },
        { id: "small", name: "B small physical", size: [100, 100, 100], voxelSpacing: [0.0001, 0.0001, 0.0001] },
        { id: "large", name: "A large physical", size: [10, 10, 10], voxelSpacing: [1, 1, 1] },
        { id: "unknown", name: "Unknown size" },
        { id: "no-spacing", name: "Known voxels", size: [2, 2, 2] }
      ] } : {})); return;
    }
    if (name === "/gpu-tests") { response.setHeader("Content-Type", "text/html"); response.end('<!doctype html><canvas id="canvas" style="width:640px;height:480px"></canvas><div id="provenance"></div>'); return; }
    const file = path.resolve(root, name === "/" ? "index.html" : `.${decodeURIComponent(name)}`);
    if (!file.startsWith(root + path.sep) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) { response.writeHead(404); response.end(); return; }
    response.setHeader("Content-Type", file.endsWith(".js") ? "text/javascript" : file.endsWith(".css") ? "text/css" : "text/html");
    if (file.endsWith("index.html")) { response.end(fs.readFileSync(file, "utf8").replaceAll("__BORGVR_APPLICATION_VERSION__", "test")); return; }
    fs.createReadStream(file).pipe(response);
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  let browser;
  try {
    browser = await chromium.launch({ channel: process.env.WEBGPU_TEST_BROWSER || "msedge", headless: true, args: ["--enable-unsafe-webgpu", "--use-angle=metal"] });
    const page = await browser.newPage({ viewport: { width: 1000, height: 800 }, hasTouch: true });
    page.on("console", message => { if (message.type() === "error") console.error(message.text()); });
    await page.goto(`http://127.0.0.1:${server.address().port}/gpu-tests`);
    const result = await page.evaluate(async () => {
      const { CoordinateCubeRenderer } = await import("/src/cube-renderer.js");
      const { SubbrickCache, subbrickDivisions } = await import("/src/subbrick-cache.js");
      const { TransferFunction1D } = await import("/src/transfer-function.js");
      const { renderDatasetProvenance } = await import("/src/dataset-provenance.js");
      const check = (ok, text) => { if (!ok) throw new Error(text); };
      // Resolve compilations out of order without depending on driver timings.
      const probe = new CoordinateCubeRenderer(document.createElement("canvas"));
      const pending = [];
      probe.device = {
        createRenderPipelineAsync: () => new Promise((resolve, reject) => pending.push({ resolve, reject }))
      };
      probe.volumePipelineDescriptor = { fragment: {} };
      probe.genericVolumePipeline = {};
      probe.brickAtlas = { atlasBricksPerAxis: 2, brickSize: 32, textureSize: 64,
        manifest: { bricking: { overlap: 2 } } };
      probe.rebuildBindGroup = () => { probe.bindGroup = { pipeline: probe.pipeline, atlas: probe.brickAtlas }; };
      probe.requestRender = () => {};
      const select = mode => {
        probe.renderMode = mode;
        probe.selectVolumePipeline();
        return probe.activeVolumeVariant;
      };
      const first = select(0);
      const second = select(1);
      check(select(0) === first && pending.length === 2, "Duplicate pending compilation");
      pending[1].resolve({});
      await second.ready;
      check(probe.pipeline === probe.genericVolumePipeline, "Stale compilation replaced fallback");
      pending[0].resolve({});
      await first.ready;
      check(probe.bindGroup.pipeline === first.pipeline, "Missing specialized bind group");
      probe.brickAtlas = { ...probe.brickAtlas };
      check(select(1) === second && probe.pipeline === second.pipeline &&
        probe.bindGroup.atlas === probe.brickAtlas, "Cache hit reused stale resources");
      probe.brickAtlas.textureSize = 96;
      probe.brickAtlas.atlasBricksPerAxis = 3;
      const failed = select(1);
      pending[2].reject(new Error("Intentional pipeline failure"));
      await failed.ready;
      check(select(1) === failed && probe.pipeline === probe.genericVolumePipeline &&
        pending.length === 3, "Failed compilation was retried or did not fall back");
      probe.device.createRenderPipelineAsync = async () => ({});
      for (let axis = 4; axis <= 20; axis++) {
        probe.brickAtlas.atlasBricksPerAxis = axis;
        probe.brickAtlas.textureSize = 32 * axis;
        await select(0).ready;
        probe.brickAtlas.atlasBricksPerAxis = 2;
        probe.brickAtlas.textureSize = 64;
        check(select(0) === first, "Frequently used pipeline evicted");
      }
      check(probe.volumeVariants.size === 16 && ![...probe.volumeVariants.values()].includes(second),
        "Volume pipeline cache is not bounded by recency");
      probe.blendLOD = true;
      const blended = select(0);
      await blended.ready;
      check(blended !== first && blended.constants.blendLOD === 1, "Missing blended LOD variant");
      probe.blendLOD = false;
      check(select(0) === first, "Near view did not reuse the single-level pipeline");

      const renderer = new CoordinateCubeRenderer(document.querySelector("canvas"));
      const errors = [];
      await renderer.initialize(message => { if (message.startsWith("WebGPU error:")) errors.push(message); });
      renderer.device.addEventListener("uncapturederror", event => errors.push(event.error.message));
      const device = renderer.device;
      const sizes = [16, 32, 64, 128];
      check(subbrickDivisions(17, 7) === 1, "Oversized overlap must disable subbrick skipping");
      check(sizes.map(n => subbrickDivisions(n, 2)).join() === "1,4,4,4", "Wrong automatic subdivision");
      const reports = [];
      for (const [width, channels, size] of [[1, 1, 32], [1, 4, 32], [2, 2, 32], [2, 4, 32], [4, 1, 32], [1, 1, 64], [1, 1, 128]]) {
        const overlap = 2;
        const format = width === 1 && channels === 1 ? "r8unorm" : width === 2 && channels === 1 ? "rg8unorm" : "rgba8unorm";
        const atlas = {
          brickSize: size, componentCount: channels, bytesPerComponent: width, slotCapacity: 1,
          atlasBricksPerAxis: 1, loadedBricks: new Map([[0, 0]]), manifest: { bricking: { overlap } },
          texture: device.createTexture({ size: [size, size, size], dimension: "3d", format, usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST })
        };
        if (width === 2 && channels > 2) atlas.secondaryTexture = device.createTexture({ size: [size, size, size], dimension: "3d", format: "rgba8unorm", usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST });
        const bytesPerVoxel = format === "r8unorm" ? 1 : format === "rg8unorm" ? 2 : 4;
        const bytesPerRow = Math.ceil(size * bytesPerVoxel / 256) * 256;
        const input = new Uint8Array(bytesPerRow * size * size);
        // Only the last cell is nonzero, with a complete interpolation halo.
        const divisions = subbrickDivisions(size, overlap);
        const lastCellStart = overlap + Math.floor((divisions - 1) * (size - 2 * overlap) / divisions) + 2;
        for (let z = lastCellStart; z < size; z++) for (let y = lastCellStart; y < size; y++) for (let x = lastCellStart; x < size; x++) {
          input.fill(255, (z * size + y) * bytesPerRow + x * bytesPerVoxel, (z * size + y) * bytesPerRow + (x + 1) * bytesPerVoxel);
        }
        device.queue.writeTexture({ texture: atlas.texture }, input, { bytesPerRow, rowsPerImage: size }, [size, size, size]);
        if (atlas.secondaryTexture) device.queue.writeTexture({ texture: atlas.secondaryTexture }, input, { bytesPerRow, rowsPerImage: size }, [size, size, size]);
        const cache = new SubbrickCache(device, atlas);
        cache.invalidate(0);
        const tf = new TransferFunction1D(256);
        tf.data.fill(0); tf.data[tf.data.length - 1] = 255; tf.updateVisibilityRange();
        async function readMask(mode = 0, threshold = 0.5) {
          const encoder = device.createCommandEncoder();
          cache.prepare(encoder, atlas, Array(channels).fill(tf), [1, 1, 1, 1], mode, threshold);
          const readback = device.createBuffer({ size: cache.maskStride * 4, usage: GPUBufferUsage.MAP_READ | GPUBufferUsage.COPY_DST });
          encoder.copyBufferToBuffer(cache.masks, 0, readback, 0, cache.maskStride * 4);
          device.queue.submit([encoder.finish()]);
          await readback.mapAsync(GPUMapMode.READ);
          const mask = Array.from(new Uint32Array(readback.getMappedRange()));
          readback.unmap(); readback.destroy();
          return mask;
        }
        // Reading masks is test-only; production keeps them on the GPU.
        const mask = await readMask();
        const lastCell = divisions ** 3 - 1;
        const expectedBits = (1 << (lastCell & 31)) >>> 0;
        check(mask[0] === 1 && mask[1 + Math.floor(lastCell / 32)] === expectedBits, `Wrong sparse mask (${width}/${channels}/${size}): ${mask}; GPU: ${errors.join("; ")}`);
        check((await readMask(2))[1 + Math.floor(lastCell / 32)] === expectedBits, "ISO occupancy differs");
        tf.data.fill(255); tf.updateVisibilityRange();
        check((await readMask())[0] === 2, "TF change did not reclassify cached ranges");
        tf.data.fill(0); tf.updateVisibilityRange();
        check((await readMask())[0] === 0, "Transparent TF did not empty subbricks");
        tf.data[tf.data.length - 1] = 255; tf.updateVisibilityRange();
        input.fill(0);
        const boundary = overlap + Math.floor((size - 2 * overlap) / divisions);
        const byte = (boundary * size + boundary) * bytesPerRow + boundary * bytesPerVoxel;
        input.fill(255, byte, byte + bytesPerVoxel);
        function replaceSlot() {
          device.queue.writeTexture({ texture: atlas.texture }, input, { bytesPerRow, rowsPerImage: size }, [size, size, size]);
          if (atlas.secondaryTexture) device.queue.writeTexture({ texture: atlas.secondaryTexture }, input, { bytesPerRow, rowsPerImage: size }, [size, size, size]);
          cache.invalidate(0);
        }
        replaceSlot();
        const haloMask = await readMask();
        let occupied = 0;
        for (let bits of haloMask.slice(1)) { while (bits) { occupied++; bits = (bits & (bits - 1)) >>> 0; } }
        check(occupied === 8, "Interpolation halo lost a boundary sample");
        input.fill(0); replaceSlot();
        check((await readMask())[0] === 0, "Reused atlas slot retained stale occupancy");
        cache.destroy(); atlas.texture.destroy(); atlas.secondaryTexture?.destroy();
        reports.push(`${width}-byte/${channels}-channel/${size}³`);
      }
      const container = document.querySelector("#provenance");
      renderDatasetProvenance(container, [{ timestampMilliseconds: 1793529045123, text: '<script>unsafe()</script> source' }]);
      check(container.querySelectorAll("script").length === 0 && container.textContent.includes("<script>"), "Unsafe provenance markup");
      check(container.querySelector("time").dateTime === "2026-11-01T10:30:45.123Z", "Wrong provenance timestamp");
      renderDatasetProvenance(container, []);
      check(container.textContent === "No provenance recorded.", "Empty provenance state missing");
      const manifest = {
        id: "A726EA76-CE70-4BFC-9974-9CF3541080D0", baseURL: location.origin + "/",
        volume: { size: [28, 28, 28], voxelSpacing: [1 / 28, 1 / 28, 1 / 28], componentCount: 1,
          bytesPerComponent: 1, valueType: "uint", dataRange: [0, 255], valueRange: [0, 255], componentRanges: [[0, 255]] },
        bricking: { brickSize: 32, overlap: 2, compression: "none" },
        levels: [{ level: 0, size: [28, 28, 28], brickCount: [1, 1, 1], firstBrick: 0 }],
        bricks: [{ index: 0, min: 0, max: 255, byteLength: 32768, componentRanges: [[0, 255]], url: location.origin + "/brick.bin" }]
      };
      renderer.setPersistentBrickCacheEnabled(false);
      for (const interpretation of ["unknown"]) {
        let rejected = false;
        try {
          renderer.setDataset({ ...manifest, volume: { ...manifest.volume,
            componentCount: interpretation === "rgb" ? 3 : 4, channelInterpretation: interpretation } });
        } catch (error) { rejected = error.message.includes("RGB/RGBA"); }
        check(rejected, "Unknown color layout was accepted");
      }
      renderer.setDataset(manifest);
      const deadline = performance.now() + 10000;
      while (renderer.brickAtlas.loadedBricks.size < 1 && performance.now() < deadline) await new Promise(resolve => setTimeout(resolve, 10));
      check(renderer.brickAtlas.loadedBricks.size === 1, "Fixture brick did not load");
      window.testRenderer = renderer;
      window.testErrors = errors;
      await device.queue.onSubmittedWorkDone();
      check(errors.length === 0, errors.join("\n"));
      return { reports, errors };
    });
    assert.equal(result.errors.length, 0);
    const screenshots = process.env.WEBGPU_SCREENSHOTS || "/private/tmp/borgvr-web-optimizations";
    fs.mkdirSync(screenshots, { recursive: true });
    for (const mode of ["tf", "tf-lighting", "iso", "tf2d", "tf2d-lighting"]) {
      const images = [];
      for (const enabled of [false, true]) {
        await page.evaluate(async ({ mode, enabled }) => {
          const renderer = window.testRenderer;
          renderer.setRenderMode(mode);
          await renderer.activeVolumeVariant.ready;
          if (renderer.pipeline !== renderer.activeVolumeVariant.pipeline ||
              renderer.activeVolumeVariant.constants.volumeRenderMode !== renderer.renderMode) {
            throw new Error(`Missing specialized pipeline: ${mode}`);
          }
          renderer.setRenderOptimizations({ subbrickSkipping: enabled, opacityAdaptiveSampling: false });
          renderer.draw();
          await renderer.device.queue.onSubmittedWorkDone();
        }, { mode, enabled });
        images.push(await page.locator("canvas").screenshot({ path: path.join(screenshots, `${mode}-${enabled}.png`) }));
      }
      assert.deepEqual(images[1], images[0], `${mode}: subbrick skipping shifted the sampling lattice`);
    }
    // The bottom band includes the uniform interior; the top only isolated edge points.
    const coverage = [];
    for (const y of [0.05, 0.95, null]) {
      await page.evaluate(async y => {
        const r = window.testRenderer;
        r.setRenderMode("tf2d");
        const shape = {...r.transferFunction.primitives[0], center:[0.85,y],size:[0.3,0.12],
          color:[0,0,1], gradient:false,opacity:1,softness:0};
        r.transferFunction.setPrimitives(y == null ? [] : [shape]);
        r.finishTransferFunctionEdit();
        r.draw();
        await r.device.queue.onSubmittedWorkDone();
      }, y);
      const png = await page.locator("canvas").screenshot({path:path.join(screenshots,`gradient-${y}.png`)});
      coverage.push(bluePixelCount(png));
      if (y === 0.05) {
        const {data, width, height} = PNG.sync.read(png);
        const hits = [];
        for (let i=0; i<data.length; i+=4) if (data[i+2] > 200 && data[i] < 20) hits.push(i/4);
        const index = hits[Math.floor(hits.length/2)];
        const pixel = [(index%width+0.5)/width, (Math.floor(index/width)+0.5)/height];
        const [hit, miss, clipped] = await page.evaluate(async pixel => {
          const r = window.testRenderer;
          const hit = await r.pickTransferPoint(...pixel);
          const miss = await r.pickTransferPoint(0.01, 0.01);
          r.setClipBound(0, "min", 0.95);
          const clipped = await r.pickTransferPoint(...pixel);
          r.resetClipping();
          return [hit, miss, clipped];
        }, pixel);
        assert.ok(hit && hit[0] >= 0.69 && hit[1] <= 0.12, "Eyedropper sampled outside the visible band: " + hit);
        assert.equal(miss, null, "A background pick reused stale GPU data");
        assert.equal(clipped, null, "A pick ignored the clipping box");
      }
    }
    assert.ok(coverage[0] > 1000 && coverage[0] > 5 * coverage[1], "Gradient selection in 2D shader: " + coverage);
    assert.equal(coverage[2], 0, "Empty 2D transfer function must be transparent");
    const empty = await page.evaluate(async () => {
      const { TransferFunction2D, makePrimitive } = await import("/src/transfer-function-2d.js");
      const tf = new TransferFunction2D();
      const fill = { ...makePrimitive(), center: [0.5, 0.8], softness: 0 };
      tf.setPrimitives([fill]);
      const checks = [tf.isRangeEmpty(125, 130, 255), // Legacy dataset: all gradient rows possible.
        tf.isRangeEmpty(125, 130, 255, [0, 40]), tf.isRangeEmpty(125, 130, 255, [200, 202])];
      tf.setPrimitives([fill, { ...makePrimitive("ellipse"), center: fill.center,
        subtract: true, opacity: 1, softness: 0 }]);
      const restored = new TransferFunction2D();
      restored.loadNative(tf.serializeNative());
      checks.push(restored.isRangeEmpty(125, 130, 255, [200, 202]));
      return checks;
    });
    assert.deepEqual(empty, [false,true,false,true], "2D emptiness must respect gradient bounds and cutouts");
    await page.evaluate(async () => {
      testRenderer.setRenderMode("tf");
      testRenderer.setRenderOptimizations({ subbrickSkipping: true, opacityAdaptiveSampling: true });
      testRenderer.draw();
      await testRenderer.device.queue.onSubmittedWorkDone();
      if (testErrors.length) throw new Error(testErrors.join("\n"));
    });
    await page.locator("canvas").screenshot({ path: path.join(screenshots, "adaptive.png") });
    // Texels 12...19 are symmetric about the volume center (between texels 15 and 16).
    await page.evaluate(async () => {
      const r = window.testRenderer;
      const brick = new Uint8Array(32 ** 3);
      for (let z = 12; z < 20; ++z) for (let y = 12; y < 20; ++y) {
        const row = 32 * (y + 32 * z);
        brick.fill(255, row + 12, row + 20);
      }
      r.brickAtlas.uploadBrick(r.brickAtlas.loadedBricks.get(0), brick);
      r.orientation = [0, 0, 0, 1];
      r.draw();
      await r.device.queue.onSubmittedWorkDone();
    });
    const centered = PNG.sync.read(await page.locator("canvas").screenshot());
    const { width, height, data } = centered;
    for (const [length, offset, stride] of [
      [width, Math.floor(height / 2) * width, 1],
      [height, Math.floor(width / 2), width]
    ]) {
      const line = Array.from({ length }, (_, i) => data[4 * (offset + i * stride)]);
      const inside = value => value > 128;
      const first = line.findIndex(inside);
      const last = line.findLastIndex(inside);
      assert.ok(first > 0 && last > first, "Centered block is missing");
      assert.ok(Math.abs(first + last + 1 - length) <= 2, "Atlas sampling shifted the centered block");
    }
    for (const interpretation of Object.keys(colorVolumes)) {
      const atlas = await page.evaluate(async ({ manifest, interpretation }) => {
        const renderer = window.testRenderer;
        const channels = interpretation.startsWith("rgba") ? 4 : 3;
        const block = interpretation.endsWith("ASTC4x4") ? 4 : interpretation.endsWith("ASTC8x8") ? 8 : 0;
        const byteLength = block ? (32 / block) ** 2 * 32 * 16 : 32 ** 3 * channels;
        const ranges = channels === 3 ? [] : [[0, 8]];
        renderer.setRenderOptimizations({ alphaEpsilon: 0, opacityAdaptiveSampling: false });
        window.testColorManifest = { ...manifest, id: interpretation, baseURL: location.origin + `/${interpretation}/`, volume: { ...manifest.volume,
          size: [28, 28, 28], componentCount: channels, channelInterpretation: interpretation, componentRanges: ranges },
          levels: [{ level: 0, size: [28, 28, 28], brickCount: [1, 1, 1], firstBrick: 0 }],
          brickMetadata: { values: [0, channels === 3 ? 0 : 8, byteLength, ...ranges.flat()] },
          bricks: undefined };
        renderer.setDataset(window.testColorManifest);
        await renderer.activeVolumeVariant.ready;
        if (renderer.pipeline !== renderer.activeVolumeVariant.pipeline ||
            renderer.activeVolumeVariant.constants.channelCount !== channels) {
          throw new Error(`Missing specialized pipeline: ${interpretation}`);
        }
        const deadline = performance.now() + 10000;
        while (renderer.brickAtlas.loadedBricks.size < 1 && performance.now() < deadline) await new Promise(resolve => setTimeout(resolve, 10));
        if (renderer.brickAtlas.loadedBricks.size !== 1) throw new Error("Color brick failed to load");
        renderer.draw(); await renderer.device.queue.onSubmittedWorkDone();
        const native = block !== 0 && renderer.device.features.has("texture-compression-astc-sliced-3d");
        const profile = renderer.brickAtlas.profileSnapshot();
        const format = native ? `astc-${block}x${block}-unorm` : "rgba8unorm";
        const bytes = native ? byteLength : 32 ** 3 * 4;
        if (profile.textureFormat !== format || profile.textureBytes !== bytes) {
          throw new Error(`Unexpected atlas: ${profile.textureFormat} using ${profile.textureBytes} bytes, expected ${format} using ${bytes}`);
        }
        return { native, format, block };
      }, { manifest, interpretation });
      const reference = await page.locator("canvas").screenshot({ path: path.join(screenshots, `${interpretation}.png`) });
      assert.ok(bluePixelCount(reference) > 50, `${interpretation}: color canvas is blank`);
      if (atlas.native && interpretation.startsWith("rgba")) {
        const software = await page.evaluate(async () => {
          const { CoordinateCubeRenderer } = await import("/src/cube-renderer.js");
          const canvas = document.createElement("canvas");
          canvas.id = "software-astc";
          canvas.style.cssText = document.querySelector("#canvas").style.cssText;
          document.body.append(canvas);
          const fallback = new CoordinateCubeRenderer(canvas);
          window.testSoftwareRenderer = fallback;
          await fallback.initialize(() => {}, { allowASTC: false });
          fallback.device.addEventListener("uncapturederror", event => testErrors.push(event.error.message));
          fallback.setPersistentBrickCacheEnabled(false);
          fallback.setRenderOptimizations({ alphaEpsilon: 0, opacityAdaptiveSampling: false });
          fallback.setDataset(window.testColorManifest);
          const deadline = performance.now() + 10000;
          while (fallback.brickAtlas.loadedBricks.size < 1 && performance.now() < deadline) await new Promise(resolve => setTimeout(resolve, 10));
          if (fallback.brickAtlas.loadedBricks.size !== 1) throw new Error("Software ASTC failed to load");
          fallback.draw(); await fallback.device.queue.onSubmittedWorkDone();
          return fallback.brickAtlas.profileSnapshot();
        });
        assert.equal(software.textureFormat, "rgba8unorm");
        assert.equal(software.textureBytes, 32 ** 3 * 4);
        const fallbackImage = await page.locator("#software-astc").screenshot({ path: path.join(screenshots, `${interpretation}-software.png`) });
        const nativePixel = PNG.sync.read(reference);
        const softwarePixel = PNG.sync.read(fallbackImage);
        assert.deepEqual([nativePixel.width, nativePixel.height], [softwarePixel.width, softwarePixel.height]);
        let maxDelta = 0;
        for (let i = 0; i < nativePixel.data.length; i++) maxDelta = Math.max(maxDelta, Math.abs(nativePixel.data[i] - softwarePixel.data[i]));
        assert.ok(maxDelta <= 2, `Native and software ASTC disagree for ${atlas.format}: max pixel delta ${maxDelta}`);
        await page.evaluate(() => {
          const fallback = window.testSoftwareRenderer;
          fallback.brickAtlas.destroy();
          fallback.canvas.remove();
          fallback.device.destroy();
        });
        console.log(`${atlas.format}: ${atlas.block === 4 ? 4 : 16}x smaller atlas payload, native/software pixel delta ${maxDelta}`);
      }
      await page.evaluate(async () => {
        const renderer = window.testRenderer;
        for (const [channel, tf] of renderer.activeTransferFunctions().entries()) {
          tf.data.fill(0); tf.updateVisibilityRange(); renderer.updateTransferFunctionTexture(channel);
        }
        renderer.reclassifyCurrentDataset();
        renderer.setRenderMode("iso"); // Scalar render modes must not change direct-color data.
        renderer.draw(); await renderer.device.queue.onSubmittedWorkDone();
      });
      assert.deepEqual(await page.locator("canvas").screenshot(), reference, `${interpretation}: TF/ISO altered direct color`);
      await page.evaluate(async () => {
        testRenderer.setRenderOptimizations({ subbrickSkipping: false });
        testRenderer.draw(); await testRenderer.device.queue.onSubmittedWorkDone();
      });
      assert.deepEqual(await page.locator("canvas").screenshot(), reference, `${interpretation}: subblocks changed samples`);
      if (interpretation.startsWith("rgba")) {
        const empty = await page.evaluate(async () => {
          testRenderer.setRenderOptimizations({ subbrickSkipping: true, alphaEpsilon: 0.1 });
          testRenderer.draw(); await testRenderer.device.queue.onSubmittedWorkDone();
          return Array.from(testRenderer.brickAtlas.brickClassification.meta);
        });
        assert.ok(empty.every(flag => flag === 1 || flag === 2), "RGBA epsilon ignored alpha bounds");
        const skipped = await page.locator("canvas").screenshot({ path: path.join(screenshots, "rgba-skipped.png") });
        assert.equal(bluePixelCount(skipped), 0, "Empty RGBA bricks still rendered color");
      }
      await page.setViewportSize({ width: 390, height: 844 });
      await page.locator("canvas").evaluate(canvas => { canvas.style.width = "100vw"; canvas.style.height = "60vh"; });
      await page.evaluate(async () => {
        testRenderer.setRenderOptimizations({ alphaEpsilon: 0 }); testRenderer.resize();
        testRenderer.draw(); await testRenderer.device.queue.onSubmittedWorkDone();
      });
      const mobile = await page.locator("canvas").screenshot({ path: path.join(screenshots, `${interpretation}-mobile.png`) });
      assert.ok(bluePixelCount(mobile) > 50, `${interpretation}: mobile canvas is blank`);
      await page.setViewportSize({ width: 1000, height: 800 });
      await page.locator("canvas").evaluate(canvas => { canvas.style.width = "640px"; canvas.style.height = "480px"; });
      await page.evaluate(() => testRenderer.resize());
      assert.deepEqual(await page.evaluate(() => testErrors), []);
    }
    await page.setViewportSize({ width: 1440, height: 1000 });
    await page.goto(`http://127.0.0.1:${server.address().port}/`);
    await page.locator(".dataset-button").last().waitFor();
    const exportButton = page.getByRole("button", { name: "Export dataset as NRRD" });
    assert.ok(await exportButton.isDisabled(), "Export must start disabled without a dataset");
    const catalogOrder = () => page.locator(".dataset-button").evaluateAll(buttons => buttons.map(button => button.dataset.datasetId));
    assert.deepEqual(await catalogOrder(), ["large", "small", "no-spacing", manifest.id, "unknown"], "Catalog must default to description order");
    await page.selectOption("#dataset-sort-direction", "descending");
    assert.deepEqual(await catalogOrder(), ["unknown", manifest.id, "no-spacing", "small", "large"]);
    await page.selectOption("#dataset-sort", "volume");
    assert.deepEqual(await catalogOrder(), ["large", manifest.id, "small", "no-spacing", "unknown"], "Volume order must include voxel spacing and put unknown sizes last");
    await page.selectOption("#dataset-sort-direction", "ascending");
    assert.deepEqual(await catalogOrder(), ["small", manifest.id, "large", "no-spacing", "unknown"]);
    await page.selectOption("#dataset-sort", "voxels");
    assert.deepEqual(await catalogOrder(), ["no-spacing", "large", manifest.id, "small", "unknown"], "Voxel count must not depend on physical spacing");
    await page.selectOption("#dataset-sort-direction", "descending");
    assert.deepEqual(await catalogOrder(), ["small", manifest.id, "large", "no-spacing", "unknown"]);
    await page.locator(`[data-dataset-id="${manifest.id}"]`).click();
    await page.locator("#info-button:not([disabled])").waitFor();
    const samples = Array.from({ length: 256 }, (_, i) => [i, (3 * i + 41) % 256, 255 - i, i % 2 ? 0 : 255]);
    const nativeTF = Buffer.alloc(4 + 4 * samples.length);
    nativeTF.writeUInt32LE(samples.length, 0);
    nativeTF.set(samples.flat(), 4);
    const previousTF = new URL(page.url()).searchParams.get("TF");
    await page.locator("#tf-load-input").setInputFiles({ name: "custom.tf1d", mimeType: "application/octet-stream", buffer: nativeTF });
    await page.waitForFunction((previous) => {
      const current = new URL(location.href).searchParams.get("TF");
      return current && current !== previous;
    }, previousTF);
    await page.getByRole("button", { name: "Alpha channel", exact: true }).click();
    const [csv] = await Promise.all([
      page.waitForEvent("download"), page.getByRole("button", { name: "Export transfer function as CSV" }).click()
    ]);
    assert.equal(csv.suggestedFilename(), "Subbrick-test-tf.csv");
    assert.equal(fs.readFileSync(await csv.path(), "utf8"), samples.map(row => `${row.join(",")}\n`).join(""));
    const [savedTF] = await Promise.all([
      page.waitForEvent("download"), page.getByRole("button", { name: "Save transfer function locally" }).click()
    ]);
    assert.deepEqual(fs.readFileSync(await savedTF.path()), nativeTF);
    assert.equal(histogramRequests, 0, "Only the 2D editor should download the histogram");
    await page.locator('[data-render-mode="tf2d"]').click();
    await page.locator("#tf2d-intensity").waitFor();
    assert.equal(histogramRequests, 1);
    await checkModeViewports(page);
    const originalURL = page.url();
    async function save2D() {
      const [file] = await Promise.all([page.waitForEvent("download"),page.locator("#tf-save").click()]);
      assert.ok(file.suggestedFilename().endsWith(".tf2d"));
      return JSON.parse(fs.readFileSync(await file.path(),"utf8"));
    }
    const volumeCanvas = page.locator("#render-canvas");
    await page.locator("#tf2d-eyedropper").click();
    const frame = PNG.sync.read(await volumeCanvas.screenshot());
    const bright = [];
    for (let i=0; i<frame.data.length; i+=4) if (frame.data[i]>65) bright.push(i/4);
    assert.ok(bright.length, "No visible volume to pick");
    const target = bright[Math.floor(bright.length/2)];
    const pick = {position:{x:target%frame.width, y:Math.floor(target/frame.width)}};
    const ready = () => page.waitForFunction(() => !document.getElementById("tf2d-apply").disabled);
    await volumeCanvas.click(pick);
    await ready();
    await volumeCanvas.click({position:{x:3, y:3}});
    assert.ok(await page.locator("#tf2d-apply").isDisabled(), "A miss must clear the previous selection");
    await volumeCanvas.click(pick);
    await ready();
    await page.screenshot({path:path.join(screenshots,"eyedropper.png")});
    assert.equal(page.url(), originalURL);
    await page.locator("#tf2d-apply").click();
    assert.equal((await save2D()).primitives.at(-1).shape, "ellipse");
    await page.locator("#tf2d-undo").click();
    assert.equal(page.url(),originalURL);
    await page.locator("#tf2d-auto-arc").click();
    const plot = await page.locator("#tf2d-canvas").boundingBox();
    const ridge = x => [plot.x+plot.width*x/255, plot.y+plot.height*(1-Math.sqrt(118**2-(x-128)**2)/255)];
    await page.mouse.move(...ridge(128));
    await ready();
    assert.equal(page.url(),originalURL,"Preview leaked into share link");
    await page.screenshot({path:path.join(screenshots,"automatic-arc.png")});
    await page.mouse.click(...ridge(76));
    await page.waitForFunction(() => document.getElementById("tf2d-selection").length === 2);
    assert.equal((await save2D()).primitives.at(-1).shape, "arc");
    await page.locator("#tf2d-undo").click();
    assert.equal(page.url(),originalURL);
    await page.locator("#tf2d-preview").click();
    await page.locator("#tf2d-canvas").click();
    await page.locator("#tf2d-isolate").click();
    await page.keyboard.press("Escape");
    assert.equal(page.url(),originalURL,"Cancelling a preview must preserve the transfer function");
    await page.locator("#tf2d-preview").click();
    await page.locator("#tf2d-canvas").click();
    await page.locator('[data-render-mode="tf"]').click();
    await page.locator('[data-render-mode="tf2d"]').click();
    assert.ok(await page.locator("#tf2d-options").isHidden());
    assert.equal(page.url(),originalURL,"Switching modes during preview must restore the real TF");
    assert.equal(histogramRequests, 1, "The same dataset should reuse its histogram");
    await page.locator("#tf-load-input").setInputFiles(path.resolve(__dirname,"../../TransferFunctions/Edges.tf2d"));
    await page.waitForFunction(() => document.querySelector("#tf2d-selection").length === 2);
    await page.locator("#tf2d-rectangle").click();
    assert.ok(await page.locator("#tf2d-global-row").isHidden());
    const box = await page.locator("#tf2d-canvas").boundingBox();
    await page.mouse.move(box.x+box.width/2, box.y+box.height/2);
    await page.mouse.down();
    await page.mouse.move(box.x+box.width*0.72, box.y+box.height*0.4,{steps:10});
    await page.mouse.up();
    await page.locator("#tf2d-undo").click();
    assert.equal(await page.locator("#tf2d-selection option").count(),3,"A drag is one undo step");
    await page.locator("#tf2d-redo").click();
    await page.locator("#tf2d-copy").click();
    assert.ok(await page.locator("#tf2d-global-row").isVisible());
    await page.locator('[data-render-mode="tf2d-lighting"]').click();
    assert.match(page.url(), /#TF=l\./);
    const saved = await save2D();
    assert.equal(saved.version,2);
    assert.deepEqual(saved.primitives[2].curve.samples,samples);
    assert.ok(Math.abs(saved.primitives[2].center[0]-0.72)<0.01);
    const viewport = await page.locator("#render-canvas").boundingBox();
    assert.ok(viewport.x >= box.x + box.width, "2D editor obscures the volume on desktop");
    await page.screenshot({path:path.join(screenshots,"desktop-tf2d.png")});
    await page.locator('[data-render-mode="tf"]').click();
    const [again] = await Promise.all([page.waitForEvent("download"),page.locator("#tf-save").click()]);
    assert.deepEqual(fs.readFileSync(await again.path()), nativeTF, "2D edits modified the 1D transfer function");
    await page.getByRole("button", { name: "Alpha channel", exact: true }).click();
    await page.getByRole("button", { name: "Reset transfer function" }).click();
    const exportDialog = page.getByRole("dialog", { name: "Export dataset" });
    const exportLevel = exportDialog.getByLabel("Level of detail");
    async function startExport(lod = "0") {
      await exportButton.click();
      assert.equal(await exportLevel.inputValue(), "0", "LoD 0 should be selected by default");
      await exportLevel.selectOption(lod);
      await exportDialog.getByRole("button", { name: "Download NRRD" }).click();
    }
    await page.waitForFunction(async (id) => {
      const database = "borgvr-brick-cache-v1";
      if (!(await indexedDB.databases()).some(entry => entry.name === database)) return false;
      return new Promise((resolve, reject) => {
        const open = indexedDB.open(database);
        open.onerror = () => reject(open.error);
        open.onsuccess = () => {
          const db = open.result;
          const request = db.transaction("bricks", "readonly").objectStore("bricks").getAllKeys();
          request.onsuccess = () => {
            db.close();
            resolve(request.result.some(key => key.startsWith(`${id}|`) && key.endsWith("|2")));
          };
          request.onerror = () => { db.close(); reject(request.error); };
        };
      });
    }, manifest.id);
    forbidOverviewBrick = true;
    const previousOverviewRequests = overviewBrickRequests;
    const [cachedDownload] = await Promise.all([page.waitForEvent("download"), startExport("1")]);
    const cachedNRRD = fs.readFileSync(await cachedDownload.path());
    assert.equal(overviewBrickRequests, previousOverviewRequests, "The export must reuse the overview brick written by the renderer");
    forbidOverviewBrick = false;
    const cachePanel = page.locator('[data-ui-panel="browser-cache"]');
    if (!await cachePanel.evaluate(element => element.open)) await cachePanel.locator("summary").click();
    await page.locator("#persistent-brick-cache").uncheck();

    const [download] = await Promise.all([page.waitForEvent("download"), startExport()]);
    assert.equal(download.suggestedFilename(), "Subbrick-test.nrrd");
    const nrrd = fs.readFileSync(await download.path());
    const headerEnd = nrrd.indexOf("\n\n");
    const header = nrrd.toString("ascii", 0, headerEnd);
    assert.match(header, /^NRRD0005\n/);
    assert.match(header, /\ndimension: 3\nsizes: 56 28 28\n/);
    assert.doesNotMatch(header, /data file:/i);
    const rows = [];
    for (let z = 2; z < 30; z++) for (let y = 2; y < 30; y++) {
      const start = (z * 32 + y) * 32 + 2;
      rows.push(volume.subarray(start, start + 28));
      rows.push(exportDetailBrick.subarray(start, start + 28));
    }
    assert.deepEqual(nrrd.subarray(headerEnd + 2), Buffer.concat(rows), "Download must contain the cropped original brick bytes");
    let extraDownloads = 0;
    page.on("download", () => extraDownloads++);
    brickReplyMode = "delayed";
    await startExport();
    await page.getByRole("button", { name: "Cancel NRRD export" }).click();
    await page.getByText("Export cancelled.", { exact: true }).waitFor();
    brickReplyMode = "unavailable";
    await startExport();
    await page.locator("#dataset-export-status").filter({ hasText: "Export failed: HTTP 503" }).waitFor();
    await exportButton.waitFor();
    assert.equal(extraDownloads, 0, "A cancelled or failed export must never download a partial file");
    brickReplyMode = "normal";
    const [retryDownload] = await Promise.all([page.waitForEvent("download"), startExport()]);
    assert.deepEqual(fs.readFileSync(await retryDownload.path()), nrrd, "Retry after an export failure must recover");
    const [coarseDownload] = await Promise.all([page.waitForEvent("download"), startExport("1")]);
    assert.equal(coarseDownload.suggestedFilename(), "Subbrick-test-lod1.nrrd");
    const coarse = fs.readFileSync(await coarseDownload.path());
    assert.deepEqual(coarse, cachedNRRD, "Cached and uncached exports must be identical");
    const coarseEnd = coarse.indexOf("\n\n");
    assert.match(coarse.toString("ascii", 0, coarseEnd), /\nsizes: 28 14 14\n/);
    assert.deepEqual(coarse.subarray(coarseEnd + 2), Buffer.alloc(28 * 14 * 14, 137));
    let sortingRequests = 0;
    const countSortingRequests = request => {
      if (/\/(datasets\.json|test\.lz4)(\?|$)/.test(request.url())) sortingRequests++;
    };
    page.on("request", countSortingRequests);
    await page.selectOption("#dataset-sort", "description");
    await page.selectOption("#dataset-sort-direction", "ascending");
    assert.equal(await page.locator(".dataset-button.active").getAttribute("data-dataset-id"), manifest.id, "Sorting must preserve the selected dataset");
    assert.equal(sortingRequests, 0, "Sorting must not fetch the catalog or reopen the dataset");
    page.off("request", countSortingRequests);
    await page.screenshot({ path: path.join(screenshots, "desktop-catalog-sort.png") });
    await page.locator("#info-button").click();
    await page.locator(".provenance-list li").last().waitFor();
    assert.equal(await page.locator(".provenance-list li").count(), 2);
    await page.locator("#info-button").click();
    const performancePanel = page.locator('[data-ui-panel="render-performance"]');
    if (!await performancePanel.evaluate(element => element.open)) await performancePanel.locator("summary").click();
    for (const setting of ["subbrickSkipping", "lodBlending"]) {
      const toggle = page.locator(`[data-render-optimization="${setting}"]`);
      assert.ok(await toggle.isChecked());
      await toggle.uncheck();
      assert.equal(await page.evaluate(key => localStorage.getItem("borgvr." + key), setting), "0");
      await toggle.check();
    }
    await page.locator("#controls-collapse-button").click();
    await page.locator("#info-button").click();
    await page.locator(".provenance-list").scrollIntoViewIfNeeded();
    await page.screenshot({ path: path.join(screenshots, "desktop-info.png") });
    await exportButton.click();
    await exportDialog.screenshot({ path: path.join(screenshots, "desktop-nrrd-lod.png") });
    await exportDialog.getByRole("button", { name: "Cancel", exact: true }).click();
    await page.setViewportSize({ width: 393, height: 852 });
    assert.ok(await page.locator(".dataset-sort-controls").evaluate(element => element.scrollWidth <= element.clientWidth), "Sort controls overflow on mobile");
    await page.screenshot({ path: path.join(screenshots, "mobile-catalog-sort.png") });
    await page.locator("#dataset-panel-toggle").click();
    assert.ok(await page.locator("#dataset-sort").isHidden(), "Collapsed dataset list must hide sort controls");
    await page.locator(".provenance-list").scrollIntoViewIfNeeded();
    assert.ok(await page.locator("#dataset-info").evaluate(element => element.scrollWidth <= element.clientWidth + 1), "Provenance overflows on mobile");
    await page.screenshot({ path: path.join(screenshots, "mobile-info.png") });
    await exportButton.click();
    await exportDialog.screenshot({ path: path.join(screenshots, "mobile-nrrd-lod.png") });
    await page.keyboard.press("Escape");
    assert.ok(await exportDialog.isHidden(), "Escape must dismiss LoD selection without downloading");
    await page.locator("#info-button").click();
    await page.locator("#controls-collapse-button").click();
    const tfActions = page.locator(".tf-action-row");
    assert.ok(await tfActions.evaluate(element => element.scrollWidth <= element.clientWidth), "TF file controls overflow on mobile");
    await tfActions.screenshot({ path: path.join(screenshots, "mobile-tf-actions.png") });
    await checkModeViewports(page);
    await page.locator("#tf2d-arc").click();
    await page.locator("#tf2d-canvas").scrollIntoViewIfNeeded();
    const mobileView = await page.locator("#render-canvas").boundingBox();
    const controls = await page.locator("#render-controls").boundingBox();
    assert.ok(mobileView.y + mobileView.height <= controls.y, "2D editor obscures the volume on mobile");
    assert.ok(await page.locator("#tf2d").evaluate(el => el.scrollWidth <= el.clientWidth+1));
    await page.screenshot({path:path.join(screenshots,"mobile-tf2d.png")});
    await page.locator("#tf2d-auto-arc").click();
    const touchPlot = await page.locator("#tf2d-canvas").boundingBox();
    await page.touchscreen.tap(touchPlot.x+touchPlot.width/2, touchPlot.y+touchPlot.height*(1-118/255));
    await ready();
    await page.locator("#tf2d-size").fill("0.03");
    await ready();
    assert.equal(await page.locator("#tf2d-selection option").count(),4,"Touch should pin, not commit");
    await page.screenshot({path:path.join(screenshots,"mobile-arc.png")});
    await page.locator("#tf2d-apply").click();
    assert.equal(await page.locator("#tf2d-selection option").count(),5);
    console.log("WebGPU RGB/RGBA pixel tests (desktop/mobile, no TF/ISO, alpha epsilon), scalar pipelines, subbrick occupancy and provenance passed:", result.reports.join(", "));
  } finally { await browser?.close(); await new Promise(resolve => server.close(resolve)); }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
