#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
BUILD=$(mktemp -d "${TMPDIR:-/tmp}/borgvr-notebook.XXXXXXXX")
trap 'rm -rf "$BUILD"' EXIT
swiftc -parse-as-library -module-cache-path "$BUILD/cache" -I "$1" -L "$1" -lBorgVRAssistant \
  "$1/BorgVRRenderTiming.o" "$ROOT/Tests/Core/NotebookTests.swift" -o "$BUILD/tests"
"$BUILD/tests" "$BUILD/store" "$1/BorgVR.app/Contents/Resources"
