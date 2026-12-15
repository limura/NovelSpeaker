// The x86 kernels with AVX-512F, BW and VL, and BF16 and VNNI for those precisions: the set both of Muse's hosts (Zen 5
// and Cooper Lake) have. The matrix products are in avx512-products.cpp; here the element-wise work and the attention.

#include <immintrin.h>

#include <algorithm>
#include <cmath>
#include <stdexcept>
#include <type_traits>

#include "avx512.h"
#include "parallel.h"

#if defined(__clang__)
#define UNROLL _Pragma("unroll")
#else
#define UNROLL _Pragma("GCC unroll 16")
#endif

namespace irodori {

namespace {

using avx512::lanes;
using avx512::rms_scale;

constexpr int64_t kChunk = 96;

// e^x to within a few ulp: 2^n times e^r for r = x - n ln 2 in two parts, by the polynomial of Cephes's expf.
__m512 exp_ps(__m512 x) {
    x = _mm512_min_ps(_mm512_max_ps(x, _mm512_set1_ps(-87.3f)), _mm512_set1_ps(88.7f));
    const __m512 n = _mm512_roundscale_ps(_mm512_mul_ps(x, _mm512_set1_ps(1.44269504088896341f)),
                                          _MM_FROUND_TO_NEAREST_INT | _MM_FROUND_NO_EXC);
    __m512 r = _mm512_fnmadd_ps(n, _mm512_set1_ps(0.693359375f), x);
    r = _mm512_fnmadd_ps(n, _mm512_set1_ps(-2.12194440e-4f), r);
    __m512 p = _mm512_fmadd_ps(_mm512_set1_ps(1.9875691500e-4f), r, _mm512_set1_ps(1.3981999507e-3f));
    p = _mm512_fmadd_ps(p, r, _mm512_set1_ps(8.3334519073e-3f));
    p = _mm512_fmadd_ps(p, r, _mm512_set1_ps(4.1665795894e-2f));
    p = _mm512_fmadd_ps(p, r, _mm512_set1_ps(1.6666665459e-1f));
    p = _mm512_fmadd_ps(p, r, _mm512_set1_ps(5.0000001201e-1f));
    p = _mm512_fmadd_ps(p, _mm512_mul_ps(r, r), _mm512_add_ps(r, _mm512_set1_ps(1.0f)));
    return _mm512_scalef_ps(p, n);
}

__m512 sigmoid_ps(__m512 x) {
    const __m512 one = _mm512_set1_ps(1.0f);
    return _mm512_div_ps(one, _mm512_add_ps(one, exp_ps(_mm512_sub_ps(_mm512_setzero_ps(), x))));
}

// (1 - exp(-2|x|)) / (1 + exp(-2|x|)) for |x| >= 0.5, where nothing cancels, and the odd Taylor polynomial of degree 15
// below it: 147 dB from std::tanh over [-8, 8] (idunafu, 2026-12-14), which kernels-check holds to 120 dB. A NaN stays a
// NaN, which exp_ps's clamp would turn into 1.
__m512 tanh_ps(__m512 x) {
    const __m512 ax = _mm512_abs_ps(x);
    const __m512 one = _mm512_set1_ps(1.0f);
    const __m512 e = exp_ps(_mm512_mul_ps(_mm512_set1_ps(-2.0f), ax));
    const __m512 hi = _mm512_div_ps(_mm512_sub_ps(one, e), _mm512_add_ps(one, e));
    const __m512 x2 = _mm512_mul_ps(ax, ax);
    __m512 p = _mm512_fmadd_ps(x2, _mm512_set1_ps(21844.0f / 6081075.0f), _mm512_set1_ps(-1382.0f / 155925.0f));
    p = _mm512_fmadd_ps(p, x2, _mm512_set1_ps(62.0f / 2835.0f));
    p = _mm512_fmadd_ps(p, x2, _mm512_set1_ps(-17.0f / 315.0f));
    p = _mm512_fmadd_ps(p, x2, _mm512_set1_ps(2.0f / 15.0f));
    p = _mm512_fmadd_ps(p, x2, _mm512_set1_ps(-1.0f / 3.0f));
    const __m512 lo = _mm512_fmadd_ps(_mm512_mul_ps(p, x2), ax, ax);
    const __mmask16 small = _mm512_cmp_ps_mask(ax, _mm512_set1_ps(0.5f), _CMP_LT_OQ);
    const __m512 mag = _mm512_mask_blend_ps(small, hi, lo);
    const __m512i sign = _mm512_and_si512(_mm512_castps_si512(x), _mm512_set1_epi32((int) 0x80000000u));
    const __m512 y = _mm512_castsi512_ps(_mm512_or_si512(_mm512_castps_si512(mag), sign));
    return _mm512_mask_mov_ps(y, _mm512_cmp_ps_mask(x, x, _CMP_UNORD_Q), x);
}

/** f(i) for the vectors of [0, n), the last masked, cut into chunks for the threads. */
template <typename F> void elementwise(int64_t n, F && f) {
    constexpr int64_t chunk = 16 * 1024;
    parallel_for((n + chunk - 1) / chunk, [&](int64_t c) {
        for (int64_t i = c * chunk; i < std::min(n, (c + 1) * chunk); i += 16) f(i, lanes(n - i));
    });
}

void swiglu(float * a, const float * b, int64_t n) {
    elementwise(n, [&](int64_t i, __mmask16 m) {
        const __m512 x = _mm512_maskz_loadu_ps(m, a + i);
        _mm512_mask_storeu_ps(a + i, m, _mm512_mul_ps(_mm512_mul_ps(x, sigmoid_ps(x)), _mm512_maskz_loadu_ps(m, b + i)));
    });
}

void sigmoid_gate(float * y, const float * g, int64_t n) {
    elementwise(n, [&](int64_t i, __mmask16 m) {
        _mm512_mask_storeu_ps(y + i, m, _mm512_mul_ps(_mm512_maskz_loadu_ps(m, y + i), sigmoid_ps(_mm512_maskz_loadu_ps(m, g + i))));
    });
}

void tanh_op(float * x, int64_t n) {
    elementwise(n, [&](int64_t i, __mmask16 m) {
        _mm512_mask_storeu_ps(x + i, m, tanh_ps(_mm512_maskz_loadu_ps(m, x + i)));
    });
}

void qk_norm_rope(float * q, float * k, int64_t rows, int64_t frames, int64_t heads, int64_t rope_heads,
                  int64_t head_dim, float eps, const float * q_weight, const float * k_weight, const float * rope) {
    if (head_dim % 2 != 0) throw std::logic_error("qk_norm_rope requires an even head_dim");
    const int64_t dim = heads * head_dim;
    auto apply = [&](float * a, int64_t f, const float * w) {
        const float * rp = rope + f * head_dim;
        for (int64_t h = 0; h < heads; h++) {
            float * v = a + h * head_dim;
            const float * wh = w + h * head_dim;
            const __m512 norm = _mm512_set1_ps(rms_scale(v, head_dim, eps));
            const bool rot = h < rope_heads;
            for (int64_t d = 0; d < head_dim; d += 16) {
                const __mmask16 m = lanes(head_dim - d);
                __m512 x = _mm512_mul_ps(_mm512_mul_ps(_mm512_maskz_loadu_ps(m, v + d), norm), _mm512_maskz_loadu_ps(m, wh + d));
                if (rot) {
                    const __m512 cs = _mm512_maskz_loadu_ps(m, rp + d);
                    const __m512 sc = _mm512_permute_ps(cs, 0xb1);
                    const __m512 ev = _mm512_moveldup_ps(x);
                    const __m512 od = _mm512_movehdup_ps(x);
                    x = _mm512_fmaddsub_ps(ev, cs, _mm512_mul_ps(od, sc));
                }
                _mm512_mask_storeu_ps(v + d, m, x);
            }
        }
    };
    parallel_for((rows + 15) / 16, [&](int64_t c) {
        for (int64_t r = c * 16; r < std::min(rows, c * 16 + 16); r++) {
            const int64_t f = r % frames;
            apply(q + r * dim, f, q_weight);
            if (k) apply(k + r * dim, f, k_weight);
        }
    });
}

void add_gated(float * x, const float * d, const float * gate, int64_t rows, int64_t dim) {
    parallel_for((rows + 15) / 16, [&](int64_t c) {
        for (int64_t r = c * 16; r < std::min(rows, c * 16 + 16); r++) {
            float * xr = x + r * dim;
            const float * dr = d + r * dim;
            for (int64_t i = 0; i < dim; i += 16) {
                const __mmask16 m = lanes(dim - i);
                const __m512 xv = _mm512_maskz_loadu_ps(m, xr + i);
                const __m512 dv = _mm512_maskz_loadu_ps(m, dr + i);
                const __m512 gv = _mm512_maskz_loadu_ps(m, gate + i);
                _mm512_mask_storeu_ps(xr + i, m, _mm512_fmadd_ps(dv, gv, xv));
            }
        }
    });
}

/**
 * y_r = inv_r sum_j s_r[j] v_j, v_j being V vectors, for nr <= R rows of scores at once, so that each v_j loaded serves
 * them all and R V sums run side by side; one row at a time waited on each sum's latency.
 */
template <int V, int R>
void weigh_values(const float * const * s, int64_t nr, const float * v, int64_t n_kv, const float * inv, float * const * y) {
    __m512 out[R][V];
    UNROLL for (int r = 0; r < R; r++) {
        UNROLL for (int e = 0; e < V; e++) out[r][e] = _mm512_setzero_ps();
    }
    for (int64_t j = 0; j < n_kv; j++) {
        __m512 vj[V];
        UNROLL for (int e = 0; e < V; e++) vj[e] = _mm512_loadu_ps(v + (j * V + e) * 16);
        UNROLL for (int r = 0; r < R; r++) {
            const __m512 p = _mm512_set1_ps(s[r][j]);
            UNROLL for (int e = 0; e < V; e++) out[r][e] = _mm512_fmadd_ps(p, vj[e], out[r][e]);
        }
    }
    // Compile-time unrolled epilogue keeps all R*V accumulators in ZMM registers (a runtime r loop forces GCC to spill).
    UNROLL for (int r = 0; r < R; r++) {
        if (r >= nr) break;
        const __m512 scale = _mm512_set1_ps(inv[r]);
        UNROLL for (int e = 0; e < V; e++) _mm512_storeu_ps(y[r] + 16 * e, _mm512_mul_ps(out[r][e], scale));
    }
}

/** Transpose a 16x16 float block in AVX-512 registers, optionally multiplying every element by `scale`. */
template <bool Scaled>
inline void transpose16x16(const float * src, int64_t src_stride, float * dst, int64_t dst_stride, __m512 scale) {
    __m512 r[16], t[16], u[16], v[16];
    UNROLL for (int i = 0; i < 16; i++) {
        __m512 row = _mm512_loadu_ps(src + i * src_stride);
        if constexpr (Scaled) row = _mm512_mul_ps(row, scale);
        r[i] = row;
    }
    UNROLL for (int i = 0; i < 16; i += 2) {
        t[i] = _mm512_unpacklo_ps(r[i], r[i + 1]);
        t[i + 1] = _mm512_unpackhi_ps(r[i], r[i + 1]);
    }
    UNROLL for (int g = 0; g < 16; g += 4) {
        UNROLL for (int j = 0; j < 2; j++) {
            u[g + 2 * j] = _mm512_castpd_ps(_mm512_unpacklo_pd(_mm512_castps_pd(t[g + j]), _mm512_castps_pd(t[g + j + 2])));
            u[g + 2 * j + 1] = _mm512_castpd_ps(_mm512_unpackhi_pd(_mm512_castps_pd(t[g + j]), _mm512_castps_pd(t[g + j + 2])));
        }
    }
    UNROLL for (int p : {0, 8}) {
        UNROLL for (int q = 0; q < 4; q++) {
            v[p + q] = _mm512_shuffle_f32x4(u[p + q], u[p + 4 + q], 0x88);
            v[p + 4 + q] = _mm512_shuffle_f32x4(u[p + q], u[p + 4 + q], 0xdd);
        }
    }
    UNROLL for (int q = 0; q < 4; q++) {
        _mm512_storeu_ps(dst + (0 + q) * dst_stride, _mm512_shuffle_f32x4(v[0 + q], v[8 + q], 0x88));
        _mm512_storeu_ps(dst + (8 + q) * dst_stride, _mm512_shuffle_f32x4(v[0 + q], v[8 + q], 0xdd));
        _mm512_storeu_ps(dst + (4 + q) * dst_stride, _mm512_shuffle_f32x4(v[4 + q], v[12 + q], 0x88));
        _mm512_storeu_ps(dst + (12 + q) * dst_stride, _mm512_shuffle_f32x4(v[4 + q], v[12 + q], 0xdd));
    }
}

void pack_head_kv(const KvSegment * segs, int n_segs, int64_t width, int64_t h, int64_t head_dim, float * kt, float * vh) {
    constexpr int64_t kKeys = 32;
    auto pack_scalar = [&](const KvSegment & seg, int64_t j, int64_t dst_j, bool scaled, __m512 sc) {
        const float * kj = seg.k + j * width + h * head_dim;
        const float * vj = seg.v + j * width + h * head_dim;
        float * col = kt + (dst_j / kKeys) * head_dim * kKeys + (dst_j % kKeys);
        float * vd = vh + dst_j * head_dim;
        if (scaled) {
            for (int64_t d = 0; d < head_dim; d++) col[d * kKeys] = kj[d] * seg.scale;
            for (int64_t d = 0; d < head_dim; d += 16) _mm512_storeu_ps(vd + d, _mm512_mul_ps(_mm512_loadu_ps(vj + d), sc));
        } else {
            for (int64_t d = 0; d < head_dim; d++) col[d * kKeys] = kj[d];
            for (int64_t d = 0; d < head_dim; d += 16) _mm512_storeu_ps(vd + d, _mm512_loadu_ps(vj + d));
        }
    };
    int64_t dst_j = 0;
    for (int s = 0; s < n_segs; s++) {
        const KvSegment & seg = segs[s];
        const bool scaled = seg.scale != 1.0f;
        const __m512 sc = _mm512_set1_ps(seg.scale);
        int64_t j = 0;
        // Align dst_j to a 16-key boundary so every 16x16 transpose lands within one 32-key block of kt.
        const int64_t lead = std::min(seg.len, (16 - (dst_j % 16)) % 16);
        for (; j < lead; j++, dst_j++) pack_scalar(seg, j, dst_j, scaled, sc);
        for (; j + 16 <= seg.len; j += 16, dst_j += 16) {
            const float * kb = seg.k + j * width + h * head_dim;
            float * dst = kt + (dst_j / kKeys) * head_dim * kKeys + (dst_j % kKeys);
            for (int64_t d = 0; d < head_dim; d += 16) {
                if (scaled) {
                    transpose16x16<true>(kb + d, width, dst + d * kKeys, kKeys, sc);
                } else {
                    transpose16x16<false>(kb + d, width, dst + d * kKeys, kKeys, sc);
                }
            }
            for (int64_t i = 0; i < 16; i++) {
                const float * vj = seg.v + (j + i) * width + h * head_dim;
                float * vd = vh + (dst_j + i) * head_dim;
                for (int64_t d = 0; d < head_dim; d += 16) {
                    __m512 vv = _mm512_loadu_ps(vj + d);
                    if (scaled) vv = _mm512_mul_ps(vv, sc);
                    _mm512_storeu_ps(vd + d, vv);
                }
            }
        }
        for (; j < seg.len; j++, dst_j++) pack_scalar(seg, j, dst_j, scaled, sc);
    }
}

void score_and_weigh(const float * q, int64_t r0, int64_t nr, int64_t width, int64_t h, int64_t head_dim, float scale,
                     const float * kt, const float * vh, int64_t n_kv, int64_t padded, float * s, float * y) {
    constexpr int64_t kQ = 12, kKeys = 32;
    const int64_t vectors = head_dim / 16;
    // Stage and pre-scale the kQ queries contiguously in L1 so the score loop uses stride head_dim with no GPR spills.
    alignas(64) float ql[kQ * 128];
    const __m512 sc = _mm512_set1_ps(scale);
    for (int64_t rr = 0; rr < kQ; rr++) {
        const float * src = q + (r0 + std::min(rr, nr - 1)) * width + h * head_dim;
        float * dst = ql + rr * head_dim;
        for (int64_t d = 0; d < head_dim; d += 16) _mm512_store_ps(dst + d, _mm512_mul_ps(_mm512_loadu_ps(src + d), sc));
    }
    for (int64_t j = 0; j < padded; j += kKeys) {
        __m512 acc0[kQ], acc1[kQ];
        UNROLL for (int rr = 0; rr < kQ; rr++) acc0[rr] = acc1[rr] = _mm512_setzero_ps();
        const float * block = kt + j * head_dim;
        for (int64_t d = 0; d < head_dim; d++) {
            const __m512 k0 = _mm512_loadu_ps(block + d * kKeys);
            const __m512 k1 = _mm512_loadu_ps(block + d * kKeys + 16);
            UNROLL for (int rr = 0; rr < kQ; rr++) {
                const __m512 x = _mm512_set1_ps(ql[rr * head_dim + d]);
                acc0[rr] = _mm512_fmadd_ps(x, k0, acc0[rr]);
                acc1[rr] = _mm512_fmadd_ps(x, k1, acc1[rr]);
            }
        }
        UNROLL for (int rr = 0; rr < kQ; rr++) {
            float * row = s + rr * padded + j;
            _mm512_storeu_ps(row, acc0[rr]);
            _mm512_storeu_ps(row + 16, acc1[rr]);
        }
    }
    float inv[kQ];
    for (int64_t rr = 0; rr < nr; rr++) {
        float * sr = s + rr * padded;
        __m512 most = _mm512_set1_ps(-INFINITY);
        for (int64_t j = 0; j < n_kv; j += 16) most = _mm512_max_ps(most, _mm512_mask_loadu_ps(most, lanes(n_kv - j), sr + j));
        const __m512 m = _mm512_set1_ps(_mm512_reduce_max_ps(most));
        __m512 sum = _mm512_setzero_ps();
        for (int64_t j = 0; j < n_kv; j += 16) {
            const __mmask16 l = lanes(n_kv - j);
            const __m512 e = _mm512_maskz_mov_ps(l, exp_ps(_mm512_sub_ps(_mm512_loadu_ps(sr + j), m)));
            _mm512_storeu_ps(sr + j, e);
            sum = _mm512_add_ps(sum, e);
        }
        inv[rr] = 1.0f / _mm512_reduce_add_ps(sum);
    }
    const int rows = vectors <= 4 ? 6 : 2;
    for (int64_t g = 0; g < nr; g += rows) {
        const int64_t ng = std::min<int64_t>(rows, nr - g);
        const float * sr[6];
        float * yr[6];
        for (int64_t rr = 0; rr < rows; rr++) {
            const int64_t r = g + std::min(rr, ng - 1);
            sr[rr] = s + r * padded;
            yr[rr] = y + (r0 + r) * width + h * head_dim;
        }
        switch (vectors) {
            case 1: weigh_values<1, 6>(sr, ng, vh, n_kv, inv + g, yr); break;
            case 2: weigh_values<2, 6>(sr, ng, vh, n_kv, inv + g, yr); break;
            case 3: weigh_values<3, 6>(sr, ng, vh, n_kv, inv + g, yr); break;
            case 4: weigh_values<4, 6>(sr, ng, vh, n_kv, inv + g, yr); break;
            case 5: weigh_values<5, 2>(sr, ng, vh, n_kv, inv + g, yr); break;
            case 6: weigh_values<6, 2>(sr, ng, vh, n_kv, inv + g, yr); break;
            case 7: weigh_values<7, 2>(sr, ng, vh, n_kv, inv + g, yr); break;
            default: weigh_values<8, 2>(sr, ng, vh, n_kv, inv + g, yr); break;
        }
    }
}

// Each head's keys are transposed in blocks of 32 via 16x16 AVX-512 transposes directly from the input segments.
// A query broadcast feeds two vectors of scores and 12 queries share each pair of key vectors.
void attention(const float * q, int64_t n_q, const KvSegment * segs, int n_segs, int64_t heads,
               int64_t head_dim, float scale, float * y) {
    if (head_dim <= 0 || head_dim % 16 != 0 || head_dim > 128) throw std::logic_error("heads must be a multiple of 16 values, at most 128");
    int64_t n_kv = 0;
    for (int s = 0; s < n_segs; s++) n_kv += segs[s].len;
    constexpr int64_t kQ = 12, kKeys = 32;
    const int64_t width = heads * head_dim, padded = (n_kv + kKeys - 1) / kKeys * kKeys;
    parallel_for(heads, [&](int64_t h) {
        thread_local std::vector<float> kt, vh, s;
        kt.resize((size_t) (head_dim * padded));
        vh.resize((size_t) (n_kv * head_dim));
        s.resize((size_t) (kQ * padded));
        pack_head_kv(segs, n_segs, width, h, head_dim, kt.data(), vh.data());
        for (int64_t r0 = 0; r0 < n_q; r0 += kQ) {
            score_and_weigh(q, r0, std::min(kQ, n_q - r0), width, h, head_dim, scale, kt.data(), vh.data(), n_kv, padded, s.data(), y);
        }
    });
}

}  // namespace

namespace avx512 {

void snake(const float * x, float * y, int64_t t, int64_t c, const float * alpha, const float * inv_alpha) {
    parallel_for((t + kChunk - 1) / kChunk, [&](int64_t chunk) {
        for (int64_t n = chunk * kChunk; n < std::min(t, (chunk + 1) * kChunk); n++) {
            snake_row(x + n * c, y + n * c, c, {alpha, inv_alpha});
        }
    });
}

void rms_norm_modulate(const float * x, int64_t rows, int64_t dim, float eps, const float * shift, const float * scale, float * y) {
    const __m512 one = _mm512_set1_ps(1.0f);
    parallel_for((rows + 15) / 16, [&](int64_t c) {
        for (int64_t r = c * 16; r < std::min(rows, c * 16 + 16); r++) {
            const float * xr = x + r * dim;
            float * yr = y + r * dim;
            const __m512 norm = _mm512_set1_ps(rms_scale(xr, dim, eps));
            for (int64_t i = 0; i < dim; i += 16) {
                const __mmask16 m = lanes(dim - i);
                const __m512 xv = _mm512_maskz_loadu_ps(m, xr + i);
                const __m512 sv = _mm512_add_ps(_mm512_maskz_loadu_ps(m, scale + i), one);
                const __m512 sh = _mm512_maskz_loadu_ps(m, shift + i);
                _mm512_mask_storeu_ps(yr + i, m, _mm512_fmadd_ps(_mm512_mul_ps(xv, norm), sv, sh));
            }
        }
    });
}

}  // namespace avx512

const Kernels & avx512_kernels() {
    static const Kernels k{"avx512", Precision::F32, avx512::pack, avx512::conv1d, avx512::linear_group,
                           avx512::conv_transpose, avx512::snake, avx512::snake_conv1d, avx512::snake_conv_transpose,
                           avx512::residual_units, attention, swiglu, sigmoid_gate, tanh_op, avx512::rms_norm_modulate,
                           qk_norm_rope, add_gated};
    return k;
}

}  // namespace irodori
