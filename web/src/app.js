import { CoordinateCubeRenderer } from "./cube-renderer.js?v=20261214-probe";
import { installTF2DEditor } from "./tf2d-editor.js?v=20261214-probe";
import { MAX_TF2D_BYTES, decodeHistogram } from "./transfer-function-2d.js?v=20261214-probe";
import { renderDatasetProvenance } from "./dataset-provenance.js?v=20261101";
import { decodeAppleLZ4, encodeLZ4Block } from "./lz4.js?v=20260911-urltf";
import {
  MAX_MARKER_FILE_BYTES,
  MAX_MESH_FILE_BYTES,
  MAX_MEASUREMENT_FILE_BYTES,
  MAX_TRANSFER_FUNCTION_ENTRIES,
  MAX_TRANSFER_FUNCTION_FILE_BYTES,
} from "./format-constants.js?v=20261005-annotations";
import {
  parseMarkerFile,
  parseMeasurementFile,
  parseMeshFile
} from "./annotation-formats.js?v=20261005-annotations";
import {
  buildMeasurementGeometry,
  formatMeasurementValue
} from "./measurement-geometry.js?v=20261005-annotations";
import { transferFunctionRGBAData } from "./transfer-function.js?v=20261101-filter-footprint";
import { installLightingEditor } from "./lighting-editor.js?v=20260928-lighting";

const catalogStatus = document.querySelector("#catalog-status");
const datasetPanel = document.querySelector(".dataset-panel");
const datasetPanelToggle = document.querySelector("#dataset-panel-toggle");
const datasetList = document.querySelector("#dataset-list");
const datasetSort = document.querySelector("#dataset-sort");
const datasetSortDirection = document.querySelector("#dataset-sort-direction");
const canvas = document.querySelector("#render-canvas");
const viewerEmpty = document.querySelector("#viewer-empty");
const infoButton = document.querySelector("#info-button");
const statusButton = document.querySelector("#status-button");
const datasetExportButton = document.querySelector("#dataset-export");
const datasetExportStatus = document.querySelector("#dataset-export-status");
const datasetExportDialog = document.querySelector("#dataset-export-dialog");
const datasetExportLevel = document.querySelector("#dataset-export-level");
const datasetInfo = document.querySelector("#dataset-info");
const statusLine = document.querySelector("#status-line");
const renderControls = document.querySelector("#render-controls");
const controlsCollapseButton = document.querySelector("#controls-collapse-button");
const persistentUIPanels = Array.from(document.querySelectorAll("[data-ui-panel]"));
const renderModeButtons = Array.from(document.querySelectorAll("[data-render-mode]"));
const editorPanels = Array.from(document.querySelectorAll("[data-editor-mode]"));
const transferEditorCanvas = document.querySelector("#tf-editor-canvas");
const tfDataChannelRow = document.querySelector("#tf-data-channel-row");
const tfDataChannel = document.querySelector("#tf-data-channel");
const tfChannelButtons = Array.from(document.querySelectorAll("[data-tf-channel]"));
const tfSave = document.querySelector("#tf-save");
const tfExportCSV = document.querySelector("#tf-export-csv");
const tfLoad = document.querySelector("#tf-load");
const tfLoadInput = document.querySelector("#tf-load-input");
const tfCatalogSelect = document.querySelector("#tf-catalog-select");
const tfReset = document.querySelector("#tf-reset");
const isoValue = document.querySelector("#iso-value");
const clipInputs = Array.from(document.querySelectorAll("[data-clip-axis]"));
const clipReset = document.querySelector("#clip-reset");
const markerCatalogSelect = document.querySelector("#marker-catalog-select");
const markerLoad = document.querySelector("#marker-load");
const markerLoadInput = document.querySelector("#marker-load-input");
const markerClear = document.querySelector("#marker-clear");
const markerCount = document.querySelector("#marker-count");
const meshLoad = document.querySelector("#mesh-load");
const meshLoadInput = document.querySelector("#mesh-load-input");
const measurementCatalogSelect = document.querySelector("#measurement-catalog-select");
const measurementLoad = document.querySelector("#measurement-load");
const measurementLoadInput = document.querySelector("#measurement-load-input");
const measurementClear = document.querySelector("#measurement-clear");
const measurementList = document.querySelector("#measurement-list");
const measurementLabelOverlay = document.querySelector("#measurement-label-overlay");
const persistentBrickCacheControls = Array.from(document.querySelectorAll("[data-persistent-brick-cache]"));
const renderOptimizationControls = Array.from(document.querySelectorAll("[data-render-optimization]"));
const persistentBrickCacheInfoButton = document.querySelector("#persistent-brick-cache-info-button");
const persistentBrickCacheInfo = document.querySelector("#persistent-brick-cache-info");
const clearBrickCache = document.querySelector("#clear-brick-cache");
const brickCacheStats = document.querySelector("#brick-cache-stats");
const lightingDirectionCanvas = document.querySelector("#lighting-direction");
const ambientLightColor = document.querySelector("#ambient-light-color");
const diffuseLightColor = document.querySelector("#diffuse-light-color");
const specularLightColor = document.querySelector("#specular-light-color");
const lightingReset = document.querySelector("#lighting-reset");
const MINIMUM_TRANSFER_SMOOTH_WIDTH = 0.02;
const MAXIMUM_TRANSFER_SMOOTH_WIDTH = 1.0;
const TRANSFER_FUNCTION_URL_PARAMETER = "TF";
const RENDER_MODE_URL_PARAMETER = "mode";
const ISO_VALUE_URL_PARAMETER = "iso";
const PERSISTENT_BRICK_CACHE_SETTING = "borgvr.persistentBrickCache";
const RENDER_CONTROLS_COLLAPSED_SETTING = "borgvr.renderControlsCollapsed";
const DATASET_PANEL_COLLAPSED_SETTING = "borgvr.datasetPanelCollapsed";
const OPEN_UI_PANELS_SETTING = "borgvr.openUIPanels";
const VALID_RENDER_MODES = new Set(["tf", "tf-lighting", "tf2d", "tf2d-lighting", "iso"]);
const MAX_TRANSFER_FUNCTION_URL_BYTES = MAX_TRANSFER_FUNCTION_FILE_BYTES;

let renderer = null;
let editor2D;
let datasetCatalog = [];
let currentManifest = null;
let datasetExportWorker = null;
let datasetExportStatusTimeout = null;
let transferFunctionCatalog = [];
let transferFunctionCatalogBuffers = new Map();
let markerFileCatalog = [];
let markerFileCatalogBuffers = new Map();
let measurementFileCatalog = [];
let measurementFileCatalogBuffers = new Map();
let meshCatalog = [];
let meshCatalogBuffers = new Map();
let meshAssets = new Map();
let currentMarkers = [];
let currentMeshInstances = [];
let currentMeasurements = [];
const measurementLabels = new Map();
let rendererStatus = "Initializing WebGPU...";
let statusVisible = false;
let controlsCollapsed = false;
let datasetPanelCollapsed = false;
let currentRenderMode = "tf";
let lastTransferPaintPoint = null;
let transferPointerMode = null;
let rendererReadyPromise = null;
let profilingEnabled = false;
let persistentBrickCacheEnabled = true;

main().catch((error) => {
  setStatus(error.message ?? String(error));
});

async function main() {
  profilingEnabled = profilingRequested();
  persistentBrickCacheEnabled = loadPersistentBrickCacheSetting();
  setPersistentBrickCacheControls(persistentBrickCacheEnabled);
  controlsCollapsed = loadRenderControlsCollapsedSetting();
  datasetPanelCollapsed = loadDatasetPanelCollapsedSetting();
  restoreOpenUIPanels();
  renderer = new CoordinateCubeRenderer(canvas);
  editor2D = installTF2DEditor({ renderer, commit: updateURLState, report: setStatus,
    loadHistogram: async manifest => {
      const response = await fetch(new URL("histogram.bin", manifest.baseURL));
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const channels = manifest.volume.componentCount;
      const buffer = await responseArrayBufferWithLimit(response, channels * 256 * 256 * 8 + 17, "histogram");
      return decodeHistogram(buffer, channels);
    }
  });
  const renderOptimizations = {};
  for (const control of renderOptimizationControls) {
    const name = control.dataset.renderOptimization;
    control.checked = localStorage.getItem(`borgvr.${name}`) !== "0";
    renderOptimizations[name] = control.checked;
  }
  renderer.setRenderOptimizations(renderOptimizations);
  renderer.setMeasurementLabelLayoutCallback(updateMeasurementLabels);
  installLightingEditor({
    canvas: lightingDirectionCanvas,
    ambientInput: ambientLightColor,
    diffuseInput: diffuseLightColor,
    specularInput: specularLightColor,
    resetButton: lightingReset,
    onChange: (lighting) => renderer?.setLighting(lighting)
  });
  window.borgvrProfileSnapshot = () => renderer?.profileSnapshot();
  window.borgvrProfileSummary = () => renderer?.profileSummaryText();
  renderer.setProfiling(profilingEnabled);
  renderer.setStatusReporting(statusVisible);
  renderer.setPersistentBrickCacheEnabled(persistentBrickCacheEnabled);
  rendererReadyPromise = renderer.initialize((message) => {
    setStatus(message);
  }).then(() => {
    drawTransferFunctionEditor();
  });
  rendererReadyPromise.catch((error) => {
    setStatus(error.message ?? String(error));
  });

  infoButton.addEventListener("click", () => {
    datasetInfo.hidden = !datasetInfo.hidden;
    infoButton.setAttribute("aria-label", datasetInfo.hidden ? "Show dataset information" : "Hide dataset information");
  });
  datasetExportButton.addEventListener("click", toggleDatasetExport);
  document.querySelector("#dataset-export-dismiss").addEventListener("click", () => datasetExportDialog.close());
  document.querySelector("#dataset-export-form").addEventListener("submit", (event) => {
    event.preventDefault();
    const level = Number(datasetExportLevel.value);
    datasetExportDialog.close();
    startDatasetExport(currentManifest, level);
  });

  statusButton.addEventListener("click", () => {
    statusVisible = !statusVisible;
    renderer?.setStatusReporting(statusVisible);
    statusLine.hidden = !statusVisible;
    statusButton.classList.toggle("active", statusVisible);
    statusButton.setAttribute("aria-label", statusVisible ? "Hide renderer status" : "Show renderer status");
    if (statusVisible) {
      statusLine.textContent = rendererStatus;
    }
  });

  installRenderControls();
  installDatasetPanelControls();
  datasetSort.addEventListener("change", sortDatasetList);
  datasetSortDirection.addEventListener("change", sortDatasetList);
  setControlsCollapsed(controlsCollapsed, { persist: false });
  setDatasetPanelCollapsed(datasetPanelCollapsed, { persist: false });
  window.addEventListener("resize", drawTransferFunctionEditor);
  if (profilingEnabled) {
    showStatusLine();
    setInterval(reportProfile, 2000);
  }
  setInterval(updateBrickCacheStats, 1000);

  const catalog = await fetchJSON("./web-data/datasets.json", "catalog");
  await loadTransferFunctionCatalog();
  await loadMarkerFileCatalog();
  await loadMeasurementFileCatalog();
  await loadMeshCatalog();
  catalogStatus.textContent = `${catalog.datasets.length} datasets available`;
  if (rendererStatus === "Initializing WebGPU...") {
    setStatus(`${catalog.datasets.length} datasets available`);
  }
  datasetCatalog = catalog.datasets;
  sortDatasetList();
  await openDatasetFromURL(catalog.datasets);
}

async function loadMeshCatalog() {
  try {
    const catalog = await fetchJSON("./web-data/meshes.json", "objects");
    meshCatalog = Array.isArray(catalog.meshes)
      ? catalog.meshes.filter((entry) => entry?.id && entry?.url && isUUID(entry.id))
      : [];
  } catch {
    meshCatalog = [];
  }
  meshCatalogBuffers = new Map();
  meshAssets = new Map();
}

async function loadMarkerFileCatalog() {
  try {
    const catalog = await fetchJSON("./web-data/marker-files.json", "marker files");
    markerFileCatalog = Array.isArray(catalog.markerFiles)
      ? catalog.markerFiles.filter(validMarkerCatalogEntry)
      : [];
  } catch {
    markerFileCatalog = [];
  }
  markerFileCatalogBuffers = new Map();
  updateMarkerCatalogOptions();
}

function validMarkerCatalogEntry(entry) {
  return Boolean(entry?.id && entry?.url && isUUID(entry?.datasetID));
}

function updateMarkerCatalogOptions() {
  if (!markerCatalogSelect) {
    return;
  }
  const currentDatasetID = currentManifest?.id?.toLowerCase() ?? "";
  const sortedEntries = [...markerFileCatalog].sort((left, right) => {
    const leftMatches = left.datasetID.toLowerCase() === currentDatasetID;
    const rightMatches = right.datasetID.toLowerCase() === currentDatasetID;
    if (leftMatches !== rightMatches) {
      return leftMatches ? -1 : 1;
    }
    return displayMarkerFileName(left).localeCompare(displayMarkerFileName(right), undefined, { sensitivity: "base" });
  });
  const options = [new Option(sortedEntries.length ? "Server Object Files" : "No object files", "")];
  options[0].selected = true;
  for (const entry of sortedEntries) {
    const matches = entry.datasetID.toLowerCase() === currentDatasetID;
    const label = matches
      ? `${displayMarkerFileName(entry)} (this dataset)`
      : displayMarkerFileName(entry);
    options.push(new Option(label, entry.id));
  }
  markerCatalogSelect.replaceChildren(...options);
  markerCatalogSelect.disabled = sortedEntries.length === 0;
}

function displayMarkerFileName(entry) {
  return entry.description?.trim() || entry.id;
}

async function loadMeasurementFileCatalog() {
  try {
    const catalog = await fetchJSON("./web-data/measurement-files.json", "measurement files");
    measurementFileCatalog = Array.isArray(catalog.measurementFiles)
      ? catalog.measurementFiles.filter(validMeasurementCatalogEntry)
      : [];
  } catch {
    measurementFileCatalog = [];
  }
  measurementFileCatalogBuffers = new Map();
  updateMeasurementCatalogOptions();
}

function validMeasurementCatalogEntry(entry) {
  return Boolean(entry?.id && entry?.url && isUUID(entry?.datasetID));
}

function updateMeasurementCatalogOptions() {
  if (!measurementCatalogSelect) {
    return;
  }
  const currentDatasetID = currentManifest?.id?.toLowerCase() ?? "";
  const sortedEntries = [...measurementFileCatalog].sort((left, right) => {
    const leftMatches = left.datasetID.toLowerCase() === currentDatasetID;
    const rightMatches = right.datasetID.toLowerCase() === currentDatasetID;
    if (leftMatches !== rightMatches) {
      return leftMatches ? -1 : 1;
    }
    return displayMeasurementFileName(left).localeCompare(
      displayMeasurementFileName(right),
      undefined,
      { sensitivity: "base" }
    );
  });
  const options = [new Option(
    sortedEntries.length ? "Server Measurement Files" : "No measurement files",
    ""
  )];
  options[0].selected = true;
  for (const entry of sortedEntries) {
    const matches = entry.datasetID.toLowerCase() === currentDatasetID;
    const label = matches
      ? `${displayMeasurementFileName(entry)} (this dataset)`
      : displayMeasurementFileName(entry);
    options.push(new Option(label, entry.id));
  }
  measurementCatalogSelect.replaceChildren(...options);
  measurementCatalogSelect.disabled = sortedEntries.length === 0;
}

function displayMeasurementFileName(entry) {
  return entry.description?.trim() || entry.id;
}

async function loadTransferFunctionCatalog() {
  try {
    const catalog = await fetchJSON("./web-data/transfer-functions.json", "transfer functions");
    transferFunctionCatalog = groupTransferFunctionCatalog(
      Array.isArray(catalog.transferFunctions) ? catalog.transferFunctions : []
    );
  } catch {
    transferFunctionCatalog = [];
  }
  transferFunctionCatalogBuffers = new Map();

  const options = [
    new Option("Server Presets", ""),
    ...transferFunctionCatalog.map((entry) => new Option(displayTransferFunctionName(entry), entry.id)),
  ];
  options[0].disabled = true;
  options[0].selected = true;
  tfCatalogSelect.replaceChildren(...options);
  tfCatalogSelect.hidden = renderer?.is2D || transferFunctionCatalog.length === 0;
}

async function loadCatalogTransferFunction(id) {
  if (!id) {
    return;
  }

  const entry = transferFunctionCatalog.find((candidate) => candidate.id === id);
  if (!entry) {
    setStatus("Transfer function not found.");
    return;
  }

  try {
    const data = await fetchCatalogTransferFunction(entry);
    if (renderer.is2D) return;
    renderer.loadTransferFunction(data);
    drawTransferFunctionEditor();
    updateTransferFunctionURL();
    tfCatalogSelect.value = id;
    setStatus(`Transfer function loaded: ${displayTransferFunctionName(entry)}`);
  } catch (error) {
    setStatus(`Transfer function load failed: ${error.message ?? String(error)}`);
  }
}

function displayTransferFunctionName(entry) {
  if (entry.displayName) {
    return entry.displayName;
  }
  return entry.description?.trim() || entry.id;
}

function groupTransferFunctionCatalog(entries) {
  const groups = new Map();
  for (const entry of entries) {
    if (!entry?.id) {
      continue;
    }

    const name = displayTransferFunctionName(entry);
    let group = groups.get(entry.id);
    if (!group) {
      group = {
        ...entry,
        displayNames: [],
      };
      groups.set(entry.id, group);
    }
    if (!group.displayNames.includes(name)) {
      group.displayNames.push(name);
    }
  }

  return Array.from(groups.values()).map((group) => ({
    ...group,
    displayName: group.displayNames.join(" / "),
  }));
}

function sortDatasetList() {
  const direction = datasetSortDirection.value === "descending" ? -1 : 1;
  const sortBy = datasetSort.value;
  const names = new Intl.Collator(undefined, { sensitivity: "base", numeric: true });
  const sorted = [...datasetCatalog].sort((left, right) => {
    if (sortBy !== "description") {
      const a = datasetSortValue(left, sortBy);
      const b = datasetSortValue(right, sortBy);
      if (a === null && b !== null) return 1;
      if (b === null && a !== null) return -1;
      if (a !== null && b !== null && a !== b) return direction * (a - b);
    }
    const byName = names.compare(displayDatasetName(left), displayDatasetName(right));
    return (sortBy === "description" ? direction : 1) * byName || names.compare(left.id, right.id);
  });
  // Move existing buttons so selection and click handlers survive reordering.
  const buttons = new Map(Array.from(datasetList.children, button => [button.dataset.datasetId, button]));
  datasetList.replaceChildren(...sorted.map(dataset => buttons.get(dataset.id) ?? datasetButton(dataset)));
}

function datasetSortValue(dataset, sortBy) {
  if (!validDimensions(dataset.size)) return null;
  let value = dataset.size.reduce((product, size) => product * size, 1);
  if (sortBy === "volume") {
    if (!validVoxelSpacing(dataset.voxelSpacing)) return null;
    value *= dataset.voxelSpacing.reduce((product, spacing) => product * spacing, 1);
  }
  return Number.isFinite(value) && value > 0 ? value : null;
}

function datasetButton(dataset) {
  const button = document.createElement("button");
  button.className = "dataset-button";
  button.type = "button";
  button.innerHTML = `
    <span class="dataset-title"></span>
    <span class="dataset-physical-size"></span>
    <span class="dataset-voxel-size"></span>
  `;
  button.querySelector(".dataset-title").textContent = displayDatasetName(dataset);
  button.querySelector(".dataset-physical-size").textContent =
    formatPhysicalDimensions(dataset.size, dataset.voxelSpacing) || "Physical size unavailable";
  button.querySelector(".dataset-voxel-size").textContent = formatVoxelDimensions(dataset.size);
  button.dataset.datasetId = dataset.id;
  button.addEventListener("click", async () => {
    await selectDataset(dataset, button, true);
  });
  return button;
}

async function openDatasetFromURL(datasets) {
  const datasetID = requestedDatasetID();
  if (!datasetID) {
    return;
  }

  const normalizedID = datasetID.toLowerCase();
  const dataset = datasets.find((candidate) => candidate.id?.toLowerCase() === normalizedID);
  if (!dataset) {
    setStatus(`Dataset ${datasetID} is not available on this server.`);
    return;
  }

  const button = datasetList.querySelector(`[data-dataset-id="${CSS.escape(dataset.id)}"]`);
  await selectDataset(dataset, button, false);
}

function requestedDatasetID() {
  const params = new URLSearchParams(window.location.search);
  return params.get("ID") || params.get("id") || params.get("dataset") || "";
}

async function selectDataset(dataset, button, updateURL) {
  document.querySelectorAll(".dataset-button.active").forEach((element) => {
    element.classList.remove("active");
  });
  button?.classList.add("active");
  if (updateURL) {
    updateDatasetURL(dataset.id);
  }
  try {
    await showDataset(dataset);
    collapseDatasetPanelOnNarrowViewport();
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    setStatus(`Could not open ${dataset.name}: ${message}`);
    console.error("BorgVR dataset loading failed", error);
  }
}

function installDatasetPanelControls() {
  datasetPanelToggle?.addEventListener("click", () => {
    setDatasetPanelCollapsed(!datasetPanelCollapsed);
  });
}

function loadDatasetPanelCollapsedSetting() {
  return localStorage.getItem(DATASET_PANEL_COLLAPSED_SETTING) === "1";
}

function setDatasetPanelCollapsed(collapsed, options = {}) {
  datasetPanelCollapsed = collapsed;
  if (options.persist !== false) {
    localStorage.setItem(DATASET_PANEL_COLLAPSED_SETTING, datasetPanelCollapsed ? "1" : "0");
  }
  datasetPanel?.classList.toggle("collapsed", datasetPanelCollapsed);
  if (datasetPanelToggle) {
    datasetPanelToggle.textContent = datasetPanelCollapsed ? "☰" : "×";
    datasetPanelToggle.setAttribute("aria-label", datasetPanelCollapsed ? "Show dataset list" : "Hide dataset list");
    datasetPanelToggle.title = datasetPanelCollapsed ? "Show dataset list" : "Hide dataset list";
  }
}

function collapseDatasetPanelOnNarrowViewport() {
  if (window.matchMedia("(max-width: 860px)").matches) {
    setDatasetPanelCollapsed(true);
  }
}

function updateDatasetURL(datasetID) {
  const url = new URL(window.location.href);
  url.searchParams.delete("id");
  url.searchParams.delete("dataset");
  url.searchParams.set("ID", datasetID);
  window.history.replaceState(null, "", url);
}

async function showDataset(dataset) {
  setStatus(`Loading ${dataset.name}...`);
  await rendererReadyPromise;
  const manifestURL = new URL(`./web-data/${dataset.metadata}`, window.location.href);
  const manifest = await fetchLZ4JSON(manifestURL, "manifest");
  manifest.baseURL = new URL(".", manifestURL).href;
  if (!renderer?.ready) {
    setStatus(rendererStatus);
    return;
  }
  renderer.setDataset(manifest);
  currentManifest = manifest;
  datasetExportButton.disabled = false;
  updateDatasetExportPopupHint();
  updateTransferFunctionDataChannels();
  currentMarkers = [];
  currentMeshInstances = [];
  currentMeasurements = [];
  renderer?.setAnnotations({
    markers: currentMarkers,
    meshInstances: currentMeshInstances,
    meshAssets,
    measurements: currentMeasurements
  });
  updateAnnotationState();
  updateMarkerCatalogOptions();
  updateMeasurementCatalogOptions();
  isoValue.value = String(renderer.getNormalizedIsoValue());
  applyRenderStateFromURL();
  const transferFunctionStatus = await applyTransferFunctionFromURL();
  viewerEmpty.hidden = true;
  infoButton.disabled = false;
  renderControls.hidden = false;
  datasetInfo.hidden = true;
  renderDatasetInfo(currentManifest);
  updateVisibleEditor();
  updateBrickCacheStats();
  drawTransferFunctionEditor();
  updateURLState();
  setStatus(transferFunctionStatus || `Rendering ${currentManifest.name}`);
}

function toggleDatasetExport() {
  if (datasetExportWorker) {
    finishDatasetExport("Export cancelled.");
    return;
  }
  if (!currentManifest) return;

  const levels = [...currentManifest.levels].sort((a, b) => a.level - b.level);
  if (levels.length <= 1) {
    startDatasetExport(currentManifest, levels[0]?.level ?? 0);
    return;
  }
  datasetExportLevel.replaceChildren(...levels.map(({ level, size }) => {
    const resolution = size.join(" \u00d7 ");
    return new Option(`LoD ${level} (${resolution})`, String(level));
  }));
  datasetExportDialog.showModal();
}

function startDatasetExport(manifest, level) {
  if (!manifest || datasetExportWorker) return;
  const name = safeFilename(displayDatasetName(manifest).replace(/\.(data|nrrd)$/i, ""), "BorgVR-Volume");
  const suffix = level === 0 ? "" : `-lod${level}`;
  try {
    const worker = new Worker(new URL("./brick-worker.js?v=20261213-native-astc", import.meta.url), { type: "module" });
    datasetExportWorker = worker;
    updateDatasetExportPopupHint();
    const label = "Cancel NRRD export";
    datasetExportButton.title = label;
    datasetExportButton.setAttribute("aria-label", label);
    datasetExportButton.classList.add("active");
    showDatasetExportStatus(`Exporting LoD ${level}: 0%`);
    worker.onmessage = ({ data }) => {
      if (worker !== datasetExportWorker) return;
      if (data.type === "exportProgress") {
        showDatasetExportStatus(`Exporting LoD ${level}: ${data.percent}%`);
      } else if (data.type === "exportFailed") {
        finishDatasetExport(`Export failed: ${data.error}`, true);
      } else if (data.type === "exportComplete") {
        try {
          downloadBlob(data.blob, `${name}${suffix}.nrrd`);
          finishDatasetExport("NRRD download started.");
        } catch (error) {
          finishDatasetExport(`Export failed: ${error.message}`, true);
        }
      }
    };
    worker.onerror = (error) => {
      if (worker === datasetExportWorker) finishDatasetExport(`Export failed: ${error.message || "Worker unavailable."}`, true);
    };
    worker.postMessage({ type: "exportNRRD", level, cache: renderer.getPersistentBrickCacheConfiguration(), manifest: {
      baseURL: manifest.baseURL,
      volume: manifest.volume,
      bricking: manifest.bricking,
      levels: manifest.levels,
      bricks: manifest.bricks
    } });
  } catch (error) {
    finishDatasetExport(`Export failed: ${error.message}`, true);
  }
}

function finishDatasetExport(message, failed = false) {
  datasetExportWorker?.terminate();
  datasetExportWorker = null;
  updateDatasetExportPopupHint();
  const label = "Export dataset as NRRD";
  datasetExportButton.title = label;
  datasetExportButton.setAttribute("aria-label", label);
  datasetExportButton.classList.remove("active");
  showDatasetExportStatus(message);
  if (!failed) datasetExportStatusTimeout = setTimeout(() => { datasetExportStatus.hidden = true; }, 5000);
}

function updateDatasetExportPopupHint() {
  if (!datasetExportWorker && currentManifest?.levels.length > 1) {
    datasetExportButton.setAttribute("aria-haspopup", "dialog");
  } else {
    datasetExportButton.removeAttribute("aria-haspopup");
  }
}

function showDatasetExportStatus(message) {
  clearTimeout(datasetExportStatusTimeout);
  datasetExportStatus.hidden = false;
  datasetExportStatus.textContent = message;
}

function setStatus(message) {
  rendererStatus = message;
  if (statusVisible) {
    statusLine.textContent = message;
  }
}

function showStatusLine() {
  statusVisible = true;
  renderer?.setStatusReporting(true);
  statusLine.hidden = false;
  statusButton.classList.add("active");
  statusButton.setAttribute("aria-label", "Hide renderer status");
  statusLine.textContent = rendererStatus;
}

function reportProfile() {
  if (!renderer) {
    return;
  }
  const snapshot = renderer.profileSnapshot();
  const rows = flattenProfileSnapshot(snapshot);
  document.documentElement.dataset.borgvrProfile = JSON.stringify(snapshot);
  console.info("BorgVR profile", JSON.stringify(rows));
  console.table(rows);
  setStatus(renderer.profileSummaryText());
}

function updateBrickCacheStats() {
  if (!brickCacheStats || !renderer || renderControls.hidden) {
    return;
  }
  const atlas = renderer.profileSnapshot().atlas;
  if (!atlas) {
    brickCacheStats.textContent = "Cache: 0 bricks · Server: 0 bricks";
    return;
  }
  const cacheBytes = atlas.cacheHitMiB?.toFixed?.(1) ?? "0.0";
  const serverBytes = atlas.serverMiB?.toFixed?.(1) ?? "0.0";
  brickCacheStats.textContent = [
    `Cache: ${atlas.cacheHits ?? 0} bricks (${cacheBytes} MiB)`,
    `Server: ${atlas.serverBricks ?? 0} bricks (${serverBytes} MiB)`
  ].join(" · ");
}

function installRenderControls() {
  controlsCollapseButton.addEventListener("click", () => {
    setControlsCollapsed(!controlsCollapsed);
  });

  persistentUIPanels.forEach((panel) => {
    panel.addEventListener("toggle", () => {
      saveOpenUIPanels();
    });
  });

  renderModeButtons.forEach((button) => {
    button.addEventListener("click", () => {
      const mode = button.dataset.renderMode;
      if (!VALID_RENDER_MODES.has(mode)) {
        return;
      }
      selectRenderMode(mode);
      updateURLState();
    });
  });

  tfDataChannel?.addEventListener("change", () => {
    renderer?.selectTransferFunctionChannel(Number(tfDataChannel.value));
    clearTransferFunctionSelection();
    drawTransferFunctionEditor();
  });

  tfChannelButtons.forEach((button) => {
    button.addEventListener("click", () => {
      button.classList.toggle("active");
      button.setAttribute("aria-pressed", button.classList.contains("active") ? "true" : "false");
      drawTransferFunctionEditor();
    });
  });

  tfSave.addEventListener("click", () => {
    saveTransferFunction();
  });
  tfExportCSV.addEventListener("click", exportTransferFunctionCSV);

  tfLoad.addEventListener("click", () => {
    tfLoadInput.value = "";
    tfLoadInput.click();
  });

  tfLoadInput.addEventListener("change", async () => {
    await loadTransferFunction(tfLoadInput.files?.[0]);
  });

  tfCatalogSelect.addEventListener("change", async () => {
    await loadCatalogTransferFunction(tfCatalogSelect.value);
  });

  tfReset.addEventListener("click", () => {
    renderer?.resetTransferFunction();
    drawTransferFunctionEditor();
    if (renderer?.is2D) updateURLState();
    else clearTransferFunctionURL();
    clearTransferFunctionSelection();
  });

  transferEditorCanvas.addEventListener("pointerdown", (event) => {
    event.preventDefault();
    if (event.button === 2 || event.ctrlKey) {
      lastTransferPaintPoint = null;
      transferPointerMode = "smoothstep";
      transferEditorCanvas.setPointerCapture(event.pointerId);
      setSmoothStepFromTransferEditorPoint(transferEditorPoint(event));
      return;
    }
    transferPointerMode = "paint";
    transferEditorCanvas.setPointerCapture(event.pointerId);
    lastTransferPaintPoint = transferEditorPoint(event);
    renderer?.paintTransferFunction(lastTransferPaintPoint, lastTransferPaintPoint, selectedTransferChannels());
    drawTransferFunctionEditor();
  });

  transferEditorCanvas.addEventListener("pointermove", (event) => {
    if (!transferPointerMode) {
      return;
    }
    event.preventDefault();
    const point = transferEditorPoint(event);
    if (transferPointerMode === "smoothstep") {
      setSmoothStepFromTransferEditorPoint(point);
      return;
    }
    if (!lastTransferPaintPoint) {
      return;
    }
    renderer?.paintTransferFunction(lastTransferPaintPoint, point, selectedTransferChannels());
    lastTransferPaintPoint = point;
    drawTransferFunctionEditor();
  });

  transferEditorCanvas.addEventListener("pointerup", () => {
    lastTransferPaintPoint = null;
    transferPointerMode = null;
    updateTransferFunctionURL();
    clearTransferFunctionSelection();
  });

  transferEditorCanvas.addEventListener("pointercancel", () => {
    lastTransferPaintPoint = null;
    transferPointerMode = null;
    updateTransferFunctionURL();
    clearTransferFunctionSelection();
  });

  transferEditorCanvas.addEventListener("contextmenu", (event) => {
    event.preventDefault();
  });

  isoValue.addEventListener("input", () => {
    renderer?.setIsoValue(Number(isoValue.value));
    updateURLState();
  });

  clipInputs.forEach((input) => {
    input.addEventListener("input", () => {
      renderer?.setClipBound(
        Number(input.dataset.clipAxis),
        input.dataset.clipBound,
        Number(input.value)
      );
    });
  });

  clipReset.addEventListener("click", () => {
    clipInputs.forEach((input) => {
      input.value = input.dataset.clipBound === "min" ? "0" : "1";
    });
    renderer?.resetClipping();
  });

  markerCatalogSelect?.addEventListener("change", async () => {
    const entry = markerFileCatalog.find((candidate) => candidate.id === markerCatalogSelect.value);
    if (!entry) {
      return;
    }
    try {
      const contents = parseMarkerFile(await fetchCatalogMarkerFile(entry));
      if (!confirmMarkerDataset(contents.datasetID)) {
        markerCatalogSelect.value = "";
        return;
      }
      await applyMarkerContents(contents, entry.id);
      setStatus(`Object file loaded: ${displayMarkerFileName(entry)}`);
    } catch (error) {
      markerCatalogSelect.value = "";
      setStatus(`Object file load failed: ${error.message ?? String(error)}`);
    }
  });

  markerLoad?.addEventListener("click", () => {
    markerLoadInput.value = "";
    markerLoadInput.click();
  });

  markerLoadInput?.addEventListener("change", async () => {
    const file = markerLoadInput.files?.[0];
    if (!file) {
      return;
    }
    try {
      if (file.size <= 0 || file.size > MAX_MARKER_FILE_BYTES) {
        throw new Error("Object file exceeds the supported size limit.");
      }
      const contents = parseMarkerFile(await file.arrayBuffer());
      if (!confirmMarkerDataset(contents.datasetID)) {
        return;
      }
      await applyMarkerContents(contents);
      setStatus(`Object file loaded: ${file.name}`);
    } catch (error) {
      setStatus(`Object file load failed: ${error.message ?? String(error)}`);
    }
  });

  markerClear?.addEventListener("click", () => {
    currentMarkers = [];
    currentMeshInstances = [];
    applyAnnotations();
    if (markerCatalogSelect) markerCatalogSelect.value = "";
    setStatus("Objects cleared.");
  });

  meshLoad?.addEventListener("click", () => {
    meshLoadInput.value = "";
    meshLoadInput.click();
  });

  meshLoadInput?.addEventListener("change", async () => {
    const files = Array.from(meshLoadInput.files ?? []);
    if (files.length === 0) return;
    try {
      for (const file of files) {
        if (file.size <= 0 || file.size > MAX_MESH_FILE_BYTES) {
          throw new Error(`${file.name} exceeds the supported object size limit.`);
        }
        const asset = parseMeshFile(await file.arrayBuffer());
        meshAssets.set(asset.id.toLowerCase(), asset);
      }
      await applyAnnotations();
      setStatus(`${files.length} local object asset${files.length === 1 ? "" : "s"} loaded.`);
    } catch (error) {
      setStatus(`Object load failed: ${error.message ?? String(error)}`);
    }
  });

  measurementCatalogSelect?.addEventListener("change", async () => {
    const entry = measurementFileCatalog.find(
      (candidate) => candidate.id === measurementCatalogSelect.value
    );
    if (!entry) {
      return;
    }
    try {
      const contents = parseMeasurementFile(await fetchCatalogMeasurementFile(entry));
      if (!confirmMeasurementDataset(contents.datasetID)) {
        measurementCatalogSelect.value = "";
        return;
      }
      applyMeasurementContents(contents, entry.id);
      setStatus(`Measurements loaded: ${displayMeasurementFileName(entry)}`);
    } catch (error) {
      measurementCatalogSelect.value = "";
      setStatus(`Measurement load failed: ${error.message ?? String(error)}`);
    }
  });

  measurementLoad?.addEventListener("click", () => {
    measurementLoadInput.value = "";
    measurementLoadInput.click();
  });

  measurementLoadInput?.addEventListener("change", async () => {
    const file = measurementLoadInput.files?.[0];
    if (!file) return;
    try {
      if (file.size <= 0 || file.size > MAX_MEASUREMENT_FILE_BYTES) {
        throw new Error("Measurement file exceeds the supported size limit.");
      }
      const contents = parseMeasurementFile(await file.arrayBuffer());
      if (!confirmMeasurementDataset(contents.datasetID)) return;
      applyMeasurementContents(contents);
      setStatus(`Measurements loaded: ${file.name}`);
    } catch (error) {
      setStatus(`Measurement load failed: ${error.message ?? String(error)}`);
    }
  });

  measurementClear?.addEventListener("click", () => {
    currentMeasurements = [];
    applyAnnotations();
    if (measurementCatalogSelect) measurementCatalogSelect.value = "";
    setStatus("Measurements cleared.");
  });

  persistentBrickCacheControls.forEach((control) => {
    control.addEventListener("change", async () => {
      await setPersistentBrickCacheEnabled(control.checked);
    });
  });
  renderOptimizationControls.forEach((control) => {
    control.addEventListener("change", () => {
      const name = control.dataset.renderOptimization;
      localStorage.setItem(`borgvr.${name}`, control.checked ? "1" : "0");
      renderer?.setRenderOptimizations({ [name]: control.checked });
    });
  });

  persistentBrickCacheInfoButton?.addEventListener("click", () => {
    const expanded = persistentBrickCacheInfoButton.getAttribute("aria-expanded") === "true";
    persistentBrickCacheInfoButton.setAttribute("aria-expanded", expanded ? "false" : "true");
    if (persistentBrickCacheInfo) {
      persistentBrickCacheInfo.hidden = expanded;
    }
  });

  clearBrickCache.addEventListener("click", async () => {
    try {
      clearBrickCache.disabled = true;
      setStatus("Clearing persistent brick cache...");
      await clearPersistentBrickCache();
    } catch (error) {
      setStatus(error.message ?? String(error));
    } finally {
      clearBrickCache.disabled = false;
    }
  });

  updateVisibleEditor();
  drawTransferFunctionEditor();
}

function updateTransferFunctionDataChannels() {
  if (!renderer || !tfDataChannel || !tfDataChannelRow) {
    return;
  }
  const channelCount = renderer.getTransferFunctionChannelCount();
  tfDataChannel.replaceChildren(
    ...Array.from({ length: channelCount }, (_, channel) =>
      new Option(`Channel ${channel + 1}`, String(channel))
    )
  );
  tfDataChannel.value = String(renderer.selectedTransferFunctionChannel);
  tfDataChannelRow.hidden = channelCount <= 1;
}

async function applyMarkerContents(contents, catalogID = "") {
  currentMarkers = contents.markers;
  currentMeshInstances = contents.meshInstances;
  await resolveMeshAssets(currentMeshInstances);
  applyAnnotations();
  if (markerCatalogSelect) {
    markerCatalogSelect.value = catalogID;
  }
}

function applyMeasurementContents(contents, catalogID = "") {
  currentMeasurements = contents.measurements;
  applyAnnotations();
  if (measurementCatalogSelect) {
    measurementCatalogSelect.value = catalogID;
  }
}

function applyAnnotations() {
  const physicalExtent = currentManifest?.volume?.size?.map(
    (value, index) => value * currentManifest.volume.voxelSpacing[index]
  ) ?? [1, 1, 1];
  const measurementGeometry = buildMeasurementGeometry(currentMeasurements, physicalExtent);
  renderer?.setAnnotations({
    markers: currentMarkers,
    meshInstances: currentMeshInstances,
    meshAssets,
    measurements: measurementGeometry
  });
  updateAnnotationState(measurementGeometry);
}

function updateAnnotationState(measurementGeometry = []) {
  const count = currentMarkers.length + currentMeshInstances.length;
  if (markerCount) {
    markerCount.textContent = count === 0
      ? "No objects loaded"
      : `${count} object${count === 1 ? "" : "s"} loaded`;
  }
  if (markerClear) {
    markerClear.disabled = count === 0;
  }
  if (measurementClear) {
    measurementClear.disabled = currentMeasurements.length === 0;
  }
  if (measurementList) {
    if (measurementGeometry.length === 0) {
      measurementList.replaceChildren(Object.assign(document.createElement("span"), {
        className: "measurement-empty",
        textContent: "No measurements loaded"
      }));
    } else {
      measurementList.replaceChildren(...measurementGeometry.map((measurement) => {
        const row = document.createElement("div");
        row.className = "measurement-row";
        const name = document.createElement("span");
        name.textContent = measurement.name;
        const value = document.createElement("strong");
        value.textContent = formatMeasurementValue(measurement.kind, measurement.value);
        row.append(name, value);
        return row;
      }));
    }
  }
}

function updateMeasurementLabels(layout = []) {
  if (!measurementLabelOverlay) return;

  const activeKeys = new Set();
  for (const item of layout) {
    const key = String(item.key);
    activeKeys.add(key);
    let label = measurementLabels.get(key);
    if (!label) {
      label = document.createElement("span");
      label.className = `measurement-value-label measurement-value-label-${item.kind}`;
      measurementLabels.set(key, label);
      measurementLabelOverlay.append(label);
    }
    label.textContent = formatMeasurementValue(item.kind, item.value);
    label.style.left = `${item.x}px`;
    label.style.top = `${item.y}px`;
    label.hidden = !item.visible;
  }

  for (const [key, label] of measurementLabels) {
    if (!activeKeys.has(key)) {
      label.remove();
      measurementLabels.delete(key);
    }
  }
}

function confirmMarkerDataset(datasetID) {
  if (!currentManifest?.id || datasetID.toLowerCase() === currentManifest.id.toLowerCase()) {
    return true;
  }
  return window.confirm("This object file was created for a different dataset. Load it anyway?");
}

function confirmMeasurementDataset(datasetID) {
  if (!currentManifest?.id || datasetID.toLowerCase() === currentManifest.id.toLowerCase()) {
    return true;
  }
  return window.confirm("This measurement file was created for a different dataset. Load it anyway?");
}

function loadPersistentBrickCacheSetting() {
  return localStorage.getItem(PERSISTENT_BRICK_CACHE_SETTING) !== "0";
}

async function setPersistentBrickCacheEnabled(enabled) {
  persistentBrickCacheEnabled = enabled;
  localStorage.setItem(PERSISTENT_BRICK_CACHE_SETTING, persistentBrickCacheEnabled ? "1" : "0");
  setPersistentBrickCacheControls(persistentBrickCacheEnabled);
  renderer?.setPersistentBrickCacheEnabled(persistentBrickCacheEnabled);
  updateBrickCacheStats();
  if (!persistentBrickCacheEnabled) {
    datasetExportWorker?.postMessage({ type: "disableExportCache" });
    try {
      await clearPersistentBrickCache();
    } catch (error) {
      setStatus(error.message ?? String(error));
    }
  }
}

function setPersistentBrickCacheControls(enabled) {
  persistentBrickCacheControls.forEach((control) => {
    control.checked = enabled;
  });
}

function loadRenderControlsCollapsedSetting() {
  return localStorage.getItem(RENDER_CONTROLS_COLLAPSED_SETTING) === "1";
}

function restoreOpenUIPanels() {
  const openPanels = new Set(readJSONLocalStorage(OPEN_UI_PANELS_SETTING, []));
  persistentUIPanels.forEach((panel) => {
    panel.open = openPanels.has(panel.dataset.uiPanel);
  });
}

function saveOpenUIPanels() {
  const openPanels = persistentUIPanels
    .filter((panel) => panel.open)
    .map((panel) => panel.dataset.uiPanel);
  localStorage.setItem(OPEN_UI_PANELS_SETTING, JSON.stringify(openPanels));
}

function readJSONLocalStorage(key, fallback) {
  try {
    const value = localStorage.getItem(key);
    return value === null ? fallback : JSON.parse(value);
  } catch {
    return fallback;
  }
}

async function clearPersistentBrickCache() {
  await renderer?.clearPersistentBrickCache();
  setStatus("Persistent brick cache cleared.");
  updateBrickCacheStats();
}

function updateVisibleEditor() {
  const color = renderer?.colorMode !== undefined && renderer.colorMode !== 0;
  renderModeButtons.forEach(button => { button.disabled = color; });
  const lighting = document.querySelector('[data-ui-panel="lighting"]');
  if (lighting) lighting.hidden = color;
  const activeEditor = currentRenderMode === "iso" ? "iso" : "transfer";
  editorPanels.forEach((panel) => {
    panel.hidden = color || panel.dataset.editorMode !== activeEditor;
  });
}

function selectRenderMode(mode) {
  if (!VALID_RENDER_MODES.has(mode)) {
    return;
  }
  currentRenderMode = mode;
  renderModeButtons.forEach((button) => {
    const active = button.dataset.renderMode === mode;
    button.classList.toggle("active", active);
    button.setAttribute("aria-pressed", active ? "true" : "false");
  });
  renderer?.setRenderMode(mode);
  updateVisibleEditor();
  drawTransferFunctionEditor();
}

function setControlsCollapsed(collapsed, options = {}) {
  controlsCollapsed = collapsed;
  if (options.persist !== false) {
    localStorage.setItem(RENDER_CONTROLS_COLLAPSED_SETTING, controlsCollapsed ? "1" : "0");
  }
  renderControls.classList.toggle("collapsed", controlsCollapsed);
  if (controlsCollapsed) editor2D?.cancelProbe();
  controlsCollapseButton.textContent = controlsCollapsed ? "UI" : "x";
  controlsCollapseButton.setAttribute("aria-label", controlsCollapsed ? "Show render controls" : "Hide render controls");
  controlsCollapseButton.title = controlsCollapsed ? "Show render controls" : "Hide render controls";
  if (!controlsCollapsed) {
    drawTransferFunctionEditor();
  }
}

function saveTransferFunction() {
  const buffer = renderer?.serializeTransferFunction();
  if (!buffer?.byteLength) {
    setStatus("No transfer function is available.");
    return;
  }

  const blob = new Blob([buffer], { type: "application/octet-stream" });
  const suffix = renderer.is2D ? "tf2d" : "tf1d";
  downloadBlob(blob, `${safeFilename(currentManifest?.name ?? "BorgVR-TransferFunction")}.${suffix}`);
  setStatus("Transfer function saved.");
}

function exportTransferFunctionCSV() {
  const rgba = renderer?.getTransferFunctionData();
  if (!rgba?.length) {
    setStatus("No transfer function is available.");
    return;
  }

  const rows = [];
  for (let i = 0; i < rgba.length; i += 4) {
    rows.push(`${rgba[i]},${rgba[i + 1]},${rgba[i + 2]},${rgba[i + 3]}\n`);
  }
  const name = safeFilename(currentManifest ? displayDatasetName(currentManifest) : "BorgVR-Volume");
  const channel = renderer.getTransferFunctionChannelCount() > 1 ? `-channel${renderer.selectedTransferFunctionChannel + 1}` : "";
  downloadBlob(new Blob([rows.join("")], { type: "text/csv;charset=utf-8" }), `${name}-tf${channel}.csv`);
  setStatus("Transfer function CSV downloaded.");
}

function downloadBlob(blob, filename) {
  const url = URL.createObjectURL(blob);
  const link = document.createElement("a");
  link.href = url;
  link.download = filename;
  document.body.append(link);
  try {
    link.click();
  } finally {
    link.remove();
    setTimeout(() => URL.revokeObjectURL(url), 30_000);
  }
}

async function loadTransferFunction(file) {
  if (!file) {
    return;
  }

  try {
    if (file.size > (renderer.is2D ? MAX_TF2D_BYTES : MAX_TRANSFER_FUNCTION_FILE_BYTES)) {
      throw new Error("Transfer function too large.");
    }
    renderer?.loadTransferFunction(await file.arrayBuffer());
    drawTransferFunctionEditor();
    updateTransferFunctionURL();
    if (!renderer.is2D) await selectMatchingCatalogTransferFunction(renderer?.serializeTransferFunction());
    setStatus(`Transfer function loaded: ${file.name}`);
  } catch (error) {
    setStatus(`Transfer function load failed: ${error.message ?? String(error)}`);
  }
}

async function applyTransferFunctionFromURL() {
  if (currentRenderMode === "iso") {
    return "";
  }

  const encodedTransferFunctions = requestedTransferFunctions();
  if (!encodedTransferFunctions.some(Boolean)) {
    return "";
  }

  try {
    const loadedTransferFunctions = [];
    for (let channel = 0; channel < encodedTransferFunctions.length; channel += 1) {
      const encoded = encodedTransferFunctions[channel];
      if (!encoded) {
        continue;
      }
      const transferFunction = decodeTransferFunctionURLValue(encoded);
      renderer?.loadTransferFunction(transferFunction, channel);
      loadedTransferFunctions.push(transferFunction);
    }
    const matchingEntry = !renderer.is2D && loadedTransferFunctions.length === 1
      ? await selectMatchingCatalogTransferFunction(loadedTransferFunctions[0])
      : null;
    if (matchingEntry) {
      return `Transfer function loaded from URL: ${displayTransferFunctionName(matchingEntry)}.`;
    }
    return loadedTransferFunctions.length === 1
      ? "Transfer function loaded from URL."
      : `${loadedTransferFunctions.length} transfer functions loaded from URL.`;
  } catch (error) {
    return `Transfer function URL parameter ignored: ${error.message ?? String(error)}`;
  }
}

function requestedTransferFunctions() {
  const params = new URLSearchParams(renderer.is2D && location.hash.startsWith("#TF=")
    ? location.hash.slice(1) : location.search);
  const count = Math.min(4, renderer?.getTransferFunctionChannelCount() ?? 1);
  return Array.from({ length: count }, (_, channel) => {
    if (channel === 0) {
      return params.get(TRANSFER_FUNCTION_URL_PARAMETER) || params.get("tf") || "";
    }
    return params.get(`${TRANSFER_FUNCTION_URL_PARAMETER}${channel + 1}`) || "";
  });
}

function applyRenderStateFromURL() {
  const normalizedIsoValue = requestedIsoValue();
  if (normalizedIsoValue !== null) {
    isoValue.value = String(normalizedIsoValue);
    renderer?.setIsoValue(normalizedIsoValue);
  }

  const renderMode = requestedRenderMode();
  if (renderMode) {
    selectRenderMode(renderMode);
  }
}

function requestedRenderMode() {
  const params = new URLSearchParams(window.location.search);
  const mode = (params.get(RENDER_MODE_URL_PARAMETER) || params.get("renderMode") || "").toLowerCase();
  return VALID_RENDER_MODES.has(mode) ? mode : "";
}

function requestedIsoValue() {
  const params = new URLSearchParams(window.location.search);
  const value = params.get(ISO_VALUE_URL_PARAMETER) || params.get("isoValue") || params.get("isovalue");
  if (value === null) {
    return null;
  }
  const numberValue = Number(value);
  return Number.isFinite(numberValue) ? clamp(numberValue, 0, 1) : null;
}

function updateURLState() {
  const url = new URL(window.location.href);
  if (url.hash.startsWith("#TF=")) url.hash = "";
  url.searchParams.delete("tf");
  for (let channel = 1; channel <= 4; channel += 1) {
    url.searchParams.delete(channel === 1
      ? TRANSFER_FUNCTION_URL_PARAMETER
      : `${TRANSFER_FUNCTION_URL_PARAMETER}${channel}`);
  }
  url.searchParams.delete("renderMode");
  url.searchParams.delete("isoValue");
  url.searchParams.delete("isovalue");
  url.searchParams.set(RENDER_MODE_URL_PARAMETER, currentRenderMode);

  if (currentRenderMode === "iso") {
    url.searchParams.set(ISO_VALUE_URL_PARAMETER, normalizedIsoValueForURL());
  } else {
    url.searchParams.delete(ISO_VALUE_URL_PARAMETER);
    const count = Math.min(4, renderer?.getTransferFunctionChannelCount() ?? 1);
    // Large editable curves belong in the fragment, not in an HTTP request line.
    const destination = renderer.is2D ? new URLSearchParams() : url.searchParams;
    for (let channel = 0; channel < count; channel += 1) {
      const buffer = renderer?.serializeTransferFunction(channel);
      if (buffer?.byteLength) {
        destination.set(
          channel === 0 ? TRANSFER_FUNCTION_URL_PARAMETER : `${TRANSFER_FUNCTION_URL_PARAMETER}${channel + 1}`,
          encodeTransferFunctionURLValue(buffer)
        );
      }
    }
    if (renderer.is2D) url.hash = destination.toString();
  }

  window.history.replaceState(null, "", url);
}

function normalizedIsoValueForURL() {
  const value = clamp(Number(isoValue.value), 0, 1);
  return Number.isFinite(value) ? value.toPrecision(6).replace(/(?:\.0+|(\.\d+?)0+)$/, "$1") : "0";
}

function updateTransferFunctionURL() {
  updateURLState();
}

function clearTransferFunctionURL() {
  const url = new URL(window.location.href);
  url.searchParams.delete("tf");
  for (let channel = 1; channel <= 4; channel += 1) {
    url.searchParams.delete(channel === 1
      ? TRANSFER_FUNCTION_URL_PARAMETER
      : `${TRANSFER_FUNCTION_URL_PARAMETER}${channel}`);
  }
  window.history.replaceState(null, "", url);
}

function clearTransferFunctionSelection() {
  if (tfCatalogSelect) {
    tfCatalogSelect.value = "";
  }
}

async function selectMatchingCatalogTransferFunction(buffer) {
  if (!buffer?.byteLength || transferFunctionCatalog.length === 0) {
    clearTransferFunctionSelection();
    return null;
  }

  const bytes = transferFunctionRGBAData(buffer);
  for (const entry of transferFunctionCatalog) {
    try {
      if (bytesEqual(bytes, transferFunctionRGBAData(await fetchCatalogTransferFunction(entry)))) {
        tfCatalogSelect.value = entry.id;
        return entry;
      }
    } catch {
      // Ignore broken catalog entries; loading the transfer function itself already succeeded.
    }
  }

  clearTransferFunctionSelection();
  return null;
}

async function fetchCatalogTransferFunction(entry) {
  if (!entry?.id || !entry?.url) {
    throw new Error("Transfer function catalog entry is incomplete.");
  }
  const declaredByteCount = transferFunctionByteCount(entry);

  if (transferFunctionCatalogBuffers.has(entry.id)) {
    return transferFunctionCatalogBuffers.get(entry.id);
  }

  const url = new URL(`./web-data/${entry.url}`, window.location.href);
  const response = await fetch(url);
  if (!response.ok) {
    throw new Error(`HTTP ${response.status}`);
  }
  validateResponseContentLength(response, MAX_TRANSFER_FUNCTION_FILE_BYTES, "transfer function");
  const buffer = await responseArrayBufferWithLimit(
    response,
    MAX_TRANSFER_FUNCTION_FILE_BYTES,
    "transfer function"
  );
  if (declaredByteCount !== null && buffer.byteLength !== declaredByteCount) {
    throw new Error(
      `Transfer function byte count mismatch: expected ${declaredByteCount}, received ${buffer.byteLength}.`
    );
  }
  transferFunctionCatalogBuffers.set(entry.id, buffer);
  return buffer;
}

async function fetchCatalogMarkerFile(entry) {
  if (!entry?.id || !entry?.url) {
    throw new Error("Marker file catalog entry is incomplete.");
  }
  const declaredByteCount = markerFileByteCount(entry);
  if (markerFileCatalogBuffers.has(entry.id)) {
    return markerFileCatalogBuffers.get(entry.id);
  }

  const url = new URL(`./web-data/${entry.url}`, window.location.href);
  const response = await fetch(url, { credentials: "same-origin" });
  if (!response.ok) {
    throw new Error(`HTTP ${response.status}`);
  }
  validateResponseContentLength(response, MAX_MARKER_FILE_BYTES, "marker file");
  const buffer = await responseArrayBufferWithLimit(response, MAX_MARKER_FILE_BYTES, "marker file");
  if (declaredByteCount !== null && buffer.byteLength !== declaredByteCount) {
    throw new Error(
      `Marker file byte count mismatch: expected ${declaredByteCount}, received ${buffer.byteLength}.`
    );
  }
  markerFileCatalogBuffers.set(entry.id, buffer);
  return buffer;
}

function markerFileByteCount(entry) {
  if (entry.byteCount === undefined || entry.byteCount === null) {
    return null;
  }
  const byteCount = Number(entry.byteCount);
  if (!Number.isInteger(byteCount) || byteCount <= 0 || byteCount > MAX_MARKER_FILE_BYTES) {
    throw new Error("Marker file catalog entry exceeds the supported size limit.");
  }
  return byteCount;
}

async function fetchCatalogMeasurementFile(entry) {
  if (!entry?.id || !entry?.url) {
    throw new Error("Measurement file catalog entry is incomplete.");
  }
  const declaredByteCount = measurementFileByteCount(entry);
  if (measurementFileCatalogBuffers.has(entry.id)) {
    return measurementFileCatalogBuffers.get(entry.id);
  }

  const url = new URL(`./web-data/${entry.url}`, window.location.href);
  const response = await fetch(url, { credentials: "same-origin" });
  if (!response.ok) {
    throw new Error(`HTTP ${response.status}`);
  }
  validateResponseContentLength(response, MAX_MEASUREMENT_FILE_BYTES, "measurement file");
  const buffer = await responseArrayBufferWithLimit(
    response,
    MAX_MEASUREMENT_FILE_BYTES,
    "measurement file"
  );
  if (declaredByteCount !== null && buffer.byteLength !== declaredByteCount) {
    throw new Error(
      `Measurement file byte count mismatch: expected ${declaredByteCount}, received ${buffer.byteLength}.`
    );
  }
  measurementFileCatalogBuffers.set(entry.id, buffer);
  return buffer;
}

function measurementFileByteCount(entry) {
  if (entry.byteCount === undefined || entry.byteCount === null) {
    return null;
  }
  const byteCount = Number(entry.byteCount);
  if (!Number.isInteger(byteCount) ||
      byteCount <= 0 ||
      byteCount > MAX_MEASUREMENT_FILE_BYTES) {
    throw new Error("Measurement file catalog entry exceeds the supported size limit.");
  }
  return byteCount;
}

async function resolveMeshAssets(instances) {
  const requiredIDs = [...new Set(
    instances.filter((instance) => instance.visible).map((instance) => instance.assetID.toLowerCase())
  )];
  const missing = requiredIDs.filter((id) => !meshAssets.has(id));
  const failures = [];
  await Promise.all(missing.map(async (id) => {
    const entry = meshCatalog.find((candidate) => candidate.id.toLowerCase() === id);
    if (!entry) {
      failures.push(id);
      return;
    }
    try {
      const asset = parseMeshFile(await fetchCatalogMesh(entry));
      if (asset.id.toLowerCase() !== id) {
        throw new Error(`Object ID mismatch for ${entry.name || entry.id}.`);
      }
      meshAssets.set(id, asset);
    } catch (error) {
      console.warn(`Could not load object ${id}`, error);
      failures.push(id);
    }
  }));
  if (failures.length > 0) {
    setStatus(`${failures.length} referenced object asset${failures.length === 1 ? " is" : "s are"} unavailable.`);
  }
}

async function fetchCatalogMesh(entry) {
  if (!entry?.id || !entry?.url) {
    throw new Error("Object catalog entry is incomplete.");
  }
  const key = entry.id.toLowerCase();
  if (meshCatalogBuffers.has(key)) {
    return meshCatalogBuffers.get(key);
  }
  const declaredByteCount = boundedCatalogByteCount(entry, MAX_MESH_FILE_BYTES, "Object");
  const url = new URL(`./web-data/${entry.url}`, window.location.href);
  const response = await fetch(url, { credentials: "same-origin" });
  if (!response.ok) {
    throw new Error(`HTTP ${response.status}`);
  }
  validateResponseContentLength(response, MAX_MESH_FILE_BYTES, "object file");
  const buffer = await responseArrayBufferWithLimit(response, MAX_MESH_FILE_BYTES, "object file");
  if (declaredByteCount !== null && buffer.byteLength !== declaredByteCount) {
    throw new Error(`Object byte count mismatch: expected ${declaredByteCount}, received ${buffer.byteLength}.`);
  }
  meshCatalogBuffers.set(key, buffer);
  return buffer;
}

function boundedCatalogByteCount(entry, maximum, label) {
  if (entry.byteCount === undefined || entry.byteCount === null) {
    return null;
  }
  const byteCount = Number(entry.byteCount);
  if (!Number.isInteger(byteCount) || byteCount <= 0 || byteCount > maximum) {
    throw new Error(`${label} catalog entry exceeds the supported size limit.`);
  }
  return byteCount;
}

function isUUID(value) {
  return typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu.test(value);
}

function transferFunctionByteCount(entry) {
  if (entry.byteCount === undefined || entry.byteCount === null) {
    return null;
  }
  const byteCount = Number(entry.byteCount);
  if (!Number.isInteger(byteCount) || byteCount <= 0 || byteCount > MAX_TRANSFER_FUNCTION_FILE_BYTES) {
    throw new Error("Transfer function catalog entry exceeds the supported size limit.");
  }
  return byteCount;
}

function validateResponseContentLength(response, maxBytes, label) {
  const contentLength = response.headers.get("content-length");
  if (!contentLength) {
    return;
  }
  const byteCount = Number(contentLength);
  if (!Number.isInteger(byteCount) || byteCount < 0) {
    throw new Error(`Invalid ${label} Content-Length.`);
  }
  if (byteCount > maxBytes) {
    throw new Error(`${capitalize(label)} exceeds the supported size limit.`);
  }
}

async function responseArrayBufferWithLimit(response, maxBytes, label) {
  if (!response.body?.getReader) {
    throw new Error(`Cannot safely load ${label}: streaming response bodies are not available.`);
  }

  const reader = response.body.getReader();
  const chunks = [];
  let totalBytes = 0;

  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) {
        break;
      }
      totalBytes += value.byteLength;
      if (totalBytes > maxBytes) {
        throw new Error(`${capitalize(label)} exceeds the supported size limit.`);
      }
      chunks.push(value);
    }
  } catch (error) {
    try {
      await reader.cancel();
    } catch {
      // Ignore cancellation failures; the original read error is more useful.
    }
    throw error;
  }

  const bytes = new Uint8Array(totalBytes);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return bytes.buffer;
}

function capitalize(text) {
  return text.length === 0 ? text : text[0].toUpperCase() + text.slice(1);
}

function bytesEqual(left, right) {
  if (left.byteLength !== right.byteLength) {
    return false;
  }
  for (let index = 0; index < left.byteLength; index += 1) {
    if (left[index] !== right[index]) {
      return false;
    }
  }
  return true;
}

function encodeTransferFunctionURLValue(buffer) {
  const bytes = buffer instanceof ArrayBuffer
    ? new Uint8Array(buffer)
    : new Uint8Array(buffer.buffer, buffer.byteOffset, buffer.byteLength);
  const nativeCompressed = encodeLZ4Block(bytes);
  const nativeToken = `l.${bytes.byteLength}.${bytesToBase64URL(nativeCompressed)}`;
  if (renderer.is2D) return nativeToken;

  const rgba = transferFunctionRGBAData(bytes);
  const deltaCompressed = encodeLZ4Block(deltaEncodeRGBA(rgba));
  const deltaToken = `d.${rgba.byteLength / 4}.${bytesToBase64URL(deltaCompressed)}`;
  return deltaToken.length < nativeToken.length ? deltaToken : nativeToken;
}

function decodeTransferFunctionURLValue(value) {
  const parts = value.split(".");
  if (parts.length !== 3) {
    throw new Error("Unsupported transfer function encoding.");
  }

  if (parts[0] === "lz4" || parts[0] === "l") {
    const byteLength = Number(parts[1]);
    const limit = renderer.is2D ? MAX_TF2D_BYTES : MAX_TRANSFER_FUNCTION_URL_BYTES;
    if (!Number.isInteger(byteLength) || byteLength <= 0 || byteLength > limit) {
      throw new Error("Invalid transfer function byte length.");
    }

    const compressed = base64URLToBytes(parts[2]);
    return decodeAppleLZ4(compressed, byteLength).buffer;
  }

  if (parts[0] === "d") {
    const count = Number(parts[1]);
    if (!Number.isInteger(count) || count <= 0 || count > MAX_TRANSFER_FUNCTION_ENTRIES) {
      throw new Error("Invalid transfer function entry count.");
    }

    const compressed = base64URLToBytes(parts[2]);
    const deltaRGBA = decodeAppleLZ4(compressed, count * 4);
    return nativeTransferFunctionBuffer(deltaDecodeRGBA(deltaRGBA));
  }

  throw new Error("Unsupported transfer function encoding.");
}

function nativeTransferFunctionBuffer(rgba) {
  const bytes = new Uint8Array(4 + rgba.byteLength);
  new DataView(bytes.buffer).setUint32(0, rgba.byteLength / 4, true);
  bytes.set(rgba, 4);
  return bytes.buffer;
}

function deltaEncodeRGBA(rgba) {
  const result = new Uint8Array(rgba.byteLength);
  for (let index = 0; index < rgba.byteLength; index += 1) {
    result[index] = index < 4 ? rgba[index] : (rgba[index] - rgba[index - 4]) & 0xff;
  }
  return result;
}

function deltaDecodeRGBA(deltaRGBA) {
  const result = new Uint8Array(deltaRGBA.byteLength);
  for (let index = 0; index < deltaRGBA.byteLength; index += 1) {
    result[index] = index < 4 ? deltaRGBA[index] : (deltaRGBA[index] + result[index - 4]) & 0xff;
  }
  return result;
}

function bytesToBase64URL(bytes) {
  let binary = "";
  const chunkSize = 0x8000;
  for (let offset = 0; offset < bytes.byteLength; offset += chunkSize) {
    binary += String.fromCharCode(...bytes.subarray(offset, offset + chunkSize));
  }
  return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/u, "");
}

function base64URLToBytes(value) {
  const padded = value
    .replaceAll("-", "+")
    .replaceAll("_", "/")
    .padEnd(Math.ceil(value.length / 4) * 4, "=");
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index += 1) {
    bytes[index] = binary.charCodeAt(index);
  }
  return bytes;
}

function selectedTransferChannels() {
  const channels = tfChannelButtons
    .filter((button) => button.classList.contains("active"))
    .map((button) => Number(button.dataset.tfChannel));
  return channels.length > 0 ? channels : [3];
}

function setSmoothStepFromTransferEditorPoint(point) {
  const steepness = 1 - point.y;
  const width = MAXIMUM_TRANSFER_SMOOTH_WIDTH -
    steepness * (MAXIMUM_TRANSFER_SMOOTH_WIDTH - MINIMUM_TRANSFER_SMOOTH_WIDTH);
  renderer?.setTransferFunctionSmoothStep({
    start: point.x - width * 0.5,
    shift: width,
    channels: selectedTransferChannels()
  });
  drawTransferFunctionEditor();
}

function transferEditorPoint(event) {
  const rect = transferEditorCanvas.getBoundingClientRect();
  return {
    x: clamp((event.clientX - rect.left) / Math.max(1, rect.width), 0, 1),
    y: clamp(1 - (event.clientY - rect.top) / Math.max(1, rect.height), 0, 1)
  };
}

function drawTransferFunctionEditor() {
  if (!transferEditorCanvas || !renderer) {
    return;
  }
  const twoD = renderer.is2D;
  renderControls.classList.toggle("editing-2d", twoD && !renderer.colorMode);
  document.querySelector("#tf2d").hidden = !twoD;
  transferEditorCanvas.hidden = twoD;
  document.querySelector("#tf-editor .tf-channel-row").hidden = twoD;
  document.querySelector("#tf-editor .panel-title").textContent = twoD ? "2D Transfer Function" : "Transfer Function";
  tfExportCSV.hidden = twoD;
  tfCatalogSelect.hidden = twoD || transferFunctionCatalog.length === 0;
  tfLoadInput.accept = twoD ? ".tf2d,application/json" : ".tf1d,application/octet-stream";
  editor2D.sync(currentManifest);
  if (twoD) return;
  const rect = transferEditorCanvas.getBoundingClientRect();
  const scale = window.devicePixelRatio || 1;
  const width = Math.max(1, Math.round((rect.width || 320) * scale));
  const height = Math.max(1, Math.round((rect.height || 120) * scale));
  if (transferEditorCanvas.width !== width || transferEditorCanvas.height !== height) {
    transferEditorCanvas.width = width;
    transferEditorCanvas.height = height;
  }

  const context = transferEditorCanvas.getContext("2d");
  const data = renderer.getTransferFunctionData();
  if (!context || !data.length) {
    return;
  }
  context.clearRect(0, 0, width, height);
  drawCheckerboard(context, width, height, scale);
  drawTransferRibbon(context, data, width, height);
  drawTransferGrid(context, width, height, scale);
  drawTransferCurves(context, data, width, height);
}

function drawCheckerboard(context, width, height, scale) {
  const cell = Math.max(6, Math.round(8 * scale));
  for (let y = 0; y < height; y += cell) {
    for (let x = 0; x < width; x += cell) {
      context.fillStyle = ((x / cell + y / cell) % 2) < 1 ? "#20282d" : "#0b1218";
      context.fillRect(x, y, cell, cell);
    }
  }
}

function drawTransferRibbon(context, data, width, height) {
  const top = Math.round(height * 0.38);
  const ribbonHeight = Math.max(1, Math.round(height * 0.24));
  const bins = data.length / 4;
  for (let x = 0; x < width; x += 1) {
    const index = Math.min(bins - 1, Math.floor(x * bins / Math.max(1, width)));
    const offset = index * 4;
    const alpha = data[offset + 3] / 255;
    context.fillStyle = `rgba(${data[offset]}, ${data[offset + 1]}, ${data[offset + 2]}, ${Math.max(0.08, alpha)})`;
    context.fillRect(x, top, 1, ribbonHeight);
  }
}

function drawTransferGrid(context, width, height, scale) {
  context.strokeStyle = "rgba(190, 249, 255, 0.16)";
  context.lineWidth = Math.max(1, scale);
  context.beginPath();
  for (let i = 0; i <= 4; i += 1) {
    const x = Math.round(i * width / 4) + 0.5;
    const y = Math.round(i * height / 4) + 0.5;
    context.moveTo(x, 0);
    context.lineTo(x, height);
    context.moveTo(0, y);
    context.lineTo(width, y);
  }
  context.stroke();
}

function drawTransferCurves(context, data, width, height) {
  const colors = ["#ff5b5b", "#41e884", "#5ca9ff", "#ffffff"];
  const bins = data.length / 4;
  const activeChannels = new Set(selectedTransferChannels());
  for (let channel = 0; channel < 4; channel += 1) {
    context.globalAlpha = activeChannels.has(channel) ? 1 : 0.26;
    context.strokeStyle = colors[channel];
    context.lineWidth = activeChannels.has(channel) ? 2 : 1;
    context.beginPath();
    for (let index = 0; index < bins; index += 1) {
      const x = index * (width - 1) / Math.max(1, bins - 1);
      const y = height - 1 - data[index * 4 + channel] * (height - 1) / 255;
      if (index === 0) {
        context.moveTo(x, y);
      } else {
        context.lineTo(x, y);
      }
    }
    context.stroke();
  }
  context.globalAlpha = 1;
}

function renderDatasetInfo(manifest) {
  datasetInfo.innerHTML = `
    <div class="details-header">
      <div>
        <h2></h2>
        <p></p>
      </div>
      <span class="variant-badge"></span>
    </div>
    <dl class="manifest-grid">
      <div><dt>Dataset ID</dt><dd class="dataset-uuid"></dd></div>
      <div>
        <dt>Volume</dt>
        <dd class="volume-size">
          <span class="physical-size"></span>
          <span class="voxel-size"></span>
        </dd>
      </div>
      <div><dt>Components</dt><dd class="components"></dd></div>
      <div><dt>Brick layout</dt><dd class="brick-layout"></dd></div>
      <div><dt>LOD levels</dt><dd class="lod-levels"></dd></div>
      <div><dt>Bricks</dt><dd class="brick-count"></dd></div>
    </dl>
    <section class="dataset-provenance"><h3>Provenance</h3><div class="provenance-entries"></div></section>
  `;

  datasetInfo.querySelector("h2").textContent = displayDatasetName(manifest);
  datasetInfo.querySelector("p").textContent = manifest.description;
  datasetInfo.querySelector(".variant-badge").textContent = variantLabel(manifest.variant);
  datasetInfo.querySelector(".dataset-uuid").textContent = manifest.id;
  datasetInfo.querySelector(".physical-size").textContent =
    formatPhysicalDimensions(manifest.volume.size, manifest.volume.voxelSpacing) || "Physical size unavailable";
  datasetInfo.querySelector(".voxel-size").textContent = `(${formatVoxelDimensions(manifest.volume.size)})`;
  datasetInfo.querySelector(".components").textContent = `${manifest.volume.componentCount} x ${manifest.volume.bytesPerComponent * 8}-bit`;
  const interpretation = manifest.volume.channelInterpretation ?? "independentChannels";
  if (interpretation !== "independentChannels") {
    datasetInfo.querySelector(".components").textContent += ` (${interpretation.toUpperCase()})`;
  }
  datasetInfo.querySelector(".brick-layout").textContent = `${manifest.bricking.brickSize}³, overlap ${manifest.bricking.overlap}`;
  datasetInfo.querySelector(".lod-levels").textContent = String(manifest.levels.length);
  datasetInfo.querySelector(".brick-count").textContent = String(brickCountForManifest(manifest));
  renderDatasetProvenance(datasetInfo.querySelector(".provenance-entries"), manifest.provenance);
}

function brickCountForManifest(manifest) {
  if (Array.isArray(manifest.bricks)) {
    return manifest.bricks.length;
  }
  if (Array.isArray(manifest.brickMetadata?.values)) {
    return Math.floor(manifest.brickMetadata.values.length / 3);
  }
  return (manifest.levels ?? []).reduce((sum, level) => sum + (level.brickTotal ?? 0), 0);
}

async function fetchJSON(url, label = "json") {
  const requestURL = new URL(url, window.location.href);
  requestURL.searchParams.set("cacheBust", String(Date.now()));
  const fetchStart = performance.now();
  const response = await fetch(requestURL, {
    cache: "no-store",
    credentials: "same-origin"
  });
  const fetchMs = performance.now() - fetchStart;
  if (!response.ok) {
    throw new Error(`HTTP ${response.status} while loading ${requestURL}`);
  }
  const bodyStart = performance.now();
  const text = await response.text();
  const bodyMs = performance.now() - bodyStart;
  const parseStart = performance.now();
  const json = JSON.parse(text);
  const parseMs = performance.now() - parseStart;
  logProfileRow(`${label} JSON`, {
    fetchMs,
    bodyMs,
    parseMs,
    bytes: text.length
  });
  return json;
}

async function fetchLZ4JSON(url, label = "lz4-json") {
  const requestURL = new URL(url, window.location.href);
  requestURL.searchParams.set("cacheBust", String(Date.now()));
  const fetchStart = performance.now();
  const response = await fetch(requestURL, {
    cache: "no-store",
    credentials: "same-origin"
  });
  const fetchMs = performance.now() - fetchStart;
  if (!response.ok) {
    throw new Error(`HTTP ${response.status} while loading ${requestURL}`);
  }

  const expectedLength = Number(response.headers.get("X-BorgVR-Uncompressed-Length"));
  if (!Number.isFinite(expectedLength) || expectedLength <= 0) {
    throw new Error("Compressed manifest is missing its uncompressed length.");
  }

  const bodyStart = performance.now();
  const compressed = new Uint8Array(await response.arrayBuffer());
  const bodyMs = performance.now() - bodyStart;
  const decodeStart = performance.now();
  const jsonBytes = decodeAppleLZ4(compressed, expectedLength);
  const decodeMs = performance.now() - decodeStart;
  const parseStart = performance.now();
  const json = JSON.parse(new TextDecoder().decode(jsonBytes));
  const parseMs = performance.now() - parseStart;
  logProfileRow(`${label} LZ4 JSON`, {
    fetchMs,
    bodyMs,
    decodeMs,
    parseMs,
    compressedBytes: compressed.byteLength,
    decodedBytes: jsonBytes.byteLength
  });
  return json;
}

function profilingRequested() {
  const params = new URLSearchParams(window.location.search);
  return params.get("profile") === "1" || params.get("profile") === "true";
}

function logProfileRow(label, values) {
  if (!profilingEnabled) {
    return;
  }
  console.table([{ label, ...values }]);
}

function flattenProfileSnapshot(snapshot) {
  const renderer = snapshot.renderer ?? {};
  const atlas = snapshot.atlas ?? {};
  return [
    {
      section: "network",
      totalMs: atlas.fetchHeaderMs + atlas.fetchBodyMs,
      avgMs: atlas.avgFetchHeaderMsPerBatch + atlas.avgFetchBodyMsPerBatch,
      detail: `${atlas.batchRequests ?? 0} batches, ${atlas.serverBricks ?? 0} bricks, ${atlas.serverMiB?.toFixed?.(1) ?? "0.0"} MiB from server`
    },
    {
      section: "persistent cache",
      totalMs: 0,
      avgMs: 0,
      detail: `${atlas.cacheHits ?? 0} hits (${atlas.cacheHitMiB?.toFixed?.(1) ?? "0.0"} MiB)`
    },
    {
      section: "lz4 decode",
      totalMs: atlas.lz4DecodeMs,
      avgMs: atlas.avgLZ4DecodeMs,
      detail: `${atlas.lz4Bricks ?? 0} bricks`
    },
    {
      section: "upload prepare",
      totalMs: atlas.uploadPrepareMs,
      avgMs: atlas.avgUploadPrepareMs,
      detail: `${atlas.uploadedMiB?.toFixed?.(1) ?? "0.0"} MiB upload data`
    },
    {
      section: "writeTexture",
      totalMs: atlas.uploadSubmitMs,
      avgMs: atlas.avgUploadSubmitMs,
      detail: `${atlas.loads ?? 0} bricks`
    },
    {
      section: "draw CPU",
      totalMs: renderer.drawCpuMs,
      avgMs: renderer.avgDrawCpuMs,
      detail: `${renderer.frames ?? 0} frames`
    },
    {
      section: "readback wait",
      totalMs: renderer.readbackMapMs,
      avgMs: renderer.avgReadbackMapMs,
      detail: `${renderer.requestedBricks ?? 0} requests, ${renderer.readbackOverflows ?? 0} overflows`
    },
    {
      section: "readback process",
      totalMs: renderer.readbackProcessMs,
      avgMs: renderer.avgReadbackProcessMs,
      detail: `${renderer.requestedBricks ?? 0} request ids filtered/enqueued`
    }
  ].map((row) => ({
    section: row.section,
    totalMs: Number(row.totalMs ?? 0).toFixed(2),
    avgMs: Number(row.avgMs ?? 0).toFixed(3),
    detail: row.detail
  }));
}

function variantLabel(variant) {
  switch (variant) {
  case "compressed":
    return "LZ4";
  case "decompressed":
    return "Raw";
  case "stored":
    return "Stored";
  default:
    return variant || "Dataset";
  }
}

function displayDatasetName(dataset) {
  return (dataset.name || dataset.id).replace(/\s+\((LZ4|Raw|Stored)\)$/i, "");
}

function formatPhysicalDimensions(size, voxelSpacing) {
  if (!validDimensions(size) || !validVoxelSpacing(voxelSpacing)) {
    return null;
  }

  const dimensionsMeters = size.map((value, index) => value * voxelSpacing[index]);
  const maximumMeters = Math.max(...dimensionsMeters);
  if (!Number.isFinite(maximumMeters) || maximumMeters <= 0) {
    return null;
  }

  const unit = preferredPhysicalUnit(maximumMeters);
  const formatter = new Intl.NumberFormat(undefined, {
    maximumSignificantDigits: 4
  });
  const values = dimensionsMeters.map((value) => formatter.format(value / unit.meters));
  return `${values.join(" × ")} ${unit.symbol}`;
}

function formatVoxelDimensions(size) {
  if (!validDimensions(size)) {
    return "voxel dimensions unavailable";
  }
  return `${size.join(" × ")} voxels`;
}

function validDimensions(values) {
  return Array.isArray(values) && values.length === 3 &&
    values.every((value) => Number.isInteger(value) && value > 0);
}

function validVoxelSpacing(values) {
  return Array.isArray(values) && values.length === 3 &&
    values.every((value) => Number.isFinite(value) && value > 0);
}

function preferredPhysicalUnit(meters) {
  if (meters >= 1_000) return { meters: 1_000, symbol: "km" };
  if (meters >= 1) return { meters: 1, symbol: "m" };
  if (meters >= 1e-2) return { meters: 1e-2, symbol: "cm" };
  if (meters >= 1e-3) return { meters: 1e-3, symbol: "mm" };
  if (meters >= 1e-6) return { meters: 1e-6, symbol: "µm" };
  if (meters >= 1e-9) return { meters: 1e-9, symbol: "nm" };
  return { meters: 1e-12, symbol: "pm" };
}

function safeFilename(name, fallback = "BorgVR-TransferFunction") {
  const safe = String(name)
    .trim()
    .replace(/[^A-Za-z0-9._-]+/g, "-")
    .replace(/^-+|-+$/g, "");
  return safe || fallback;
}

function clamp(value, min, max) {
  return Math.min(max, Math.max(min, value));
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
