#include "speaker.h"

#include <algorithm>
#include <cmath>
#include <stdexcept>
#include <string>

namespace irodori {

/*
 * Each head's query and key get their own RMSNorm, then RoPE that turns neighbouring pairs of channels across the whole
 * head, at the patch's index. The input projection is scaled by 1/6, as the official encoder does.
 */

SpeakerEncoder::SpeakerEncoder(const Gguf & model, const Kernels & kernels) : m_(model), k_(kernels), linears_(model, kernels, Precision::F32) {
    dim_ = (int64_t) m_.u64("irodori-tts.speaker.dim");
    heads_ = (int64_t) m_.u64("irodori-tts.speaker.num_heads");
    layers_ = (int64_t) m_.u64("irodori-tts.speaker.num_layers");
    patch_ = (int64_t) m_.u64("irodori-tts.speaker.patch_size");
    latent_dim_ = (int64_t) m_.u64("irodori-tts.latent_dim");
    if (!std::get<bool>(m_.values().at("irodori-tts.pad_last_patch"))) throw std::runtime_error("the speaker encoder does not pad its last patch, as v5's does");
    eps_ = (float) m_.f64("irodori-tts.norm_eps");
    theta_ = (float) m_.f64("irodori-tts.rope_theta");
    linears_.add("speaker.in_proj.weight", "speaker.in_proj.bias");
    for (int64_t i = 0; i < layers_; i++) {
        const std::string b = "speaker.blk." + std::to_string(i) + ".";
        for (const char * w : {"attn_q", "attn_k", "attn_v", "attn_o", "attn_gate", "ffn_gate", "ffn_up", "ffn_down"}) linears_.add(b + w);
    }
    m_.release({"speaker."});
}

std::vector<float> SpeakerEncoder::encode(const std::vector<float> & latent) const {
    const int64_t frames = (int64_t) latent.size() / latent_dim_;
    const int64_t patches = (frames + patch_ - 1) / patch_;
    if (patches == 0) throw std::runtime_error("the reference is shorter than one patch of the speaker encoder");
    const int64_t head_dim = dim_ / heads_;
    // A patch is its frames one after another, which the row-major latent already is; the last is padded with zeros.
    std::vector<float> whole((size_t) (patches * patch_ * latent_dim_), 0.0f);
    std::copy(latent.begin(), latent.begin() + std::min(frames, patches * patch_) * latent_dim_, whole.begin());
    std::vector<float> x = linears_.apply("speaker.in_proj.weight", whole, patches);
    for (float & v : x) v *= 1.0f / 6.0f;

    auto norm = [&](std::vector<float> & a, const std::string & weight) {
        const float * w = m_.tensor(weight).f32();
        rms_norm(a.data(), patches, dim_, eps_);
        for (int64_t r = 0; r < patches; r++) {
            for (int64_t c = 0; c < dim_; c++) a[(size_t) (r * dim_ + c)] *= w[c];
        }
    };
    auto heads = [&](std::vector<float> & a, const std::string & weight) {
        const float * w = m_.tensor(weight).f32();
        rms_norm(a.data(), patches * heads_, head_dim, eps_);
        for (int64_t r = 0; r < patches; r++) {
            for (int64_t c = 0; c < dim_; c++) a[(size_t) (r * dim_ + c)] *= w[c];
            for (int64_t h = 0; h < heads_; h++) {
                float * v = &a[(size_t) (r * dim_ + h * head_dim)];
                for (int64_t j = 0; j < head_dim / 2; j++) {
                    const float angle = (float) r * std::pow(theta_, -2.0f * (float) j / (float) head_dim);
                    const float c = std::cos(angle), s = std::sin(angle), x0 = v[2 * j], x1 = v[2 * j + 1];
                    v[2 * j] = x0 * c - x1 * s;
                    v[2 * j + 1] = x0 * s + x1 * c;
                }
            }
        }
    };
    std::vector<float> y((size_t) (patches * dim_));
    for (int64_t i = 0; i < layers_; i++) {
        const std::string b = "speaker.blk." + std::to_string(i) + ".";
        std::vector<float> h = x;
        norm(h, b + "attn_norm");
        std::vector<float> q = linears_.apply(b + "attn_q", h, patches), k = linears_.apply(b + "attn_k", h, patches);
        const std::vector<float> v = linears_.apply(b + "attn_v", h, patches);
        heads(q, b + "q_norm");
        heads(k, b + "k_norm");
        const KvSegment seg{k.data(), v.data(), patches, 1.0f};
        k_.attention(q.data(), patches, &seg, 1, heads_, head_dim, 1.0f / std::sqrt((float) head_dim), y.data());
        const std::vector<float> g = linears_.apply(b + "attn_gate", h, patches);
        k_.sigmoid_gate(y.data(), g.data(), (int64_t) y.size());
        const std::vector<float> o = linears_.apply(b + "attn_o", y, patches);
        for (size_t j = 0; j < x.size(); j++) x[j] += o[j];
        h = x;
        norm(h, b + "ffn_norm");
        std::vector<float> a = linears_.apply(b + "ffn_gate", h, patches);
        k_.swiglu(a.data(), linears_.apply(b + "ffn_up", h, patches).data(), (int64_t) a.size());
        const std::vector<float> d = linears_.apply(b + "ffn_down", a, patches);
        for (size_t j = 0; j < x.size(); j++) x[j] += d[j];
    }
    norm(x, "speaker.norm");
    std::vector<float> out((size_t) ((patches + 1) * dim_));
    for (int64_t c = 0; c < dim_; c++) {
        double sum = 0;
        for (int64_t r = 0; r < patches; r++) sum += x[(size_t) (r * dim_ + c)];
        out[(size_t) c] = (float) (sum / (double) patches);
    }
    std::copy(x.begin(), x.end(), out.begin() + dim_);
    return out;
}

}  // namespace irodori
