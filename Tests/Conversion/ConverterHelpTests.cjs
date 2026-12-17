const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");

const converter = process.argv[2];
assert.ok(converter, "Usage: node Tests/Conversion/ConverterHelpTests.cjs CONVERTER");

function run(args) {
  const result = spawnSync(converter, args, { encoding: "utf8", timeout: 10000 });
  assert.ifError(result.error);
  assert.equal(result.signal, null);
  return result;
}

for (const flag of ["--help", "-h"]) {
  const result = run([flag]);
  assert.equal(result.status, 0);
  assert.equal(result.stderr, "");
  assert.ok(result.stdout.includes("--help"), "Help output should document the help option");
}

for (const args of [[], ["unknown"], ...["D", "S", "Q", "N", "P", "I", "Z", "E", "R", "C"].map(mode => [mode])]) {
  const result = run(args);
  assert.equal(result.status, 1);
  assert.ok(result.stderr.trim(), "Missing error output");
  assert.ok(!result.stdout.includes("--help"), "Usage instructions leaked to stdout");
}

const version = run(["--version"]);
assert.equal(version.status, 0);
assert.match(version.stdout, /\d+\.\d+/);
assert.equal(version.stderr, "");
console.log("Converter help, output streams, error paths and version output passed.");
