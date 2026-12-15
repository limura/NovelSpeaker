#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

#include "codec.h"
#include "dit.h"
#include "duration.h"
#include "gguf.h"
#include "kernels.h"
#include "sampler.h"
#include "speaker.h"
#include "stages.h"
#include "text-encoder.h"

namespace irodori {

/** A voice: the speaker condition [tokens, dim] the model speaks in, or none for the runtime's no_ref. */
struct Voice {
    std::vector<float> speaker;
    int64_t tokens = 0;
};

/**
 * The official runtime's cut where a sampled latent goes flat (find_flattening_point()): the first frame from which
 * `window` frames, zeros past the end, have a standard deviation under `std_threshold` and a mean within
 * `mean_threshold` of zero. A request that keeps the tail is not cut.
 */
struct TailCut {
    bool keep = false;
    int window = 0;
    float std_threshold = 0, mean_threshold = 0;
};

struct Request {
    std::string text;
    /** The voice caption, which describes the voice of a request without a reference (v5-Small alone). */
    std::string caption;
    /** The style caption, the request's instructions: the way of speaking. */
    std::string style;
    uint64_t seed = 0;
    int steps = 0;  // 0 for the model's default
    LengthOptions length;
    std::optional<Guidance> guidance;  // none for the model's own; a MeanFlow model takes none
    std::optional<TailCut> tail;       // none for the model's own
    /** The sampler's noise [frames, 32] and, in noise mode, the speaker's draw, instead of the seed's (for checks). */
    std::vector<float> noise, speaker_draw;
};

/**
 * Irodori-TTS v5-Small or v5-Small-MF from a text to its 48 kHz samples, in one pass: the text, caption and style
 * conditions, the predicted or fixed length, the sampler, the tail cut and the codec, which decodes only up to its
 * reach past the cut.
 */
class Synthesizer {
public:
    Synthesizer(const Gguf & model, const Kernels & kernels);

    /** The voice of a voice file as `speech voice` writes it: a reference's latent, or a speaker condition itself. */
    Voice load_voice(const std::string & path) const;
    Voice voice_from_latent(const std::vector<float> & latent) const;

    struct Result {
        std::vector<float> samples;
        int frames = 0;
        int64_t tokens = 0;
        double text_seconds = 0, sampling_seconds = 0, codec_seconds = 0;  // text_seconds through the DiT's prepare
        StageCounts stages;
    };

    /** The speech of `r` in `voice`; a request the runtime would refuse throws RequestError naming the option. */
    Result synthesize(const Request & r, const Voice & voice);

    int sample_rate() const { return codec_.sample_rate(); }
    bool meanflow() const { return dit_.meanflow(); }
    bool has_caption() const { return text_.has(Condition::Caption); }
    bool has_style() const { return text_.has(Condition::Style); }
    bool has_tags() const { return tags_; }
    const Guidance & default_guidance() const { return sampler_.guidance(); }
    const TailCut & default_tail() const { return tail_; }
    int default_steps() const { return sampler_.default_steps(); }

private:
    const Gguf & m_;
    TextEncoder text_;
    SpeakerEncoder speaker_;
    Duration duration_;
    Dit dit_;
    Sampler sampler_;
    Codec codec_;
    TailCut tail_;
    std::string caption_prefix_, style_prefix_;
    int64_t caption_max_tokens_ = 0, style_max_tokens_ = 0;
    int latent_dim_;
    bool tags_;
};

}  // namespace irodori
