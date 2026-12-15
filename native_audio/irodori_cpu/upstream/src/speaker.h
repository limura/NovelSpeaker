#pragma once

#include <vector>

#include "gguf.h"
#include "kernels.h"
#include "linear.h"

namespace irodori {

/** The speaker encoder: a reference's latent to the speaker condition the DiT and the duration predictor read. */
class SpeakerEncoder {
public:
    SpeakerEncoder(const Gguf & model, const Kernels & kernels);

    /** The condition of latent[frames, 32]: the mean of the patches' states first, then each patch's, [1 + patches, dim]. */
    std::vector<float> encode(const std::vector<float> & latent) const;

    int64_t dim() const { return dim_; }

private:
    const Gguf & m_;
    const Kernels & k_;
    Linears linears_;
    int64_t dim_, heads_, layers_, patch_, latent_dim_;
    float eps_, theta_;
};

}  // namespace irodori
