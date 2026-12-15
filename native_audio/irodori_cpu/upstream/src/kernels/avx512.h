#pragma once

#include <immintrin.h>

#include <algorithm>
#include <cmath>

#include "kernels.h"
#include "numeric.h"

namespace irodori::avx512 {

// The packed weights' tiles of output channels, which pack() lays out and the products read.
// int8 takes 48 (three vectors by 8 rows, 24 accumulators), which divides each of the codec's widths (96 to 768).
constexpr int64_t kCols = 32;
constexpr int64_t kCols8 = 48;

inline int64_t tiles(int64_t out) { return (out + kCols - 1) / kCols; }
inline int64_t tiles8(int64_t out) { return (out + kCols8 - 1) / kCols8; }
inline int64_t blocks(int64_t in) { return (in + kBlock - 1) / kBlock; }
inline int64_t even(int64_t in) { return (in + 1) / 2 * 2; }

void pack(const Source & w, Format format, Packed & p);

void conv1d(const float * x, int64_t t, const Packed & w, const float * bias, int64_t dilation, float * y);
void linear_group(const float * x, int64_t t, const LinearOut * outs, int n, const RmsModulate * mod, float * work);
void conv_transpose(const float * x, int64_t t, const Packed & w, const float * bias, int64_t stride, float * y);
void snake(const float * x, float * y, int64_t t, int64_t c, const float * alpha, const float * inv_alpha);
void snake_conv1d(const float * x, int64_t t, const Snake & s, float * work, const Packed & w, const float * bias,
                  int64_t dilation, float * y);
void snake_conv_transpose(const float * x, int64_t t, const Snake & s, float * work, const Packed & w, const float * bias,
                          int64_t stride, float * y);
float * residual_units(float * x, int64_t t, const ResidualUnit * us, int n, float * work);
void rms_norm_modulate(const float * x, int64_t rows, int64_t dim, float eps, const float * shift, const float * scale, float * y);

inline __mmask16 lanes(int64_t n) { return n >= 16 ? (__mmask16) 0xffff : n <= 0 ? (__mmask16) 0 : (__mmask16) ((1u << n) - 1); }

inline float rms_scale(const float * x, int64_t n, float eps) {
    __m512d s0 = _mm512_setzero_pd(), s1 = _mm512_setzero_pd();
    int64_t i = 0;
    for (; i + 16 <= n; i += 16) {
        const __m512d a = _mm512_cvtps_pd(_mm256_loadu_ps(x + i));
        const __m512d b = _mm512_cvtps_pd(_mm256_loadu_ps(x + i + 8));
        s0 = _mm512_fmadd_pd(a, a, s0);
        s1 = _mm512_fmadd_pd(b, b, s1);
    }
    double sum = _mm512_reduce_add_pd(_mm512_add_pd(s0, s1));
    for (; i < n; i++) sum += (double) x[i] * x[i];
    return 1.0f / std::sqrt((float) (sum / (double) n) + eps);
}

/**
 * A row of a product's input in the weight's format, by the same rounding as numeric.h's, so that the plain kernels
 * multiply the same values: BF16 pairs into bf16[even(in)], or int8 offset to unsigned into u8, padded with zeros to
 * whole blocks, and its scale into *scale.
 */
inline void round_row(const Packed & w, const float * xr, uint16_t * bf16, uint8_t * u8, float * scale) {
    const int64_t in = w.in;
    if (w.format == Format::BF16) {
        int64_t i = 0;
        // vcvtneps2bf16 rounds as bf16_bits does, whatever MXCSR says: to nearest even, a denormal to a signed zero and
        // a NaN kept quiet.
        for (; i + 16 <= in; i += 16) {
            const __m256bh rounded = _mm512_cvtneps_pbh(_mm512_loadu_ps(xr + i));
            _mm256_storeu_si256(reinterpret_cast<__m256i *>(bf16 + i), (__m256i) rounded);
        }
        for (; i < in; i++) bf16[i] = bf16_bits(xr[i]);
        if (even(in) > in) bf16[in] = 0;
        return;
    }
    __m512 most = _mm512_setzero_ps();
    for (int64_t i = 0; i < in; i += 16) most = _mm512_max_ps(most, _mm512_abs_ps(_mm512_maskz_loadu_ps(lanes(in - i), xr + i)));
    const float m = _mm512_reduce_max_ps(most);
    const __m512 inverse = _mm512_set1_ps(m > 0 ? 127.0f / m : 0.0f);
    // vpdpbusd multiplies unsigned bytes: q + 128, whose extra 128 times the weights' sum is taken off.
    const __m128i offset = _mm_set1_epi8((char) 0x80);
    for (int64_t i = 0; i < blocks(in) * kBlock; i += 16) {
        const __m512 v = _mm512_maskz_loadu_ps(lanes(in - i), xr + i);
        const __m512i q = _mm512_cvt_roundps_epi32(_mm512_mul_ps(v, inverse), _MM_FROUND_TO_NEAREST_INT | _MM_FROUND_NO_EXC);
        _mm_storeu_si128(reinterpret_cast<__m128i *>(u8 + i), _mm_xor_si128(_mm512_cvtepi32_epi8(q), offset));
    }
    *scale = m / 127.0f;
}

/**
 * RMSNorm + AdaLN modulation fused directly into round_row(): BF16 converts in registers with zero intermediate writes;
 * int8 tracks max(|y|) while writing one L1 row buffer `tmp` [in], skipping round_row's first pass. Matches
 * rms_norm_modulate() followed by round_row() to the bit.
 */
inline void round_modulated_row(const Packed & w, const float * xr, const RmsModulate & mod, float * tmp,
                                uint16_t * bf16, uint8_t * u8, float * scale) {
    const int64_t in = w.in;
    const __m512 norm = _mm512_set1_ps(rms_scale(xr, in, mod.eps));
    const __m512 one = _mm512_set1_ps(1.0f);
    if (w.format == Format::BF16) {
        int64_t i = 0;
        for (; i + 16 <= in; i += 16) {
            const __m512 xv = _mm512_loadu_ps(xr + i);
            const __m512 sv = _mm512_add_ps(_mm512_loadu_ps(mod.scale + i), one);
            const __m512 sh = _mm512_loadu_ps(mod.shift + i);
            const __m512 yv = _mm512_fmadd_ps(_mm512_mul_ps(xv, norm), sv, sh);
            _mm256_storeu_si256(reinterpret_cast<__m256i *>(bf16 + i), (__m256i) _mm512_cvtneps_pbh(yv));
        }
        if (i < in) {
            const __mmask16 m = lanes(in - i);
            const __m512 xv = _mm512_maskz_loadu_ps(m, xr + i);
            const __m512 sv = _mm512_add_ps(_mm512_maskz_loadu_ps(m, mod.scale + i), one);
            const __m512 sh = _mm512_maskz_loadu_ps(m, mod.shift + i);
            alignas(64) float tail[16];
            _mm512_store_ps(tail, _mm512_fmadd_ps(_mm512_mul_ps(xv, norm), sv, sh));
            for (int64_t k = 0; i + k < in; k++) bf16[i + k] = bf16_bits(tail[k]);
        }
        if (even(in) > in) bf16[in] = 0;
        return;
    }
    __m512 most = _mm512_setzero_ps();
    for (int64_t i = 0; i < in; i += 16) {
        const __mmask16 m = lanes(in - i);
        const __m512 xv = _mm512_maskz_loadu_ps(m, xr + i);
        const __m512 sv = _mm512_add_ps(_mm512_maskz_loadu_ps(m, mod.scale + i), one);
        const __m512 sh = _mm512_maskz_loadu_ps(m, mod.shift + i);
        const __m512 yv = _mm512_maskz_mov_ps(m, _mm512_fmadd_ps(_mm512_mul_ps(xv, norm), sv, sh));
        _mm512_mask_storeu_ps(tmp + i, m, yv);
        most = _mm512_max_ps(most, _mm512_abs_ps(yv));
    }
    const float m = _mm512_reduce_max_ps(most);
    const __m512 inverse = _mm512_set1_ps(m > 0 ? 127.0f / m : 0.0f);
    const __m128i offset = _mm_set1_epi8((char) 0x80);
    for (int64_t i = 0; i < blocks(in) * kBlock; i += 16) {
        const __m512 v = _mm512_maskz_loadu_ps(lanes(in - i), tmp + i);
        const __m512i q = _mm512_cvt_roundps_epi32(_mm512_mul_ps(v, inverse), _MM_FROUND_TO_NEAREST_INT | _MM_FROUND_NO_EXC);
        _mm_storeu_si128(reinterpret_cast<__m128i *>(u8 + i), _mm_xor_si128(_mm512_cvtepi32_epi8(q), offset));
    }
    *scale = m / 127.0f;
}

// sin^2 x for |x| below about 1e4: x - q pi/2 = r in three parts, then sin r by the minimax polynomial of Cephes's sinf
// on [-pi/4, pi/4], squared, and for odd q cos^2 r = 1 - sin^2 r, which is at least 1/2 there: one polynomial, where
// sin x needs sin r's and cos r's.
inline __m512 sin2_ps(__m512 x) {
    const __m512 qf = _mm512_roundscale_ps(_mm512_mul_ps(x, _mm512_set1_ps(0.63661977236758134f)),
                                           _MM_FROUND_TO_NEAREST_INT | _MM_FROUND_NO_EXC);
    const __m512i q = _mm512_cvtps_epi32(qf);
    __m512 r = _mm512_fnmadd_ps(qf, _mm512_set1_ps(1.5703125f), x);
    r = _mm512_fnmadd_ps(qf, _mm512_set1_ps(4.837512969970703125e-4f), r);
    r = _mm512_fnmadd_ps(qf, _mm512_set1_ps(7.54978995489188216e-8f), r);
    const __m512 r2 = _mm512_mul_ps(r, r);
    __m512 s = _mm512_fmadd_ps(r2, _mm512_set1_ps(-1.9515295891e-4f), _mm512_set1_ps(8.3321608736e-3f));
    s = _mm512_fmadd_ps(s, r2, _mm512_set1_ps(-1.6666654611e-1f));
    s = _mm512_fmadd_ps(_mm512_mul_ps(s, r2), r, r);
    const __m512 s2 = _mm512_mul_ps(s, s);
    return _mm512_mask_sub_ps(s2, _mm512_test_epi32_mask(q, _mm512_set1_epi32(1)), _mm512_set1_ps(1.0f), s2);
}

/** y[c] = the snake of x[c]; y may be x. Two vectors at a time, so that one's sin2_ps runs while the other's waits. */
inline void snake_row(const float * x, float * y, int64_t c, const Snake & s) {
    int64_t i = 0;
    for (; i + 32 <= c; i += 32) {
        const __m512 v0 = _mm512_loadu_ps(x + i);
        const __m512 v1 = _mm512_loadu_ps(x + i + 16);
        const __m512 s0 = sin2_ps(_mm512_mul_ps(v0, _mm512_loadu_ps(s.alpha + i)));
        const __m512 s1 = sin2_ps(_mm512_mul_ps(v1, _mm512_loadu_ps(s.alpha + i + 16)));
        _mm512_storeu_ps(y + i, _mm512_fmadd_ps(s0, _mm512_loadu_ps(s.inv_alpha + i), v0));
        _mm512_storeu_ps(y + i + 16, _mm512_fmadd_ps(s1, _mm512_loadu_ps(s.inv_alpha + i + 16), v1));
    }
    for (; i < c; i += 16) {
        const __mmask16 m = lanes(c - i);
        const __m512 v = _mm512_maskz_loadu_ps(m, x + i);
        const __m512 s2 = sin2_ps(_mm512_mul_ps(v, _mm512_maskz_loadu_ps(m, s.alpha + i)));
        _mm512_mask_storeu_ps(y + i, m, _mm512_fmadd_ps(s2, _mm512_maskz_loadu_ps(m, s.inv_alpha + i), v));
    }
}

/**
 * snake_row() and then round_row() of one row, kept in registers: the snake of xr, or with Add of xr + a, which is also
 * stored into yr, so that the next residual unit's input is rounded without reading the sum back. BF16 is rounded from
 * the registers; int8 writes the snake once to tmp[in] while finding its largest magnitude. The values are those of
 * the separate calls to the bit. Two vectors at a time, so that one's sin2_ps runs while the other's waits.
 */
template <bool Add>
inline void snake_round(const Packed & w, const float * xr, const float * a, float * yr, const Snake & s, float * tmp,
                        uint16_t * bf16, uint8_t * u8, float * scale) {
    const int64_t in = w.in;
    const __mmask16 all = (__mmask16) 0xffff;
    auto source = [&](int64_t i, __mmask16 m) {
        if (!Add) return _mm512_maskz_loadu_ps(m, xr + i);
        const __m512 v = _mm512_add_ps(_mm512_maskz_loadu_ps(m, xr + i), _mm512_maskz_loadu_ps(m, a + i));
        _mm512_mask_storeu_ps(yr + i, m, v);
        return v;
    };
    auto snake = [&](__m512 v, int64_t i, __mmask16 m) {
        const __m512 s2 = sin2_ps(_mm512_mul_ps(v, _mm512_maskz_loadu_ps(m, s.alpha + i)));
        return _mm512_maskz_mov_ps(m, _mm512_fmadd_ps(s2, _mm512_maskz_loadu_ps(m, s.inv_alpha + i), v));
    };
    if (w.format == Format::BF16) {
        auto store = [&](int64_t i, __m512 y) {
            _mm256_storeu_si256(reinterpret_cast<__m256i *>(bf16 + i), (__m256i) _mm512_cvtneps_pbh(y));
        };
        int64_t i = 0;
        for (; i + 32 <= in; i += 32) {
            const __m512 v0 = source(i, all), v1 = source(i + 16, all);
            store(i, snake(v0, i, all));
            store(i + 16, snake(v1, i + 16, all));
        }
        for (; i + 16 <= in; i += 16) store(i, snake(source(i, all), i, all));
        if (i < in) {
            const __mmask16 m = lanes(in - i);
            alignas(64) float tail[16];
            _mm512_store_ps(tail, snake(source(i, m), i, m));
            for (int64_t k = 0; i + k < in; k++) bf16[i + k] = bf16_bits(tail[k]);
        }
        if (even(in) > in) bf16[in] = 0;
        return;
    }
    __m512 most0 = _mm512_setzero_ps(), most1 = _mm512_setzero_ps();
    int64_t i = 0;
    for (; i + 32 <= in; i += 32) {
        const __m512 v0 = source(i, all), v1 = source(i + 16, all);
        const __m512 y0 = snake(v0, i, all), y1 = snake(v1, i + 16, all);
        _mm512_storeu_ps(tmp + i, y0);
        _mm512_storeu_ps(tmp + i + 16, y1);
        most0 = _mm512_max_ps(most0, _mm512_abs_ps(y0));
        most1 = _mm512_max_ps(most1, _mm512_abs_ps(y1));
    }
    for (; i < in; i += 16) {
        const __mmask16 m = lanes(in - i);
        const __m512 y = snake(source(i, m), i, m);
        _mm512_mask_storeu_ps(tmp + i, m, y);
        most0 = _mm512_max_ps(most0, _mm512_abs_ps(y));
    }
    const float m = _mm512_reduce_max_ps(_mm512_max_ps(most0, most1));
    const __m512 inverse = _mm512_set1_ps(m > 0 ? 127.0f / m : 0.0f);
    const __m128i offset = _mm_set1_epi8((char) 0x80);
    for (int64_t j = 0; j < blocks(in) * kBlock; j += 16) {
        const __m512 v = _mm512_maskz_loadu_ps(lanes(in - j), tmp + j);
        const __m512i q = _mm512_cvt_roundps_epi32(_mm512_mul_ps(v, inverse), _MM_FROUND_TO_NEAREST_INT | _MM_FROUND_NO_EXC);
        _mm_storeu_si128(reinterpret_cast<__m128i *>(u8 + j), _mm_xor_si128(_mm512_cvtepi32_epi8(q), offset));
    }
    *scale = m / 127.0f;
}

inline void snake_round_row(const Packed & w, const float * xr, const Snake & s, float * tmp, uint16_t * bf16, uint8_t * u8,
                            float * scale) {
    snake_round<false>(w, xr, nullptr, nullptr, s, tmp, bf16, u8, scale);
}

/** yr = xr + a, and the next unit's input rounded from the snake of yr. */
inline void add_snake_round_row(const Packed & w, const float * xr, const float * a, float * yr, const Snake & s, float * tmp,
                                uint16_t * bf16, uint8_t * u8, float * scale) {
    snake_round<true>(w, xr, a, yr, s, tmp, bf16, u8, scale);
}

}  // namespace irodori::avx512
