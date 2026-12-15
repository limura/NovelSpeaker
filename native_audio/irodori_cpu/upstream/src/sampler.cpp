#include "sampler.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <string>

#include "error.h"

namespace irodori {

namespace {

/**
 * torch.linspace() on the CPU in float32: the first half from the start, the second from the end. (Its vectorized path
 * can round the last bit of a few points differently; dit_t in the dumps shows the times the official run used.)
 */
std::vector<float> linspace(float start, float end, int64_t n) {
    std::vector<float> out((size_t) n);
    const float step = (end - start) / (float) (n - 1);
    for (int64_t i = 0; i < n; i++) out[(size_t) i] = i < n / 2 ? start + step * (float) i : end - step * (float) (n - i - 1);
    return out;
}

std::string number(double v) {
    char s[32];
    std::snprintf(s, sizeof s, "%g", v);
    return s;
}

/** The shortest decimal that reads back as `v` in float32, as a double: 0.7 for the 0.699999988 a file holds. */
double shortest_decimal(float v) {
    char text[32];
    for (int digits = 1;; digits++) {
        std::snprintf(text, sizeof text, "%.*g", digits, (double) v);
        if ((float) std::strtod(text, nullptr) == v) return std::strtod(text, nullptr);
    }
}

}  // namespace

Sampler::Sampler(Dit & dit, const Gguf & m) : dit_(dit) {
    default_steps_ = (int) m.u64("irodori-tts.sampler.default_steps");
    if (dit.meanflow()) return;
    const std::string p = "irodori-tts.sampler.";
    auto f32 = [&](const std::string & key) { return (float) m.f64(key); };
    guidance_.text = f32(p + "cfg_text");
    guidance_.speaker = f32(p + "cfg_speaker");
    guidance_.min_t = shortest_decimal(f32(p + "cfg_min_t"));
    guidance_.max_t = shortest_decimal(f32(p + "cfg_max_t"));
    if (m.boolean("irodori-tts.caption_condition")) {
        guidance_.caption = f32(p + "cfg_caption");
        guidance_.caption_min_t = shortest_decimal(f32(p + "cfg_min_t_caption"));
    }
    if (m.boolean("irodori-tts.style_condition")) {
        guidance_.style = f32(p + "cfg_style");
        guidance_.style_min_t = shortest_decimal(f32(p + "cfg_min_t_style"));
    }
    if (m.boolean("irodori-tts.text.tags")) {
        guidance_.tag = f32(p + "cfg_tag");
        guidance_.tag_min_t = shortest_decimal(f32(p + "cfg_min_t_tag"));
    }
    guidance_.speaker_kv_min_t = f32(p + "speaker_kv_min_t");
    guidance_.speaker_kv_layers = (int) m.u64("irodori-tts.dit.num_layers");
}

Guidance Sampler::check(const Guidance & g, int steps, Present present) const {
    struct Idle {
        bool present, set;
        const char * option, * what;
    };
    for (const Idle & i : {Idle{present.caption, g.caption != guidance_.caption && g.caption != 0, "cfg_scale_voice_caption", "a voice caption"},
                           Idle{present.caption, g.caption_min_t != guidance_.caption_min_t, "cfg_min_t_voice_caption", "a voice caption"},
                           Idle{present.style, g.style != guidance_.style && g.style != 0, "cfg_scale_instructions", "instructions"},
                           Idle{present.style, g.style_min_t != guidance_.style_min_t, "cfg_min_t_instructions", "instructions"}}) {
        if (!i.present && i.set) {
            throw RequestError("invalid_argument",
                               std::string("a request without ") + i.what + " has nothing for " + i.option + " to guide by, so it has no effect; leave it out",
                               i.option);
        }
    }
    if (!present.reference) {
        // Without a reference the runtime turns the speaker's guidance off and ignores what would steer it.
        const char * idle = g.speaker != guidance_.speaker && g.speaker != 0 ? "cfg_scale_speaker"
                            : g.speaker_noise                                 ? "speaker_uncond_mode"
                            : g.speaker_kv_scale != 1                         ? "speaker_kv_scale"
                                                                              : nullptr;
        if (idle) {
            throw RequestError("invalid_argument",
                               std::string("a request without a reference has no speaker condition, so ") + idle + " has no effect; leave it out", idle);
        }
    }
    if (g.speaker_kv_scale == 1) {
        const char * idle = g.speaker_kv_min_t != guidance_.speaker_kv_min_t    ? "speaker_kv_min_t"
                            : g.speaker_kv_layers != guidance_.speaker_kv_layers ? "speaker_kv_max_layers"
                                                                                 : nullptr;
        if (idle) {
            throw RequestError("invalid_argument", std::string("with speaker_kv_scale at 1 nothing is scaled, so ") + idle + " has no effect; leave it out",
                               idle);
        }
    }
    if (g.rescale_k.has_value() != g.rescale_sigma.has_value()) {
        const char * missing = g.rescale_k ? "rescale_sigma" : "rescale_k";
        throw RequestError("invalid_argument", std::string("the rescaling takes rescale_k and rescale_sigma together; give ") + missing + " as well",
                           missing);
    }
    if (g.min_t > g.max_t) {
        throw RequestError("invalid_argument",
                           "cfg_min_t is " + number(g.min_t) + " and cfg_max_t " + number(g.max_t) +
                               ", so the guidance runs at no step; give a cfg_min_t no greater than cfg_max_t",
                           "cfg_min_t");
    }
    struct Range {
        bool guided;
        double min_t;
        const char * option;
    };
    // The range of a condition the request lacks, or does not guide, runs at no step whatever it is.
    for (const Range & range : {Range{present.caption && g.caption > 0, g.caption_min_t, "cfg_min_t_voice_caption"},
                                Range{present.style && g.style > 0, g.style_min_t, "cfg_min_t_instructions"},
                                Range{present.tags && g.tag > 0, g.tag_min_t, "cfg_min_t_tag"}}) {
        if (range.guided && range.min_t > g.max_t) {
            throw RequestError("invalid_argument",
                               std::string(range.option) + " is " + number(range.min_t) + " and cfg_max_t " + number(g.max_t) +
                                   ", so that guidance runs at no step; give one no greater than cfg_max_t",
                               range.option);
        }
    }
    Guidance run = g;
    if (!present.reference) run.speaker = 0;
    if (!present.caption) run.caption = 0;
    if (!present.style) run.style = 0;
    const bool speaker = run.speaker > 0;
    if (run.text <= 0 && !speaker && run.caption <= 0 && run.style <= 0 && !(present.tags && run.tag > 0)) {
        // Without a scale above 0 for a condition the request has, the runtime runs no guidance and ignores how it
        // would have run.
        const char * idle = g.mode != guidance_.mode     ? "cfg_guidance_mode"
                            : g.min_t != guidance_.min_t ? "cfg_min_t"
                            : g.max_t != guidance_.max_t ? "cfg_max_t"
                            : g.speaker_noise            ? "speaker_uncond_mode"
                                                         : nullptr;
        if (idle) {
            throw RequestError("invalid_argument",
                               std::string("with no scale above 0 for a condition of the request no guidance runs, so ") + idle + " has no effect; leave it out",
                               idle);
        }
    }
    if (g.speaker_noise && !speaker) {
        throw RequestError("invalid_argument",
                           "speaker_uncond_mode noise fills the branch without the speaker, which the guidance runs only with cfg_scale_speaker above "
                           "0; leave it out or give a cfg_scale_speaker",
                           "speaker_uncond_mode");
    }
    const std::vector<float> t = schedule(steps, g.sway);
    for (size_t i = 0; i + 1 < t.size(); i++) {
        if (!(t[i] > t[i + 1])) {
            throw RequestError("out_of_range",
                               "a sway_coeff of " + number(g.sway) + " leaves steps " + std::to_string(i) + " and " + std::to_string(i + 1) + " of " +
                                   std::to_string(steps) + " at the same time; give a coefficient nearer to 0",
                               "sway_coeff");
        }
    }
    return run;
}

std::vector<float> Sampler::schedule(int steps, float sway) const {
    if (dit_.meanflow()) return linspace(1.0f, 0.0f, (int64_t) steps + 1);
    // Sway Sampling (F5-TTS) as the runtime bends the linear schedule, in float32; RF then starts just short of pure noise.
    std::vector<float> t = linspace(0.0f, 1.0f, (int64_t) steps + 1);
    // Python's 0.5 * math.pi, which torch rounds to float32 to multiply a float32 tensor.
    const float half_pi = (float) 1.5707963267948966;
    for (float & u : t) {
        const float bend = std::cos(half_pi * u) + u - 1.0f;
        u = std::min(1.0f, std::max(0.0f, u + sway * bend));
        u = (1.0f - u) * 0.999f;
    }
    return t;
}

bool Sampler::tags_guided(const Guidance & g) {
    const float text = std::max(0.0f, g.text);
    return g.tag != text || (text > 0 && g.tag_min_t > g.min_t);
}

float Sampler::tag_coefficient(const Guidance & g, float t) {
    const double at = t, start = std::max(g.tag_min_t, g.min_t);
    return (start <= at && at <= g.max_t ? g.tag : 0.0f) - (g.text > 0 && g.min_t <= at && at <= g.max_t ? g.text : 0.0f);
}

std::vector<Branch> Sampler::branches(int step, float t, const Guidance & g, bool tags, std::vector<float> * scales) const {
    std::vector<Branch> out(1);
    if (scales) scales->clear();
    if (dit_.meanflow()) return out;
    enum class Condition { Text, Speaker, Caption, Style, Tag };
    struct Guide {
        Condition condition;
        float scale;
        double min_t;
    };
    // The runtime's order: the text's guidance added first, then the speaker's, the caption's, the style's and the tags'.
    std::vector<Guide> enabled;
    if (g.text > 0) enabled.push_back({Condition::Text, g.text, g.min_t});
    if (g.speaker > 0) enabled.push_back({Condition::Speaker, g.speaker, g.min_t});
    if (g.caption > 0) enabled.push_back({Condition::Caption, g.caption, g.caption_min_t});
    if (g.style > 0) enabled.push_back({Condition::Style, g.style, g.style_min_t});
    // The tags' branch takes the text without them; its coefficient may be negative, where the text's guidance runs and
    // the tags' does not.
    const bool tagged = tags && tags_guided(g);
    const auto active = [&](const Guide & e) { return e.min_t <= (double) t && (double) t <= g.max_t; };
    const float tag_scale = tagged ? tag_coefficient(g, t) : 0.0f;
    auto add = [&](Condition c, float scale) {
        Branch b;
        if (c == Condition::Text) b.text = false;
        if (c == Condition::Speaker) b.speaker = g.speaker_noise ? Branch::Speaker::Noise : Branch::Speaker::Left;
        if (c == Condition::Caption) b.caption = false;
        if (c == Condition::Style) b.style = false;
        if (c == Condition::Tag) b.tags = false;
        out.push_back(b);
        if (scales) scales->push_back(scale);
    };
    if (g.mode == GuidanceMode::Independent) {
        for (const Guide & e : enabled) {
            if (active(e)) add(e.condition, e.scale);
        }
        if (tag_scale != 0) add(Condition::Tag, tag_scale);
        return out;
    }
    // Alternating: the turns go round the conditions guided at this step, the tags' riding on the text's; the runtime
    // counts the steps without guidance too.
    std::vector<Condition> turns;
    for (Condition c : {Condition::Text, Condition::Speaker, Condition::Caption, Condition::Style}) {
        const auto e = std::find_if(enabled.begin(), enabled.end(), [&](const Guide & x) { return x.condition == c; });
        if ((e != enabled.end() && active(*e)) || (c == Condition::Text && tag_scale != 0)) turns.push_back(c);
    }
    if (turns.empty()) return out;
    const Condition turn = turns[(size_t) step % turns.size()];
    const auto e = std::find_if(enabled.begin(), enabled.end(), [&](const Guide & x) { return x.condition == turn; });
    if (e != enabled.end() && active(*e)) add(turn, e->scale);
    if (turn == Condition::Text && tag_scale != 0) add(Condition::Tag, tag_scale);
    return out;
}

SpeakerScale Sampler::speaker_scale(const Guidance & g, const std::vector<float> & times, int step) const {
    // The runtime scales the keys and values once and restores them after the step from which the time falls below
    // speaker_kv_min_t: a step is scaled when it starts at or above it, and every step when the first starts below it.
    if (g.speaker_kv_scale == 1 || !(times[(size_t) step] >= g.speaker_kv_min_t || times[0] < g.speaker_kv_min_t)) return {};
    return {g.speaker_kv_scale, g.speaker_kv_layers};
}

std::vector<float> Sampler::velocity(const Dit::Prepared & p, const std::vector<float> & x, int64_t frames, const std::vector<float> & times,
                                     int step, const Guidance & g, bool tags, std::vector<float> * out) {
    const float t = times[(size_t) step], t_next = times[(size_t) step + 1];
    std::vector<float> scales;
    const std::vector<Branch> b = branches(step, t, g, tags, &scales);
    std::vector<float> v = dit_.velocity(x, frames, t, t - t_next, p, b, speaker_scale(g, times, step));
    if (out) *out = v;
    const size_t n = x.size();
    if (b.size() > 1) {
        std::vector<float> guided(v.begin(), v.begin() + (std::ptrdiff_t) n);
        for (size_t k = 1; k < b.size(); k++) {
            const float scale = scales[k - 1];
            for (size_t i = 0; i < n; i++) guided[i] = guided[i] + scale * (v[i] - v[k * n + i]);
        }
        v = std::move(guided);
    }
    if (g.rescale_k && (double) t < 1.0) {
        // The runtime's temporal_score_rescale(): the ratio in double precision, as Python computes it, and the velocity
        // in float32 with the ratio and 1 - t rounded to it.
        const double one_minus_t = 1.0 - (double) t, snr = one_minus_t * one_minus_t / ((double) t * (double) t);
        const double sigma_sq = *g.rescale_sigma * *g.rescale_sigma;
        const float ratio = (float) ((snr * sigma_sq + 1.0) / (snr * sigma_sq / *g.rescale_k + 1.0)), omt = (float) one_minus_t;
        for (size_t i = 0; i < n; i++) v[i] = (ratio * (omt * v[i] + x[i]) - x[i]) / omt;
    }
    return v;
}

std::vector<float> Sampler::sample(const Dit::Prepared & p, std::vector<float> x, int64_t frames, int steps, const Guidance & g, bool tags) {
    const std::vector<float> times = schedule(steps, g.sway);
    if (g.truncation) {
        for (float & v : x) v = v * *g.truncation;
    }
    for (int i = 0; i < steps; i++) {
        const std::vector<float> v = velocity(p, x, frames, times, i, g, tags);
        const float dt = times[(size_t) i + 1] - times[(size_t) i];
        for (size_t j = 0; j < x.size(); j++) x[j] = x[j] + v[j] * dt;
    }
    return x;
}

std::vector<float> gaussian_noise(uint64_t seed, size_t n) {
    std::mt19937_64 rng(seed);
    std::vector<float> out(n);
    constexpr double kTwoPi = 6.283185307179586;
    for (size_t i = 0; i < n; i += 2) {
        // Uniform on (0, 1]: 53 random bits, offset so that the logarithm never sees zero.
        const double u1 = ((rng() >> 11) + 1.0) * 0x1.0p-53, u2 = (rng() >> 11) * 0x1.0p-53;
        const double r = std::sqrt(-2.0 * std::log(u1));
        out[i] = (float) (r * std::cos(kTwoPi * u2));
        if (i + 1 < n) out[i + 1] = (float) (r * std::sin(kTwoPi * u2));
    }
    return out;
}

std::vector<float> speaker_noise(const std::vector<float> & draw, const std::vector<float> & speaker) {
    // torch's std() of a float32 tensor accumulates in double precision.
    double sum = 0;
    for (float v : speaker) sum += v;
    const double mean = sum / (double) speaker.size();
    double squares = 0;
    for (float v : speaker) squares += ((double) v - mean) * ((double) v - mean);
    const float deviation = std::max((float) std::sqrt(squares / (double) (speaker.size() - 1)), 1e-6f);
    std::vector<float> out(draw.size());
    for (size_t i = 0; i < draw.size(); i++) out[i] = draw[i] * deviation;
    return out;
}

}  // namespace irodori
