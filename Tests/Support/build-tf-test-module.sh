#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
BUILD_DIR=$1
MODULE=$2
PACKAGE=${3:-BorgVRTF2DEditor}

# These standalone tests use swiftc without linking the BorgVR app.
set -- "$ROOT/Packages/$PACKAGE/Sources/$MODULE"/*.swift
if [ "$MODULE" = BorgVRTF2D ]; then
  RASTER="$ROOT/Packages/$PACKAGE/Sources/BorgVRTF2DRaster"
  mkdir -p "$BUILD_DIR/BorgVRTF2DRaster"
  cp "$RASTER/include/"* "$BUILD_DIR/BorgVRTF2DRaster/"
  xcrun clang -I "$RASTER/include" -c "$RASTER/Raster.c" -o "$BUILD_DIR/Raster.o"
  set -- "$@" "$BUILD_DIR/Raster.o"
fi
swiftc -parse-as-library -swift-version 5 -enable-testing -package-name "$PACKAGE" \
  -module-cache-path "$BUILD_DIR/swift-module-cache" \
  -emit-module -emit-library -static -module-name "$MODULE" -I "$BUILD_DIR" \
  -emit-module-path "$BUILD_DIR/$MODULE.swiftmodule" \
  "$@" \
  -o "$BUILD_DIR/lib$MODULE.a"
