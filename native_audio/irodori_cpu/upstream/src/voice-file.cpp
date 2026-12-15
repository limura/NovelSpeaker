#include "voice-file.h"

#include <cmath>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <stdexcept>

#include "encoder.h"
#include "loudness.h"
#include "resample.h"
#include "wav.h"

namespace irodori {

namespace {

// ggml's GGUF writer (gguf_write_to_file()) byte for byte, for the keys a voice file has, so that a file of either
// program is the other's for the same latent.
class GgufWriter {
public:
    void str(const std::string & key, const std::string & v) {
        kv(key, kString);
        put_string(v);
    }
    void u32(const std::string & key, uint32_t v) {
        kv(key, kU32);
        put(v);
    }
    void f32(const std::string & key, float v) {
        kv(key, kF32);
        put(v);
    }
    void boolean(const std::string & key, bool v) {
        kv(key, kBool);
        put((int8_t) v);
    }
    template <typename T> void array(const std::string & key, uint32_t type, const std::vector<T> & v) {
        kv(key, kArray);
        put(type);
        put((uint64_t) v.size());
        for (const T & x : v) put(x);
    }

    void write(const std::string & path, const std::string & name, const std::vector<float> & data, int64_t ne0, int64_t ne1) {
        std::string out = "GGUF";
        append(out, (uint32_t) 3);
        append(out, (int64_t) 1);
        append(out, (int64_t) count_);
        out += kvs_;
        append(out, (uint64_t) name.size());
        out += name;
        append(out, (uint32_t) 2);
        append(out, ne0);
        append(out, ne1);
        append(out, (uint32_t) 0);  // F32
        append(out, (uint64_t) 0);
        pad(out);
        out.append(reinterpret_cast<const char *>(data.data()), data.size() * sizeof(float));
        pad(out);
        std::ofstream f(path, std::ios::binary);
        if (!f || !f.write(out.data(), (std::streamsize) out.size())) throw std::runtime_error("cannot write " + path);
    }

    static constexpr uint32_t kI32 = 5, kF32 = 6;

private:
    static constexpr uint32_t kU32 = 4, kBool = 7, kString = 8, kArray = 9;
    static constexpr size_t kAlignment = 32;

    template <typename T> static void append(std::string & s, T v) { s.append(reinterpret_cast<const char *>(&v), sizeof v); }
    static void pad(std::string & s) { s.append((kAlignment - s.size() % kAlignment) % kAlignment, '\0'); }
    template <typename T> void put(T v) { append(kvs_, v); }
    void put_string(const std::string & v) {
        put((uint64_t) v.size());
        kvs_ += v;
    }
    void kv(const std::string & key, uint32_t type) {
        put_string(key);
        put(type);
        count_++;
    }

    std::string kvs_;
    int64_t count_ = 0;
};

}  // namespace

double model_lufs(const Gguf & model) {
    return model.f64("irodori-tts.reference.lufs");
}

void make_voice_file(const Gguf & model, const Kernels & kernels, const VoiceRecipe & recipe, const std::string & path) {
    if (recipe.references.empty()) throw std::runtime_error("a voice needs at least one recording");
    const CodecEncoder encoder(model, kernels);
    const double max_seconds = model.f64("irodori-tts.reference.max_seconds");
    std::vector<float> latent, seconds;
    std::vector<int32_t> rates;
    for (const std::string & reference : recipe.references) {
        const Wav wav = read_wav(reference);
        std::vector<float> mono = wav.mono();
        const double length = (double) mono.size() / wav.sample_rate;
        if (length > max_seconds) {
            throw std::runtime_error(reference + " is " + std::to_string(length) + " s long; a reference is at most " + std::to_string(max_seconds) + " s");
        }
        std::vector<float> audio = Resampler(wav.sample_rate, encoder.sample_rate())(std::move(mono));
        audio = recipe.lufs ? normalize_loudness(audio, encoder.sample_rate(), *recipe.lufs) : bound_peak(std::move(audio));
        const std::vector<float> part = encoder.encode(audio);
        latent.insert(latent.end(), part.begin(), part.end());
        seconds.push_back((float) length);
        rates.push_back(wav.sample_rate);
    }
    // The runtime cuts the joined latent at the frames that hold max_ref_seconds.
    const int64_t most = (int64_t) std::ceil(max_seconds * encoder.sample_rate() / encoder.hop());
    const int64_t frames = (int64_t) latent.size() / encoder.latent_dim();
    if (frames > most) {
        throw std::runtime_error("the recordings are " + std::to_string(frames) + " frames of the codec together, and a voice takes at most " +
                                 std::to_string(most) + "; give shorter recordings");
    }
    GgufWriter w;
    w.str("general.architecture", "irodori-tts-voice");
    w.u32("speech.layout", 2);
    w.str("speech.requires", "0.8.0");
    w.str("irodori-tts-voice.source", "references");
    w.str("irodori-tts-voice.codec_sha256", model.str("irodori-tts.codec.sha256"));
    w.array("irodori-tts-voice.references.seconds", GgufWriter::kF32, seconds);
    w.array("irodori-tts-voice.references.sample_rates", GgufWriter::kI32, rates);
    w.boolean("irodori-tts-voice.normalized", recipe.lufs.has_value());
    if (recipe.lufs) w.f32("irodori-tts-voice.lufs", (float) *recipe.lufs);
    w.str("irodori-tts-voice.device_kind", "cpu");
    w.write(path, "latent", latent, encoder.latent_dim(), frames);
}

}  // namespace irodori
