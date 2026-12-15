#!/bin/bash
# Prepare the pinned engine in a disposable directory, then link both iOS slices.
# No install, vendor replacement, or network access.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd -P)"
root="$(cd "$here/../.." && pwd -P)"
upstream="$(cd "${1:?Pass a local irodori-cpu Git checkout containing v0.1.7}" && pwd -P)"
pin=01b1f3188afbc8cb37662b83a2c4091fbd003db9
tmp="$(mktemp -d "${TMPDIR:-/tmp}/nsirodori.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/cpu" "$tmp/gpu-src/ggml"
cp "$here"/ggml/*.h "$tmp/gpu-src/ggml/"
git -C "$upstream" archive "$pin" src | tar -x -C "$tmp/cpu"
(cd "$tmp/cpu"
 for patch in apple trim; do
   git apply --check --no-index "$here/$patch.patch"
   git apply --no-index "$here/$patch.patch"
 done
 shasum -a 256 -c "$here/engine.sha256" >/dev/null)
echo "PASS: 77 pinned engine source files"
for sdk in iphoneos iphonesimulator; do
    slice=ios-arm64
    target=arm64-apple-ios15.0
    if [[ "$sdk" == iphonesimulator ]]; then
        slice=ios-arm64-simulator
        target=arm64-apple-ios15.0-simulator
    fi
    archive="$root/NovelSpeaker/Vendor/SpeechCpp/SpeechRuntime.xcframework/$slice/libSpeechRuntime.a"
    xcrun --sdk "$sdk" clang++ -target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -std=c++17 -march=armv8.2-a+dotprod -O3 -DNDEBUG -DAPPLE_CODEC_CHUNK=1536 \
        -Dirodori=novelspeaker_irodori_cpu -I"$tmp/cpu/src" -Wno-deprecated-declarations \
        -dynamiclib -Wl,-u,_speech_model_load -Wl,-u,_speech_synthesize \
        "$here/Bridge.mm" "$tmp/cpu"/src/*.cpp "$tmp/cpu"/src/kernels/{dispatch,plain}.cpp "$archive" \
        -framework Accelerate -framework Foundation -framework Metal -framework MetalKit \
        -o "$tmp/$sdk.dylib"
    xcrun nm -gU "$tmp/$sdk.dylib" > "$tmp/$sdk.nm"
    for symbol in nsirodori_cpu_open nsirodori_cpu_prepare nsirodori_cpu_render nsirodori_cpu_discard dequantize_row_q4_K speech_model_load speech_synthesize; do
        test "$(awk -v symbol="_$symbol" '$NF==symbol{n++} END{print n+0}' "$tmp/$sdk.nm")" -eq 1
    done
    echo "PASS: $target bridge and current SpeechRuntime"
done
