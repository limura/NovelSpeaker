#pragma once

#include <string>
#include <vector>

namespace irodori {

// A WAVE file's samples as float, channels interleaved, scaled as torchaudio.load() scales them (speech.cpp's reader).
struct Wav {
    int sample_rate = 0;
    int channels = 0;
    std::vector<float> samples;

    std::vector<float> mono() const;
};

// 16-, 24- or 32-bit integer PCM or 32-bit float; anything else throws.
Wav read_wav(const std::string & path);

// Mono 16-bit PCM, clipped to [-1, 1].
void write_wav(const std::string & path, const std::vector<float> & samples, int sample_rate);

}  // namespace irodori
