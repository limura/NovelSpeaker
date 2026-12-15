// The AVX-512 matrix products: the tiles of F32, F16, BF16 (vdpbf16ps) and int8 (vpdpbusd) products that convolutions,
// linear layers and the codec's residual units (avx512-codec.cpp) run on, over the weights avx512-pack.cpp packs. A
// precision's instructions run only once the CPU is known to have them.

#include <immintrin.h>

#include <algorithm>
#include <cstring>
#include <memory>
#include <stdexcept>
#include <type_traits>

#include "avx512-products.h"
#include "numeric.h"

namespace irodori {
namespace avx512 {

// The rounded inputs, one product's at a time on each thread. Allocated for each product, the codec's largest (46 MB
// for 10 s of speech) were mapped and faulted in afresh every time, 1.7% of the codec's time at int8 under 1.5 CPUs
// (2026-12-13).
// Two sets, so that the codec's residual units can round the next unit's input while they read their own.
thread_local Scratch<uint16_t> t_bf16[2];
thread_local Scratch<uint8_t> t_u8[2];
thread_local Scratch<float> t_scales[2];
thread_local Scratch<float> t_pre_row;

namespace {

// vpdpbusd by its intrinsic. An inline asm with a "+v" operand, which GCC 14 ran 1.3% faster in the codec, made GCC
// 11 (CI's, which builds the releases) keep all 24 accumulators on the stack, a load and a store around every
// vpdpbusd: 0.1.6's release ran its int8 products at 0.44 of the speed, the whole worker at 0.6 of 0.1.5's on Muse and
// the development machine. With the intrinsic, GCC 11, 12, 13 and 14 and clang 18 ran within 1.5% of each other
// (development machine, 2026-12-15).
inline void dpbusd(__m512i & acc, __m512i u8_a, __m512i s8_b) { acc = _mm512_dpbusd_epi32(acc, u8_a, s8_b); }

template <Format F> void tile(const Product & p, int64_t r0, int64_t nr, int64_t t, const void * zeros) {
    const Packed & w = *p.w;
    const int64_t cols = std::min<int64_t>(kCols, w.out - t * kCols), ot = tiles(w.out);
    const __mmask16 m0 = lanes(cols), m1 = lanes(cols - 16);
    const __m512 b0 = _mm512_maskz_loadu_ps(m0, p.bias + t * kCols), b1 = _mm512_maskz_loadu_ps(m1, p.bias + t * kCols + 16);
    __m512 acc0[kRows], acc1[kRows];
    UNROLL for (int rr = 0; rr < kRows; rr++) {
        acc0[rr] = b0;
        acc1[rr] = b1;
    }
    const int64_t row = F == Format::BF16 ? even(w.in) : w.in;
    for (int j = 0; j < p.n_terms; j++) {
        const Term & term = p.terms[j];
        const uint8_t * xr[kRows];
        term_rows<kRows>(term, r0, nr, row_bytes(w), zeros, xr);
        if constexpr (F == Format::BF16) {
            const uint16_t * wp = static_cast<const uint16_t *>(w.values) + (term.tap * ot + t) * row * kCols;
            for (int64_t i = 0; i < row; i += 2) {
                const __m512bh w0 = (__m512bh) _mm512_loadu_si512(wp + i * kCols), w1 = (__m512bh) _mm512_loadu_si512(wp + i * kCols + 32);
                UNROLL for (int rr = 0; rr < kRows; rr++) {
                    int32_t pair;
                    std::memcpy(&pair, xr[rr] + i * 2, 4);
                    const __m512bh b = (__m512bh) _mm512_set1_epi32(pair);
                    acc0[rr] = _mm512_dpbf16_ps(acc0[rr], w0, b);
                    acc1[rr] = _mm512_dpbf16_ps(acc1[rr], w1, b);
                }
            }
        } else {
            using W = std::conditional_t<F == Format::F16, uint16_t, float>;
            const W * wp = static_cast<const W *>(w.values) + (term.tap * ot + t) * row * kCols;
            for (int64_t i = 0; i < row; i++) {
                __m512 w0, w1;
                if constexpr (F == Format::F16) {
                    w0 = _mm512_cvtph_ps(_mm256_loadu_si256(reinterpret_cast<const __m256i *>(wp + i * kCols)));
                    w1 = _mm512_cvtph_ps(_mm256_loadu_si256(reinterpret_cast<const __m256i *>(wp + i * kCols + 16)));
                } else {
                    w0 = _mm512_loadu_ps(wp + i * kCols);
                    w1 = _mm512_loadu_ps(wp + i * kCols + 16);
                }
                UNROLL for (int rr = 0; rr < kRows; rr++) {
                    const __m512 b = _mm512_set1_ps(reinterpret_cast<const float *>(xr[rr])[i]);
                    acc0[rr] = _mm512_fmadd_ps(b, w0, acc0[rr]);
                    acc1[rr] = _mm512_fmadd_ps(b, w1, acc1[rr]);
                }
            }
        }
    }
    UNROLL for (int rr = 0; rr < kRows; rr++) {
        if (rr >= nr) break;
        float * yr = p.y + (r0 + rr - p.y_from) * p.y_stride + t * kCols;
        _mm512_mask_storeu_ps(yr, m0, acc0[rr]);
        _mm512_mask_storeu_ps(yr + 16, m1, acc1[rr]);
    }
}

// Each term's integer sums, from -128 times the weights' sum, times the weights' and the input row's scales, added to
// the float32 sums term after term, as the plain kernels add them. With a scale for each block of 32, as Q8_0 has, the
// conversions took a tenth of the products' time; a scale for each row cut the codec's time at int8 by 11% and a step
// of the DiT's by 10 to 12%, the CER unchanged (development machine, 2026-12-13).
//
// One tap (term j) of an 8x48 int8 product over rows [r_begin, r_end) (at most kChunk rows so y stays in L1d).
// Keeping the tap loop outside the row loop keeps one tap's weight panel (9-37 KB in the codec) hot in L1d across all
// 12 row tiles while writing/accumulating directly into p.y with zero stack acc buffer.
template <int C, bool FirstTap>
void tap_int8_cols(const Product & p, int j, int64_t r_begin, int64_t r_end, int64_t t, int64_t cols,
                   const void * zeros, const float * zero_scale) {
    const Packed & w = *p.w;
    const int64_t ot = tiles8(w.out), padded = blocks(w.in) * kBlock;
    const Term & term = p.terms[j];
    const size_t at = (size_t) (term.tap * ot + t);
    const int8_t * wp = static_cast<const int8_t *>(w.values) + at * (size_t) padded * kCols8;

    __mmask16 mask[C];
    __m512 bias[C], cv[C];
    __m512i sum_init[C];
    UNROLL for (int c = 0; c < C; c++) {
        mask[c] = lanes(cols - c * 16);
        if constexpr (FirstTap) bias[c] = _mm512_maskz_loadu_ps(mask[c], p.bias + t * kCols8 + c * 16);
        cv[c] = _mm512_loadu_ps(w.scales.data() + at * kCols8 + c * 16);
        sum_init[c] = _mm512_loadu_si512(w.sums.data() + at * kCols8 + c * 16);
    }

    for (int64_t r0 = r_begin; r0 < r_end; r0 += kRows8) {
        const int64_t nr = std::min<int64_t>(kRows8, r_end - r0);
        __m512i iv[kRows8][C];
        UNROLL for (int rr = 0; rr < kRows8; rr++) {
            UNROLL for (int c = 0; c < C; c++) iv[rr][c] = sum_init[c];
        }
        const float * xs[kRows8];
        if (nr == kRows8 && r0 >= term.lo && r0 + kRows8 <= term.hi) {
            const int64_t first = r0 + term.offset;
            const uint8_t * xb = static_cast<const uint8_t *>(term.x) + first * padded;
            UNROLL for (int rr = 0; rr < kRows8; rr++) xs[rr] = p.x_scales + first + rr;
            for (int64_t k = 0; k < padded; k += 4) {
                const int8_t * wk = wp + k * kCols8;
                __m512i wv[C];
                UNROLL for (int c = 0; c < C; c++) wv[c] = _mm512_loadu_si512(wk + c * 64);
                UNROLL for (int rr = 0; rr < kRows8; rr++) {
                    int32_t four;
                    std::memcpy(&four, xb + rr * padded + k, 4);
                    const __m512i x4 = _mm512_set1_epi32(four);
                    UNROLL for (int c = 0; c < C; c++) dpbusd(iv[rr][c], x4, wv[c]);
                }
            }
        } else {
            const uint8_t * xr[kRows8];
            term_rows<kRows8>(term, r0, nr, padded, zeros, xr, p.x_scales, zero_scale, xs);
            for (int64_t k = 0; k < padded; k += 4) {
                const int8_t * wk = wp + k * kCols8;
                __m512i wv[C];
                UNROLL for (int c = 0; c < C; c++) wv[c] = _mm512_loadu_si512(wk + c * 64);
                UNROLL for (int rr = 0; rr < kRows8; rr++) {
                    int32_t four;
                    std::memcpy(&four, xr[rr] + k, 4);
                    const __m512i x4 = _mm512_set1_epi32(four);
                    UNROLL for (int c = 0; c < C; c++) dpbusd(iv[rr][c], x4, wv[c]);
                }
            }
        }
        UNROLL for (int rr = 0; rr < kRows8; rr++) {
            if (rr >= nr) break;
            const __m512 scale = _mm512_set1_ps(*xs[rr]);
            float * yr = p.y + (r0 + rr - p.y_from) * p.y_stride + t * kCols8;
            UNROLL for (int c = 0; c < C; c++) {
                __m512 base;
                if constexpr (FirstTap) {
                    base = bias[c];
                } else {
                    base = _mm512_maskz_loadu_ps(mask[c], yr + c * 16);
                }
                _mm512_mask_storeu_ps(yr + c * 16, mask[c], _mm512_fmadd_ps(_mm512_cvtepi32_ps(iv[rr][c]), _mm512_mul_ps(cv[c], scale), base));
            }
        }
    }
}

void run_int8_tile(const Product & p, int64_t r_begin, int64_t r_end, int64_t t, const void * zeros, const float * zero_scale) {
    const int64_t cols = std::min<int64_t>(kCols8, p.w->out - t * kCols8);
    if (p.n_terms <= 0 || r_begin >= r_end) return;
    const int64_t step = p.n_terms > 1 ? kChunk : (r_end - r_begin);
    for (int64_t rb = r_begin; rb < r_end; rb += step) {
        const int64_t re = std::min(r_end, rb + step);
        if (cols > 32) {
            tap_int8_cols<3, true>(p, 0, rb, re, t, cols, zeros, zero_scale);
            for (int j = 1; j < p.n_terms; j++) tap_int8_cols<3, false>(p, j, rb, re, t, cols, zeros, zero_scale);
        } else if (cols > 16) {
            tap_int8_cols<2, true>(p, 0, rb, re, t, cols, zeros, zero_scale);
            for (int j = 1; j < p.n_terms; j++) tap_int8_cols<2, false>(p, j, rb, re, t, cols, zeros, zero_scale);
        } else {
            tap_int8_cols<1, true>(p, 0, rb, re, t, cols, zeros, zero_scale);
            for (int j = 1; j < p.n_terms; j++) tap_int8_cols<1, false>(p, j, rb, re, t, cols, zeros, zero_scale);
        }
    }
}

}  // namespace

/** The tiles of p's output columns t_begin to t_end over rows r_begin to r_end. */
void run_rows(const Product & p, int64_t r_begin, int64_t r_end, int64_t t_begin, int64_t t_end, const void * zeros,
              const float * zero_scale) {
    if (p.w->out == 1 && p.y_stride == 1 && t_begin == 0 && t_end == 1) {
        run_rows_out1(p, r_begin, r_end, zeros, zero_scale);
        return;
    }
    const Format f = p.w->format;
    if (f == Format::Int8) {
        for (int64_t t = t_begin; t < t_end; t++) run_int8_tile(p, r_begin, r_end, t, zeros, zero_scale);
        return;
    }
    for (int64_t t = t_begin; t < t_end; t++) {
        for (int64_t r = r_begin; r < r_end; r += kRows) {
            const int64_t nr = std::min(kRows, r_end - r);
            switch (f) {
                case Format::F32: tile<Format::F32>(p, r, nr, t, zeros); break;
                case Format::F16: tile<Format::F16>(p, r, nr, t, zeros); break;
                case Format::BF16: tile<Format::BF16>(p, r, nr, t, zeros); break;
                case Format::Int8: break;
            }
        }
    }
}

void run(const std::vector<Product> & ps) {
    struct Job {
        const Product * p;
        int64_t r_begin, r_end, t_begin, t_end;
    };
    int64_t chunks = 0, bytes = 0, total_ot = 0;
    bool all_linear_short = !ps.empty();
    for (const Product & p : ps) {
        chunks += (p.rows + kChunk - 1) / kChunk;
        bytes = std::max(bytes, row_bytes(*p.w));
        total_ot += output_tiles(*p.w);
        if (p.n_terms != 1 || p.rows > 512) all_linear_short = false;
    }
    // Enough jobs for every thread to take several, when the rows alone are too few.
    const int64_t want = 8 * (int64_t) threads();
    std::vector<Job> jobs;
    // For linear layers with moderate row counts and enough output tiles, partition along output columns only so each
    // weight panel is streamed once across all rows instead of once per kChunk.
    if (all_linear_short && total_ot >= 2 * (int64_t) threads()) {
        for (const Product & p : ps) {
            const int64_t ot = output_tiles(*p.w);
            const int64_t groups = std::max<int64_t>(1, std::min<int64_t>(ot, (want * ot + total_ot - 1) / total_ot));
            for (int64_t g = 0; g < groups; g++) {
                const int64_t t0 = g * ot / groups, t1 = (g + 1) * ot / groups;
                if (t0 < t1) jobs.push_back({&p, 0, p.rows, t0, t1});
            }
        }
    } else {
        for (const Product & p : ps) {
            const int64_t ot = output_tiles(*p.w);
            const int64_t groups = std::max<int64_t>(1, std::min<int64_t>(ot, (want + chunks - 1) / std::max<int64_t>(chunks, 1)));
            const int64_t per = (ot + groups - 1) / groups;
            for (int64_t r = 0; r < p.rows; r += kChunk) {
                for (int64_t t = 0; t < ot; t += per) jobs.push_back({&p, r, std::min(p.rows, r + kChunk), t, std::min(ot, t + per)});
            }
        }
    }
    const std::vector<uint8_t> zeros((size_t) bytes, 0);
    const float zero_scale = 0.0f;
    parallel_for((int64_t) jobs.size(), [&](int64_t j) {
        const Job & job = jobs[(size_t) j];
        run_rows(*job.p, job.r_begin, job.r_end, job.t_begin, job.t_end, zeros.data(), &zero_scale);
    });
}

/** conv1d's product: output row r of tap j reads input row r + j d - (k - 1) d / 2, zero beyond the input. */
Product convolution(const Input & in, int64_t t, const Packed & w, const float * bias, int64_t dilation, float * y) {
    if (w.k < 1) throw std::logic_error("a convolution needs at least one tap");
    if (w.k > 8) throw std::logic_error("convolutions wider than 8 taps are not written");
    Product p{y, w.out, t, &w, bias, in.scales, {}, (int) w.k};
    const int64_t pad = (w.k - 1) * dilation / 2;
    for (int64_t tap = 0; tap < w.k; tap++) {
        const int64_t offset = tap * dilation - pad;
        p.terms[tap] = {in.x, offset, std::max<int64_t>(0, -offset), std::min<int64_t>(t, t - offset), tap};
    }
    return p;
}

namespace {

void convolve(const float * x, int64_t t, const Packed & w, const float * bias, int64_t dilation, float * y, const Snake * pre) {
    const Input in(w, x, t, pre);
    run({convolution(in, t, w, bias, dilation, y)});
}

void convolve_transposed(const float * x, int64_t t, const Packed & w, const float * bias, int64_t stride, float * y,
                         const Snake * pre) {
    // Output sample f * s + j of phase j is tap j + s/2 of input frame f, plus tap j + s/2 + s of frame f - 1 in the
    // first half of the phases or tap j - s/2 of frame f + 1 in the second: two terms per phase.
    const Input in(w, x, t, pre);
    const int64_t half = stride / 2;
    std::vector<Product> ps;
    for (int64_t j = 0; j < stride; j++) {
        Product p{y + j * w.out, stride * w.out, t, &w, bias, in.scales, {}, 2};
        p.terms[0] = {in.x, 0, 0, t, j + half};
        p.terms[1] = j < half ? Term{in.x, -1, 1, t, j + half + stride} : Term{in.x, 1, 0, t - 1, j - half};
        ps.push_back(p);
    }
    run(ps);
}

}  // namespace

void conv1d(const float * x, int64_t t, const Packed & w, const float * bias, int64_t dilation, float * y) {
    convolve(x, t, w, bias, dilation, y, nullptr);
}

void linear_group(const float * x, int64_t t, const LinearOut * outs, int n, const RmsModulate * mod, float * work) {
    if (n <= 0) return;
    const float * src = x;
    const RmsModulate * fused_mod = nullptr;
    std::vector<float> tmp;
    if (mod) {
        if (rounds_input(*outs[0].w)) {
            fused_mod = mod;
        } else {
            const int64_t in = outs[0].w->in;
            if (!work) {
                tmp.resize((size_t) (t * in));
                work = tmp.data();
            }
            rms_norm_modulate(x, t, in, mod->eps, mod->shift, mod->scale, work);
            src = work;
        }
    }
    const Input in(*outs[0].w, src, t, nullptr, fused_mod);
    std::vector<Product> ps;
    ps.reserve((size_t) n);
    for (int i = 0; i < n; i++) {
        if (outs[i].w->k != 1 || outs[i].w->in != outs[0].w->in || outs[i].w->format != outs[0].w->format) {
            throw std::logic_error("linear_group outputs must be linear layers of the same input width and format");
        }
        ps.push_back(convolution(in, t, *outs[i].w, outs[i].bias, 1, outs[i].y));
    }
    run(ps);
}

void conv_transpose(const float * x, int64_t t, const Packed & w, const float * bias, int64_t stride, float * y) {
    convolve_transposed(x, t, w, bias, stride, y, nullptr);
}

void snake_conv1d(const float * x, int64_t t, const Snake & s, float * work, const Packed & w, const float * bias,
                  int64_t dilation, float * y) {
    if (rounds_input(w)) return convolve(x, t, w, bias, dilation, y, &s);
    snake(x, work, t, w.in, s.alpha, s.inv_alpha);
    convolve(work, t, w, bias, dilation, y, nullptr);
}

void snake_conv_transpose(const float * x, int64_t t, const Snake & s, float * work, const Packed & w, const float * bias,
                          int64_t stride, float * y) {
    if (rounds_input(w)) return convolve_transposed(x, t, w, bias, stride, y, &s);
    snake(x, work, t, w.in, s.alpha, s.inv_alpha);
    convolve_transposed(work, t, w, bias, stride, y, nullptr);
}

}  // namespace avx512
}  // namespace irodori
