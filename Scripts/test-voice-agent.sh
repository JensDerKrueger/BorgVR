#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SOURCES="$ROOT/BorgVRAssistant/Sources"
GSC="$ROOT/AppSupport/GSC"
TEMP=$(mktemp -d)
cleanup() {
  rm -rf "$TEMP"
}
trap cleanup EXIT HUP INT TERM
xcrun swiftc -parse-as-library -module-cache-path "$TEMP/policy-modules" \
  "$SOURCES/VoiceAgentAudioSession.swift" \
  "$ROOT/Tests/VoiceAgentAudioSessionTests.swift" -o "$TEMP/audio-session-tests"
"$TEMP/audio-session-tests"
xcrun swiftc -parse-as-library -module-cache-path "$TEMP/policy-modules" \
  "$GSC/GSCRamp.swift" "$SOURCES/VoiceAgentProtocol.swift" "$SOURCES/VoiceAgentMarkdown.swift" \
  "$SOURCES/VoiceAgentAnnotationPolicy.swift" \
  "$ROOT/Tests/VoiceAgentPolicyTests.swift" -o "$TEMP/policy-tests"
"$TEMP/policy-tests"
PREVIEW="$ROOT/BORGVR-Render/Preview"
xcrun swiftc -parse-as-library -module-cache-path "$TEMP/policy-modules" \
  -emit-module -emit-library -static -module-name BorgVRRenderTiming \
  -emit-module-path "$TEMP/BorgVRRenderTiming.swiftmodule" \
  "$ROOT/Packages/BorgVRRenderTiming/Sources/BorgVRRenderTiming/RenderOperationTiming.swift" \
  -o "$TEMP/libBorgVRRenderTiming.a"
xcrun swiftc -parse-as-library -module-cache-path "$TEMP/policy-modules" \
  "$PREVIEW/RenderPreview.swift" -I "$TEMP" -L "$TEMP" -lBorgVRRenderTiming \
  "$ROOT/Tests/RenderPreviewTests.swift" -o "$TEMP/render-preview-tests"
"$TEMP/render-preview-tests"
xcrun swiftc -parse-as-library -module-cache-path "$TEMP/policy-modules" \
  "$SOURCES/VoiceAgentProtocol.swift" "$SOURCES/VoiceAgentAnnotationPolicy.swift" \
  "$GSC"/*.swift "$SOURCES/BorgVRAssistantCore.swift" "$SOURCES/AssistantScriptRuntime.swift" \
  "$SOURCES/AssistantPreviewTools.swift" "$ROOT/AppSupport/Voice/BorgVRVoicePreview.swift" \
  "$PREVIEW/RenderPreview.swift" -I "$TEMP" -L "$TEMP" -lBorgVRRenderTiming \
  "$SOURCES/VoiceAgentModelClient.swift" \
  "$ROOT/Tests/AssistantCoreTests.swift" -o "$TEMP/assistant-core-tests"
cp "$ROOT/BorgVRAssistant/Resources/"*.gsc "$TEMP/"
"$TEMP/assistant-core-tests" "$ROOT/BorgVRAssistant/Resources/assistant-knowledge.json"
if [ "$#" -eq 0 ]; then
  printf 'For native command, TLS and GSC integration, pass <macOS Debug products directory>.\n'
  exit 0
fi
PRODUCTS=${1:?Usage: test-voice-agent.sh <macOS Debug products directory>}
PYTHONPATH="$ROOT/BorgVRAgentServer" python3 -c '
import sys
from pathlib import Path
from configure import create_configuration
create_configuration(Path(sys.argv[1]), "localhost", "127.0.0.1", 8766, "0")
' "$TEMP"
xcrun swiftc -parse-as-library -module-cache-path "$TEMP/modules" -I "$PRODUCTS" \
  -I "$ROOT/Packages/BorgVRTF2DEditor/Sources/BorgVRTF2DRaster/include" \
  "$ROOT/Tests/VoiceAgentTests.swift" "$PRODUCTS/BorgVR.app/Contents/MacOS/BorgVR.debug.dylib" \
  -Xlinker -rpath -Xlinker "$PRODUCTS/BorgVR.app/Contents/MacOS" -o "$TEMP/voice-agent-tests"
"$TEMP/voice-agent-tests" "$ROOT/c60_32.data" "$TEMP"
