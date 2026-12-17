#!/bin/bash
# Prepare the pinned engine in a disposable directory, then link both iOS slices.
# No install, vendor replacement, or network access.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd -P)"
root="$(cd "$here/../.." && pwd -P)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/nsirodori.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
for sdk in iphoneos iphonesimulator; do
    slice=ios-arm64
    target=arm64-apple-ios15.0
    if [[ "$sdk" == iphonesimulator ]]; then
        slice=ios-arm64-simulator
        target=arm64-apple-ios15.0-simulator
    fi
    archive="$root/NovelSpeaker/Vendor/SpeechCpp/SpeechRuntime.xcframework/$slice/libSpeechRuntime.a"
    sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
    PLATFORM_NAME="$sdk" SDKROOT="$sysroot" IPHONEOS_DEPLOYMENT_TARGET=15.0 \
        SCRIPT_OUTPUT_FILE_0="$tmp/$sdk/irodori-cpu.a" bash "$here/build-app-library.sh"
    xcrun --sdk "$sdk" clang++ -target "$target" -isysroot "$sysroot" \
        -dynamiclib -Wl,-u,_speech_model_load -Wl,-u,_speech_synthesize -Wl,-u,_nsirodori_cpu_open \
        "$tmp/$sdk/irodori-cpu.a" "$archive" \
        -framework Accelerate -framework Foundation -framework Metal -framework MetalKit \
        -o "$tmp/$sdk.dylib"
    xcrun nm -gU "$tmp/$sdk.dylib" > "$tmp/$sdk.nm"
    for symbol in nsirodori_cpu_open nsirodori_cpu_prepare nsirodori_cpu_render nsirodori_cpu_discard dequantize_row_q4_K speech_model_load speech_synthesize; do
        test "$(awk -v symbol="_$symbol" '$NF==symbol{n++} END{print n+0}' "$tmp/$sdk.nm")" -eq 1
    done
    echo "PASS: $target bridge and current SpeechRuntime"
done
