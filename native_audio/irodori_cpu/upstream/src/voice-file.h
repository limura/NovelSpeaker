#pragma once

#include <optional>
#include <string>
#include <vector>

#include "gguf.h"
#include "kernels.h"

namespace irodori {

// How the recordings of a voice are brought before they are encoded: to `lufs`, or, without it, kept as recorded with
// a peak above 1 scaled down, as the runtime's ref_normalize_db of None.
struct VoiceRecipe {
    std::vector<std::string> references;
    std::optional<double> lufs;
};

// speech.cpp's `speech voice` for Irodori-TTS: each recording averaged to mono, resampled to the codec's rate, brought
// to the recipe's loudness and encoded on its own, the latents joined in order, written as a voice file of
// speech.cpp's layout 2 that either program reads. Reads the codec alone from `model`.
void make_voice_file(const Gguf & model, const Kernels & kernels, const VoiceRecipe & recipe, const std::string & path);

// The model file's loudness for references, irodori-tts.reference.lufs.
double model_lufs(const Gguf & model);

}  // namespace irodori
