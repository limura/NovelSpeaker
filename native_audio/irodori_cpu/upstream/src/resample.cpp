#include "resample.h"

#include <algorithm>
#include <cmath>
#include <numeric>
#include <stdexcept>
#include <string>

namespace irodori {

namespace {

constexpr double kZeroCrossings = 64;
constexpr double kRolloff = 0.9475937167399596;
constexpr double kBeta = 14.769656459379492;
constexpr double kPi = 3.141592653589793;
constexpr int kMaxRatioTerm = 4096;

double bessel_i0(double x) {
    const double q = x * x / 4;
    double sum = 1, term = 1;
    for (int k = 1; term > sum * 1e-17; k++) {
        term *= q / ((double) k * k);
        sum += term;
    }
    return sum;
}

}  // namespace

Resampler::Resampler(int from_rate, int to_rate) {
    const std::string rates = "from " + std::to_string(from_rate) + " Hz to " + std::to_string(to_rate) + " Hz";
    if (from_rate <= 0 || to_rate <= 0) throw std::invalid_argument("cannot resample " + rates + ": a sample rate is a positive number of Hz");
    const int gcd = std::gcd(from_rate, to_rate);
    from_ = from_rate / gcd;
    to_ = to_rate / gcd;
    if (from_ > kMaxRatioTerm || to_ > kMaxRatioTerm) {
        throw std::invalid_argument("cannot resample " + rates + ": their ratio in lowest terms has a term above 4096; convert the audio to "
                                    "a common rate such as 16000, 44100 or 48000 Hz first");
    }
    if (from_ == to_) return;
    // torchaudio's _get_sinc_resample_kernel() step by step, so that each tap is torchaudio's to the last bit or two;
    // the window's beta and its peak i0(beta) are float32, as torchaudio computes them.
    const double base = std::min(from_, to_) * kRolloff;
    width_ = (long long) std::ceil(kZeroCrossings * from_ / base);
    const double scale = base / from_;
    const double beta = (float) kBeta;
    const double peak = (float) bessel_i0(beta);
    const long long span = 2 * width_ + from_;
    std::vector<std::vector<double>> phases((size_t) to_);
    first_.assign((size_t) to_, 0);
    for (int j = 0; j < to_; j++) {
        for (long long k = 0; k < span; k++) {
            const double t = ((double) -j / to_ + (double) (k - width_) / from_) * base;
            if (std::fabs(t) >= kZeroCrossings) continue;
            if (phases[j].empty()) first_[j] = k;
            const double r = t / kZeroCrossings;
            const double window = bessel_i0(beta * std::sqrt(1 - r * r)) / peak;
            const double x = t * kPi;
            phases[j].push_back((x == 0 ? 1.0 : std::sin(x) / x) * (window * scale));
        }
        taps_ = std::max(taps_, (int) phases[j].size());
    }
    kernel_.assign((size_t) to_ * taps_, 0.0);
    for (int j = 0; j < to_; j++) std::copy(phases[j].begin(), phases[j].end(), kernel_.begin() + (ptrdiff_t) j * taps_);
}

size_t Resampler::length(long long n) const {
    // torchaudio rounds n · to / from to float32 before its ceiling.
    return std::min((size_t) std::ceil((float) ((double) n * to_ / from_)), (size_t) (n / from_ + 1) * to_);
}

double Resampler::sample(size_t m, const float * x, long long n) const {
    const int phase = (int) (m % (size_t) to_);
    const long long start = (long long) (m / (size_t) to_) * from_ + first_[phase] - width_;
    const long long lo = std::max(0LL, -start), hi = std::min((long long) taps_, n - start);
    const double * h = kernel_.data() + (size_t) phase * taps_;
    double sum[4] = {0, 0, 0, 0};
    long long r = lo;
    for (; r + 4 <= hi; r += 4) {
        for (int s = 0; s < 4; s++) sum[s] += h[r + s] * x[start + r + s];
    }
    for (; r < hi; r++) sum[0] += h[r] * x[start + r];
    return (sum[0] + sum[1]) + (sum[2] + sum[3]);
}

std::vector<float> Resampler::operator()(std::vector<float> samples) const {
    if (from_ == to_) return samples;
    const long long n = (long long) samples.size();
    std::vector<float> out(length(n));
    for (size_t m = 0; m < out.size(); m++) out[m] = (float) sample(m, samples.data(), n);
    return out;
}

}  // namespace irodori
