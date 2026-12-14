import { MAX_ANGLE, MAX_PRIMITIVES, makePrimitive, sampleCurve, localPoint, inset } from "./transfer-function-2d.js?v=20261214-probe";
import { installProbe } from "./tf2d-probe.js?v=20261214-probe";

const clamp = (x, lo = 0, hi = 1) => Math.min(hi, Math.max(lo, x));
const srgb = x => Math.round(255 * clamp(x <= 0.0031308 ? 12.92*x : 1.055*x**(1/2.4) - 0.055));
const linear = x => x <= 0.04045 ? x/12.92 : ((x+0.055)/1.055)**2.4;
const colorTable = Uint8Array.from({ length: 256 }, (_, i) => srgb(i/255));
const corners = [[0,0], [1,0], [1,1], [0,1]];
const handles = p => p.shape === "polygon" ? p.vertices : p.shape === "arc" ? [[0,0], [0.5,1], [1,0]] : corners;

function world(p, [x, y]) {
  const c = Math.cos(p.rotation), s = Math.sin(p.rotation);
  x = (x - 0.5) * p.size[0]; y = (y - 0.5) * p.size[1];
  return [p.center[0] + x*c - y*s, p.center[1] + x*s + y*c];
}

function contour(p) {
  if (p.shape === "rectangle") return corners;
  if (p.shape === "polygon") return p.vertices;
  if (p.shape === "ellipse") return Array.from({length: 96}, (_, i) =>
    [0.5 + 0.5*Math.cos(i*Math.PI/48), 0.5 + 0.5*Math.sin(i*Math.PI/48)]);
  const [w, h] = p.size, half = w/2, brush = p.thickness/2;
  const r = (half*half+h*h)/(2*h), angle = 2*Math.atan2(h,half);
  const points = [];
  function arc(x,y,radius,start,end,steps) {
    for (let i=0; i<=steps; i++) {
      const t = start+(end-start)*i/steps;
      points.push([(x+radius*Math.sin(t))/w, (y+radius*Math.cos(t))/h]);
    }
  }
  arc(half,h-r,r+brush,-angle,angle,96);
  arc(w,0,brush,angle,angle+Math.PI,20);
  arc(half,h-r,r-brush,angle,-angle,96);
  arc(0,0,brush,Math.PI-angle,2*Math.PI-angle,20);
  return points;
}

function resize(p, start, index, point) {
  const local = localPoint(start, ...point);
  if (p.shape === "polygon") {
    const vertices = start.vertices.with(index, local);
    const low = [0,1].map(i => Math.min(...vertices.map(v => v[i])));
    const extent = low.map((a,i) => Math.max(...vertices.map(v => v[i])) - a);
    const size = extent.map((v,i) => v * start.size[i]);
    if (size.some(v => v < 0.004 || v > 4)) return;
    p.center = world(start, low.map((v,i) => v + extent[i]/2)).map(v => clamp(v,-2,3));
    p.size = size;
    p.vertices = vertices.map(v => v.map((x,i) => clamp((x-low[i])/extent[i])));
    return;
  }
  const corner = handles(start)[index];
  const direction = corner.map(v => v*2-1);
  if (p.shape === "arc" && index !== 1) direction[1] = 0;
  const size = start.size.map((w,i) => clamp(w * (1 + direction[i]*(local[i]-corner[i])), 0.004, 4));
  if (p.shape === "arc") {
    if (index === 1) size[1] = Math.min(size[1],size[0]/2);
    else size[0] = Math.max(size[0],2*size[1]);
    if (maxThickness(size) < 2/255) return;
    p.thickness = Math.min(start.thickness, maxThickness(size));
  }
  p.center = world(start, size.map((v,i) => 0.5 + direction[i]*(v/start.size[i]-1)/2)).map(v => clamp(v,-2,3));
  p.size = size;
}

function maxThickness([w,h]) {
  return Math.min(0.4,(w*w/4+h*h)/h - 0.00001);
}

export function installTF2DEditor({ renderer, commit, loadHistogram, report }) {
  const ui = id => document.getElementById("tf2d-" + id);
  const canvas = ui("canvas");
  const ctx = canvas.getContext("2d");
  const bitmap = document.createElement("canvas");
  bitmap.width = bitmap.height = 256;
  const pixels = bitmap.getContext("2d");
  const image = pixels.createImageData(256,256);
  const histories = new WeakMap();
  let tf, state, dataset, histogram, drag, polygon, before;
  const probe = installProbe({ ui, renderer, draw, refresh,
    apply: shape => change([...tf.primitives,shape],tf.primitives.length)
  });
  const selected = () => tf.primitives[state.index];
  const snapshot = () => ({ shapes: tf.primitives, index: state.index });
  function remember(old) {
    state.undo.push(old);
    if (state.undo.length > 100) state.undo.shift();
    state.redo.length = 0;
  }

  function publish(shapes, index) {
    state.index = index;
    state.shapes = shapes;
    tf.setPrimitives(shapes);
    renderer.finishTransferFunctionEdit();
    refresh();
  }

  function change(shapes, index) {
    remember(snapshot());
    publish(shapes, index);
    commit();
  }

  function edit(modify) {
    const p = { ...selected() };
    modify(p);
    publish(tf.primitives.with(state.index, p), state.index);
  }

  function restore(from, to) {
    const step = from.pop();
    if (!step) return;
    to.push(snapshot());
    publish(step.shapes, step.index);
    commit();
  }

  function finish() {
    drag = null;
    if (!before) return;
    if (before.shapes !== tf.primitives) {
      remember(before);
      commit();
    }
    before = null;
    refresh();
  }

  function sync(manifest) {
    const current = renderer.is2D && !renderer.colorMode ? renderer.transferFunction : null;
    if (dataset !== manifest) {
      probe.stop();
      dataset = current ? manifest : null;
      histogram = null;
      if (dataset?.hasHistogram) {
        loadHistogram(manifest).then(data => {
          if (dataset !== manifest) return;
          histogram = data;
          if (tf) refresh();
        }).catch(error => {
          if (dataset === manifest) report("Histogram unavailable: " + error.message);
        });
      }
    }
    if (tf !== current || current?.primitives !== state?.shapes) {
      probe.stop();
      tf = current;
      drag = polygon = before = null;
      if (!tf) { state = null; return; }
      state = histories.get(tf);
      if (state?.shapes !== tf.primitives) {
        state = { shapes: tf.primitives, index: tf.primitives.length-1, undo: [], redo: [] };
        histories.set(tf,state);
      }
    }
    if (tf) refresh();
  }

  function refresh() {
    if (!tf) return;
    const p = selected();
    ui("selection").replaceChildren(...tf.primitives.map((shape,i) =>
      new Option(`${i+1} · ${shape.shape}${shape.visible ? "" : " (hidden)"}`, String(i))));
    ui("selection").selectedIndex = state.index;
    ui("inspector").hidden = !p;
    const full = tf.primitives.length >= MAX_PRIMITIVES;
    for (const id of ["rectangle","ellipse","arc","polygon"]) ui(id).disabled = full || !!polygon || probe.active;
    ui("undo").disabled = !!polygon || !state.undo.length;
    ui("redo").disabled = !!polygon || !state.redo.length;
    ui("delete").disabled = !p || probe.active;
    ui("duplicate").disabled = !p || full || probe.active;
    ui("duplicate").hidden = ui("delete").hidden = !!polygon;
    ui("cancel").hidden = ui("accept").hidden = !polygon;
    ui("accept").disabled = !(polygon?.length >= 3);
    ui("polygon").setAttribute("aria-pressed", String(!!polygon));
    probe.sync(histogram, full, !!polygon);
    for (const key of ["visible", "subtract"]) {
      ui(key).disabled = !p;
      ui(key).checked = !!p?.[key];
    }
    if (p) {
      ui("fill").value = p.curve ? "curve" : p.gradient ? "linear" : "solid";
      ui("color").hidden = !!p.curve;
      ui("endColor").hidden = !p.gradient;
      ui("global-row").hidden = !p.curve;
      ui("global").checked = p.curve?.mapping === "global";
      for (const key of ["color","endColor"]) {
        ui(key).value = "#" + p[key].map(v => srgb(v).toString(16).padStart(2,"0")).join("");
      }
      ui("gradientAngle").parentElement.hidden = !p.gradient && p.curve?.mapping !== "local";
      ui("thickness").parentElement.hidden = p.shape !== "arc";
      if (p.shape === "arc") ui("thickness").max = maxThickness(p.size);
      for (const key of ["opacity","softness","thickness","rotation","gradientAngle"]) {
        if (p[key] == null) continue;
        const value = key === "rotation" || key === "gradientAngle" ? p[key]*180/Math.PI : p[key];
        ui(key).value = value;
        ui(key).title = String(ui(key).value);
      }
    }
    draw();
  }

  function draw() {
    if (!tf || !canvas.clientWidth) return;
    const width = canvas.clientWidth, height = canvas.clientHeight, scale = window.devicePixelRatio || 1;
    canvas.width = Math.round(width*scale);
    canvas.height = Math.round(height*scale);
    ctx.scale(scale,scale);
    const base = renderer.selectedTransferFunctionChannel * 65536;
    const counts = histogram?.subarray(base,base+65536);
    let peak = 0;
    if (counts) for (const v of counts) peak = Math.max(peak,v);
    const factor = peak ? Number(ui("intensity").value) * 239 / Math.log1p(peak) : 0;
    for (let i=0; i<65536; i++) {
      const offset = (i ^ 0xff00)*4;
      const bg = 16 + (factor ? Math.log1p(counts[i])*factor : 0);
      const alpha = tf.data[i*4+3]/255*0.84;
      for (let c=0; c<3; c++) image.data[offset+c] = bg*(1-alpha) + colorTable[tf.data[i*4+c]]*alpha;
      image.data[offset+3] = 255;
    }
    pixels.putImageData(image,0,0);
    ctx.drawImage(bitmap,0,0,width,height);
    const screen = ([x,y]) => [x*width,(1-y)*height];
    ctx.strokeStyle = "rgba(255,255,255,0.13)";
    ctx.beginPath();
    for (let i=1; i<8; i++) {
      ctx.moveTo(i*width/8,0); ctx.lineTo(i*width/8,height);
      ctx.moveTo(0,i*height/8); ctx.lineTo(width,i*height/8);
    }
    ctx.stroke();
    function line(points, color, closed) {
      ctx.beginPath();
      for (const point of points) ctx.lineTo(...screen(point));
      if (closed) ctx.closePath();
      ctx.strokeStyle = "#000a"; ctx.lineWidth = 3; ctx.stroke();
      ctx.strokeStyle = color; ctx.lineWidth = 1.4; ctx.stroke();
    }
    function handle(point) {
      ctx.beginPath();
      ctx.arc(...screen(point),4,0,Math.PI*2);
      ctx.fillStyle = "white"; ctx.fill();
      ctx.strokeStyle = "#171b20"; ctx.stroke();
    }
    for (const p of tf.primitives) {
      if (!p.visible) continue;
      ctx.setLineDash(p.subtract ? [5,3] : []);
      line(contour(p).map(v => world(p,v)),p.subtract ? "#ff974d" : p === selected() ? "#fff" : "#ffffff88",true);
    }
    ctx.setLineDash([]);
    if (probe.active) {
      const shape = probe.region;
      if (shape) line(contour(shape).map(v => world(shape,v)), "#37d3f0", true);
      if (probe.point) {
        const [x,y] = probe.point;
        if (shape?.shape === "arc") {
          const circle = {center:[x,y],size:[shape.thickness,shape.thickness],rotation:0,shape:"ellipse"};
          line(contour(circle).map(v => world(circle,v)), "#fff", true);
        }
        line([[x-8/width,y],[x+8/width,y]], "#fff", false);
        line([[x,y-8/height],[x,y+8/height]], "#fff", false);
      }
    } else if (polygon) {
      line(polygon,"#37d3f0",false);
      polygon.forEach(handle);
    } else if (selected()?.visible) {
      handles(selected()).forEach(v => handle(world(selected(),v)));
    }
  }

  const point = e => {
    const rect = canvas.getBoundingClientRect();
    return [(e.clientX-rect.left)/rect.width,1-(e.clientY-rect.top)/rect.height];
  };
  canvas.addEventListener("pointerdown", e => {
    if (!tf || drag || probe.active || e.button !== 0) return;
    e.preventDefault();
    canvas.focus({preventScroll:true});
    const start = point(e);
    const near = v => Math.hypot((start[0]-v[0])*canvas.clientWidth,(start[1]-v[1])*canvas.clientHeight) < 11;
    if (polygon) {
      if (polygon.length >= 3 && near(polygon[0])) { finishPolygon(); return; }
      if (polygon.length < 64) polygon.push(start);
      refresh();
      return;
    }
    const p = selected();
    const handle = p?.visible ? handles(p).findIndex(v => near(world(p,v))) : -1;
    const hit = shape => shape?.visible && inset(shape,...localPoint(shape,...start)) >= 0;
    if (handle < 0 && !hit(p)) {
      const index = tf.primitives.findLastIndex(hit);
      if (index < 0) return;
      state.index = index;
      refresh();
    }
    drag = { start, handle, shape:selected(), id:e.pointerId };
    before = snapshot();
    canvas.setPointerCapture(e.pointerId);
  });
  canvas.addEventListener("pointermove", e => {
    if (e.pointerId !== drag?.id) return;
    const now = point(e);
    edit(p => {
      if (drag.handle >= 0) resize(p,drag.shape,drag.handle,now);
      else p.center = drag.shape.center.map((v,i) => clamp(v+now[i]-drag.start[i]));
    });
  });
  canvas.addEventListener("lostpointercapture", e => { if (drag?.id === e.pointerId) finish(); });
  function finishPolygon() {
    if (!polygon || polygon.length < 3) return;
    const low = [0,1].map(i => Math.min(...polygon.map(v => v[i])));
    const size = low.map((a,i) => Math.max(...polygon.map(v => v[i])) - a);
    if (size.some(v => v < 0.004)) return;
    const p = makePrimitive("polygon");
    p.center = low.map((v,i) => v+size[i]/2);
    p.size = size;
    p.vertices = polygon.map(v => v.map((x,i) => (x-low[i])/size[i]));
    polygon = null;
    change([...tf.primitives,p], tf.primitives.length);
  }
  ui("polygon").onclick = () => { polygon = []; refresh(); };
  ui("accept").onclick = finishPolygon;
  ui("cancel").onclick = () => { polygon = null; refresh(); };
  ui("undo").onclick = () => { probe.stop(); restore(state.undo,state.redo); };
  ui("redo").onclick = () => { probe.stop(); restore(state.redo,state.undo); };
  canvas.addEventListener("keydown", e => {
    if (e.key === "Escape" && polygon) ui("cancel").click();
    if (e.key === "Enter") finishPolygon();
    if (e.key === "Delete" || e.key === "Backspace") ui("delete").click();
    if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "z") {
      e.preventDefault();
      ui(e.shiftKey ? "redo" : "undo").click();
    }
  });
  for (const shape of ["rectangle","ellipse","arc"]) {
    ui(shape).onclick = () => change([...tf.primitives, makePrimitive(shape)],tf.primitives.length);
  }
  ui("duplicate").onclick = () => {
    const p = selected();
    change([...tf.primitives, {...p,id:crypto.randomUUID(),center:p.center.map(v=>clamp(v+0.04))}],tf.primitives.length);
  };
  ui("delete").onclick = () => change(tf.primitives.filter((_,i) => i !== state.index),
    Math.min(state.index, tf.primitives.length-2));
  ui("selection").onchange = e => { state.index = e.target.selectedIndex; refresh(); };
  ui("intensity").oninput = draw;
  function copyCurve(p) {
    p.curve = { mapping:"global", samples: sampleCurve(renderer.transferFunctions1D[renderer.selectedTransferFunctionChannel].data) };
    p.gradient = false;
  }
  ui("copy").onclick = () => { before = snapshot(); edit(copyCurve); finish(); };
  for (const key of ["opacity","softness","rotation","gradientAngle","thickness","color","endColor",
                     "visible","subtract","fill","global"]) {
    const input = ui(key);
    input.addEventListener("input", () => {
      before ??= snapshot();
      edit(p => {
        switch (key) {
          case "color": case "endColor":
            p[key] = input.value.slice(1).match(/../g).map(s => linear(parseInt(s,16)/255));
            break;
          case "subtract": case "visible": p[key] = input.checked; break;
          case "rotation": case "gradientAngle": p[key] = clamp(Number(input.value)*Math.PI/180,-MAX_ANGLE,MAX_ANGLE); break;
          case "fill":
            if (input.value === "curve") copyCurve(p);
            else { delete p.curve; p.gradient = input.value === "linear"; }
            break;
          case "global": p.curve = {...p.curve,mapping:input.checked ? "global" : "local"}; break;
          default: p[key] = Number(input.value);
        }
      });
    });
    input.addEventListener("change",finish);
  }
  new ResizeObserver(draw).observe(canvas);
  return {sync, cancelProbe: probe.cancel};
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
