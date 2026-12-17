#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
TEMP=$(mktemp -d)
cleanup() {
  rm -rf "$TEMP"
}
trap cleanup EXIT HUP INT TERM
PREVIEW="$ROOT/BORGVR-Render/Preview"
xcrun swiftc -parse-as-library -module-cache-path "$TEMP/modules" \
  -emit-module -emit-library -static -module-name BorgVRRenderTiming \
  -emit-module-path "$TEMP/BorgVRRenderTiming.swiftmodule" \
  "$ROOT/Packages/BorgVRRenderTiming/Sources/BorgVRRenderTiming/RenderOperationTiming.swift" \
  -o "$TEMP/libBorgVRRenderTiming.a"
xcrun swiftc -parse-as-library -module-cache-path "$TEMP/modules" \
  "$PREVIEW/RenderPreview.swift" -I "$TEMP" -L "$TEMP" -lBorgVRRenderTiming \
  "$ROOT/Tests/Rendering/RenderPreviewTests.swift" -o "$TEMP/render-preview-tests"
"$TEMP/render-preview-tests"
