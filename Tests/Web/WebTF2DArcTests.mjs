import assert from "node:assert/strict";
import test from "node:test";
import { ArcFinder } from "../../web/src/tf2d-arc-finder.js";
import { inset, localPoint, makePrimitive, TransferFunction2D } from "../../web/src/transfer-function-2d.js";

// Same synthetic ridges as the native TF2DArcTests.
const histogram = value => Float64Array.from({ length: 65536 }, (_, i) => value(i%256, i>>8));
const anchor = x => [x/255, (Math.sqrt(85**2 - (x-112)**2) - 30)/255];
const band = xOK => histogram((x, y) => xOK(x) && Math.abs(Math.hypot(x-112, y+30)-85) <= 2 ? 100 : 0);
const contains = (shape, point) => inset(shape, ...localPoint(shape, ...point)) > 0;
const endpoint = (p, side) => 255*(p.center[0] + (side*p.size[0]*Math.cos(p.rotation) + p.size[1]*Math.sin(p.rotation))/2);
function fit(finder, point) {
  const match = finder.fit(point, 5/255);
  assert.ok(match);
  const arc = { ...makePrimitive("arc"), ...match };
  assert.ok(inset(arc,...localPoint(arc,...point)) > 0.9999);
  return arc;
}

test("Anchor may be on either flank or the apex, even beside a brighter arc", () => {
  const finder = new ArcFinder(histogram((x,y) => {
    const d = Math.hypot(x-112, y+30)-85;
    return Math.abs(d) <= 2 ? 100 : Math.abs(d+25)<7 ? 10000 : 0;
  }));
  for (const x of [54,112,163]) {
    const arc = fit(finder, anchor(x));
    for (const i of [45,80,112,150,178]) assert.ok(contains(arc, anchor(i)));
    assert.ok(!contains(arc,[112/255,30/255]));
    const tf = new TransferFunction2D([arc]);
    const copy = new TransferFunction2D([]);
    copy.loadNative(tf.serializeNative());
    assert.deepEqual(copy.data,tf.data);
  }
});

test("Asymmetric endpoints follow the ridge and stop at gaps", () => {
  for (const [lo,hi] of [[68,128],[68,171],[96,171]]) {
    const arc = fit(new ArcFinder(band(x => x>=lo && x<=hi)),anchor(112));
    assert.ok(Math.abs(endpoint(arc,-1)-lo) < 3);
    assert.ok(Math.abs(endpoint(arc,1)-hi) < 3);
  }
  const arc = fit(new ArcFinder(band(x => x<75 || x>99)),anchor(120));
  assert.ok(Math.abs(endpoint(arc,-1)-100) < 3);
  assert.ok(contains(arc,anchor(188)) && !contains(arc,anchor(60)));
});

test("Histogram mass favors the denser ridge at a crossing", () => {
  for (const sign of [-1,1]) {
    const dense = 128+36*sign, sparse = 128-36*sign;
    const finder = new ArcFinder(histogram((x,y) => {
      const d = Math.abs(Math.hypot(x-dense,y)-85);
      if (d<=9) return d<=2 ? 10000 : 1300;
      return Math.abs(Math.hypot(x-sparse,y)-85)<=2 ? 100 : 0;
    }));
    const arc = fit(finder,[128/255,77/255]);
    assert.ok(contains(arc,[dense/255,85/255]));
    assert.ok(!contains(arc,[sparse/255,85/255]));
  }
});

test("No fit for an empty or flat histogram or a point far from a ridge", () => {
  for (const n of [0,8]) assert.equal(new ArcFinder(histogram(()=>n)).fit([0.5,0.5],0.03),null);
  const finder = new ArcFinder(band(()=>true));
  assert.equal(finder.fit([0.5,0.9],0.03),null);
  assert.equal(finder.fit([0.5,NaN],0.03),null);
  assert.equal(finder.fit(anchor(112),0),null);
});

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
