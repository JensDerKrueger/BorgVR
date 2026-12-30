#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
BUILD_DIR="${TMPDIR:-/tmp}/borgvr-vision-reprojection-depth-tests"
mkdir -p "$BUILD_DIR/swift-module-cache"

swiftc \
  -parse-as-library \
  -module-cache-path "$BUILD_DIR/swift-module-cache" \
  -import-objc-header "$ROOT/AppSupport/Rendering/Shaders/ShaderTypes.h" \
  "$ROOT/BORGVR-Render/Helpers/Tesselation.swift" \
  "$ROOT/AppSupport/Rendering/VolumeBoundingBoxRenderer.swift" \
  "$ROOT/BORGVR-IO/BorgVRSharedConstants.swift" \
  "$ROOT/BORGVR-Render/Hands/VisionHandMesh.swift" \
  "$ROOT/BORGVR-Render/VolumeMarkerPoint.swift" \
  "$ROOT/BORGVR-Render/SpatialPreview.swift" \
  "$ROOT/BORGVR-Render/Hands/SharedHandMeshRenderer.swift" \
  "$ROOT/VisionApp/Rendering/VisionHandMeshRenderer.swift" \
  "$ROOT/VisionApp/Rendering/VisionRayReuseMeasurement.swift" \
  "$ROOT/Tests/Rendering/VisionHandMeshTests.swift" \
  "$ROOT/Tests/Rendering/VisionReprojectionDepthTests.swift" \
  -o "$BUILD_DIR/vision-reprojection-depth-tests"

"$BUILD_DIR/vision-reprojection-depth-tests"
