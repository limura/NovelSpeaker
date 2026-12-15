#pragma once

#include <cstdint>
#include <utility>
#include <vector>

#include "gguf.h"
#include "kernels.h"
#include "linear.h"

namespace irodori {

/**
 * What a request asks of the length of its speech: the runtime's `seconds` and `duration_scale`, and
 * Irodori-TTS-Server's `speed`, which divides both to serve OpenAI's speech API.
 */
struct LengthOptions {
    double seconds = 0;  // 0 for the predicted length
    double duration_scale = 1;
    double speed = 1;

    bool fixed() const { return seconds > 0; }
};

/** The latent's frames, and the samples its audio is cut to before the cut where the latent goes flat. */
struct Length {
    int frames = 0;
    int64_t samples = 0;
};

/**
 * Where each token stands among v5's tags, as duration_units.build_duration_token_layout() finds them from the tokens
 * alone: whether it adds no frames of its own (a scope tag, or a token of a closed [...] span), its span, and for each
 * kind of scope the token that opens the innermost one around it.
 */
struct TokenLayout {
    std::vector<bool> silent;
    std::vector<int> unit;                   // the span of each token, or -1
    std::vector<std::pair<int, int>> units;  // each span's first token and its end
    std::vector<std::vector<int>> scope_source;
};

/**
 * The duration predictor of v5: SwiGLU blocks over the text state, each modulated by the speaker's summary and, without
 * a bias, by the means of the voice caption and the style, so that a missing one adds nothing. Each token adds
 * softplus(output) frames; a scope tag (<slow>...</slow>) adds none and scales those of the tokens inside it by a rate
 * its opening tag predicts, and a closed [...] span adds the frames its tokens' mean predicts, in place of theirs.
 */
class Duration {
public:
    Duration(const Gguf & model, const Kernels & kernels);

    /**
     * The frames of each of `ids`, of text state text[ids, 512], with summary the speaker condition's first row or none,
     * and the caption and style states [tokens, 512], empty where the request has none.
     */
    std::vector<float> token_frames(const std::vector<int32_t> & ids, const std::vector<float> & text, const float * summary,
                                    const std::vector<float> & caption = {}, const std::vector<float> & style = {}) const;

    /** The frames summed in float32 one after another, as the runtime sums them. */
    static float sum(const std::vector<float> & frames);

    TokenLayout layout(const std::vector<int32_t> & ids) const;

    /** Throws RequestError, naming the option, unless the runtime takes `options` as given. */
    void check(const LengthOptions & options) const;

    /**
     * The length for checked options: fixed seconds, or the predicted sum through the runtime's float32 log1p and
     * expm1, scaled and rounded to the nearest frame. A prediction past the longest length is refused rather than
     * squeezed into it, where it loses words; at the model's own rate a shorter one is raised to the shortest length.
     */
    Length length(const LengthOptions & options, float predicted_sum) const;

private:
    const Gguf & m_;
    Linears linears_;
    std::vector<int32_t> opens_, closes_;
    std::vector<uint8_t> brackets_;  // each token's bracket code; empty without spans
    int64_t layers_;
    float eps_, max_log_rate_ = 0;
    int sample_rate_, hop_, min_frames_, max_frames_;
    double min_seconds_, max_seconds_, min_speed_, max_speed_;
};

}  // namespace irodori
