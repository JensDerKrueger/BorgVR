import { makePrimitive, MAX_PRIMITIVES } from "./transfer-function-2d.js?v=20261214-probe";

const modes = ["eyedropper", "preview", "auto-arc"];
const percent = value => (100 * value).toFixed(1) + "%";
const clamp = (x, min, max) => Math.min(max, Math.max(min, x));

export function installProbe({ ui, renderer, draw, refresh, apply }) {
  const canvas = ui("canvas");
  const size = ui("size");
  let mode = null, point = null, region = null;
  let pinned = false, isolated = false, pendingApply = false;
  let thickness = 5/255, radius = 0.035;
  let worker, running, latest, histogram;
  let pickRevision = 0;

  function display(message = "") {
    ui("readout").textContent = message || (point
      ? percent(point[0]) + " · " + percent(point[1])
      : mode ? ui(mode).title : "");
    ui("apply").disabled = !region || !!latest || renderer.transferFunction?.primitives.length >= MAX_PRIMITIVES;
    ui("size-value").textContent = percent(mode === "auto-arc" ? thickness : radius);
    ui("isolate").setAttribute("aria-pressed", String(isolated));
    draw();
  }

  function clear() {
    pickRevision++;
    pinned = pendingApply = false;
    latest = point = region = null;
    renderer.setTransferPreview(null);
  }

  function stop() {
    if (!mode) return;
    clear();
    mode = null;
    worker?.terminate();
    worker = running = null;
    renderer.canvas.classList.remove("picking-volume");
  }

  function cancel() {
    stop();
    refresh();
  }

  function sync(counts, full, blocked) {
    histogram = counts;
    for (const id of modes) {
      ui(id).disabled = blocked || (id === "auto-arc" && (full || !counts));
      ui(id).setAttribute("aria-pressed", String(mode === id));
    }
    ui("auto-arc").hidden = !counts;
    ui("histogram-row").hidden = !!mode || !counts;
    ui("properties").hidden = !!mode;
    ui("options").hidden = ui("readout").hidden = ui("stop").hidden = !mode;
    ui("apply").hidden = !mode || full;
    ui("isolate").hidden = mode === "eyedropper";
  }

  function activate(id) {
    if (mode === id) return cancel();
    const anchor = point;
    stop();
    mode = id;
    const arc = mode === "auto-arc";
    renderer.canvas.classList.toggle("picking-volume", mode === "eyedropper");
    size.min = arc ? 2/255 : 1/255;
    size.max = arc ? 0.4 : 0.2;
    size.value = arc ? thickness : radius;
    ui("size-label").textContent = arc ? "Thickness" : "Radius";
    ui("apply").title = arc ? "Add arc" : "Add ellipse";
    ui("apply").setAttribute("aria-label", ui("apply").title);
    refresh();
    if (anchor && mode !== "eyedropper") {
      pinned = true;
      preview(anchor);
    } else display();
  }

  function accept() {
    if (!region || latest || ui("apply").disabled) return;
    const shape = region;
    stop();
    apply(shape);
  }

  // At most one fit in progress and one replaceable target. Never apply
  // a result for an old hover location after a click or a channel change.
  function runFit() {
    if (running || !latest) return;
    running = latest;
    const request = { ...running };
    if (!worker) {
      worker = new Worker(new URL("./tf2d-arc-worker.js?v=20261214-probe", import.meta.url), { type: "module" });
      const base = renderer.selectedTransferFunctionChannel * 65536;
      request.counts = histogram.slice(base, base + 65536);
      worker.onerror = event => {
        if (event.currentTarget !== worker) return;
        clear();
        worker.terminate();
        worker = running = null;
        display("Search unavailable");
      };
      worker.onmessage = event => {
        if (event.currentTarget !== worker) return;
        const result = running;
        running = null;
        if (result !== latest) { runFit(); return; }
        latest = null;
        point = result.point;
        region = event.data && { ...makePrimitive("arc"), ...event.data, color: [0,0.9,1] };
        if (pendingApply && region) {
          display();
          accept();
          return;
        }
        if (pendingApply) pinned = false;
        pendingApply = false;
        renderer.setTransferPreview(region, isolated);
        display(region ? "" : "No arc found");
      };
    }
    worker.postMessage(request, request.counts ? [request.counts.buffer] : []);
  }

  function preview(target) {
    if (mode === "auto-arc") {
      latest = { point: target, thickness };
      ui("apply").disabled = true;
      ui("size-value").textContent = percent(thickness);
      runFit();
      return;
    }
    point = target;
    region = { ...makePrimitive("ellipse"), center: point, size: [2*radius, 2*radius], color: [0,0.9,1] };
    if (mode === "preview") renderer.setTransferPreview(region, isolated);
    display();
  }

  for (const id of modes) ui(id).onclick = () => activate(id);
  ui("apply").onclick = accept;
  ui("stop").onclick = cancel;
  ui("isolate").onclick = () => {
    isolated = !isolated;
    if (region) renderer.setTransferPreview(region, isolated);
    display();
  };
  size.oninput = () => {
    if (mode === "auto-arc") thickness = Number(size.value);
    else radius = Number(size.value);
    const target = latest?.point ?? point;
    if (target) preview(target);
    else display();
  };

  function position(event) {
    const rect = canvas.getBoundingClientRect();
    return [clamp((event.clientX - rect.left)/rect.width, 0, 1),
            clamp(1 - (event.clientY - rect.top)/rect.height, 0, 1)];
  }
  canvas.addEventListener("pointermove", e => {
    if (!mode || mode === "eyedropper" || pendingApply || !e.isPrimary) return;
    if (!pinned || (e.buttons & 1)) preview(position(e));
  });
  canvas.addEventListener("pointerdown", e => {
    if (!mode || mode === "eyedropper" || e.button !== 0 || !e.isPrimary) return;
    e.preventDefault();
    pinned = true;
    pendingApply = mode === "auto-arc" && e.pointerType === "mouse";
    if (!pendingApply) canvas.setPointerCapture(e.pointerId);
    preview(position(e));
  });
  canvas.addEventListener("pointerleave", () => {
    if (!mode || pinned || mode === "eyedropper") return;
    clear();
    display();
  });
  canvas.addEventListener("wheel", e => {
    if (!mode || e.ctrlKey) return;
    e.preventDefault();
    size.value = clamp(Number(size.value) - Math.sign(e.deltaY)/255, Number(size.min), Number(size.max));
    size.oninput();
  }, { passive: false });
  window.addEventListener("keydown", e => {
    if (mode && e.key === "Escape") { e.preventDefault(); cancel(); }
  });

  // Capture before the renderer starts its rotation gesture. Results from a
  // previous pick, channel or dataset must not override a more recent one.
  renderer.canvas.addEventListener("pointerdown", async e => {
    if (mode !== "eyedropper" || e.button !== 0) return;
    e.preventDefault();
    e.stopImmediatePropagation();
    if (!e.isPrimary) return;
    clear();
    display("Sampling...");
    const revision = pickRevision;
    const box = renderer.canvas.getBoundingClientRect();
    try {
      const hit = await renderer.pickTransferPoint((e.clientX-box.left)/box.width, (e.clientY-box.top)/box.height);
      if (revision !== pickRevision) return;
      if (hit) preview(hit);
      else display("No volume hit");
    } catch {
      if (revision === pickRevision) display("Sample unavailable");
    }
  }, true);

  return { sync, stop, cancel, get active() { return !!mode; }, get point() { return point; },
    get region() { return region; } };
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
