#pragma once

#include <vector>

namespace irodori {

// The integrated loudness of mono audio in LUFS (ITU-R BS.1770-4) as audiotools measures it, speech.cpp's port:
// pyloudnorm's K-weighting filters, 400 ms blocks every 100 ms, the last padded with silence, absolute and relative
// gating, and a floor of -70. Audio shorter than 0.5 s is measured padded to 0.5 s.
double integrated_loudness(const std::vector<float> & samples, int sample_rate);

// The official runtime's gain to `target_lufs`, then a scale down when a sample exceeds 1.
std::vector<float> normalize_loudness(const std::vector<float> & samples, int sample_rate, double target_lufs);

// The runtime's ensure_max for a reference it does not normalize.
std::vector<float> bound_peak(std::vector<float> samples);

}  // namespace irodori
