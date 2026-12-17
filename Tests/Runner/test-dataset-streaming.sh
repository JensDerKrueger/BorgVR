#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
PRODUCTS=${1:?Usage: test-dataset-streaming.sh <macOS Debug products directory>}
TEMP=$(mktemp -d)
trap 'rm -rf "$TEMP"' EXIT

xcrun swiftc -parse-as-library -module-cache-path "${BORGVR_TEST_MODULE_CACHE:-$TEMP/modules}" -I "$PRODUCTS" \
  -I "$ROOT/Packages/BorgVRTF2DEditor/Sources/BorgVRTF2DRaster/include" \
  "$ROOT/Tests/Core/DatasetStreamingProgressTests.swift" \
  "$PRODUCTS/BorgVR.app/Contents/MacOS/BorgVR.debug.dylib" \
  -Xlinker -rpath -Xlinker "$PRODUCTS/BorgVR.app/Contents/MacOS" \
  -o "$TEMP/streaming-tests"
"$TEMP/streaming-tests"
