#include "Raster.h"

// Keep the same rounding at bin boundaries in debug and optimized builds.
#pragma clang fp contract(off)

float tf2dArcInset(simd_float2 p, simd_float2 size, float thickness) {
    if (thickness <= 0) return -1;
    float halfChord = size.x * 0.5f, rise = size.y;
    float radius = (halfChord * halfChord + rise * rise) / (2 * rise);
    float below = radius - rise;
    float x = fabsf(p.x - 0.5f) * size.x, y = p.y * rise;
    float distance = x * below <= halfChord * (y + below)
        ? fabsf(simd_length((simd_float2){x, y + below}) - radius)
        : simd_length((simd_float2){x - halfChord, y});
    return 1 - 2 * distance / thickness;
}

float tf2dInset(TF2DGeometry shape, simd_float2 p, const simd_float2 *vertices, int count) {
    switch (shape.kind) {
        case TF2DRectangle: return 1 - simd_reduce_max(simd_abs(p * 2 - 1));
        case TF2DEllipse: return 1 - simd_length(p * 2 - 1);
        case TF2DArcBand: return tf2dArcInset(p, shape.size, shape.thickness);
        case TF2DPolygon: break;
    }
    if (!count) return -1;
    bool inside = false;
    float nearest = 1;
    simd_float2 a = vertices[count - 1];
    for (int i = 0; i < count; ++i) {
        simd_float2 b = vertices[i], edge = b - a;
        if ((a.y > p.y) != (b.y > p.y) && p.x < a.x + (p.y - a.y) * edge.x / edge.y)
            inside = !inside;
        float t = simd_clamp(simd_dot(p - a, edge) / fmaxf(simd_length_squared(edge), 1e-12f), 0, 1);
        nearest = fminf(nearest, simd_distance_squared(p, a + edge * t));
        a = b;
    }
    return inside ? 2 * sqrtf(nearest) : -1;
}

// Use the same covered bins and fill coordinates for the LUT, probe and curve histogram.
int tf2dRasterize(TF2DGeometry shape, const simd_float2 *vertices, int count,
                  int n, TF2DSample *samples) {
    float scale = n - 1;
    simd_float2x2 axes = simd_transpose(shape.inverseRotation);
    simd_float2 radius = (simd_abs(axes.columns[0] * shape.size.x)
                        + simd_abs(axes.columns[1] * shape.size.y) + shape.thickness) * 0.5f;
    simd_float2 low = simd_clamp((shape.center - radius) * scale, 0, scale);
    simd_float2 high = simd_clamp((shape.center + radius) * scale, 0, scale);
    int endX = (int)ceilf(high.x), endY = (int)ceilf(high.y);
    int used = 0;
    for (int y = (int)low.y; y <= endY; ++y) {
        for (int x = (int)low.x; x <= endX; ++x) {
            simd_float2 world = (simd_float2){x, y} / scale;
            simd_float2 p = simd_mul(shape.inverseRotation, world - shape.center) / shape.size + 0.5f;
            float inset = tf2dInset(shape, p, vertices, count);
            if (inset < 0) continue;
            float u = shape.globalFill ? world.x
                : simd_clamp(0.5f + simd_dot(p - 0.5f, shape.fillDirection), 0, 1);
            samples[used++] = (TF2DSample){y * n + x, inset, u};
        }
    }
    return used;
}

void tf2dAccumulate(TF2DPaint paint, const simd_uchar4 *curve, int curveCount,
                    const TF2DSample *samples, int count, TF2DCell *cells) {
    for (int j = 0; j < count; ++j) {
        TF2DSample s = samples[j];
        TF2DCell *cell = &cells[s.index];
        float t = paint.softness > 0 ? fminf(1, s.inset / paint.softness) : 1;
        float weight = paint.opacity * t * t * (3 - 2 * t);
        simd_float3 rgb = paint.color;
        if (curveCount > 0) {
            float pos = s.coordinate * (curveCount - 1);
            int i = (int)pos;
            simd_float4 a = __builtin_convertvector(curve[i], simd_float4);
            simd_float4 b = __builtin_convertvector(curve[i + 1 < curveCount ? i + 1 : i], simd_float4);
            simd_float4 rgba = (a + (b - a) * (pos - i)) / 255;
            rgb = rgba.xyz;
            weight *= rgba.w;
        } else if (paint.gradient) {
            rgb += (paint.endColor - paint.color) * s.coordinate;
        }
        if (paint.subtract) {
            cell->cutout = fmaxf(cell->cutout, weight);
        } else {
            cell->colorSum += simd_make_float4(rgb, 1) * weight;
            cell->opacity = fmaxf(cell->opacity, weight);
        }
    }
}

void tf2dResolve(const TF2DCell *cells, int n, simd_uchar4 *pixels, uint8_t *maxima) {
    for (int i = 0; i < n * n; ++i) {
        TF2DCell cell = cells[i];
        if (cell.colorSum.w <= 0) continue;
        simd_float4 rgba = cell.colorSum / cell.colorSum.w;
        rgba.w = cell.opacity * (1 - cell.cutout);
        rgba = simd_clamp(rgba * 255 + 0.5f, 0, 255);
        pixels[i] = __builtin_convertvector(rgba, simd_uchar4);
        if (pixels[i].w > maxima[i % n]) maxima[i % n] = pixels[i].w;
    }
}

/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of
 Duisburg-Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of
 this software and associated documentation files (the "Software"), to deal in
 the Software without restriction, including without limitation the rights to
 use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
 the Software, and to permit persons to whom the Software is furnished to do so,
 subject to the following conditions:

 The above copyright notice and this permission notice shall be included in all
 copies or substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
 FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
 COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
 IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
 WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */
