#pragma once

#include <map>
#include <string>
#include <vector>

#include "gguf.h"
#include "kernels.h"

namespace irodori {

// The encoder of Semantic-DACVAE-Japanese-32dim to its posterior mean, which the official runtime takes as a
// reference's latent: 48 kHz samples to 25 frames a second.
class CodecEncoder {
public:
    CodecEncoder(const Gguf & model, const Kernels & kernels);

    // The latent [frames, 32] of mono audio at sample_rate(): padded at the end by reflection to whole frames, as the
    // runtime pads it, and encoded in windows with enough frames around each that the result is that of the whole.
    std::vector<float> encode(const std::vector<float> & audio) const;

    // The output of the encoder for samples that are whole frames, [samples / hop, 32].
    std::vector<float> encode_frames(const std::vector<float> & samples) const;

    int sample_rate() const { return sample_rate_; }
    int hop() const { return hop_; }
    int latent_dim() const { return latent_dim_; }

private:
    struct Conv {
        Packed w;
        std::vector<float> taps;  // a strided convolution's two halves joined as the taps of one
        const float * bias;
        int64_t in, out, k;
    };

    void add_conv(const std::string & name);
    void add_down(const std::string & name, int64_t stride);
    std::vector<float> run(const std::string & name, const std::vector<float> & x, int64_t t, int64_t dilation = 1) const;
    void snake(const std::string & name, std::vector<float> & x, int64_t t, int64_t c) const;

    const Gguf & m_;
    const Kernels & k_;
    int latent_dim_, hop_, sample_rate_;
    std::vector<int64_t> rates_;
    std::map<std::string, Conv> convs_;
};

}  // namespace irodori
