// Port of TF2DArcFinder. All distances here are in histogram bins, independent
// of the size and aspect ratio of the editor canvas.
const limit = 255;
const clamp = (x, lo, hi) => Math.min(hi, Math.max(lo, x));

function sample(plane, x, y) {
  const i = Math.min(254, Math.floor(x)), j = Math.min(254, Math.floor(y));
  const u = x - i, v = y - j, p = j * 256 + i;
  const low = plane[p] * (1-u) + plane[p+1] * u;
  const high = plane[p+256] * (1-u) + plane[p+257] * u;
  return low * (1-v) + high * v;
}

export class ArcFinder {
  constructor(counts) {
    if (counts.length !== 256 * 256) throw new RangeError("Expected one 256 x 256 histogram");
    this.counts = counts;
    let peak = 0, total = 0;
    for (const n of counts) { peak = Math.max(peak, n); total += n; }
    this.logTotal = Math.log1p(total);
    const scale = 1 / (Math.log1p(peak) || 1);
    this.density = Float32Array.from(counts, n => Math.log1p(n) * scale);
  }

  fit([x, y], thickness) {
    if (!this.logTotal || !(x >= 0 && x <= 1 && y >= 0 && y <= 1 &&
        thickness >= 2/limit && thickness <= 0.4)) return null;
    const ax = x * limit, ay = y * limit, brush = thickness * limit / 2;
    const minLength = Math.max(12, 4 * brush);
    const minRadius = Math.max(4, brush * 1.5), maxRadius = limit * 4;
    const quarter = Math.PI / 2;
    let best = null;

    // The chosen point is on the centerline, not necessarily at the apex.
    const consider = (angle, radius, samples) => {
      if (Math.abs(angle) > quarter || radius < minRadius || radius > maxRadius) return;
      const nx = Math.sin(angle), ny = Math.cos(angle);
      const ox = ax - nx * radius, oy = ay - ny * radius;
      const extent = Math.acos(clamp(-oy / radius, 0, 1));
      const left = Math.max(-extent, Math.asin(clamp(-ox / radius, -1, 1)));
      const right = Math.min(extent, Math.asin(clamp((limit - ox) / radius, -1, 1)));
      const length = (right - left) * radius;
      if (length < minLength) return;
      const step = (right - left) / Math.min(samples, Math.floor(length));
      const a = this.support(ox, oy, radius, brush, nx, ny, angle - left, -step);
      const b = this.support(ox, oy, radius, brush, nx, ny, right - angle, step);
      const span = a.extent + b.extent, covered = span * radius, valid = a.valid + b.valid;
      if (covered < minLength || valid * 3 * step < span || (a.hits + b.hits) * 4 < valid ||
          radius * (1 - Math.cos(span/2)) < 0.001 * limit) return;
      const mass = Math.min(1, Math.log1p(a.mass + b.mass) / this.logTotal);
      const score = ((a.evidence + b.evidence) / valid + 0.12 * mass) *
        covered / (covered + Math.max(30, 8 * brush));
      if (score > (best?.score ?? 0)) {
        best = { angle, radius, ox, oy, left: angle - a.extent, right: angle + b.extent, score };
      }
    };

    let angleStep = quarter / 20, ratio = 1.16;
    for (let r = minRadius; r <= maxRadius; r *= ratio) {
      for (let i = -20; i <= 20; i++) consider(i * angleStep, r, 36);
    }
    for (const samples of [96, 96, Infinity]) {
      if (!best) return null;
      const seed = best;
      angleStep /= 4;
      ratio = Math.sqrt(Math.sqrt(ratio));
      best = null;
      for (let i = -4; i <= 4; i++) {
        const r = seed.radius * ratio ** i;
        for (let j = -4; j <= 4; j++) consider(seed.angle + j * angleStep, r, samples);
      }
    }
    if (!best) return null;
    const { left, right, ox, oy, radius } = best;
    const half = (right - left) / 2, mid = (right + left) / 2;
    const rise = radius * (1 - Math.max(0, Math.cos(half)));
    const distance = radius - rise / 2;
    const center = [(ox + Math.sin(mid) * distance) / limit, (oy + Math.cos(mid) * distance) / limit];
    const size = [2 * radius * Math.sin(half) / limit, rise / limit];
    if (size[0] > 4 || size[1] > size[0] / 2 || center.some(v => v < -2 || v > 3)) return null;
    return { center, size, rotation: -mid, thickness };
  }

  // Optimize each endpoint independently. Short gaps are allowed; longer
  // gaps stop the trace before it can jump to an unrelated ridge.
  support(ox, oy, radius, brush, normalX, normalY, extent, signedStep) {
    const { counts, density } = this;
    const step = Math.abs(signedStep), c = Math.cos(signedStep / 2), s = Math.sin(signedStep / 2);
    const best = { extent: 0, evidence: 0, mass: 0, valid: 0, hits: 0 };
    let length = 0, evidence = 0, mass = 0, valid = 0, hits = 0, lastHit = 0, bestScore = 0;
    const anchorGap = Math.max(2 * step, 2 * brush / radius);
    const maxGap = Math.max(3 * step, 4 * brush / radius);
    const pairs = Math.max(1, Math.ceil((brush - 1) / 2));
    const strip = 2 * brush / (2 * pairs + 1);
    let nx = normalX*c + normalY*s, ny = normalY*c - normalX*s;
    const cosine = c*c - s*s, sine = 2*c*s;
    while (length + step/2 <= extent) {
      const x = ox + radius*nx, y = oy + radius*ny;
      const dx = nx*strip, dy = ny*strip, fx = nx*brush*1.6, fy = ny*brush*1.6;
      const nextX = cosine*nx + sine*ny;
      ny = cosine*ny - sine*nx;
      nx = nextX;
      const width = Math.min(step, extent - length);
      length += width;
      if (length - lastHit > (lastHit ? maxGap : anchorGap) + step/2) break;
      if (x < Math.abs(fx) || y < Math.abs(fy) || x + Math.abs(fx) > limit || y + Math.abs(fy) > limit) continue;

      // Contrast uses log density; integrate actual voxel counts across the
      // band with the radius of each strip before compressing the total.
      let inside = 2 * sample(density, x, y);
      let weight = sample(counts, x, y) * radius;
      for (let i = 1; i <= pairs; i++) {
        const u = dx*i, v = dy*i, offset = strip*i;
        inside += sample(density, x+u, y+v) + sample(density, x-u, y-v);
        weight += sample(counts, x+u, y+v) * (radius+offset) + sample(counts, x-u, y-v) * (radius-offset);
      }
      mass += weight * strip * width;
      const outside = (sample(density, x+fx, y+fy) + sample(density, x-fx, y-fy)) / 2;
      const contrast = inside / (2*pairs + 2) - outside;
      evidence += clamp(contrast, -0.10, 0.20);
      valid++;
      if (contrast > 0.0125) {
        hits++;
        evidence += 0.045;
        lastHit = length;
        const score = evidence - 0.02 * valid;
        if (score > bestScore) {
          bestScore = score;
          best.extent = length;
          best.evidence = evidence;
          best.mass = mass;
          best.valid = valid;
          best.hits = hits;
        }
      }
    }
    return best;
  }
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
