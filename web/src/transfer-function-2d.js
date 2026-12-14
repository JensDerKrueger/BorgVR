import { decodeAppleLZ4 } from "./lz4.js?v=20260911-urltf";

// Same bottom-left, scalar-fastest grid as BorgVR's v6 histograms and Metal LUTs.
const n = 256;
export const MAX_TF2D_BYTES = 1 << 20;
export const MAX_PRIMITIVES = 64;
const clamp = (x, lo = 0, hi = 1) => Math.min(hi, Math.max(lo, x));
const inRange = (v, lo = 0, hi = 1) => Number.isFinite(v) && v >= lo && v <= hi;
const vector = (a, count, lo, hi) => Array.isArray(a) && a.length === count && a.every(x => inRange(x, lo, hi));
// Swift's Float.pi rounds toward zero; Math.fround(Math.PI) is one ULP larger.
export const MAX_ANGLE = 3.141592502593994;
const angle = a => inRange(a, -Math.PI, Math.PI) && Math.abs(Math.fround(a)) <= MAX_ANGLE;

export function makePrimitive(shape = "rectangle") {
  return {
    id: crypto.randomUUID(), shape, center: [0.5, 0.5], size: [0.3, 0.3], rotation: 0,
    vertices: [], color: [0.95, 0.38, 0.1], endColor: [1, 0.95, 0.76], gradient: false,
    gradientAngle: 0, opacity: 0.7, softness: 0.15, subtract: false, visible: true,
    ...(shape === "arc" ? { size: [0.6, 0.2], thickness: 0.08 } : {})
  };
}

function validPrimitive(p, version) {
  if (!p || typeof p.id !== "string" ||
      !/^[a-f\d]{8}-(?:[a-f\d]{4}-){3}[a-f\d]{12}$/i.test(p.id) ||
      !["rectangle", "ellipse", "polygon", "arc"].includes(p.shape) ||
      !vector(p.center, 2, -2, 3) || !vector(p.size, 2, 0.001, 4) ||
      !angle(p.rotation) || !angle(p.gradientAngle) ||
      !vector(p.color, 3) || !vector(p.endColor, 3) || !inRange(p.opacity) || !inRange(p.softness) ||
      ![p.visible, p.subtract, p.gradient].every(v => typeof v === "boolean") ||
      !Array.isArray(p.vertices)) return false;
  if (p.shape === "polygon") {
    if (!inRange(p.vertices.length, 3, 64) || !p.vertices.every(v => vector(v, 2))) return false;
  } else if (p.vertices.length) return false;
  if (p.shape === "arc") {
    const [w, h] = p.size.map(Math.fround);
    if (h > w / 2 || !Number.isFinite(p.thickness) ||
        !inRange(Math.fround(p.thickness), Math.fround(2 / 255), Math.fround(0.4)) ||
        Math.fround(p.thickness) >= Math.fround((w * w / 4 + h * h) / h)) return false;
  } else if (p.thickness != null) return false;
  if (p.curve == null) return true;
  return version === 2 && !p.gradient && ["local", "global"].includes(p.curve.mapping) &&
    Array.isArray(p.curve.samples) && p.curve.samples.length === n &&
    p.curve.samples.every(row => vector(row, 4, 0, 255) && row.every(Number.isInteger));
}

export function sampleCurve(rgba) {
  const count = rgba.length / 4;
  return Array.from({ length: n }, (_, i) => {
    const pos = i * (count - 1) / (n - 1);
    const a = Math.floor(pos), b = Math.min(a + 1, count - 1);
    return [0, 1, 2, 3].map(c => Math.round(rgba[a*4+c] + (rgba[b*4+c] - rgba[a*4+c]) * (pos-a)));
  });
}

export function decodeHistogram(buffer, channels) {
  const view = new DataView(buffer);
  const bytes = n * n * 8 * channels;
  if (buffer.byteLength < 17 || view.getUint8(0) > 1 || view.getBigUint64(1, true) !== BigInt(bytes) ||
      view.getBigUint64(9, true) !== BigInt(buffer.byteLength - 17)) throw new Error("Invalid histogram header.");
  const block = new Uint8Array(buffer, 17);
  const raw = view.getUint8(0) ? decodeAppleLZ4(block, bytes) : block;
  if (raw.length !== bytes) throw new Error("Invalid histogram length.");
  const data = new DataView(raw.buffer, raw.byteOffset, raw.byteLength);
  return Float64Array.from({ length: bytes / 8 }, (_, i) => Number(data.getBigUint64(i * 8, true)));
}

export function localPoint(p, x, y) {
  const c = Math.cos(p.rotation), s = Math.sin(p.rotation);
  x -= p.center[0]; y -= p.center[1];
  return [(c * x + s * y) / p.size[0] + 0.5, (c * y - s * x) / p.size[1] + 0.5];
}

export function inset(p, u, v) {
  if (p.shape === "rectangle") return 1 - 2 * Math.max(Math.abs(u - 0.5), Math.abs(v - 0.5));
  if (p.shape === "ellipse") return 1 - 2 * Math.hypot(u - 0.5, v - 0.5);
  if (p.shape === "arc") {
    const half = p.size[0] / 2, rise = p.size[1];
    const radius = (half * half + rise * rise) / (2 * rise), below = radius - rise;
    const x = Math.abs(u - 0.5) * p.size[0], y = v * rise;
    const d = x * below <= half * (y + below)
      ? Math.abs(Math.hypot(x, y + below) - radius) : Math.hypot(x - half, y);
    return 1 - 2 * d / p.thickness;
  }
  let inside = false, nearest = 1;
  let a = p.vertices.at(-1);
  for (const b of p.vertices) {
    const dx = b[0] - a[0], dy = b[1] - a[1];
    if ((a[1] > v) !== (b[1] > v) && u < a[0] + (v - a[1]) * dx / dy) inside = !inside;
    const t = clamp(((u - a[0]) * dx + (v - a[1]) * dy) / Math.max(1e-12, dx * dx + dy * dy));
    nearest = Math.min(nearest, (u - a[0] - t * dx) ** 2 + (v - a[1] - t * dy) ** 2);
    a = b;
  }
  return inside ? 2 * Math.sqrt(nearest) : -1;
}

function rasterize(p, cells, overlay = null) {
  const c = Math.cos(p.rotation), s = Math.sin(p.rotation);
  const [cx, cy] = p.center, [w, h] = p.size;
  const rx = (Math.abs(c*w) + Math.abs(s*h) + (p.thickness ?? 0)) / 2;
  const ry = (Math.abs(s*w) + Math.abs(c*h) + (p.thickness ?? 0)) / 2;
  const ax = Math.cos(p.gradientAngle), ay = Math.sin(p.gradientAngle);
  const scale = 1 / (Math.abs(ax) + Math.abs(ay));
  const curve = p.curve?.samples;
  const x1 = Math.ceil(clamp(cx + rx) * 255), y1 = Math.ceil(clamp(cy + ry) * 255);
  for (let y = Math.floor(clamp(cy - ry) * 255); y <= y1; y++) {
    for (let x = Math.floor(clamp(cx - rx) * 255); x <= x1; x++) {
      const dx = x / 255 - cx, dy = y / 255 - cy;
      const u = (dx*c + dy*s) / w + 0.5, v = (dy*c - dx*s) / h + 0.5;
      const d = inset(p, u, v);
      if (d < 0) continue;
      if (overlay) {
        const i = (y*n + x)*4;
        overlay[i] = 0;
        overlay[i+1] = 230;
        overlay[i+2] = overlay[i+3] = 255;
        continue;
      }
      const t = p.softness ? Math.min(1, d / p.softness) : 1;
      const pos = p.curve?.mapping === "global" ? x / 255 :
        clamp(0.5 + ((u - 0.5)*ax + (v - 0.5)*ay) * scale);
      const lo = Math.floor(pos * 255), hi = Math.min(255, lo + 1), f = pos * 255 - lo;
      let weight = p.opacity * t * t * (3 - 2*t);
      if (curve) weight *= (curve[lo][3] + (curve[hi][3] - curve[lo][3]) * f) / 255;
      const i = (y*n + x) * 6;
      if (p.subtract) {
        cells[i+5] = Math.max(cells[i+5], weight);
        continue;
      }
      for (let k = 0; k < 3; k++) {
        const color = curve ? (curve[lo][k] + (curve[hi][k] - curve[lo][k]) * f) / 255 :
          p.color[k] + (p.endColor[k] - p.color[k]) * (p.gradient ? pos : 0);
        cells[i+k] += color * weight;
      }
      cells[i+3] += weight;
      cells[i+4] = Math.max(cells[i+4], weight);
    }
  }
}

export class TransferFunction2D {
  width = n;
  height = n;
  data = new Uint8Array(n * n * 4);
  sums = new Uint32Array((n + 1) ** 2);

  constructor(primitives) {
    if (primitives) this.setPrimitives(primitives);
    else this.reset();
  }

  reset() {
    this.setPrimitives([{ ...makePrimitive(), center: [0.56, 0.5], size: [0.84, 1],
      color: [0.12, 0.12, 0.12], endColor: [1, 1, 1], gradient: true, opacity: 0.35, softness: 0 }]);
  }

  serializeNative() {
    const version = this.primitives.some(p => p.curve) ? 2 : 1;
    return new TextEncoder().encode(JSON.stringify({version, primitives: this.primitives})).buffer;
  }

  loadNative(buffer) {
    if (buffer.byteLength > MAX_TF2D_BYTES) throw new Error("2D transfer function too large.");
    const {version, primitives} = JSON.parse(new TextDecoder().decode(buffer));
    if (![1,2].includes(version) || !Array.isArray(primitives) || primitives.length > MAX_PRIMITIVES ||
        !primitives.every(p => validPrimitive(p, version)) ||
        new Set(primitives.map(p => p.id.toLowerCase())).size !== primitives.length) {
      throw new Error("Invalid 2D transfer function.");
    }
    this.setPrimitives(primitives);
  }

  setPrimitives(primitives) {
    this.primitives = primitives;
    this.data.fill(0);
    if (!primitives.length) return this.updateVisibility();
    const cells = new Float32Array(n * n * 6);
    for (const p of primitives) if (p.visible && p.opacity > 0) rasterize(p, cells);
    for (let i = 0; i < n * n; i++) {
      const j = i * 6;
      if (cells[j+3] <= 0) continue;
      for (let k = 0; k < 3; k++)
        this.data[i*4+k] = Math.round(255 * clamp(cells[j+k] / cells[j+3]));
      this.data[i*4+3] = Math.round(255 * cells[j+4] * (1 - cells[j+5]));
    }
    this.updateVisibility();
  }

  preview(base, region) {
    this.data.set(base.data);
    rasterize(region, null, this.data);
    this.updateVisibility();
  }

  updateVisibility() {
    this.minVisibleIndex = -1;
    this.maxVisibleIndex = -1;
    // Summed-area table: exact range queries in O(1), including holes and cutouts.
    for (let y = 0; y < n; y++) {
      let row = 0;
      for (let x = 0; x < n; x++) {
        if (this.data[(y*n+x)*4 + 3] > 0) {
          row++;
          this.minVisibleIndex = this.minVisibleIndex < 0 ? x : Math.min(this.minVisibleIndex, x);
          this.maxVisibleIndex = Math.max(this.maxVisibleIndex, x);
        }
        const offset = (y + 1) * (n + 1) + x + 1;
        this.sums[offset] = this.sums[offset - n - 1] + row;
      }
    }
  }

  isRangeEmpty(min, max, rangeMax, gradient) {
    const left = Math.max(0, Math.floor(clamp(min / rangeMax) * 255) - 1);
    const right = Math.min(n, Math.ceil(clamp(max / rangeMax) * 255) + 2);
    const top = Math.max(0, (gradient?.[0] ?? 0) - 1) * (n + 1);
    const bottom = Math.min(n, (gradient?.[1] ?? 255) + 2) * (n + 1);
    return this.sums[bottom + right] - this.sums[bottom + left] ===
      this.sums[top + right] - this.sums[top + left];
  }

  isRangeFullyOpaque() { return false; }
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
