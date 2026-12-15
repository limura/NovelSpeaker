#include "options.h"

#include <algorithm>
#include <cfloat>
#include <climits>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <variant>

#include "error.h"

namespace irodori {

namespace {

constexpr double kMaxSeed = 9007199254740991.0;  // 2^53 - 1, the largest integer a JSON number holds exactly

std::string number(double v) {
    char s[32];
    std::snprintf(s, sizeof s, "%g", v);
    return s;
}

}  // namespace

Options::Options(const Gguf & m, const Synthesizer & synth) : synth_(synth) {
    const bool rf = !synth.meanflow(), caption = synth.has_caption(), style = synth.has_style(), tags = synth.has_tags();
    const double inf = INFINITY;
    const int longest = (int) std::floor(m.f64("irodori-tts.length.max_seconds") * (double) m.u64("speech.sample_rate") /
                                         (double) m.u64("irodori-tts.codec.hop_length"));
    const double layers = (double) m.u64("irodori-tts.dit.num_layers");
    struct Row {
        const char * name;
        bool taken;
        Spec spec;
    };
    // speech.cpp's ranges: a float option the runtime computes with in float32 is bounded to the floats.
    const Row rows[] = {
        {"voice", true, {Type::String, -inf, inf, false, {}}},
        {"language", true, {Type::String, -inf, inf, false, {"auto", "ja"}}},
        {"seed", true, {Type::Int, 0, kMaxSeed, false, {}}},
        {"steps", true, {Type::Int, 1, (double) INT_MAX, false, {}}},
        {"speed", true, {Type::Float, -inf, inf, false, {}}},
        {"seconds", true, {Type::Float, -inf, inf, false, {}}},
        {"duration_scale", true, {Type::Float, 0, inf, true, {}}},
        {"instructions", style, {Type::String, -inf, inf, false, {}}},
        {"voice_caption", caption, {Type::String, -inf, inf, false, {}}},
        {"keep_tail", true, {Type::Bool, -inf, inf, false, {}}},
        {"tail_window_size", true, {Type::Int, 1, (double) longest, false, {}}},
        {"tail_std_threshold", true, {Type::Float, FLT_MIN, FLT_MAX, false, {}}},
        {"tail_mean_threshold", true, {Type::Float, FLT_MIN, FLT_MAX, false, {}}},
        {"cfg_scale_text", rf, {Type::Float, 0, FLT_MAX, false, {}}},
        {"cfg_scale_speaker", rf, {Type::Float, 0, FLT_MAX, false, {}}},
        {"cfg_guidance_mode", rf, {Type::String, -inf, inf, false, {"independent", "alternating"}}},
        {"cfg_min_t", rf, {Type::Float, 0, 1, false, {}}},
        {"cfg_max_t", rf, {Type::Float, 0, 1, false, {}}},
        {"truncation_factor", rf, {Type::Float, FLT_MIN, FLT_MAX, false, {}}},
        {"rescale_k", rf, {Type::Float, FLT_MIN, FLT_MAX, false, {}}},
        {"rescale_sigma", rf, {Type::Float, FLT_MIN, FLT_MAX, false, {}}},
        {"speaker_uncond_mode", rf, {Type::String, -inf, inf, false, {"mask", "noise"}}},
        {"sway_coeff", rf, {Type::Float, -FLT_MAX, FLT_MAX, false, {}}},
        {"speaker_kv_scale", rf, {Type::Float, FLT_MIN, FLT_MAX, false, {}}},
        {"speaker_kv_min_t", rf, {Type::Float, 0, 1, false, {}}},
        {"speaker_kv_max_layers", rf, {Type::Int, 1, layers, false, {}}},
        {"cfg_scale_instructions", rf && style, {Type::Float, 0, FLT_MAX, false, {}}},
        {"cfg_min_t_instructions", rf && style, {Type::Float, 0, 1, false, {}}},
        {"cfg_scale_voice_caption", rf && caption, {Type::Float, 0, FLT_MAX, false, {}}},
        {"cfg_min_t_voice_caption", rf && caption, {Type::Float, 0, 1, false, {}}},
        {"cfg_scale_tag", rf && tags, {Type::Float, 0, FLT_MAX, false, {}}},
        {"cfg_min_t_tag", rf && tags, {Type::Float, 0, 1, false, {}}},
        // A continuation of preceding speech, which irodori-cpu does not run.
        {"original_text", false, {Type::String, -inf, inf, false, {}}},
    };
    for (const Row & r : rows) {
        Spec s = r.spec;
        s.taken = r.taken;
        specs_[r.name] = s;
    }
}

bool Options::known(const std::string & name) const { return specs_.count(name) > 0; }

bool Options::boolean(const std::string & name) const { return known(name) && specs_.at(name).type == Type::Bool; }

void Options::check(const std::string & name, const JsonScalar & value) const {
    const auto it = specs_.find(name);
    if (it == specs_.end() || !it->second.taken) {
        const std::string why = name == "original_text"     ? "; irodori-cpu does not continue preceding speech"
                                : name == "voice_caption"   ? "; this model was not trained with voice captions, so choose the voice with a reference"
                                : it == specs_.end()        ? ""
                                : !synth_.meanflow()        ? ""
                                                            : "; a MeanFlow model folded the guidance into its training";
        throw RequestError("unsupported", "this model does not take " + name + why, name);
    }
    const Spec & s = it->second;
    const char * kinds[] = {"a string", "an integer", "a number", "true or false"};
    const bool fits = s.type == Type::String ? std::holds_alternative<std::string>(value)
                      : s.type == Type::Bool ? std::holds_alternative<bool>(value)
                                             : std::holds_alternative<double>(value);
    if (!fits) throw RequestError("invalid_argument", name + " takes " + kinds[(int) s.type], name);
    if (s.type == Type::String) {
        const std::string & v = std::get<std::string>(value);
        if (!s.choices.empty() && std::find(s.choices.begin(), s.choices.end(), v) == s.choices.end()) {
            std::string list;
            for (const std::string & c : s.choices) list += (list.empty() ? "" : ", ") + c;
            throw RequestError("invalid_argument", name + " is " + v + "; it takes " + list, name);
        }
        return;
    }
    if (s.type == Type::Bool) return;
    const double v = std::get<double>(value);
    if (s.type == Type::Int && v != std::floor(v)) throw RequestError("invalid_argument", name + " takes an integer", name);
    if (!std::isfinite(v) || v < s.minimum || v > s.maximum || (s.exclusive_minimum && v == s.minimum)) {
        throw RequestError("out_of_range", name + " is " + number(v) + "; it takes from " + number(s.minimum) + (s.exclusive_minimum ? " (exclusive)" : "") +
                                               " to " + number(s.maximum),
                           name);
    }
}

Request Options::request(const std::string & text, const Values & values, uint64_t seed) const {
    for (const auto & [name, value] : values) {
        if (!std::holds_alternative<std::nullptr_t>(value)) check(name, value);
    }
    auto has = [&](const char * name) { return values.count(name) && !std::holds_alternative<std::nullptr_t>(values.at(name)); };
    auto num = [&](const char * name) { return std::get<double>(values.at(name)); };
    auto str = [&](const char * name) { return std::get<std::string>(values.at(name)); };
    Request r;
    r.text = text;
    r.seed = has("seed") ? (uint64_t) num("seed") : seed;
    if (has("steps")) r.steps = (int) num("steps");
    if (has("seconds")) r.length.seconds = num("seconds");
    if (has("duration_scale")) r.length.duration_scale = num("duration_scale");
    if (has("speed")) r.length.speed = num("speed");
    if (has("instructions")) r.style = str("instructions");
    if (has("voice_caption")) r.caption = str("voice_caption");
    TailCut tail = synth_.default_tail();
    if (has("keep_tail")) tail.keep = std::get<bool>(values.at("keep_tail"));
    if (has("tail_window_size")) tail.window = (int) num("tail_window_size");
    if (has("tail_std_threshold")) tail.std_threshold = (float) num("tail_std_threshold");
    if (has("tail_mean_threshold")) tail.mean_threshold = (float) num("tail_mean_threshold");
    r.tail = tail;
    if (!synth_.meanflow()) r.guidance = guidance_of(synth_.default_guidance(), values);
    return r;
}

Guidance guidance_of(Guidance g, const Values & values) {
    auto has = [&](const char * name) { return values.count(name) && !std::holds_alternative<std::nullptr_t>(values.at(name)); };
    auto num = [&](const char * name) { return std::get<double>(values.at(name)); };
    auto str = [&](const char * name) { return std::get<std::string>(values.at(name)); };
    // The scales, the noise's factor and Sway's coefficient in float32, as the runtime's tensors take them; the times in
    // double precision, as it compares them.
    if (has("cfg_scale_text")) g.text = (float) num("cfg_scale_text");
    if (has("cfg_scale_speaker")) g.speaker = (float) num("cfg_scale_speaker");
    if (has("cfg_guidance_mode")) g.mode = str("cfg_guidance_mode") == "alternating" ? GuidanceMode::Alternating : GuidanceMode::Independent;
    if (has("cfg_min_t")) g.min_t = num("cfg_min_t");
    if (has("cfg_max_t")) g.max_t = num("cfg_max_t");
    if (has("truncation_factor")) g.truncation = (float) num("truncation_factor");
    if (has("rescale_k")) g.rescale_k = num("rescale_k");
    if (has("rescale_sigma")) g.rescale_sigma = num("rescale_sigma");
    if (has("speaker_uncond_mode")) g.speaker_noise = str("speaker_uncond_mode") == "noise";
    if (has("sway_coeff")) g.sway = (float) num("sway_coeff");
    if (has("speaker_kv_scale")) g.speaker_kv_scale = (float) num("speaker_kv_scale");
    if (has("speaker_kv_min_t")) g.speaker_kv_min_t = (float) num("speaker_kv_min_t");
    if (has("speaker_kv_max_layers")) g.speaker_kv_layers = (int) num("speaker_kv_max_layers");
    if (has("cfg_scale_voice_caption")) g.caption = (float) num("cfg_scale_voice_caption");
    if (has("cfg_min_t_voice_caption")) g.caption_min_t = num("cfg_min_t_voice_caption");
    if (has("cfg_scale_instructions")) g.style = (float) num("cfg_scale_instructions");
    if (has("cfg_min_t_instructions")) g.style_min_t = num("cfg_min_t_instructions");
    if (has("cfg_scale_tag")) g.tag = (float) num("cfg_scale_tag");
    if (has("cfg_min_t_tag")) g.tag_min_t = num("cfg_min_t_tag");
    return g;
}

JsonScalar Options::parse(const std::string & name, const std::string & text) const {
    const auto it = specs_.find(name);
    if (it == specs_.end()) throw std::runtime_error("no option " + name);
    switch (it->second.type) {
        case Type::String:
            return text;
        case Type::Bool:
            if (text != "true" && text != "false") throw std::runtime_error("--" + name + " takes true or false after =");
            return text == "true";
        default: {
            char * end = nullptr;
            const double v = std::strtod(text.c_str(), &end);
            if (text.empty() || *end != '\0') throw std::runtime_error("--" + name + " takes a number, not " + text);
            return v;
        }
    }
}

std::string values_json(const Values & values) {
    std::string out = "{";
    for (const auto & [name, value] : values) {
        if (out.size() > 1) out += ",";
        out += json_string(name) + ":";
        if (const auto * s = std::get_if<std::string>(&value)) out += json_string(*s);
        else if (const auto * b = std::get_if<bool>(&value)) out += *b ? "true" : "false";
        else if (const auto * d = std::get_if<double>(&value)) {
            char n[32];
            std::snprintf(n, sizeof n, "%.17g", *d);
            out += n;
        } else out += "null";
    }
    return out + "}";
}

}  // namespace irodori
