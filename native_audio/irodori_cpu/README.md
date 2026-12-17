# Irodori-TTS CPU bridge

One CPU engine for v5 Small Q4_K, v5 Small-MF Q8_0, and v5 PDD2/PDD4 Q8_0.
The core is irodori-cpu v0.1.7
(`01b1f3188afbc8cb37662b83a2c4091fbd003db9`) with the app's existing Apple
and memory-trimming patches. The PDD-specific changes in `pdd.patch` use
the same optimized linear, attention, and codec kernels: the PDD flow and
cosine time grid, a separate projection head for each fixed step, and the
model's w384-48k codec tensors. RF and MeanFlow use their original sampler
and full-width decoder. The GPU continues to use speech.cpp.

PDD callers pass step count zero to take the model's fixed value. First
PDD weight packing runs during prepare, not open, so it can obey the app's
rolling process CPU budget and stop on cancellation. Once prepared, the
same engine can continue to be used after locking. The bridge still runs
single-threaded and retains the validated two-entry voice cache.

Build/link both arm64 slices against the app's SpeechRuntime (no model
download, app installation, or vendor replacement):

```sh
bash native_audio/irodori_cpu/check-link.sh
```

The build applies `apple.patch` and `trim.patch`, verifies the baseline
against `engine.sha256`, then applies `pdd.patch`. Q4_K unpacking continues
to use the ggml dequantization symbol the app's SpeechRuntime provides.

A matched Mac arm64, single-thread, same-seed/voice/text comparison (three
texts, nine timed runs excluding warmup) took 9.51 → 9.53 s with MF and
21.49 → 21.55 s with Q4_K; all ten PCM fingerprints per model matched
including warmup. PDD2/PDD4 synthesized 47.28 s of audio in 6.68/8.17 s;
device speed, locked playback and device memory usage need separate tests.

The PDD port keeps packed weights resident. In the host probe, post-render
physical footprint was about 740–797 MiB, versus 415–469 MiB with the
earlier low-memory development core. PDD4 scratch-buffer release plus
allocator pressure relief changed the post-render measurement by at most
3 MiB. Repacking DiT between utterances did not reliably lower it and
increased the nine warm runs from 8.25 to 9.75 s. Neither experimental
release policy is enabled. These are Mac process measurements, not iOS
peak memory or evidence of headroom on a device.

## Updating the pinned CPU core

- `upstream/src` is the v0.1.7 source snapshot named above.
  `apple.patch` and `trim.patch` are the existing app-side Apple
  optimizations; `engine.sha256` pins their verified result before PDD.
- The PDD behavior is adapted from irodori-cpu development revision
  `f81ef583fe28158671710f78361595a13dcceb6f` (the 0.2.0 development line,
  not a release tag). No second upstream source tree from that revision is
  built or shipped. The new patch adapts just the timestep calculation and
  output-head selection in the existing `sampler` and `dit`, plus the
  decoder tensor prefix in `codec`. Shape checks, reuse of Apple kernels,
  and packing checkpoints are port code. The Objective-C++ bridge and
  Swift playback/CPU-budget logic belong to the app.
- When rebasing, start from a new pinned snapshot, check which local
  changes upstream already covers, and regenerate/check the baseline
  hashes independently of the PDD patch. Don't fix patch conflicts by
  dropping the Apple optimizations without measuring.
- Before switching the shipped base, compare old/new Mac arm64 builds
  with 1 thread, the same installed model, reference voice, seed, text,
  and steps. Warm up before timing and compare multiple repetitions.
  Check MF Q8_0 (4 steps) and Q4_K (10 steps) against their previous PCM
  fingerprints and wall time; investigate any output or speed regression.
  Render PDD2/PDD4 with the fixed step setting and run the voice design,
  registration, and reading regression tests. Equal duration is not an
  audio-quality check; listen to changed output. Run both slice link
  checks and verify memory and timing on an SE 2 during lock/battery
  playback before release.

## App notices

Settings → Copyrights displays the Apache-2.0 irodori-cpu license separately
from speech.cpp. The header-only ggml inputs retain their own notice. The
generated Unicode tables use Unicode Character Database 15.0.0; see the
bundled Unicode license.
