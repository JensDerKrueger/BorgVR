#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
BUILD=$(mktemp -d "${TMPDIR:-/tmp}/borgvr-research.XXXXXXXX")
trap 'rm -rf "$BUILD"' EXIT
cd "$ROOT"
swiftc -module-cache-path "$BUILD/cache" \
  BORGVR-IO/Vector.swift BORGVR-IO/IOExtensions.swift BORGVR-IO/BorgVRASTCCodec.swift \
  BORGVR-IO/BORGVRMetaData.swift BORGVR-IO/BORGVRChannelInterpretation.swift \
  BORGVR-IO/BORGVRDataBase.swift BORGVR-IO/MemoryMappedFile.swift BORGVR-IO/BORGVRFileData.swift \
  BORGVR-IO/BorgVRScalarWindow.swift Research/*.swift TerminalServerApp/Research*.swift \
  Tests/Core/ResearchTests.swift -o "$BUILD/tests"
"$BUILD/tests" "$BUILD"
