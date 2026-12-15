#include "encoder.h"

#include <algorithm>
#include <stdexcept>

namespace irodori {

namespace {

constexpr int kResidualUnits = 3;
// The frames on each side of a window that the encoder's receptive field reaches, as speech.cpp's encoder takes them.
constexpr int64_t kMargin = 8;
constexpr int64_t kWindow = 100;

}  // namespace

CodecEncoder::CodecEncoder(const Gguf & model, const Kernels & kernels) : m_(model), k_(kernels) {
    latent_dim_ = (int) m_.u64("irodori-tts.latent_dim");
    hop_ = (int) m_.u64("irodori-tts.codec.hop_length");
    sample_rate_ = (int) m_.u64("speech.sample_rate");
    rates_ = m_.ints("irodori-tts.codec.encoder_rates");
    add_conv("codec.enc.conv_in");
    for (size_t b = 0; b < rates_.size(); b++) {
        const std::string blk = "codec.enc.blk." + std::to_string(b);
        for (int j = 0; j < kResidualUnits; j++) {
            add_conv(blk + ".res." + std::to_string(j) + ".conv1");
            add_conv(blk + ".res." + std::to_string(j) + ".conv2");
        }
        if (rates_[b] % 2 != 0) throw std::runtime_error("the encoder's rates must be even, as its strided convolutions pad by half");
        add_down(blk + ".down", rates_[b]);
    }
    add_conv("codec.enc.conv_out");
    const Tensor & mean = m_.tensor("codec.bottleneck.mean.weight");
    Conv & c = convs_["codec.bottleneck.mean"];
    c.in = mean.ne[0];
    c.out = mean.ne[1];
    c.k = 1;
    c.bias = m_.tensor("codec.bottleneck.mean.bias").f32();
    k_.pack({mean.type, mean.data, c.in, c.out, 1}, Format::F32, c.w);
    if (c.out != latent_dim_) throw std::runtime_error("codec.bottleneck.mean does not give the latent");
}

void CodecEncoder::add_conv(const std::string & name) {
    const Tensor & w = m_.tensor(name + ".weight");
    if (w.ne.size() != 3 || w.type != DType::F32) throw std::runtime_error(name + ".weight is not F32 [in, out, k]");
    Conv & c = convs_[name];
    c.in = w.ne[0];
    c.out = w.ne[1];
    c.k = w.ne[2];
    c.bias = m_.tensor(name + ".bias").f32();
    k_.pack({w.type, w.data, c.in, c.out, c.k}, Format::F32, c.w);
}

// A convolution of width 2s and stride s padded by s / 2 reads two consecutive frames of s samples of its padded
// input, which time-major rows of s · C values already are: a width-2 convolution over those rows, its two taps the
// file's halves.
void CodecEncoder::add_down(const std::string & name, int64_t stride) {
    const Tensor & first = m_.tensor(name + ".first");
    const Tensor & second = m_.tensor(name + ".second");
    if (first.type != DType::F32 || second.type != DType::F32 || first.ne != second.ne || first.ne.size() != 2) {
        throw std::runtime_error(name + "'s halves are not two F32 matrices of one shape");
    }
    Conv & c = convs_[name];
    c.in = first.ne[0];
    c.out = first.ne[1];
    c.k = 2;
    if (c.in % stride != 0) throw std::runtime_error(name + " does not read whole frames of its stride");
    c.taps.assign(first.f32(), first.f32() + first.elements());
    c.taps.insert(c.taps.end(), second.f32(), second.f32() + second.elements());
    c.bias = m_.tensor(name + ".bias").f32();
    k_.pack({DType::F32, c.taps.data(), c.in, c.out, 2}, Format::F32, c.w);
}

std::vector<float> CodecEncoder::run(const std::string & name, const std::vector<float> & x, int64_t t, int64_t dilation) const {
    const Conv & c = convs_.at(name);
    if ((int64_t) x.size() != t * c.in) throw std::logic_error(name + " was given input of another width");
    std::vector<float> y((size_t) (t * c.out));
    k_.conv1d(x.data(), t, c.w, c.bias, dilation, y.data());
    return y;
}

void CodecEncoder::snake(const std::string & name, std::vector<float> & x, int64_t t, int64_t c) const {
    k_.snake(x.data(), x.data(), t, c,m_.tensor(name + ".alpha").f32(), m_.tensor(name + ".inv_alpha").f32());
}

std::vector<float> CodecEncoder::encode_frames(const std::vector<float> & samples) const {
    int64_t t = (int64_t) samples.size();
    if (t == 0 || t % hop_ != 0) throw std::logic_error("the encoder takes a whole number of frames");
    std::vector<float> x = run("codec.enc.conv_in", samples, t);
    int64_t c = convs_.at("codec.enc.conv_in").out;
    for (size_t b = 0; b < rates_.size(); b++) {
        const std::string blk = "codec.enc.blk." + std::to_string(b);
        for (int j = 0, dilation = 1; j < kResidualUnits; j++, dilation *= 3) {
            const std::string res = blk + ".res." + std::to_string(j);
            std::vector<float> h = x;
            snake(res + ".snake1", h, t, c);
            h = run(res + ".conv1", h, t, dilation);
            snake(res + ".snake2", h, t, c);
            h = run(res + ".conv2", h, t);
            for (size_t i = 0; i < x.size(); i++) x[i] += h[i];
        }
        snake(blk + ".snake", x, t, c);
        const int64_t s = rates_[b], half = s / 2, n = t / s;
        std::vector<float> padded((size_t) ((t + s) * c), 0.0f);
        std::copy(x.begin(), x.end(), padded.begin() + half * c);
        // n + 1 rows of s samples; the last output, which reads past them, is not one of the layer's.
        std::vector<float> y = run(blk + ".down", padded, n + 1);
        c = convs_.at(blk + ".down").out;
        y.resize((size_t) (n * c));
        x.swap(y);
        t = n;
    }
    snake("codec.enc.snake", x, t, c);
    x = run("codec.enc.conv_out", x, t);
    return run("codec.bottleneck.mean", x, t);
}

std::vector<float> CodecEncoder::encode(const std::vector<float> & audio) const {
    const int64_t length = (int64_t) audio.size();
    const int64_t remainder = length % hop_;
    std::vector<float> padded = audio;
    if (remainder) {
        // torch's reflect padding, which repeats the samples before the last one in reverse.
        if (hop_ - remainder >= length) throw std::runtime_error("the reference is shorter than one frame of the codec");
        for (int64_t i = 0; i < hop_ - remainder; i++) padded.push_back(audio[(size_t) (length - 2 - i)]);
    }
    const int64_t frames = (int64_t) padded.size() / hop_;
    std::vector<float> latent((size_t) (frames * latent_dim_));
    for (int64_t a = 0; a < frames; a += kWindow) {
        const int64_t b = std::min(frames, a + kWindow);
        const int64_t from = std::max<int64_t>(0, a - kMargin), to = std::min(frames, b + kMargin);
        const std::vector<float> got = encode_frames(std::vector<float>(padded.begin() + from * hop_, padded.begin() + to * hop_));
        std::copy(got.begin() + (a - from) * latent_dim_, got.begin() + (b - from) * latent_dim_, latent.begin() + a * latent_dim_);
    }
    return latent;
}

}  // namespace irodori
