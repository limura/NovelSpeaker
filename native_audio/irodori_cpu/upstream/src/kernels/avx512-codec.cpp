// The codec's own AVX-512 kernels: conv_out's single output channel, and the residual units that run conv1, the snake,
// conv2 and the sum a chunk of rows at a time.

#include <immintrin.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <stdexcept>
#include <vector>

#include "avx512-products.h"
#include "numeric.h"

namespace irodori {
namespace avx512 {

// Single-output-channel convolution (codec.dec.conv_out, 96 -> 1 k=7): dense weight extraction avoids 128-byte
// strided weight loads and uses all 16/32/64 SIMD lanes across `in` instead of leaving 15 of 16 output lanes masked.
void run_rows_out1(const Product & p, int64_t r_begin, int64_t r_end, const void * zeros, const float * zero_scale) {
    const Packed & w = *p.w;
    const Format f = w.format;
    const float bias0 = p.bias[0];
    if (f == Format::Int8) {
        const int64_t ot = tiles8(w.out), padded_in = blocks(w.in) * kBlock;
        const int64_t padded64 = (padded_in + 63) / 64 * 64;
        std::vector<int8_t> w_flat((size_t) p.n_terms * (size_t) padded64, 0);
        int32_t w_sum[8];
        float w_scale[8];
        for (int j = 0; j < p.n_terms; j++) {
            const size_t at = (size_t) (p.terms[j].tap * ot);
            const int8_t * wp = static_cast<const int8_t *>(w.values) + at * (size_t) padded_in * kCols8;
            int8_t * dst = w_flat.data() + (size_t) j * (size_t) padded64;
            for (int64_t k = 0; k < padded_in; k += 4) std::memcpy(dst + k, wp + k * kCols8, 4);
            w_sum[j] = w.sums[at * kCols8];
            w_scale[j] = w.scales[at * kCols8];
        }
        for (int64_t r = r_begin; r < r_end; r += 4) {
            const int64_t nr = std::min<int64_t>(4, r_end - r);
            float acc[4] = {bias0, bias0, bias0, bias0};
            for (int j = 0; j < p.n_terms; j++) {
                const uint8_t * xr[4];
                const float * xs[4];
                term_rows<4>(p.terms[j], r, nr, padded_in, zeros, xr, p.x_scales, zero_scale, xs);
                const int8_t * wf = w_flat.data() + (size_t) j * (size_t) padded64;
                __m512i iv[4] = {_mm512_setzero_si512(), _mm512_setzero_si512(), _mm512_setzero_si512(), _mm512_setzero_si512()};
                int64_t k = 0;
                for (; k + 64 <= padded_in; k += 64) {
                    const __m512i wv = _mm512_loadu_si512(wf + k);
                    UNROLL for (int rr = 0; rr < 4; rr++) iv[rr] = _mm512_dpbusd_epi32(iv[rr], _mm512_loadu_si512(xr[rr] + k), wv);
                }
                if (k < padded_in) {
                    const __m512i wv = _mm512_loadu_si512(wf + k);
                    UNROLL for (int rr = 0; rr < 4; rr++) {
                        const __m512i xv = _mm512_zextsi256_si512(_mm256_loadu_si256(reinterpret_cast<const __m256i *>(xr[rr] + k)));
                        iv[rr] = _mm512_dpbusd_epi32(iv[rr], xv, wv);
                    }
                }
                const int32_t init = w_sum[j];
                const float ws = w_scale[j];
                UNROLL for (int rr = 0; rr < 4; rr++) {
                    if (rr >= nr) break;
                    const int32_t sum = init + _mm512_reduce_add_epi32(iv[rr]);
                    acc[rr] = std::fma((float) sum, ws * (*xs[rr]), acc[rr]);
                }
            }
            for (int64_t rr = 0; rr < nr; rr++) p.y[r + rr - p.y_from] = acc[rr];
        }
        return;
    }
    if (f == Format::BF16) {
        const int64_t ot = tiles(w.out), in2 = even(w.in), padded = (in2 + 31) / 32 * 32;
        std::vector<uint16_t> w_flat((size_t) p.n_terms * (size_t) padded, 0);
        for (int j = 0; j < p.n_terms; j++) {
            const uint16_t * wp = static_cast<const uint16_t *>(w.values) + (p.terms[j].tap * ot) * in2 * kCols;
            uint16_t * dst = w_flat.data() + (size_t) j * (size_t) padded;
            for (int64_t i = 0; i < in2; i += 2) {
                dst[i] = wp[i * kCols];
                dst[i + 1] = wp[i * kCols + 1];
            }
        }
        const int64_t bytes = row_bytes(w);
        for (int64_t r = r_begin; r < r_end; r += 4) {
            const int64_t nr = std::min<int64_t>(4, r_end - r);
            __m512 acc[4] = {_mm512_setzero_ps(), _mm512_setzero_ps(), _mm512_setzero_ps(), _mm512_setzero_ps()};
            for (int j = 0; j < p.n_terms; j++) {
                const uint8_t * xr[4];
                term_rows<4>(p.terms[j], r, nr, bytes, zeros, xr);
                const uint16_t * wf = w_flat.data() + (size_t) j * (size_t) padded;
                int64_t i = 0;
                for (; i + 32 <= in2; i += 32) {
                    const __m512bh wv = (__m512bh) _mm512_loadu_si512(wf + i);
                    UNROLL for (int rr = 0; rr < 4; rr++) {
                        acc[rr] = _mm512_dpbf16_ps(acc[rr], wv, (__m512bh) _mm512_loadu_si512(xr[rr] + i * 2));
                    }
                }
                if (i < in2) {
                    const __mmask32 m = (__mmask32) ((1u << (in2 - i)) - 1);
                    const __m512bh wv = (__m512bh) _mm512_loadu_si512(wf + i);
                    UNROLL for (int rr = 0; rr < 4; rr++) {
                        acc[rr] = _mm512_dpbf16_ps(acc[rr], wv, (__m512bh) _mm512_maskz_loadu_epi16(m, xr[rr] + i * 2));
                    }
                }
            }
            for (int64_t rr = 0; rr < nr; rr++) p.y[r + rr - p.y_from] = bias0 + _mm512_reduce_add_ps(acc[rr]);
        }
        return;
    }
    const int64_t ot = tiles(w.out), padded = (w.in + 15) / 16 * 16;
    std::vector<float> w_flat((size_t) p.n_terms * (size_t) padded, 0.0f);
    for (int j = 0; j < p.n_terms; j++) {
        float * dst = w_flat.data() + (size_t) j * (size_t) padded;
        if (f == Format::F16) {
            const uint16_t * wp = static_cast<const uint16_t *>(w.values) + (p.terms[j].tap * ot) * w.in * kCols;
            for (int64_t i = 0; i < w.in; i++) dst[i] = f16_to_f32(wp[i * kCols]);
        } else {
            const float * wp = static_cast<const float *>(w.values) + (p.terms[j].tap * ot) * w.in * kCols;
            for (int64_t i = 0; i < w.in; i++) dst[i] = wp[i * kCols];
        }
    }
    const int64_t bytes = row_bytes(w);
    for (int64_t r = r_begin; r < r_end; r += 4) {
        const int64_t nr = std::min<int64_t>(4, r_end - r);
        __m512 acc[4] = {_mm512_setzero_ps(), _mm512_setzero_ps(), _mm512_setzero_ps(), _mm512_setzero_ps()};
        for (int j = 0; j < p.n_terms; j++) {
            const uint8_t * xr[4];
            term_rows<4>(p.terms[j], r, nr, bytes, zeros, xr);
            const float * wf = w_flat.data() + (size_t) j * (size_t) padded;
            for (int64_t i = 0; i < w.in; i += 16) {
                const __mmask16 m = lanes(w.in - i);
                const __m512 wv = _mm512_loadu_ps(wf + i);
                UNROLL for (int rr = 0; rr < 4; rr++) {
                    acc[rr] = _mm512_fmadd_ps(wv, _mm512_maskz_loadu_ps(m, reinterpret_cast<const float *>(xr[rr]) + i), acc[rr]);
                }
            }
        }
        for (int64_t rr = 0; rr < nr; rr++) p.y[r + rr - p.y_from] = bias0 + _mm512_reduce_add_ps(acc[rr]);
    }
}

namespace {

// The two convolutions can reuse t_unit_x for their inputs since conv1 finishes before the second snake.
thread_local Scratch<float> t_unit_h, t_unit_x, t_unit_a, t_unit_scales;
thread_local Scratch<uint16_t> t_unit_bf16;
thread_local Scratch<uint8_t> t_unit_u8;

/**
 * A residual unit a chunk of kChunk rows at a time: conv1's rows from its input `in`, then the snake of them rounded,
 * conv2 and the sum, while the chunk is in the cache. With `next`, the next unit's input is rounded from the chunk's
 * sums into `after` too, as conv1's taps reach across chunks and so need all rows rounded before them.
 * Unfused, conv2 and the sum streamed each layer's activations through memory again, conv2 at 20 to 34% of vpdpbusd's
 * peak where conv1 ran at 56 to 74%; fused, the codec of the 20 sentences took 19.81 s where it took 22.62 at int8
 * under 1.5 CPUs with 2 threads (development machine, 2026-12-13).
 */
void unit(const float * x, float * out, int64_t t, const ResidualUnit & u, const Input & in, const ResidualUnit * next, const Input & after) {
    const Packed & w1 = *u.conv1, & w2 = *u.conv2;
    if (w2.k != 1 || w2.in != w1.out || w2.out != w1.in) {
        throw std::logic_error("a residual unit's conv2 is not a linear layer back to its input");
    }
    const Product p1 = convolution(in, t, w1, u.bias1, u.dilation, nullptr);
    const int64_t c = w1.in, mid = w1.out, nb = blocks(mid);
    const std::vector<uint8_t> zeros((size_t) std::max(row_bytes(w1), row_bytes(w2)), 0);
    const float zero_scale = 0.0f;
    parallel_for((t + kChunk - 1) / kChunk, [&](int64_t chunk) {
        const int64_t r0 = chunk * kChunk, n = std::min(kChunk, t - r0);
        Product q1 = p1;
        if (!rounds_input(w1)) {
            // Include the neighbours read by the outer taps. Repeating the snake there lets each thread
            // consume its own rows immediately, without streaming the entire layer through memory.
            const int64_t lo = std::max<int64_t>(0, r0 + q1.terms[0].offset);
            const int64_t hi = std::min(t, r0 + n + q1.terms[q1.n_terms - 1].offset);
            float * local = t_unit_x.get((hi - lo) * c);
            for (int64_t r = lo; r < hi; r++) snake_row(x + r * c, local + (r - lo) * c, c, u.snake1);
            for (int j = 0; j < q1.n_terms; j++) {
                q1.terms[j].x = local;
                q1.terms[j].offset -= lo;
            }
        }
        q1.y = t_unit_h.get(kChunk * mid);
        q1.y_from = r0;
        run_rows(q1, r0, r0 + n, 0, output_tiles(w1), zeros.data(), &zero_scale);

        uint16_t * bf16 = w2.format == Format::BF16 ? t_unit_bf16.get(kChunk * even(mid)) : nullptr;
        uint8_t * u8 = w2.format == Format::Int8 ? t_unit_u8.get(kChunk * nb * kBlock) : nullptr;
        float * scales = w2.format == Format::Int8 ? t_unit_scales.get(kChunk) : nullptr;
        float * snaked = t_unit_x.get(rounds_input(w2) ? std::max(mid, c) : kChunk * std::max(mid, c));
        if (rounds_input(w2)) {
            for (int64_t i = 0; i < n; i++) {
                snake_round_row(w2, q1.y + i * mid, u.snake2, snaked, bf16 ? bf16 + i * even(mid) : nullptr,
                                u8 ? u8 + i * nb * kBlock : nullptr, scales ? scales + i : nullptr);
            }
        } else {
            for (int64_t i = 0; i < n; i++) snake_row(q1.y + i * mid, snaked + i * mid, mid, u.snake2);
        }
        const void * x2 = bf16 ? (const void *) bf16 : u8 ? (const void *) u8 : (const void *) snaked;
        float * a = t_unit_a.get(kChunk * c);
        Product q2{a, c, n, &w2, u.bias2, scales, {{x2, 0, 0, n, 0}}, 1};
        run_rows(q2, 0, n, 0, output_tiles(w2), zeros.data(), &zero_scale);
        const float * xr = x + r0 * c;
        float * yr = out + r0 * c;
        if (!next) {
            for (int64_t i = 0; i < n * c; i += 16) {
                const __mmask16 m = lanes(n * c - i);
                _mm512_mask_storeu_ps(yr + i, m, _mm512_add_ps(_mm512_maskz_loadu_ps(m, xr + i), _mm512_maskz_loadu_ps(m, a + i)));
            }
            return;
        }
        for (int64_t i = 0; i < n; i++) {
            add_snake_round_row(*next->conv1, xr + i * c, a + i * c, yr + i * c, next->snake1, snaked,
                                after.bf16 ? after.bf16 + (r0 + i) * after.row : nullptr,
                                after.u8 ? after.u8 + (r0 + i) * after.row : nullptr,
                                after.scales ? after.scales + r0 + i : nullptr);
        }
    });
}

}  // namespace

float * residual_units(float * x, int64_t t, const ResidualUnit * us, int n, float * work) {
    if (n == 0) return x;
    if (!rounds_input(*us[0].conv1)) {
        // Keep x intact until every thread has read its neighbours.
        for (int j = 0; j < n; j++) {
            const Input in(*us[j].conv1, x, t);
            unit(x, work, t, us[j], in, nullptr, in);
            std::swap(x, work);
        }
        return x;
    }
    Input in(*us[0].conv1, x, t, &us[0].snake1);
    for (int j = 0; j < n; j++) {
        const ResidualUnit * next = j + 1 < n ? &us[j + 1] : nullptr;
        const Input after = next ? Input(*next->conv1, t, (j + 1) % 2) : in;
        unit(x, x, t, us[j], in, next, after);
        in = after;
    }
    return x;
}

}  // namespace avx512
}  // namespace irodori
