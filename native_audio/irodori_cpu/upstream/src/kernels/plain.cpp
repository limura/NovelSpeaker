// The kernels in plain C++, for any CPU: the reference the others are tested against.

#include <algorithm>
#include <cmath>
#include <stdexcept>

#include "gguf.h"
#include "kernels.h"
#include "numeric.h"

namespace irodori {

namespace {

// Eight running sums in a fixed order, which the compiler may vectorize without reassociating.
float dot(const float * a, const float * b, int64_t n) {
    float s[8] = {};
    int64_t i = 0;
    for (; i + 8 <= n; i += 8) {
        for (int j = 0; j < 8; j++) s[j] += a[i + j] * b[i + j];
    }
    for (; i < n; i++) s[0] += a[i] * b[i];
    return ((s[0] + s[1]) + (s[2] + s[3])) + ((s[4] + s[5]) + (s[6] + s[7]));
}

void source_row(const Source & w, int64_t tap, int64_t o, float * row) {
    const int64_t at = (tap * w.out + o) * w.in;
    if (w.type == DType::F32) {
        std::copy(static_cast<const float *>(w.data) + at, static_cast<const float *>(w.data) + at + w.in, row);
    } else if (w.type == DType::F16) {
        const uint16_t * h = static_cast<const uint16_t *>(w.data) + at;
        for (int64_t i = 0; i < w.in; i++) row[i] = f16_to_f32(h[i]);
    } else {
        const Q8Block * b = static_cast<const Q8Block *>(w.data) + at / kQ8Block;
        for (int64_t i = 0; i < w.in; i++) row[i] = f16_to_f32(b[i / kQ8Block].d) * b[i / kQ8Block].q[i % kQ8Block];
    }
}

int64_t blocks(int64_t in) { return (in + kBlock - 1) / kBlock; }

// The file's layout, [tap][out][in], read in place for F32 and F16 weights; F16 from Q8_0, BF16 and int8 copied so,
// int8's rows padded with zeros to whole blocks, a scale each.
void pack(const Source & w, Format format, Packed & p) {
    p.format = format;
    p.in = w.in;
    p.out = w.out;
    p.k = w.k;
    const int64_t rows = w.k * w.out;
    if ((format == Format::F32 && w.type == DType::F32) || (format == Format::F16 && w.type == DType::F16)) {
        p.values = w.data;
        return;
    }
    if (format == Format::F32) throw std::logic_error("an F32 weight is packed from F32 alone");
    std::vector<float> row((size_t) w.in);
    if (format == Format::F16 || format == Format::BF16) {
        p.store.reset(new uint8_t[(size_t) (rows * w.in) * 2]);
        uint16_t * dst = reinterpret_cast<uint16_t *>(p.store.get());
        for (int64_t r = 0; r < rows; r++) {
            source_row(w, r / w.out, r % w.out, row.data());
            for (int64_t i = 0; i < w.in; i++) dst[r * w.in + i] = format == Format::F16 ? f16_bits(row[(size_t) i]) : bf16_bits(row[(size_t) i]);
        }
    } else {
        const int64_t padded = blocks(w.in) * kBlock;
        p.store.reset(new uint8_t[(size_t) (rows * padded)]());
        p.scales.resize((size_t) rows);
        int8_t * dst = reinterpret_cast<int8_t *>(p.store.get());
        for (int64_t r = 0; r < rows; r++) {
            source_row(w, r / w.out, r % w.out, row.data());
            p.scales[(size_t) r] = quantize(row.data(), w.in, dst + r * padded);
        }
    }
    p.values = p.store.get();
}

/** The input of a product as the weight's format takes it: float32 (rounded to BF16 for BF16), or int8 rows. */
struct Input {
    std::vector<float> rounded;
    std::vector<int8_t> q;
    std::vector<float> scales;
    const float * x;
    int64_t in, padded;

    Input(const Packed & w, const float * x_in, int64_t t) : x(x_in), in(w.in), padded(blocks(w.in) * kBlock) {
        if (w.format == Format::BF16) {
            rounded.resize((size_t) (t * in));
            for (int64_t i = 0; i < t * in; i++) rounded[(size_t) i] = bf16_value(bf16_bits(x_in[i]));
            x = rounded.data();
        } else if (w.format == Format::Int8) {
            q.assign((size_t) (t * padded), 0);
            scales.resize((size_t) t);
            for (int64_t r = 0; r < t; r++) scales[(size_t) r] = quantize(x_in + r * in, in, &q[(size_t) (r * padded)]);
        }
    }
};

/**
 * y[n * stride + o] += tap `tap`'s product with input row r, for each (r, n) of `pairs`; int8 adds the row's integer sum
 * times its two scales, as the AVX-512 kernels do.
 */
void product(const Packed & w, const Input & in, int64_t tap, const std::vector<std::pair<int64_t, int64_t>> & pairs, float * y, int64_t stride) {
    static const std::vector<float> half = [] {
        std::vector<float> v(65536);
        for (uint32_t h = 0; h < 65536; h++) v[h] = f16_to_f32((uint16_t) h);
        return v;
    }();
    std::vector<float> row((size_t) w.in);
    for (int64_t o = 0; o < w.out; o++) {
        const int64_t r = tap * w.out + o;
        if (w.format == Format::Int8) {
            const int8_t * wq = static_cast<const int8_t *>(w.values) + r * in.padded;
            for (const auto & [src, n] : pairs) {
                const int8_t * xq = &in.q[(size_t) (src * in.padded)];
                int32_t sum = 0;
                for (int64_t i = 0; i < in.in; i++) sum += (int32_t) xq[i] * wq[i];
                y[n * stride + o] = std::fma((float) sum, w.scales[(size_t) r] * in.scales[(size_t) src], y[n * stride + o]);
            }
            continue;
        }
        const float * wr;
        if (w.format == Format::F32) {
            wr = static_cast<const float *>(w.values) + r * w.in;
        } else {
            const uint16_t * h = static_cast<const uint16_t *>(w.values) + r * w.in;
            for (int64_t i = 0; i < w.in; i++) row[(size_t) i] = w.format == Format::F16 ? half[h[i]] : bf16_value(h[i]);
            wr = row.data();
        }
        for (const auto & [src, n] : pairs) y[n * stride + o] += dot(wr, in.x + src * w.in, w.in);
    }
}

void fill_bias(float * y, int64_t rows, const float * bias, int64_t out) {
    for (int64_t n = 0; n < rows; n++) std::copy(bias, bias + out, y + n * out);
}

void conv1d(const float * x, int64_t t, const Packed & w, const float * bias, int64_t dilation, float * y) {
    const Input in(w, x, t);
    const int64_t pad = (w.k - 1) * dilation / 2;
    fill_bias(y, t, bias, w.out);
    for (int64_t tap = 0; tap < w.k; tap++) {
        std::vector<std::pair<int64_t, int64_t>> pairs;
        for (int64_t n = 0; n < t; n++) {
            const int64_t src = n + tap * dilation - pad;
            if (src >= 0 && src < t) pairs.push_back({src, n});
        }
        product(w, in, tap, pairs, y, w.out);
    }
}

void rms_norm_modulate(const float * x, int64_t rows, int64_t dim, float eps, const float * shift, const float * scale, float * y);

void linear_group(const float * x, int64_t t, const LinearOut * outs, int n, const RmsModulate * mod, float * work) {
    if (n <= 0) return;
    const float * src = x;
    std::vector<float> tmp;
    if (mod) {
        const int64_t in = outs[0].w->in;
        if (!work) {
            tmp.resize((size_t) (t * in));
            work = tmp.data();
        }
        rms_norm_modulate(x, t, in, mod->eps, mod->shift, mod->scale, work);
        src = work;
    }
    for (int i = 0; i < n; i++) conv1d(src, t, *outs[i].w, outs[i].bias, 1, outs[i].y);
}

void conv_transpose(const float * x, int64_t t, const Packed & w, const float * bias, int64_t stride, float * y) {
    const Input in(w, x, t);
    const int64_t pad = stride / 2, n_out = t * stride;
    fill_bias(y, n_out, bias, w.out);
    // Output sample n gets tap n - f * s + pad of each input frame f that reaches it.
    for (int64_t tap = 0; tap < w.k; tap++) {
        std::vector<std::pair<int64_t, int64_t>> pairs;
        for (int64_t f = 0; f < t; f++) {
            const int64_t n = f * stride + tap - pad;
            if (n >= 0 && n < n_out) pairs.push_back({f, n});
        }
        product(w, in, tap, pairs, y, w.out);
    }
}

void snake(const float * x, float * y, int64_t t, int64_t c, const float * alpha, const float * inv_alpha) {
    for (int64_t n = 0; n < t; n++) {
        const float * xn = x + n * c;
        float * yn = y + n * c;
        for (int64_t i = 0; i < c; i++) {
            const float s = std::sin(xn[i] * alpha[i]);
            yn[i] = xn[i] + s * s * inv_alpha[i];
        }
    }
}

void snake_conv1d(const float * x, int64_t t, const Snake & s, float * work, const Packed & w, const float * bias,
                  int64_t dilation, float * y) {
    snake(x, work, t, w.in, s.alpha, s.inv_alpha);
    conv1d(work, t, w, bias, dilation, y);
}

void snake_conv_transpose(const float * x, int64_t t, const Snake & s, float * work, const Packed & w, const float * bias,
                          int64_t stride, float * y) {
    snake(x, work, t, w.in, s.alpha, s.inv_alpha);
    conv_transpose(work, t, w, bias, stride, y);
}

float * residual_units(float * x, int64_t t, const ResidualUnit * us, int n, float * work) {
    for (int j = 0; j < n; j++) {
        const ResidualUnit & u = us[j];
        std::vector<float> h((size_t) (t * u.conv1->out)), a((size_t) (t * u.conv2->out));
        snake_conv1d(x, t, u.snake1, work, *u.conv1, u.bias1, u.dilation, h.data());
        snake_conv1d(h.data(), t, u.snake2, h.data(), *u.conv2, u.bias2, 1, a.data());
        for (size_t i = 0; i < a.size(); i++) x[i] += a[i];
    }
    return x;
}

void attention(const float * q, int64_t n_q, const KvSegment * segs, int n_segs, int64_t heads,
               int64_t head_dim, float scale, float * y) {
    const int64_t width = heads * head_dim;
    int64_t n_kv = 0;
    for (int s = 0; s < n_segs; s++) n_kv += segs[s].len;
    // A segment's scale multiplies its keys and values, as the official code scales the speaker's, before they are
    // used; scaling the scores and weights instead is the same in exact arithmetic but not in float32.
    std::vector<float> w((size_t) n_kv), scaled((size_t) head_dim);
    for (int64_t h = 0; h < heads; h++) {
        for (int64_t r = 0; r < n_q; r++) {
            const float * qr = q + r * width + h * head_dim;
            float most = -INFINITY;
            int64_t pos = 0;
            for (int s = 0; s < n_segs; s++) {
                const KvSegment & seg = segs[s];
                for (int64_t j = 0; j < seg.len; j++, pos++) {
                    const float * kj = seg.k + j * width + h * head_dim;
                    if (seg.scale != 1.0f) {
                        for (int64_t e = 0; e < head_dim; e++) scaled[(size_t) e] = seg.scale * kj[e];
                        kj = scaled.data();
                    }
                    w[(size_t) pos] = dot(qr, kj, head_dim) * scale;
                    most = std::max(most, w[(size_t) pos]);
                }
            }
            double sum = 0;
            for (int64_t j = 0; j < n_kv; j++) sum += (w[(size_t) j] = std::exp(w[(size_t) j] - most));
            const float inv = (float) (1.0 / sum);
            float * yr = y + r * width + h * head_dim;
            for (int64_t e = 0; e < head_dim; e++) yr[e] = 0;
            pos = 0;
            for (int s = 0; s < n_segs; s++) {
                const KvSegment & seg = segs[s];
                for (int64_t j = 0; j < seg.len; j++, pos++) {
                    const float * vj = seg.v + j * width + h * head_dim;
                    const float wj = w[(size_t) pos] * inv;
                    for (int64_t e = 0; e < head_dim; e++) yr[e] += wj * (seg.scale * vj[e]);
                }
            }
        }
    }
}

void swiglu(float * a, const float * b, int64_t n) {
    for (int64_t i = 0; i < n; i++) a[i] = a[i] / (1.0f + std::exp(-a[i])) * b[i];
}

void sigmoid_gate(float * y, const float * g, int64_t n) {
    for (int64_t i = 0; i < n; i++) y[i] *= 1.0f / (1.0f + std::exp(-g[i]));
}

void tanh_op(float * x, int64_t n) {
    for (int64_t i = 0; i < n; i++) x[i] = std::tanh(x[i]);
}

float rms_scale(const float * x, int64_t n, float eps) {
    double sum = 0;
    for (int64_t i = 0; i < n; i++) sum += (double) x[i] * x[i];
    return 1.0f / std::sqrt((float) (sum / n) + eps);
}

void rms_norm_modulate(const float * x, int64_t rows, int64_t dim, float eps, const float * shift, const float * scale, float * y) {
    for (int64_t r = 0; r < rows; r++) {
        const float * xr = x + r * dim;
        float * yr = y + r * dim;
        const float norm = rms_scale(xr, dim, eps);
        for (int64_t i = 0; i < dim; i++) yr[i] = (xr[i] * norm) * (scale[i] + 1.0f) + shift[i];
    }
}

void qk_norm_rope(float * q, float * k, int64_t rows, int64_t frames, int64_t heads, int64_t rope_heads,
                  int64_t head_dim, float eps, const float * q_weight, const float * k_weight, const float * rope) {
    const int64_t dim = heads * head_dim;
    auto apply = [&](float * a, int64_t f, const float * w) {
        const float * rp = rope + f * head_dim;
        for (int64_t h = 0; h < heads; h++) {
            float * v = a + h * head_dim;
            const float * wh = w + h * head_dim;
            const float norm = rms_scale(v, head_dim, eps);
            for (int64_t d = 0; d < head_dim; d++) v[d] = (v[d] * norm) * wh[d];
            if (h < rope_heads) {
                for (int64_t d = 0; d < head_dim; d += 2) {
                    const float c = rp[d], s = rp[d + 1], x0 = v[d], x1 = v[d + 1];
                    v[d] = x0 * c - x1 * s;
                    v[d + 1] = x0 * s + x1 * c;
                }
            }
        }
    };
    for (int64_t r = 0; r < rows; r++) {
        const int64_t f = r % frames;
        apply(q + r * dim, f, q_weight);
        if (k) apply(k + r * dim, f, k_weight);
    }
}

void add_gated(float * x, const float * d, const float * gate, int64_t rows, int64_t dim) {
    for (int64_t r = 0; r < rows; r++) {
        float * xr = x + r * dim;
        const float * dr = d + r * dim;
        for (int64_t i = 0; i < dim; i++) xr[i] += dr[i] * gate[i];
    }
}

}  // namespace

const Kernels & plain_kernels() {
    static const Kernels k{"plain", Precision::F32, pack, conv1d, linear_group, conv_transpose, snake, snake_conv1d,
                           snake_conv_transpose, residual_units, attention, swiglu, sigmoid_gate, tanh_op, rms_norm_modulate,
                           qk_norm_rope, add_gated};
    return k;
}

}  // namespace irodori
