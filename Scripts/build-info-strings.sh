#!/bin/sh
set -eu

info="$SCRIPT_OUTPUT_FILE_0"
localized="$SCRIPT_OUTPUT_FILE_1"
mkdir -p "$(dirname "$info")" "$(dirname "$localized")"
plutil -convert xml1 -o "$info" "$SCRIPT_INPUT_FILE_0"
plutil -convert binary1 -o "$localized" "$SCRIPT_INPUT_FILE_1"
if [ "$TARGET_NAME" != VisionApp ]; then
  plutil -remove NSAccessoryTrackingUsageDescription "$localized"
  plutil -remove NSHandsTrackingUsageDescription "$localized"
fi
if [ "$BORGVR_VOICE_INPUT" = YES ]; then
  plutil -insert NSMicrophoneUsageDescription -string "BorgVR uses the microphone when you ask the AI assistant a question." "$info"
  plutil -insert NSSpeechRecognitionUsageDescription -string "BorgVR transcribes your spoken requests for the AI assistant." "$info"
else
  plutil -remove NSMicrophoneUsageDescription "$localized"
  plutil -remove NSSpeechRecognitionUsageDescription "$localized"
fi
