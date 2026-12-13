#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
io="$root/BORGVR-IO"
output=${1:-"${TMPDIR:-/tmp}/borgvr_v5_to_v6"}
xcrun swiftc -O -whole-module-optimization \
  "$io/Vector.swift" "$io/IOExtensions.swift" "$io/BorgVRASTCCodec.swift" \
  "$io/BORGVRMetaData.swift" "$io/BORGVRChannelInterpretation.swift" \
  "$io/BORGVRDataBase.swift" "$io/MemoryMappedFile.swift" "$io/BORGVRFileData.swift" \
  "$io/BorgVRHistogramBuilder.swift" "$root/Tools/DataUpgrade/main.swift" -o "$output"
printf '%s\n' "$output"
