const fs = require("node:fs");
const path = require("node:path");
const os = require("node:os");
const { execFileSync, spawn } = require("node:child_process");

const mode = process.argv[2] || "--local";
const usage = "Usage: Tests/run.sh [--local | --full | --apple | --simulator]";
if (["--help", "-h"].includes(mode)) {
  console.log(usage + "\n  --local (default): standalone scripts, packages, manuals and offline web tests" +
    "\n  --apple: six Xcode builds and server auto-import\n  --simulator: iOS tests on a temporary device" +
    "\n  --full: all groups, including CLI, app integration and WebGPU");
  process.exit(0);
}
if (!["--local", "--full", "--apple", "--simulator"].includes(mode) || process.argv.length > 3) {
  console.error(usage);
  process.exit(2);
}

process.chdir(path.join(__dirname, "../.."));
const testScript = name => path.join(__dirname, "test-" + name + ".sh");
const logs = fs.mkdtempSync(path.join(os.tmpdir(), "borgvr-test-suite-"));
const results = new Map();
const children = new Set();
const appScripts = ["dataset-first-frame", "dataset-lifecycle", "dataset-streaming", "mcp-visualization"];
const simScripts = ["file-picker-simulator", "volume-subbricks-simulator"];
let interrupted = false;

function terminate(child) {
  if (!child.pid) return;
  try { process.kill(-child.pid, "SIGKILL"); }
  catch (error) { if (error.code !== "ESRCH") throw error; }
}
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) {
  process.on(signal, () => {
    interrupted = true;
    for (const child of children) terminate(child);
  });
}

function record(name, state, detail) {
  results.set(name, state);
  console.log(state.padEnd(8), name.padEnd(40), detail);
  return state === "PASS";
}

async function run(name, args, requires, env = {}) {
  if (interrupted) return record(name, "BLOCKED", "interrupted");
  if (requires && results.get(requires) !== "PASS") return record(name, "BLOCKED", requires);
  const started = Date.now();
  const file = path.join(logs, name + ".log");
  const fd = fs.openSync(file, "w");
  const child = spawn(args[0], args.slice(1), {
    detached: true, stdio: ["ignore", fd, fd], env: { ...process.env, ...env },
  });
  fs.closeSync(fd);
  children.add(child);
  let timedOut = false;
  const timer = setTimeout(() => { timedOut = true; terminate(child); }, 15 * 60 * 1000);
  const status = await new Promise(resolve => {
    child.once("error", error => resolve(error.message));
    child.once("close", (code, signal) => resolve(signal || code));
  });
  clearTimeout(timer);
  children.delete(child);
  const duration = ((Date.now() - started) / 1000).toFixed(1) + "s";
  // Exit 77 means a prerequisite is missing, even if part of the test ran.
  const state = status === 0 ? "PASS" : status === 77 ? "BLOCKED" : "FAIL";
  const passed = record(name, state, duration + (status ? " (" + (timedOut ? "timeout" : status) + ")" : ""));
  if (process.env.VERBOSE === "1") console.log(fs.readFileSync(file, "utf8"));
  else if (!passed) console.error(fs.readFileSync(file, "utf8").trimEnd().split("\n").slice(-16).join("\n"));
  return passed;
}

async function localTests() {
  // ASTC codecs already runs the atlas edits and consumes its fixtures.
  const special = new Set([...appScripts, ...simScripts, "volume-atlas-edits", "notebook"]);
  const queue = fs.readdirSync(__dirname).filter(file => /^test-.*\.sh$/.test(file))
    .map(file => file.slice(5, -3)).filter(name => !special.has(name));
  // Start slow compiles first; independent scripts have separate build directories.
  queue.sort((a, b) => Number(b === "volume-conversion") - Number(a === "volume-conversion"));
  async function worker() {
    while (queue.length) {
      const name = queue.shift();
      await run(name, ["sh", testScript(name)]);
    }
  }
  await Promise.all([worker(), worker(), worker()]);
  // File providers can attach FinderInfo to .xctest bundles under .build,
  // which causes codesign to reject them before any tests run.
  const scratch = path.join(logs, "build-SwiftPM");
  try {
    await run("SwiftPM", ["swift", "test", "--package-path", "Tests", "--scratch-path", scratch]);
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true });
  }
  await run("manual-guide", ["perl", "Tests/Documentation/ManualGuideTests.pl"]);
  for (const file of ["Tests/Documentation/ManualLanguageTests.js", "Tests/Web/WebNRRDExportTests.mjs",
                      "Tests/Web/WebTF2DArcTests.mjs"]) {
    await run(path.basename(file), [process.execPath, file]);
  }
}

async function appleTests(buildDir) {
  const products = {};
  for (const [scheme, platform] of [
    ["macOSApp", "platform=macOS"], ["TerminalServerApp", "platform=macOS"],
    ["TerminalConverterApp", "platform=macOS"], ["macOSServer", "platform=macOS"],
    ["iOSApp", "generic/platform=iOS Simulator"], ["VisionApp", "generic/platform=visionOS Simulator"],
  ]) {
    const cmd = ["xcodebuild", "-quiet", "-project", "BorgVR.xcodeproj", "-scheme", scheme,
      "-configuration", "Debug", "-destination", platform, "-derivedDataPath", buildDir,
      "CODE_SIGNING_ALLOWED=NO"];
    if (!await run(scheme, [...cmd, "build"])) continue;
    if (!["macOSApp", "TerminalServerApp", "TerminalConverterApp", "VisionApp"].includes(scheme)) continue;
    try {
      const targets = JSON.parse(execFileSync(cmd[0], [...cmd.slice(1), "-showBuildSettings", "-json"],
        { stdio: ["ignore", "pipe", "pipe"], timeout: 90000, maxBuffer: 8 * 1024 * 1024 }));
      const { TARGET_BUILD_DIR, EXECUTABLE_PATH } = targets.find(t => t.target === scheme).buildSettings;
      const binary = path.join(TARGET_BUILD_DIR, EXECUTABLE_PATH);
      fs.accessSync(binary, fs.constants.X_OK);
      products[scheme] = ["macOSApp", "VisionApp"].includes(scheme) ? TARGET_BUILD_DIR : binary;
    } catch (error) {
      record(scheme, "FAIL", "Cannot locate Debug product: " + error.message);
    }
  }
  const server = products.TerminalServerApp;
  await run("notebook", ["sh", testScript("notebook"), products.macOSApp], "macOSApp");
  await run("ServerAutoImport", [process.execPath, "Tests/Server/ServerAutoImportIntegrationTests.js", server], "TerminalServerApp");
  if (mode === "--apple") return;
  await run("panel-window-lifecycle", ["sh", "Tests/Support/build-panel-window-harness.sh", "--test-lifecycle"]);
  for (const name of [...appScripts, "mcp-catalog", "mcp-http"]) {
    const mcp = name.startsWith("mcp-");
    const script = mcp ? "mcp-visualization" : name;
    await run(name, ["sh", testScript(script), products.macOSApp,
      ...(mcp ? [name.slice(4)] : [])], "macOSApp", { BORGVR_TEST_MODULE_CACHE: path.join(buildDir, "TestModules") });
  }
  for (const file of ["GuidedImportIntegrationTests.js", "TerminalServerEnvironmentTests.js"]) {
    await run(file, [process.execPath, "Tests/Server/" + file, server], "TerminalServerApp");
  }
  for (const name of ["ConverterHelp", "ConverterPhysicalSize", "ImageSequenceConverter", "VFFConverter"]) {
    await run(name, [process.execPath, "Tests/Conversion/" + name + "Tests.cjs", products.TerminalConverterApp], "TerminalConverterApp");
  }
  const upgrader = path.join(logs, "upgrader");
  await run("build-upgrader", ["sh", "Scripts/build-data-upgrader.sh", upgrader]);
  await run("ConverterRepack", [process.execPath, "Tests/Conversion/ConverterRepackTests.cjs", products.TerminalConverterApp, upgrader],
    products.TerminalConverterApp ? "build-upgrader" : "TerminalConverterApp", { BORGVR_TEST_ASTC: "1" });

  const vision = products.VisionApp;
  const app = path.join(vision || buildDir, "BorgVR.app");
  const policyTest = path.join(buildDir, "recording-policy");
  if (await run("build-vision-policy", ["xcrun", "--sdk", "xrsimulator", "swiftc", "-parse-as-library",
    "-target", "arm64-apple-xros26.0-simulator", "-I", vision, "-I", "Packages/BorgVRTF2DEditor/Sources/BorgVRTF2DRaster/include",
    "Tests/Scripting/RecordingPolicyTests.swift", path.join(app, "BorgVR.debug.dylib"), "-Xlinker", "-rpath", "-Xlinker", app,
    "-o", policyTest], "VisionApp")) {
    await withSimulator("xrOS", "Apple-Vision", (id, boot) =>
      run("vision-recording-policy", ["xcrun", "simctl", "spawn", id, policyTest], boot));
  } else {
    record("vision-recording-policy", "BLOCKED", "build-vision-policy");
  }
}

async function withSimulator(platform, deviceType, tests) {
  const boot = "boot-" + platform;
  let id;
  try {
    const devices = JSON.parse(execFileSync("xcrun", ["simctl", "list", "devices", "available", "-j"],
      { timeout: 60000 })).devices;
    // Use an installed device/runtime pair, never install test apps on the user's device.
    for (const [runtime, list] of Object.entries(devices)) {
      if (!runtime.includes("." + platform + "-")) continue;
      const device = list.find(item => item.deviceTypeIdentifier?.includes("." + deviceType + "-"));
      if (!device) continue;
      id = execFileSync("xcrun", ["simctl", "create", "BorgVR Tests " + process.pid,
        device.deviceTypeIdentifier, runtime], { encoding: "utf8", timeout: 60000 }).trim();
      break;
    }
    if (!id) throw new Error("No available simulator for " + platform);
    await run(boot, ["xcrun", "simctl", "bootstatus", id, "-b"]);
  } catch (error) {
    record(boot, "FAIL", error.message);
  }
  try {
    await tests(id, boot);
  } finally {
    if (id) {
      try { execFileSync("xcrun", ["simctl", "delete", id], { timeout: 60000 }); }
      catch (error) { record("delete-" + platform, "FAIL", error.message); }
    }
  }
}

async function main() {
  console.log("BorgVR", mode, "logs:", logs);
  if (mode === "--local" || mode === "--full") await localTests();
  if (mode === "--apple" || mode === "--full") {
    // Keep Xcode's build database separate from the IDE and other runs.
    const derivedData = path.join(logs, "DerivedData");
    try {
      await appleTests(derivedData);
    } finally {
      fs.rmSync(derivedData, { recursive: true, force: true });
    }
  }
  if (mode === "--simulator" || mode === "--full") {
    await withSimulator("iOS", "iPhone", async (id, boot) => {
      for (const name of simScripts) await run(name, ["sh", testScript(name), id], boot);
    });
  }
  if (mode === "--full") {
    await run("WebGPU", [process.execPath, "Tests/Web/WebRenderOptimizationsTests.cjs"],
      null, { WEBGPU_SCREENSHOTS: process.env.WEBGPU_SCREENSHOTS || path.join(logs, "webgpu") });
  }
  fs.writeFileSync(path.join(logs, "summary.json"), JSON.stringify(Object.fromEntries(results), null, 2) + "\n");
  const names = state => [...results].filter(([, value]) => value === state).map(([name]) => name);
  console.log("\nGroups:", names("PASS").length, "passed,", names("FAIL").length, "failed,",
    names("BLOCKED").length, "blocked,", results.size, "total");
  for (const state of ["FAIL", "BLOCKED"]) if (names(state).length) console.log(state, names(state).join(", "));
  if (interrupted || !results.size || names("PASS").length !== results.size) process.exitCode = 1;
  console.log("Logs:", logs);
}
main().catch(error => { console.error(error); process.exitCode = 1; });
