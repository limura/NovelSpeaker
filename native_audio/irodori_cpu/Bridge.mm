#include "Bridge.h"
#include "synthesizer.h"
#include "voice-file.h"
#include "kernels/reader-progress.h"
#include <Accelerate/Accelerate.h>
#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <new>
#include <optional>
#include <string>
#include <string_view>
#include <stdexcept>
#include <vector>
#include <utility>

namespace irodori {
bool reader_sine_check(float *);
void set_fast_packing(bool);
void set_compact_halves(bool);
void set_trial(int);
}
namespace {
using namespace irodori;
struct Cancelled {};
struct Unsupported {};
// The optimized upstream fork has process-wide tuning controls.
std::mutex gate;
void configure() {
    if (@available(iOS 18.0, *)) {
        if (BLASSetThreading(BLAS_THREADING_SINGLE_THREADED) != 0 ||
            BLASGetThreading() != BLAS_THREADING_SINGLE_THREADED) throw Unsupported{};
    } else {
        throw Unsupported{};
    }
    set_threads(1);
    set_fast_packing(true);
    set_compact_halves(true);
    static const bool checked = [] {
        float stats[4]{};
        return reader_sine_check(stats);
    }();
    if (!checked) throw Unsupported{};
    set_trial(500);
}
struct ScopedCheckpoint {
    reader::Progress previous = reader::progress;
    NSIrodoriCPUCheckpoint check;
    void *context;
    ScopedCheckpoint(NSIrodoriCPUCheckpoint check, void *context) : check(check), context(context) {
        test();
        reader::progress = {this, [](void *p, const char *) { static_cast<ScopedCheckpoint *>(p)->test(); }};
    }
    ~ScopedCheckpoint() { reader::progress = previous; }
    void test() const { if (check && check(context)) throw Cancelled{}; }
};
template <class F> NSIrodoriCPUStatus perform(F body) noexcept {
    try { std::lock_guard<std::mutex> lock(gate); return body(); }
    catch (const Unsupported &) { return NSIrodoriCPUUnsupported; }
    catch (const Cancelled &) { return NSIrodoriCPUCancelled; }
    catch (const std::bad_alloc &) { return NSIrodoriCPUOutOfMemory; }
    catch (...) { return NSIrodoriCPUFailed; }
}
} // namespace

struct NSIrodoriCPUEngine {
    irodori::Gguf model;
    irodori::Kernels kernels = irodori::select_kernels(irodori::Precision::Int8);
    std::optional<irodori::Synthesizer> synthesizer;
    const bool pdd;
    Synthesizer &synth() {
        // First PDD prepare has the rolling-budget callback installed. Don't
        // pack layers inside open(), where the caller cannot pace them.
        if (!synthesizer) synthesizer.emplace(model, kernels);
        return *synthesizer;
    }
    bool accepts_steps(int steps) {
        return pdd ? steps == 0 : synth().meanflow() ? steps == 4 : steps >= 8 && steps <= 40;
    }
    // model-owned, MRU first. Only validated content identities get reused.
    std::vector<std::pair<std::string, irodori::Voice>> voices;
    explicit NSIrodoriCPUEngine(const char *path) : model(path), pdd(model.str("irodori-tts.flow") == "pdd") {
        if (model.u64("speech.sample_rate") != 48000) throw Unsupported{};
        if (pdd) {
            const auto steps = model.u64("irodori-tts.sampler.default_steps");
            if ((steps != 2 && steps != 4) || !model.boolean("irodori-tts.caption_condition") ||
                !model.has_tensor("codec.distilled.w384-48k.in_proj.weight")) throw Unsupported{};
        } else {
            synth();
        }
    }
};
struct NSIrodoriCPUPlan {
    NSIrodoriCPUEngine *owner;
    std::unique_ptr<irodori::Synthesizer::PreparedRequest> request;
};

NSIrodoriCPUStatus nsirodori_cpu_open(const char *model, NSIrodoriCPUEngine **out) {
    return nsirodori_cpu_open_with_diagnostic(model, out, nullptr);
}
NSIrodoriCPUStatus nsirodori_cpu_open_with_diagnostic(const char *model, NSIrodoriCPUEngine **out, const char **diagnostic) {
    if (diagnostic) *diagnostic = nullptr;
    if (!out) return NSIrodoriCPUInvalidInput;
    *out = nullptr;
    if (!model || !*model) return NSIrodoriCPUInvalidInput;
    return perform([&] {
        configure();
        try {
            auto engine = std::make_unique<NSIrodoriCPUEngine>(model);
            *out = engine.release();
            return NSIrodoriCPUOK;
        } catch (const std::runtime_error &error) {
            // Upstream messages can contain the filesystem path; export only the category.
            const std::string_view message(error.what());
            const auto startsWith = [&message](std::string_view prefix) {
                return message.substr(0, prefix.size()) == prefix;
            };
            if (diagnostic) {
                if (startsWith("cannot open ")) *diagnostic = "file_open";
                else if (startsWith("cannot stat ")) *diagnostic = "file_stat";
                else if (startsWith("cannot map ")) *diagnostic = "file_map";
                else if (startsWith("cannot read ahead ") || startsWith("cannot advise ")) *diagnostic = "file_read_ahead";
                else *diagnostic = "model_initialization";
            }
            throw;
        }
    });
}
void nsirodori_cpu_close(NSIrodoriCPUEngine *engine) { delete engine; }

NSIrodoriCPUStatus nsirodori_cpu_prepare(NSIrodoriCPUEngine *engine, const char *voice, const char *voice_sha256,
                                       const char *text, const char *style, uint64_t seed, int steps,
                                       NSIrodoriCPUCheckpoint checkpoint, void *context,
                                       NSIrodoriCPUPlan **out, int *frames) {
    if (out) *out = nullptr;
    if (frames) *frames = 0;
    if (!engine || !out || !frames || !text || !*text) return NSIrodoriCPUInvalidInput;
    return perform([&] {
        ScopedCheckpoint progress(checkpoint, context);
        configure();
        if (!engine->accepts_steps(steps)) return NSIrodoriCPUInvalidInput;
        irodori::Voice fresh;
        const irodori::Voice *selected = &fresh;
        if (voice && *voice) {
            const bool keyValid = voice_sha256 && std::strlen(voice_sha256) == 64 &&
                std::all_of(voice_sha256, voice_sha256 + 64, [](char c) {
                    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
                });
            auto &voices = engine->voices;
            auto hit = keyValid ? std::find_if(voices.begin(), voices.end(), [voice_sha256](const auto &entry) {
                return entry.first == voice_sha256;
            }) : voices.end();
            if (hit != voices.end()) {
                std::rotate(voices.begin(), hit, hit + 1);
                selected = &voices.front().second;
            } else {
                try { fresh = engine->synth().load_voice(voice); }
                catch (...) { engine->synth().release_voice_encoder(); throw; }
                engine->synth().release_voice_encoder();
                if (fresh.tokens <= 0 || fresh.speaker.empty()) return NSIrodoriCPUInvalidInput;
                if (keyValid && fresh.speaker.size() <= 256 * 1024) {
                    if (voices.size() >= 2) voices.pop_back();
                    voices.insert(voices.begin(), std::make_pair(std::string(voice_sha256), std::move(fresh)));
                    selected = &voices.front().second;
                }
            }
        }
        progress.test();
        irodori::Request request;
        request.text = text;
        if (style) request.style = style;
        request.seed = seed;
        request.steps = steps;
        auto plan = std::make_unique<NSIrodoriCPUPlan>();
        plan->owner = engine;
        plan->request = std::make_unique<irodori::Synthesizer::PreparedRequest>(
            engine->synth().prepare_request(request, *selected));
        progress.test();
        *frames = plan->request->length.frames;
        *out = plan.release();
        return NSIrodoriCPUOK;
    });
}
NSIrodoriCPUStatus nsirodori_cpu_prepare_caption(NSIrodoriCPUEngine *engine, const char *caption,
                                               const char *text, uint64_t seed, int steps,
                                               NSIrodoriCPUCheckpoint checkpoint, void *context,
                                               NSIrodoriCPUPlan **out) {
    if (out) *out = nullptr;
    if (!engine || !out || !caption || !*caption || !text || !*text)
        return NSIrodoriCPUInvalidInput;
    return perform([&] {
        ScopedCheckpoint progress(checkpoint, context);
        configure();
        if (!engine->accepts_steps(steps)) return NSIrodoriCPUInvalidInput;
        if (engine->synth().meanflow() || !engine->synth().has_caption()) return NSIrodoriCPUUnsupported;
        irodori::Request request;
        request.text = text;
        request.caption = caption;
        request.seed = seed;
        request.steps = steps;
        auto plan = std::make_unique<NSIrodoriCPUPlan>();
        plan->owner = engine;
        plan->request = std::make_unique<irodori::Synthesizer::PreparedRequest>(
            engine->synth().prepare_request(request, irodori::Voice{}));
        progress.test();
        *out = plan.release();
        return NSIrodoriCPUOK;
    });
}

NSIrodoriCPUStatus nsirodori_cpu_make_voice(const char *model, const char *reference,
                                          const char *destination, NSIrodoriCPUCheckpoint checkpoint, void *context) {
    if (!model || !*model || !reference || !*reference || !destination || !*destination)
        return NSIrodoriCPUInvalidInput;
    return perform([&] {
        ScopedCheckpoint progress(checkpoint, context);
        configure();
        const irodori::Gguf gguf(model);
        const auto kernels = irodori::select_kernels(irodori::Precision::Int8);
        irodori::make_voice_file(gguf, kernels, {{reference}, irodori::model_lufs(gguf)}, destination);
        progress.test();
        return NSIrodoriCPUOK;
    });
}

NSIrodoriCPUStatus nsirodori_cpu_render(NSIrodoriCPUEngine *engine, NSIrodoriCPUPlan *plan,
                                      NSIrodoriCPUCheckpoint checkpoint, void *context,
                                      float **samples, size_t *count) {
    if (samples) *samples = nullptr;
    if (count) *count = 0;
    if (!engine || !plan || plan->owner != engine || !plan->request || !samples || !count)
        return NSIrodoriCPUInvalidInput;
    return perform([&] {
        auto request = std::move(plan->request);
        ScopedCheckpoint progress(checkpoint, context);
        configure();
        auto result = engine->synth().render_request(std::move(*request));
        progress.test();
        const auto &pcm = result.samples;
        if (pcm.empty() || !std::all_of(pcm.begin(), pcm.end(), [](float s) { return std::isfinite(s); }))
            return NSIrodoriCPUFailed;
        auto *buffer = static_cast<float *>(std::malloc(pcm.size() * sizeof(float)));
        if (!buffer) return NSIrodoriCPUOutOfMemory;
        std::memcpy(buffer, pcm.data(), pcm.size() * sizeof(float));
        *samples = buffer;
        *count = pcm.size();
        return NSIrodoriCPUOK;
    });
}
void nsirodori_cpu_discard(NSIrodoriCPUPlan *plan) { delete plan; }
void nsirodori_cpu_free_pcm(float *samples) { std::free(samples); }
