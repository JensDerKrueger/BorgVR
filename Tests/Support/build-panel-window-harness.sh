#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
BUILD_DIR="${TMPDIR:-/tmp}/borgvr-panel-window-harness"
APP="$BUILD_DIR/BorgVR Panel Test.app"
mkdir -p "$APP/Contents/MacOS" "$BUILD_DIR/swift-module-cache"
swiftc -target "$(uname -m)-apple-macosx15.2" -module-cache-path "$BUILD_DIR/swift-module-cache" \
  "$ROOT/macOSApp/MacKeyboardShortcuts.swift" \
  "$ROOT/macOSApp/DockingController.swift" \
  "$ROOT/macOSApp/PanelWindow.swift" \
  "$ROOT/AppSupport/UI/FractionProgressLine.swift" \
  "$ROOT/AppSupport/Rendering/ScreenControlStyle.swift" \
  "$ROOT/macOSApp/NativePanelToolbar.swift" \
  "$ROOT/macOSApp/DockablePanelViews.swift" \
  "$ROOT/Tests/UI/PanelWindowHarness.swift" \
  -o "$APP/Contents/MacOS/PanelWindowHarness"
cp "$ROOT/Tests/UI/PanelWindowHarness-Info.plist" "$APP/Contents/Info.plist"
if [ "${1:-}" = "--test-lifecycle" ]; then
  exec "$APP/Contents/MacOS/PanelWindowHarness" --test-lifecycle
fi
printf '%s\n' "$APP"
