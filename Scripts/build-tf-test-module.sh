#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
BUILD_DIR=$1
MODULE=$2
PACKAGE=${3:-BorgVRTF2DEditor}

# These standalone tests use swiftc without linking the BorgVR app.
swiftc -parse-as-library -swift-version 5 -enable-testing -package-name "$PACKAGE" \
  -module-cache-path "$BUILD_DIR/swift-module-cache" \
  -emit-module -emit-library -static -module-name "$MODULE" -I "$BUILD_DIR" \
  -emit-module-path "$BUILD_DIR/$MODULE.swiftmodule" \
  "$ROOT/Packages/$PACKAGE/Sources/$MODULE"/*.swift \
  -o "$BUILD_DIR/lib$MODULE.a"
