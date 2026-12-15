#pragma once

#include <cstddef>
#include <vector>

namespace irodori {

// speech.cpp's resampling of a reference, which irodori-cpu's voice files must match: torchaudio.functional.resample()
// with librosa's kaiser_best (64 zero crossings, rolloff 0.9475937167399596, Kaiser beta 14.769656459379492 rounded to
// float32 as torchaudio rounds it), a rational polyphase windowed sinc in double precision, torchaudio's output length
// and zero padding. The official runtime resamples with torchaudio's defaults instead; speech.cpp measured 19.2 dB in
// median SNR between the two latents for recordings at 24 kHz.
class Resampler {
public:
    // Throws for a rate that is not positive and for two rates whose ratio in lowest terms has a term above 4096.
    Resampler(int from_rate, int to_rate);

    std::vector<float> operator()(std::vector<float> samples) const;

private:
    size_t length(long long n) const;
    double sample(size_t m, const float * x, long long n) const;

    int from_ = 1, to_ = 1;
    long long width_ = 0;
    int taps_ = 0;
    std::vector<long long> first_;
    std::vector<double> kernel_;  // [to_][taps_]
};

}  // namespace irodori
