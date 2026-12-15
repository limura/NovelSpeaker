# Irodori-TTS CPU bridge (integration in progress)

The new C/Objective-C++ boundary is not yet included in the application target.
Use the Apple/trim port based on irodori-cpu v0.1.7
(01b1f3188afbc8cb37662b83a2c4091fbd003db9), not the bench app. The CPU
translation units and bridge share the renamed C++ namespace
(`-Dirodori=novelspeaker_irodori_cpu`); use Accelerate, arm64 dot product
and `APPLE_CODEC_CHUNK=1536` as in the handoff. Existing SpeechRuntime owns
the ggml quantization symbol; do not link a second copy. Validate the
exact MF Q8_0 artifact, storefront, and supported CPU/OS before opening.
Do not add this to a shipped target until runtime capability checks, native
failure paths and the app's playback/asset ownership have been wired and tested.

First integration target: foreground MF Q8_0, four steps, CPU one thread,
existing text chunks and once-only sentence pause, CPU-specific audio cache.
Then reuse the prepared plan for background admission and resume at the same
block on queue underflow. Preserve the existing GPU path. Short-utterance
and truncation experiments are not part of this change.

Run the link check against a local clone containing the pinned upstream commit:

```sh
bash native_audio/irodori_cpu/check-link.sh /path/to/irodori-cpu
```

It archives the upstream revision (not the clone's working changes), applies
`apple.patch` and `trim.patch`, verifies 77 files against `engine.sha256`,
and tests both arm64 slices against the existing SpeechRuntime. It does not
replace artifacts, install an app, download weights, or run synthesis.
The patches identify modified upstream sources; `LICENSE` is the upstream
Apache-2.0 license. The header-only ggml inputs retain their separate license.

## App notices

Settings → Copyrights displays irodori-cpu separately from speech.cpp and
loads the unabridged upstream Apache-2.0 text from the app bundle.
The pinned upstream revision has no separate NOTICE file. The vendored ggml
headers use the same notice already bundled as `ggml.txt`.

The generated `src/unicode-data.inc` uses Unicode Character Database 15.0.0.
The bundled `Unicode-15.0.0.txt` contains the Unicode Data Files and Software
copyright and permission notice as preserved in the Unicode Consortium's
[ICU 72.1 release](https://github.com/unicode-org/icu/blob/release-72-1/icu4c/LICENSE)
(the section before the unrelated ICU third-party notices). This is a data
attribution, not a claim that this app bundles ICU 72.1.
