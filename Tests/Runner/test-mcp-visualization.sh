#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
PRODUCTS=${1:?Usage: test-mcp-visualization.sh <macOS Debug products directory>}
case "${2:-visualization}" in
  visualization)
    set -- "$ROOT/Tests/Scripting/MCPVisualizationTests.swift" "$ROOT/Tests/Scripting/CommandRecordingTests.swift" \
      "$ROOT/Tests/Scripting/RecordingPolicyTests.swift" ;;
  catalog) set -- "$ROOT/Tests/Scripting/MCPCatalogLimitsTests.swift" ;;
  http) set -- "$ROOT/Tests/Scripting/MCPHTTPParsingTests.swift" ;;
  *) echo "Unknown MCP test: $2" >&2; exit 2 ;;
esac
TEMP=$(mktemp -d)
trap 'rm -rf "$TEMP"' EXIT
xcrun swiftc -parse-as-library -module-cache-path "${BORGVR_TEST_MODULE_CACHE:-$TEMP/modules}" -I "$PRODUCTS" \
  -I "$ROOT/Packages/BorgVRTF2DEditor/Sources/BorgVRTF2DRaster/include" \
  "$@" \
  "$PRODUCTS/BorgVR.app/Contents/MacOS/BorgVR.debug.dylib" \
  -Xlinker -rpath -Xlinker "$PRODUCTS/BorgVR.app/Contents/MacOS" \
  -o "$TEMP/mcp-tests"
"$TEMP/mcp-tests" "$ROOT/c60_32.data"
