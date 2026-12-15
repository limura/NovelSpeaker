#include "text-encoder.h"

#include <algorithm>
#include <cmath>
#include <stdexcept>

#include "parallel.h"
#include "stages.h"
#include "text-normalizer.h"

namespace irodori {

/*
 * ModernBERT-ja: LayerNorms without bias, no attention norm in layer 0, RoPE that turns the two halves of each head
 * (NEOX) with another base in the global layers, local layers that see the tokens at most `window_` away, and a GeGLU
 * feed-forward layer whose GELU is erf's. Every activation stays in float32: ffn_down's can exceed half precision's
 * 65504, which speech.cpp found.
 */

namespace {

void expect(const Gguf & m, const std::string & key, const std::string & value) {
    if (m.str(key) != value) throw std::runtime_error(key + " is " + m.str(key) + "; only " + value + " is supported");
}

/** cos and sin [n, half] of RoPE's angles: position p turns pair i by p * theta^(-2i / head_dim), as PyTorch's inv_freq. */
void rope_table(int64_t n, int64_t head_dim, float theta, std::vector<float> & cos_t, std::vector<float> & sin_t) {
    const int64_t half = head_dim / 2;
    cos_t.resize((size_t) (n * half));
    sin_t.resize(cos_t.size());
    for (int64_t i = 0; i < half; i++) {
        const float inv_freq = 1.0f / std::pow(theta, (float) (2 * i) / (float) head_dim);
        for (int64_t p = 0; p < n; p++) {
            const float angle = (float) p * inv_freq;
            cos_t[(size_t) (p * half + i)] = std::cos(angle);
            sin_t[(size_t) (p * half + i)] = std::sin(angle);
        }
    }
}

void rope(std::vector<float> & x, int64_t n, int64_t heads, int64_t head_dim, const std::vector<float> & cos_t,
          const std::vector<float> & sin_t) {
    const int64_t half = head_dim / 2;
    for (int64_t p = 0; p < n; p++) {
        for (int64_t h = 0; h < heads; h++) {
            float * v = &x[(size_t) ((p * heads + h) * head_dim)];
            for (int64_t i = 0; i < half; i++) {
                const float c = cos_t[(size_t) (p * half + i)], s = sin_t[(size_t) (p * half + i)];
                const float x0 = v[i], x1 = v[i + half];
                v[i] = x0 * c - x1 * s;
                v[i + half] = x1 * c + x0 * s;
            }
        }
    }
}

/** y[n, heads * head_dim] = softmax(scale q k^T) v per head, each query seeing the keys at most `window` away. */
void attention(const std::vector<float> & q, const std::vector<float> & k, const std::vector<float> & v, int64_t n,
               int64_t heads, int64_t head_dim, int64_t window, std::vector<float> & y) {
    const int64_t width = heads * head_dim;
    const float scale = 1.0f / std::sqrt((float) head_dim);
    double keys = 0;
    for (int64_t r = 0; r < n; r++) keys += (double) (std::min(n - 1, r + window) - std::max<int64_t>(0, r - window) + 1);
    count_macs(2.0 * keys * width);
    parallel_for(heads, [&](int64_t h) {
        std::vector<float> w((size_t) n);
        for (int64_t r = 0; r < n; r++) {
            const int64_t lo = std::max<int64_t>(0, r - window), hi = std::min(n - 1, r + window);
            const float * qr = &q[(size_t) (r * width + h * head_dim)];
            float most = -INFINITY;
            for (int64_t j = lo; j <= hi; j++) {
                const float * kj = &k[(size_t) (j * width + h * head_dim)];
                float s = 0;
                for (int64_t e = 0; e < head_dim; e++) s += qr[e] * kj[e];
                w[(size_t) j] = s * scale;
                most = std::max(most, w[(size_t) j]);
            }
            double sum = 0;
            for (int64_t j = lo; j <= hi; j++) sum += (w[(size_t) j] = std::exp(w[(size_t) j] - most));
            const float inv = (float) (1.0 / sum);
            float * yr = &y[(size_t) (r * width + h * head_dim)];
            std::fill(yr, yr + head_dim, 0.0f);
            for (int64_t j = lo; j <= hi; j++) {
                const float * vj = &v[(size_t) (j * width + h * head_dim)];
                const float wj = w[(size_t) j] * inv;
                for (int64_t e = 0; e < head_dim; e++) yr[e] += wj * vj[e];
            }
        }
    });
}

}  // namespace

TextEncoder::TextEncoder(const Gguf & model, const Kernels & kernels)
    : m_(model), k_(kernels), tokenizer_(model), linears_(model, kernels, Precision::F32) {
    expect(m_, "irodori-tts.text.backbone", "modernbert");
    expect(m_, "irodori-tts.text.normalizer", "v5");
    hidden_ = (int64_t) m_.u64("irodori-tts.text.hidden_size");
    heads_ = (int64_t) m_.u64("irodori-tts.text.num_heads");
    layers_ = (int64_t) m_.u64("irodori-tts.text.num_layers");
    dim_ = (int64_t) m_.u64("irodori-tts.text.dim");
    max_tokens_ = (int64_t) m_.u64("irodori-tts.text.max_tokens");
    window_ = (int64_t) m_.u64("irodori-tts.text.window");
    eps_ = (float) m_.f64("irodori-tts.text.norm_eps");
    norm_eps_ = (float) m_.f64("irodori-tts.norm_eps");
    theta_global_ = (float) m_.f64("irodori-tts.text.rope_theta_global");
    theta_local_ = (float) m_.f64("irodori-tts.text.rope_theta_local");
    global_ = m_.ints("irodori-tts.text.layer_global");
    if ((int64_t) global_.size() != layers_) throw std::runtime_error("irodori-tts.text.layer_global does not name every layer");
    if (hidden_ % heads_ != 0 || (hidden_ / heads_) % 2 != 0) throw std::runtime_error("the text encoder's heads do not divide its width in halves");
    has_[(int) Condition::Text] = true;
    has_[(int) Condition::Caption] = m_.boolean("irodori-tts.caption_condition");
    has_[(int) Condition::Style] = m_.boolean("irodori-tts.style_condition");
    // v5's captions have a ModernBERT-ja of their own, of the text's shape.
    const bool captions = has_[(int) Condition::Caption] || has_[(int) Condition::Style];
    if (captions) expect(m_, "irodori-tts.caption.backbone", "own");
    for (int c = 0; c < 3; c++) {
        if (!has_[c]) continue;
        const std::string backbone = c == (int) Condition::Text ? "text." : "caption.", p = projector((Condition) c);
        const Tensor & embd = m_.tensor(backbone + "embd");
        if ((embd.type != DType::F16 && embd.type != DType::Q8_0) || embd.ne.size() != 2 || embd.ne[0] != hidden_) {
            throw std::runtime_error(backbone + "embd is not F16 or Q8_0 [hidden, vocabulary]");
        }
        m_.read_rows_only(embd);
        const Tensor & proj = m_.tensor(p + "proj.weight");
        if (proj.ne.size() != 2 || proj.ne[1] != dim_) throw std::runtime_error(p + "proj does not give irodori-tts.text.dim channels");
    }
    add(linears_, Condition::Text);
    m_.release({"text."});
}

void TextEncoder::add(Linears & linears, Condition c) const {
    const std::string backbone = c == Condition::Text ? "text." : "caption.";
    for (int64_t l = 0; l < layers_; l++) {
        const std::string b = backbone + "blk." + std::to_string(l) + ".";
        for (const char * w : {"attn_q", "attn_k", "attn_v", "attn_out", "ffn_act", "ffn_gate", "ffn_down"}) linears.add(b + w);
    }
    for (const Condition d : {Condition::Text, Condition::Caption, Condition::Style}) {
        if (!has_[(int) d] || (d == Condition::Text) != (c == Condition::Text)) continue;
        const std::string p = projector(d);
        linears.add(p + "proj.weight", p + "proj.bias");
        linears.add(p + "proj.res_up.weight", p + "proj.res_up.bias");
        linears.add(p + "proj.res_down.weight", p + "proj.res_down.bias");
    }
}

const Linears & TextEncoder::linears(Condition c) const {
    if (c == Condition::Text) return linears_;
    // The captions' backbone and projectors are packed when a request first has a caption, and the file's pages they
    // read are released again. Packed at load, with every page of the file resident until the release, the worker
    // peaked at 4.10 GiB on v5-Small-MF; packed so, 3.19 GiB, and 3.22 GiB on v5-Small with captions (2026-12-11).
    if (!captions_) {
        captions_ = std::make_unique<Linears>(m_, k_, Precision::F32);
        add(*captions_, Condition::Caption);
        m_.release({"caption.", "style."});
    }
    return *captions_;
}

const char * TextEncoder::projector(Condition c) {
    return c == Condition::Text ? "text." : c == Condition::Caption ? "caption." : "style.";
}

std::vector<int32_t> TextEncoder::tokens(const std::string & text) const {
    const std::string normalized = normalize_text(text);
    if (normalized.empty()) throw std::runtime_error("the text is empty after normalization");
    return ids(normalized, max_tokens_, "the text");
}

std::vector<int32_t> TextEncoder::ids(const std::string & text, int64_t most, const std::string & what) const {
    std::vector<int32_t> ids = tokenizer_.encode(text);
    if ((int64_t) ids.size() > most) {
        throw std::runtime_error(what + " is " + std::to_string(ids.size()) + " tokens long and Irodori-TTS takes at most " + std::to_string(most));
    }
    return ids;
}

void TextEncoder::layer_norm(std::vector<float> & x, int64_t rows, const std::string & weight) const {
    const float * w = m_.tensor(weight).f32();
    for (int64_t r = 0; r < rows; r++) {
        float * xr = &x[(size_t) (r * hidden_)];
        double sum = 0, square = 0;
        for (int64_t i = 0; i < hidden_; i++) sum += xr[i];
        const float mean = (float) (sum / hidden_);
        for (int64_t i = 0; i < hidden_; i++) square += (double) (xr[i] - mean) * (xr[i] - mean);
        const float scale = 1.0f / std::sqrt((float) (square / hidden_) + eps_);
        for (int64_t i = 0; i < hidden_; i++) xr[i] = (xr[i] - mean) * scale * w[i];
    }
}

void TextEncoder::rms_scaled(std::vector<float> & x, int64_t rows, const std::string & weight) const {
    const Tensor & t = m_.tensor(weight);
    const int64_t n = t.ne[0];
    rms_norm(x.data(), rows, n, norm_eps_);
    const float * w = t.f32();
    for (int64_t i = 0; i < rows * n; i++) x[(size_t) i] *= w[i % n];
}

std::vector<float> TextEncoder::encode(const std::vector<int32_t> & ids, Condition condition, const Hidden & hidden) const {
    if (!has_[(int) condition]) throw std::logic_error("the model has no encoder of this condition");
    const int64_t n = (int64_t) ids.size(), head_dim = hidden_ / heads_;
    if (n == 0) throw std::logic_error("the text encoder takes at least one id");
    const std::string backbone = condition == Condition::Text ? "text." : "caption.", p = projector(condition);
    const Linears & layers = linears(condition);
    const Tensor & embd = m_.tensor(backbone + "embd");
    // The rows are read only where they fault (read_rows_only), so they are asked for all at once first.
    const size_t row_bytes = embd.bytes / (size_t) embd.ne[1];
    for (int64_t t = 0; t < n; t++) {
        if (ids[(size_t) t] < 0 || ids[(size_t) t] >= embd.ne[1]) throw std::out_of_range("a token id is past the vocabulary");
        m_.prefetch((const uint8_t *) embd.data + (size_t) ids[(size_t) t] * row_bytes, row_bytes);
    }
    std::vector<float> x((size_t) (n * hidden_));
    for (int64_t t = 0; t < n; t++) {
        const int64_t at = (int64_t) ids[(size_t) t] * hidden_;
        float * xt = &x[(size_t) (t * hidden_)];
        if (embd.type == DType::Q8_0) {
            const Q8Block * row = embd.q8_0() + at / kQ8Block;
            for (int64_t i = 0; i < hidden_; i++) xt[i] = f16_to_f32(row[i / kQ8Block].d) * row[i / kQ8Block].q[i % kQ8Block];
        } else {
            const uint16_t * row = embd.f16() + at;
            for (int64_t i = 0; i < hidden_; i++) xt[i] = f16_to_f32(row[i]);
        }
    }
    layer_norm(x, n, backbone + "embd_norm");
    if (hidden) hidden(0, x);

    std::vector<float> cos_global, sin_global, cos_local, sin_local;
    rope_table(n, head_dim, theta_global_, cos_global, sin_global);
    rope_table(n, head_dim, theta_local_, cos_local, sin_local);
    std::vector<float> y(x.size());
    for (int64_t l = 0; l < layers_; l++) {
        const std::string b = backbone + "blk." + std::to_string(l) + ".";
        const bool global = global_[(size_t) l] != 0;
        std::vector<float> h = x;
        if (l > 0) layer_norm(h, n, b + "attn_norm");
        std::vector<float> q = layers.apply(b + "attn_q", h, n), k = layers.apply(b + "attn_k", h, n);
        const std::vector<float> v = layers.apply(b + "attn_v", h, n);
        rope(q, n, heads_, head_dim, global ? cos_global : cos_local, global ? sin_global : sin_local);
        rope(k, n, heads_, head_dim, global ? cos_global : cos_local, global ? sin_global : sin_local);
        attention(q, k, v, n, heads_, head_dim, global ? n : window_, y);
        const std::vector<float> o = layers.apply(b + "attn_out", y, n);
        for (size_t i = 0; i < x.size(); i++) x[i] += o[i];

        h = x;
        layer_norm(h, n, b + "ffn_norm");
        std::vector<float> a = layers.apply(b + "ffn_act", h, n);
        const std::vector<float> g = layers.apply(b + "ffn_gate", h, n);
        for (size_t i = 0; i < a.size(); i++) a[i] = 0.5f * a[i] * (1.0f + std::erf(a[i] * (float) M_SQRT1_2)) * g[i];
        const std::vector<float> d = layers.apply(b + "ffn_down", a, n);
        for (size_t i = 0; i < x.size(); i++) x[i] += d[i];
        if (hidden && l + 1 < layers_) hidden((int) l + 1, x);
    }
    layer_norm(x, n, backbone + "final_norm");
    if (hidden) hidden((int) layers_, x);

    // The projector: proj(x) + res_down(silu(res_up(rms(x) * res_norm))), then rms * norm.
    std::vector<float> out = layers.apply(p + "proj.weight", x, n);
    std::vector<float> r = x;
    rms_scaled(r, n, p + "proj.res_norm");
    r = layers.apply(p + "proj.res_up.weight", r, n);
    for (float & e : r) e = silu(e);
    r = layers.apply(p + "proj.res_down.weight", r, n);
    for (size_t i = 0; i < out.size(); i++) out[i] += r[i];
    rms_scaled(out, n, p + "norm");
    return out;
}

}  // namespace irodori
