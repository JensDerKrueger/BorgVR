#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
BUILD_DIR="${TMPDIR:-/tmp}/borgvr-transfer-function-editor-tests"
mkdir -p "$BUILD_DIR/swift-module-cache"
sh "$ROOT/Tests/Support/build-tf-test-module.sh" "$BUILD_DIR" BorgVRTF1DEditor BorgVRTF1DEditor
sh "$ROOT/Tests/Support/build-tf-test-module.sh" "$BUILD_DIR" BorgVRTF2D
sh "$ROOT/Tests/Support/build-tf-test-module.sh" "$BUILD_DIR" BorgVRTF2DEditor

swiftc \
  -swift-version 5 \
  -I "$BUILD_DIR" -L "$BUILD_DIR" -lBorgVRTF1DEditor -lBorgVRTF2DEditor -lBorgVRTF2D \
  -module-cache-path "$BUILD_DIR/swift-module-cache" \
  -import-objc-header "$ROOT/AppSupport/Rendering/Shaders/ShaderTypes.h" \
  "$ROOT/BORGVR-IO/Vector.swift" \
  "$ROOT/BORGVR-IO/IOExtensions.swift" \
  "$ROOT/BORGVR-IO/BORGVRDataBase.swift" \
  "$ROOT/BORGVR-IO/BorgVRASTCCodec.swift" "$ROOT/BORGVR-IO/BORGVRMetaData.swift" \
  "$ROOT/BORGVR-IO/BORGVRChannelInterpretation.swift" \
  "$ROOT/BORGVR-IO/BorgVRSharedConstants.swift" \
  "$ROOT/BORGVR-Render/Transfer Function 1D/TransferFunction1D.swift" \
  "$ROOT/BORGVR-Render/Transfer Function 1D/TransferFunction1DUI.swift" \
  "$ROOT/AppSupport/Rendering/TransferFunctionEditorView.swift" \
  "$ROOT/macOSApp/PanelWindow.swift" \
  "$ROOT/Tests/UI/TransferFunctionEditorTests.swift" \
  -o "$BUILD_DIR/transfer-function-editor-tests"

if ! OS_ACTIVITY_DT_MODE=YES "$BUILD_DIR/transfer-function-editor-tests" > "$BUILD_DIR/runtime.log" 2>&1; then
  cat "$BUILD_DIR/runtime.log"
  exit 1
fi
if grep -Eq 'Publishing changes from within view updates|Modifying state during view update' "$BUILD_DIR/runtime.log"; then
  cat "$BUILD_DIR/runtime.log"
  exit 1
fi
printf 'macOS TF editor: channel selection and runtime diagnostics passed\n'
