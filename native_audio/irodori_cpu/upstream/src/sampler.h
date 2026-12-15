#pragma once

#include <cstdint>
#include <optional>
#include <vector>

#include "dit.h"
#include "gguf.h"

namespace irodori {

/** How a guided sampler forms the branches it guides against; v5 has no joint mode. */
enum class GuidanceMode { Independent, Alternating };

/**
 * What a request asks of an RF model's sampler, as the official sample_euler_rf_cfg() takes it. A MeanFlow model folded
 * the guidance into its training and takes none of it.
 */
struct Guidance {
    /**
     * The scales of the guidance by the text, the speaker, the voice caption and the style; 0 runs no branch without
     * that condition. The tags take their own scale in place of the text's while t is in their range.
     */
    float text = 0, speaker = 0, caption = 0, style = 0, tag = 0;
    GuidanceMode mode = GuidanceMode::Independent;
    /**
     * The times each guidance runs at, from its earliest to max_t, compared in double precision as the runtime compares
     * them: min_t for the text and the speaker, and one of their own for the caption, the style and the tags.
     */
    double min_t = 0, max_t = 0, caption_min_t = 0, style_min_t = 0, tag_min_t = 0;
    bool speaker_noise = false;
    std::optional<float> truncation;
    std::optional<double> rescale_k, rescale_sigma;
    /** The coefficient of Sway Sampling, which bends the schedule; at 0 the schedule is the linear one. */
    float sway = 0;
    /** The factor of the speaker's keys and values in the first `speaker_kv_layers` blocks, at steps from `speaker_kv_min_t`. */
    float speaker_kv_scale = 1, speaker_kv_min_t = 0;
    int speaker_kv_layers = 0;
};

/**
 * The official samplers. A MeanFlow model takes `steps` equal steps from time 1 to 0, each told its interval. An RF
 * model takes Euler steps from 0.999 to 0 on a schedule that Sway Sampling may bend and, while t is in the request's
 * guidance range, adds the guidance against branches of the batch without a condition.
 */
class Sampler {
public:
    Sampler(Dit & dit, const Gguf & model);

    const Guidance & guidance() const { return guidance_; }
    int default_steps() const { return default_steps_; }

    struct Present {
        bool reference = true, caption = false, style = false, tags = false;
    };

    /**
     * Throws RequestError, naming the option, unless the runtime would run `g` in `steps` steps for a request with the
     * conditions `present` as it is asked; a setting that another leaves without effect is refused, as speech.cpp
     * refuses it. Returns the guidance as the runtime runs it, without a scale of a condition the request lacks.
     */
    Guidance check(const Guidance & g, int steps, Present present) const;

    /** The times the sampler visits, steps + 1 of them, computed in float32 as torch computes them. */
    std::vector<float> schedule(int steps, float sway = 0) const;

    /**
     * The branches of step `step`, at time t, the one with every condition first, and the scale of the guidance against
     * each of the others in `scales`, for a text with tags where `tags` says so.
     */
    std::vector<Branch> branches(int step, float t, const Guidance & g, bool tags, std::vector<float> * scales = nullptr) const;

    /** The scale of the speaker's keys and values at step `step` of the schedule `times`. */
    SpeakerScale speaker_scale(const Guidance & g, const std::vector<float> & times, int step) const;

    /**
     * The velocity of step `step` of the schedule `times` after the guidance and the rescaling; `out`, when given,
     * receives the DiT's output for each branch.
     */
    std::vector<float> velocity(const Dit::Prepared & p, const std::vector<float> & x, int64_t frames, const std::vector<float> & times, int step,
                                const Guidance & g, bool tags, std::vector<float> * out = nullptr);

    /** The latent [frames, 32] reached from `noise` in `steps` steps. */
    std::vector<float> sample(const Dit::Prepared & p, std::vector<float> noise, int64_t frames, int steps, const Guidance & g, bool tags);

    /** Whether the tags need a branch of their own, the text without them: their scale is not the text's, or their range starts later. */
    static bool tags_guided(const Guidance & g);

private:
    static float tag_coefficient(const Guidance & g, float t);

    Dit & dit_;
    int default_steps_;
    Guidance guidance_;
};

/** speech.cpp's draw of noise for a seed: mt19937_64, then Box-Muller in double precision. */
std::vector<float> gaussian_noise(uint64_t seed, size_t n);

/**
 * The speaker condition that the branch without the speaker attends to in noise mode: `draw` times the standard
 * deviation of every value of `speaker`, with Bessel's correction and at least 1e-6, as the runtime scales its noise.
 */
std::vector<float> speaker_noise(const std::vector<float> & draw, const std::vector<float> & speaker);

}  // namespace irodori
