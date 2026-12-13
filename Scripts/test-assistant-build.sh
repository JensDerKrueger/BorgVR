#!/bin/sh
# Inspect a built viewer, not the source tree or stale objects in DerivedData.
set -eu
app=${1:?Usage: test-assistant-build.sh <path-to-app> enabled|disabled}
mode=${2:?Specify enabled or disabled}
case "$mode" in
  enabled|disabled) ;;
  *) exit 2 ;;
esac
root=$app
resources=$app
bin=$app
if [ -d "$app/Contents/MacOS" ]; then
  root="$app/Contents"
  resources="$root/Resources"
  bin="$root/MacOS"
fi
plist="$root/Info.plist"
name=$(plutil -extract CFBundleExecutable raw -o - "$plist")
binary="$bin/$name"
if [ -f "$binary.debug.dylib" ]; then binary="$binary.debug.dylib"; fi
test -s "$binary"
check() {
  label=$1
  shift
  if "$@" >/dev/null 2>&1; then state=enabled; else state=disabled; fi
  if [ "$state" != "$mode" ]; then
    printf '%s: expected %s, got %s\n' "$label" "$mode" "$state" >&2
    exit 1
  fi
}
for key in NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription; do
  check "$key" plutil -extract "$key" raw -o - "$plist"
done
for file in assistant-knowledge.json de.lproj/VoiceAgent.strings de.lproj/KnowledgeEditor.strings; do
  check "$file" test -f "$resources/$file"
done
# Swift metadata remains in optimized binaries even when symbol tables are stripped.
for type in VoiceAgentController BorgVRAssistantCore KnowledgeEditorSession; do
  check "$type" env LC_ALL=C grep -aq "$type" "$binary"
done
printf '%s: assistant %s (code, resources and permissions)\n' "$name" "$mode"
