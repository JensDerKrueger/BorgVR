#!/bin/sh
# Precision experiment, not a pass/fail comparison against a tolerance.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
BUILD_DIR="${TMPDIR:-/tmp}/borgvr-tf-compositing-precision-tests"
mkdir -p "$BUILD_DIR/swift-module-cache"

swiftc \
  -parse-as-library \
  -module-cache-path "$BUILD_DIR/swift-module-cache" \
  "$ROOT/Tests/Experiments/TFCompositingPrecisionTests.swift" \
  -o "$BUILD_DIR/tf-compositing-precision-tests"

"$BUILD_DIR/tf-compositing-precision-tests"
