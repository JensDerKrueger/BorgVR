#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
BUILD_DIR="${TMPDIR:-/tmp}/borgvr-subbrick-tests"
mkdir -p "$BUILD_DIR/swift-module-cache"
sh "$ROOT/Tests/Support/build-tf-test-module.sh" "$BUILD_DIR" BorgVRTF2D
swiftc -parse-as-library -module-cache-path "$BUILD_DIR/swift-module-cache" \
  -I "$BUILD_DIR" -L "$BUILD_DIR" -lBorgVRTF2D \
  -import-objc-header "$ROOT/AppSupport/Rendering/Shaders/ShaderTypes.h" \
  "$ROOT/BORGVR-IO/Vector.swift" "$ROOT/BORGVR-IO/IOExtensions.swift" \
  "$ROOT/BORGVR-IO/BORGVRDataBase.swift" "$ROOT/BORGVR-IO/BorgVRASTCCodec.swift" "$ROOT/BORGVR-IO/BORGVRMetaData.swift" \
  "$ROOT/BORGVR-IO/BORGVRChannelInterpretation.swift" \
  "$ROOT/BORGVR-IO/BorgVRSharedConstants.swift" \
  "$ROOT/Packages/BorgVRTF1DEditor/Sources/BorgVRTF1DEditor/TF1DMix.swift" \
  "$ROOT/BORGVR-Render/Transfer Function 1D/TransferFunction1D.swift" \
  "$ROOT/BORGVR-Render/Transfer Function 2D/RenderTransferFunction2D.swift" \
  "$ROOT/BORGVR-Render/VolumeAtlas/VolumeAtlasSubbrickCache.swift" \
  "$ROOT/Tests/Rendering/VolumeSubbrickTests.swift" -o "$BUILD_DIR/subbrick-tests"
"$BUILD_DIR/subbrick-tests"
