#!/bin/bash
set -euo pipefail
case "${PLATFORM_NAME:-}" in iphoneos|iphonesimulator) ;; *) exit 0;; esac
[[ ${EFFECTIVE_PLATFORM_NAME:-} != -maccatalyst ]] || exit 0
here="$(cd "$(dirname "$0")" && pwd -P)"
out="${SCRIPT_OUTPUT_FILE_0:?}"
root="$(dirname "$out")/IrodoriCPUWork"
mkdir -p "$root"
cd "$here"
fingerprint="$({ find upstream ggml -type f -print | LC_ALL=C sort | while IFS= read -r f; do shasum -a 256 "$f"; done; shasum -a 256 Bridge.mm Bridge.h apple.patch trim.patch pdd.patch engine.sha256 build-app-library.sh; xcrun clang++ --version; printf '%s\n' "$PLATFORM_NAME" "$SDKROOT" "$IPHONEOS_DEPLOYMENT_TARGET"; } | shasum -a 256)"
if [[ -s "$out" && -f "$root/stamp" && "$fingerprint" == "$(cat "$root/stamp")" ]]; then exit 0; fi
tmp="$(mktemp -d "$root/build.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/cpu" "$tmp/gpu-src/ggml"
cp -R upstream/src "$tmp/cpu/"
cp ggml/*.h "$tmp/gpu-src/ggml/"
(cd "$tmp/cpu"
 for patch in apple trim; do git apply --no-index "$here/$patch.patch"; done
 shasum -a 256 -c "$here/engine.sha256" >/dev/null
 git apply --no-index "$here/pdd.patch"
 # The caller is serial and single-threaded. If the BLAS setting unexpectedly
 # changes, propagate an error through the C boundary instead of killing the app.
 sed -i '' 's/if (!pinned) std::terminate();/if (!pinned) throw std::runtime_error("CPU BLAS thread setting unavailable");/' src/kernels/plain.cpp)
target="arm64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}"
[[ "$PLATFORM_NAME" != iphonesimulator ]] || target="$target-simulator"
flags=(-target "$target" -isysroot "$SDKROOT" -std=c++17 -O3 -DNDEBUG -DAPPLE_CODEC_CHUNK=1536 -Dirodori=novelspeaker_irodori_cpu -I"$tmp/cpu/src" -Wno-deprecated-declarations)
xcrun clang++ "${flags[@]}" -c Bridge.mm -o "$tmp/Bridge.o"
for file in "$tmp"/cpu/src/*.cpp "$tmp"/cpu/src/kernels/{dispatch,plain}.cpp; do
  xcrun clang++ "${flags[@]}" -march=armv8.2-a+dotprod -c "$file" -o "$tmp/$(basename "$file").o"
done
xcrun libtool -static -o "$tmp/irodori-cpu.a" "$tmp"/*.o
mv "$tmp/irodori-cpu.a" "$out"
printf '%s\n' "$fingerprint" > "$root/stamp"
