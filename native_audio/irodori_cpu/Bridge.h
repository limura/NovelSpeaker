#pragma once
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

// All lifecycle and synthesis calls are serialized on the caller's side.
// A plan belongs to its engine and must be discarded before closing it.
// Returning nonzero from the optional synchronous checkpoint cancels the
// operation. The callback is never kept after prepare or render returns.
typedef struct NSIrodoriCPUEngine NSIrodoriCPUEngine;
typedef struct NSIrodoriCPUPlan NSIrodoriCPUPlan;
typedef int (*NSIrodoriCPUCheckpoint)(void *context);
typedef enum {
    NSIrodoriCPUOK = 0,
    NSIrodoriCPUUnsupported = 1,
    NSIrodoriCPUInvalidInput = 2,
    NSIrodoriCPUCancelled = 3,
    NSIrodoriCPUOutOfMemory = 4,
    NSIrodoriCPUFailed = 5
} NSIrodoriCPUStatus;
NSIrodoriCPUStatus nsirodori_cpu_open(const char *model, NSIrodoriCPUEngine **out);
// Optional diagnostic points to a static category, never to an exception or path.
NSIrodoriCPUStatus nsirodori_cpu_open_with_diagnostic(const char *model, NSIrodoriCPUEngine **out, const char **diagnostic);
void nsirodori_cpu_close(NSIrodoriCPUEngine *engine);
NSIrodoriCPUStatus nsirodori_cpu_prepare(NSIrodoriCPUEngine *engine, const char *voice, const char *voice_sha256,
                                       const char *text, const char *style, uint64_t seed, int steps,
                                       NSIrodoriCPUCheckpoint checkpoint, void *context,
                                       NSIrodoriCPUPlan **out, int *frames);
// PDD uses steps=0 (the model-fixed value). Caption describes an unreferenced voice.
NSIrodoriCPUStatus nsirodori_cpu_prepare_caption(NSIrodoriCPUEngine *engine, const char *caption,
                                               const char *text, uint64_t seed, int steps,
                                               NSIrodoriCPUCheckpoint checkpoint, void *context,
                                               NSIrodoriCPUPlan **out);
// Reads the codec only. Close the synthesis engine first on small-memory devices.
NSIrodoriCPUStatus nsirodori_cpu_make_voice(const char *model, const char *reference,
                                           const char *destination, NSIrodoriCPUCheckpoint checkpoint, void *context);
// A render attempt consumes the plan's payload (including on cancellation).
// The caller must still discard the handle. On success, free PCM with the
// matching function below. Samples are mono Float32, 48 kHz.
NSIrodoriCPUStatus nsirodori_cpu_render(NSIrodoriCPUEngine *engine, NSIrodoriCPUPlan *plan,
                                      NSIrodoriCPUCheckpoint checkpoint, void *context,
                                      float **samples, size_t *count);
void nsirodori_cpu_discard(NSIrodoriCPUPlan *plan);
void nsirodori_cpu_free_pcm(float *samples);
#ifdef __cplusplus
}
#endif
