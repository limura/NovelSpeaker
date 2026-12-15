#include "duration.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <stdexcept>
#include <string>
#include <variant>

#include "error.h"

namespace irodori {

namespace {

/** Bit flags of a token's bracket characters, as duration_units.py names them. */
constexpr uint8_t kBracketOpen = 1, kBracketCloseFirst = 2, kBracketInsideAfter = 4, kBracketSelfClosed = 8;

/** duration_units.bracket_code() of a token's string: the flags of its "[" and "]", 0 without either. */
uint8_t bracket_code(const std::string & token) {
    std::string brackets;
    for (char c : token) {
        if (c == '[' || c == ']') brackets += c;
    }
    if (brackets.empty()) return 0;
    uint8_t code = 0;
    const size_t open = brackets.find('[');
    if (open != std::string::npos) {
        code |= kBracketOpen;
        if (brackets.find(']', open + 1) != std::string::npos) code |= kBracketSelfClosed;
    }
    if (brackets.front() == ']') code |= kBracketCloseFirst;
    if (brackets.back() == '[') code |= kBracketInsideAfter;
    return code;
}

std::string number(double v) {
    char s[32];
    std::snprintf(s, sizeof s, "%g", v);
    return s;
}

float softplus(float v) { return v > 20.0f ? v : std::log1p(std::exp(v)); }

}  // namespace

Duration::Duration(const Gguf & model, const Kernels & kernels) : m_(model), linears_(model, kernels, Precision::F32) {
    if (m_.has("irodori-tts.duration.null_caption") && std::get<bool>(m_.values().at("irodori-tts.duration.null_caption"))) {
        throw std::runtime_error("the duration predictor has v4's null caption; only v5 is supported");
    }
    layers_ = (int64_t) m_.u64("irodori-tts.duration.num_layers");
    eps_ = (float) m_.f64("irodori-tts.norm_eps");
    for (int64_t id : m_.ints("irodori-tts.duration.scope_open_ids")) opens_.push_back((int32_t) id);
    for (int64_t id : m_.ints("irodori-tts.duration.scope_close_ids")) closes_.push_back((int32_t) id);
    if (opens_.size() != closes_.size()) throw std::runtime_error("the scope tags do not pair up");
    if (!opens_.empty()) max_log_rate_ = (float) m_.f64("irodori-tts.duration.max_log_rate");
    if (std::get<bool>(m_.values().at("irodori-tts.duration.bracket_units"))) {
        for (const std::string & token : std::get<std::vector<std::string>>(m_.values().at("irodori-tts.tokenizer.tokens"))) {
            brackets_.push_back(bracket_code(token));
        }
    }
    sample_rate_ = (int) m_.u64("speech.sample_rate");
    hop_ = (int) m_.u64("irodori-tts.codec.hop_length");
    min_seconds_ = (float) m_.f64("irodori-tts.length.min_seconds");
    max_seconds_ = (float) m_.f64("irodori-tts.length.max_seconds");
    min_speed_ = (float) m_.f64("irodori-tts.length.min_speed");
    max_speed_ = (float) m_.f64("irodori-tts.length.max_speed");
    min_frames_ = std::max(1, (int) std::ceil(min_seconds_ * sample_rate_ / (double) hop_));
    max_frames_ = std::max(1, (int) std::floor(max_seconds_ * sample_rate_ / (double) hop_));

    linears_.add("duration.in_proj.weight", "duration.in_proj.bias");
    linears_.add("duration.out_proj.weight", "duration.out_proj.bias");
    if (!opens_.empty()) linears_.add("duration.scope_proj.weight", "duration.scope_proj.bias");
    if (!brackets_.empty()) linears_.add("duration.unit_proj.weight", "duration.unit_proj.bias");
    for (int64_t i = 0; i < layers_; i++) {
        const std::string b = "duration.blk." + std::to_string(i) + ".";
        linears_.add(b + "mod.weight", b + "mod.bias");
        for (const char * w : {"caption_mod.weight", "style_mod.weight"}) {
            if (m_.has_tensor(b + w)) linears_.add(b + w);
        }
        for (const char * w : {"ffn_gate", "ffn_up", "ffn_down"}) linears_.add(b + w);
    }
    m_.release({"duration."});
}

TokenLayout Duration::layout(const std::vector<int32_t> & ids) const {
    const int n = (int) ids.size();
    TokenLayout t;
    t.silent.assign((size_t) n, false);
    t.unit.assign((size_t) n, -1);
    if (!brackets_.empty()) {
        // The official build_duration_token_layout() on one row, its cumulative maxima and minima as loops.
        std::vector<uint8_t> code((size_t) n);
        for (int i = 0; i < n; i++) code[(size_t) i] = brackets_[std::min<size_t>((size_t) std::max(ids[(size_t) i], 0), brackets_.size() - 1)];
        std::vector<bool> inside_before((size_t) n, false), closed_at_open((size_t) n, false);
        int last_bracket = -1;
        for (int i = 0; i < n; i++) {
            inside_before[(size_t) i] = last_bracket >= 0 && (code[(size_t) last_bracket] & kBracketInsideAfter);
            if (code[(size_t) i]) last_bracket = i;
        }
        int next = n;
        for (int i = n - 1; i >= 0; i--) {
            const bool next_closes = next < n && (code[(size_t) next] & kBracketCloseFirst);
            if (code[(size_t) i] & kBracketOpen) {
                closed_at_open[(size_t) i] = (code[(size_t) i] & kBracketInsideAfter) ? next_closes : (code[(size_t) i] & kBracketSelfClosed) != 0;
            }
            if (code[(size_t) i]) next = i;
        }
        int last_open = -1, units = 0;
        for (int i = 0; i < n; i++) {
            const bool opens = (code[(size_t) i] & kBracketOpen) != 0;
            if (opens) last_open = i;
            const bool member = (inside_before[(size_t) i] || opens) && last_open >= 0 && closed_at_open[(size_t) last_open];
            if (!member) continue;
            if (opens) {
                units++;
                t.units.push_back({i, i + 1});
            }
            t.silent[(size_t) i] = true;
            t.unit[(size_t) i] = units - 1;
            if (t.units.back().second != i && t.units.back().first != i) throw std::logic_error("a [...] span of the duration predictor is not contiguous");
            t.units.back().second = i + 1;
        }
    }
    for (size_t k = 0; k < opens_.size(); k++) {
        std::vector<int> source((size_t) n, -1), opener;
        // The depth with unmatched closes ignored, and the opening tag that brought each depth to its level.
        int depth = 0;
        for (int i = 0; i < n; i++) {
            const bool open = ids[(size_t) i] == opens_[k], close = ids[(size_t) i] == closes_[k];
            if (open || close) t.silent[(size_t) i] = true;
            if (open) {
                depth++;
                if ((int) opener.size() < depth) opener.resize((size_t) depth, -1);
                opener[(size_t) depth - 1] = i;
            } else if (close) {
                depth = std::max(0, depth - 1);
            } else if (depth > 0) {
                source[(size_t) i] = opener[(size_t) depth - 1];
            }
        }
        t.scope_source.push_back(std::move(source));
    }
    return t;
}

std::vector<float> Duration::token_frames(const std::vector<int32_t> & ids, const std::vector<float> & text, const float * summary,
                                          const std::vector<float> & caption, const std::vector<float> & style) const {
    const int64_t tokens = (int64_t) ids.size();
    // The learned null speaker without a reference.
    const int64_t speaker_dim = m_.tensor("duration.null_speaker").elements();
    std::vector<float> speaker = summary ? std::vector<float>(summary, summary + speaker_dim) : to_f32(m_.tensor("duration.null_speaker"));
    for (float & v : speaker) v = silu(v);
    // The runtime's masked means over the captions' tokens, every one of which is real here.
    auto mean = [](const std::vector<float> & x, int64_t width) {
        std::vector<float> out;
        if (x.empty()) return out;
        const int64_t rows = (int64_t) x.size() / width;
        out.assign((size_t) width, 0.0f);
        for (int64_t r = 0; r < rows; r++) {
            for (int64_t c = 0; c < width; c++) out[(size_t) c] += x[(size_t) (r * width + c)];
        }
        for (float & v : out) v = silu(v / (float) rows);
        return out;
    };
    const int64_t text_dim = (int64_t) text.size() / tokens;
    const std::vector<float> caption_mean = mean(caption, text_dim), style_mean = mean(style, text_dim);

    std::vector<float> h = linears_.apply("duration.in_proj.weight", text, tokens);
    const int64_t dim = linears_.out("duration.in_proj.weight");
    auto rms = [&](const std::vector<float> & x, int64_t rows, const std::string & weight) {
        std::vector<float> y = x;
        const float * w = m_.tensor(weight).f32();
        rms_norm(y.data(), rows, dim, eps_);
        for (int64_t r = 0; r < rows; r++) {
            for (int64_t c = 0; c < dim; c++) y[(size_t) (r * dim + c)] *= w[c];
        }
        return y;
    };
    for (int64_t i = 0; i < layers_; i++) {
        const std::string b = "duration.blk." + std::to_string(i) + ".";
        std::vector<float> mod = linears_.apply(b + "mod.weight", speaker, 1);
        for (const auto & [name, condition] : {std::pair<const char *, const std::vector<float> *>{"caption_mod.weight", &caption_mean},
                                               {"style_mod.weight", &style_mean}}) {
            if (condition->empty()) continue;
            const std::vector<float> m = linears_.apply(b + name, *condition, 1);
            for (size_t j = 0; j < mod.size(); j++) mod[j] += m[j];
        }
        std::vector<float> x = rms(h, tokens, b + "norm");
        for (int64_t r = 0; r < tokens; r++) {
            for (int64_t c = 0; c < dim; c++) {
                float & v = x[(size_t) (r * dim + c)];
                v = v * (mod[(size_t) (dim + c)] + 1.0f) + mod[(size_t) c];
            }
        }
        std::vector<float> a = linears_.apply(b + "ffn_gate", x, tokens);
        const std::vector<float> u = linears_.apply(b + "ffn_up", x, tokens);
        for (size_t j = 0; j < a.size(); j++) a[j] = silu(a[j]) * u[j];
        const std::vector<float> d = linears_.apply(b + "ffn_down", a, tokens);
        for (int64_t r = 0; r < tokens; r++) {
            for (int64_t c = 0; c < dim; c++) h[(size_t) (r * dim + c)] += d[(size_t) (r * dim + c)] * std::tanh(mod[(size_t) (2 * dim + c)]);
        }
    }
    std::vector<float> frames = linears_.apply("duration.out_proj.weight", rms(h, tokens, "duration.out_norm"), tokens);
    for (float & v : frames) v = softplus(v);
    const TokenLayout t = layout(ids);
    if (!opens_.empty()) {
        const std::vector<float> alpha = linears_.apply("duration.scope_proj.weight", rms(h, tokens, "duration.scope_norm"), tokens);
        for (size_t i = 0; i < frames.size(); i++) {
            float log_rate = 0;
            for (const std::vector<int> & source : t.scope_source) log_rate += source[i] >= 0 ? alpha[(size_t) source[i]] : 0.0f;
            frames[i] = frames[i] * std::exp(std::min(max_log_rate_, std::max(-max_log_rate_, log_rate)));
        }
    }
    std::vector<float> units;
    if (!t.units.empty()) {
        std::vector<float> means;
        for (const auto & [first, end] : t.units) {
            for (int64_t c = 0; c < dim; c++) {
                float s = 0;
                for (int r = first; r < end; r++) s += h[(size_t) (r * dim + c)];
                means.push_back(s / (float) (end - first));
            }
        }
        units = linears_.apply("duration.unit_proj.weight", rms(means, (int64_t) t.units.size(), "duration.unit_norm"), (int64_t) t.units.size());
        for (float & v : units) v = softplus(v);
    }
    for (size_t i = 0; i < frames.size(); i++) {
        if (t.silent[i]) frames[i] = 0;
        if (t.unit[i] >= 0) {
            const auto & [first, end] = t.units[(size_t) t.unit[i]];
            frames[i] = frames[i] + units[(size_t) t.unit[i]] / (float) (end - first);
        }
    }
    return frames;
}

float Duration::sum(const std::vector<float> & frames) {
    float total = 0;
    for (float f : frames) total += f;
    return total;
}

void Duration::check(const LengthOptions & o) const {
    if (!(o.speed >= min_speed_ && o.speed <= max_speed_)) {
        throw RequestError("out_of_range", "the speed is " + number(o.speed) + "; Irodori-TTS takes a speed from " + number(min_speed_) + " to " +
                                               number(max_speed_) + ", 1 being its own rate",
                           "speed");
    }
    if (!(o.duration_scale > 0 && std::isfinite(o.duration_scale))) {
        throw RequestError("out_of_range", "the duration scale is " + number(o.duration_scale) + "; give a factor above 0, 1 for the predicted length",
                           "duration_scale");
    }
    if (o.seconds == 0) return;
    if (!(o.seconds >= min_seconds_ && o.seconds <= max_seconds_)) {
        throw RequestError("out_of_range", "the length is " + number(o.seconds) + " s; Irodori-TTS speaks from " + number(min_seconds_) + " to " +
                                               number(max_seconds_) + " s",
                           "seconds");
    }
    if (o.duration_scale != 1) {
        throw RequestError("invalid_argument",
                           "a request fixes the length in seconds or scales the predicted one, not both; leave out seconds or the duration scale", "seconds");
    }
    const double seconds = o.seconds / o.speed;
    if (!(seconds >= min_seconds_ && seconds <= max_seconds_)) {
        throw RequestError("out_of_range", "a length of " + number(seconds) + " s (seconds divided by speed) is outside the " + number(min_seconds_) +
                                               " to " + number(max_seconds_) + " s that Irodori-TTS speaks; ask for a length within them",
                           "seconds");
    }
}

Length Duration::length(const LengthOptions & o, float predicted_sum) const {
    check(o);
    if (o.fixed()) {
        const int64_t samples = std::max<int64_t>(1, (int64_t) (o.seconds / o.speed * sample_rate_));
        return {(int) ((samples + hop_ - 1) / hop_), samples};
    }
    const float predicted = std::expm1(std::log1p(std::max(predicted_sum, 0.0f)));
    const double seconds_per_frame = (double) hop_ / sample_rate_;
    const bool own_rate = o.duration_scale == 1 && o.speed == 1;
    const double frames = std::nearbyint((double) predicted * (o.duration_scale / o.speed));
    // The runtime bounds a longer prediction to the longest length, and the speech squeezed into it loses words
    // (speech.cpp's duration.cpp gives the case). A speed or a scale that brings the length within it is the caller's.
    if (frames > max_frames_ && std::nearbyint(predicted) > max_frames_) {
        throw RequestError("out_of_range", "the text's speech is predicted to last " + number(predicted * seconds_per_frame) + " s" +
                                               (own_rate ? "" : ", " + number(frames * seconds_per_frame) + " s at the speed and duration scale given") +
                                               ", and Irodori-TTS speaks at most " + number(max_seconds_) +
                                               " s in a request; split the text into shorter ones, such as its sentences",
                           "text");
    }
    if (own_rate) {
        const int bounded = (int) std::max((double) min_frames_, frames);
        return {bounded, (int64_t) bounded * hop_};
    }
    if (!(frames >= min_frames_ && frames <= max_frames_)) {
        throw RequestError("out_of_range", "the predicted length of " + number(predicted * seconds_per_frame) + " s, times the duration scale and over " +
                                               "the speed, is " + number(frames * seconds_per_frame) + " s, outside the " + number(min_seconds_) +
                                               " to " + number(max_seconds_) + " s that Irodori-TTS speaks; ask for a length within them",
                           o.duration_scale != 1 ? "duration_scale" : "speed");
    }
    return {(int) frames, (int64_t) frames * hop_};
}

}  // namespace irodori
