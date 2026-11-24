#!/bin/bash
set -euo pipefail
# Copy the runtime built by the independent SpeechCppIOSLab prototype.
# Usage: bash scripts/prepare_speechcpp_vendor.sh /path/to/SpeechCppIOSLab
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LAB=${1:?Pass the SpeechCppIOSLab directory after running its Scripts/build-libraries.sh}
DEST="$ROOT/NovelSpeaker/Vendor/SpeechCpp"
test -f "$LAB/Frameworks/SpeechRuntime.xcframework/Info.plist"
test -f "$LAB/MetalResources/iphoneos/default.metallib"
test -f "$LAB/MetalResources/iphonesimulator/default.metallib"
# The checked-in API header must match the binaries before importing them.
cmp "$ROOT/NovelSpeaker/IrodoriSpeech.h" "$LAB/Vendor/speech.cpp/include/speech.h"
mkdir -p "$DEST"
rm -rf "$DEST/SpeechRuntime.xcframework"
cp -R "$LAB/Frameworks/SpeechRuntime.xcframework" "$DEST/"
cp "$LAB/Vendor/speech.cpp/include/speech.h" "$DEST/speech.h"
mkdir -p "$DEST/MetalResources"
cp -R "$LAB/MetalResources/iphoneos" "$LAB/MetalResources/iphonesimulator" "$DEST/MetalResources/"

# Record the exact source and diagnostic patch revision beside the ignored binary artifacts.
cp "$LAB/source-lock.json" "$DEST/source-lock.json"
# Bundle the identity with the binaries; a catalog for another build is not accepted.
cp "$LAB/source-lock.json" "$ROOT/NovelSpeaker/IrodoriRuntimeBuild.json"
cp "$LAB/Vendor/speech.cpp/LICENSE" "$ROOT/NovelSpeaker/SpeechCppLicenses/speech.cpp.txt"
cp "$LAB/Vendor/speech.cpp/ggml/LICENSE" "$ROOT/NovelSpeaker/SpeechCppLicenses/ggml.txt"
