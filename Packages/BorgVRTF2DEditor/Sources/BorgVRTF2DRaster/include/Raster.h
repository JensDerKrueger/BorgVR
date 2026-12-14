#pragma once

#include <simd/simd.h>
#include <stdbool.h>

typedef enum {
    TF2DRectangle, TF2DEllipse, TF2DPolygon, TF2DArcBand
} TF2DShapeKind;

typedef struct {
    TF2DShapeKind kind;
    simd_float2 center, size;
    simd_float2x2 inverseRotation;
    float thickness;
    simd_float2 fillDirection;
    bool globalFill;
} TF2DGeometry;

typedef struct {
    simd_float3 color, endColor;
    float softness, opacity;
    bool gradient, subtract;
} TF2DPaint;

typedef struct {
    int index;
    float inset, coordinate;
} TF2DSample;

typedef struct {
    simd_float4 colorSum;
    float opacity, cutout;
} TF2DCell;

float tf2dArcInset(simd_float2 p, simd_float2 size, float thickness);
float tf2dInset(TF2DGeometry shape, simd_float2 p, const simd_float2 *vertices, int count);

// All indices refer to the same n-by-n grid, x varying fastest. The caller
// provides space for n*n samples/cells/pixels and n column maxima.
int tf2dRasterize(TF2DGeometry shape, const simd_float2 *vertices, int count,
                  int n, TF2DSample *samples);
void tf2dAccumulate(TF2DPaint paint, const simd_uchar4 *curve, int curveCount,
                    const TF2DSample *samples, int count, TF2DCell *cells);
void tf2dResolve(const TF2DCell *cells, int n, simd_uchar4 *pixels, uint8_t *maxima);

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
