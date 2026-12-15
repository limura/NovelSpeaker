#pragma once

// What the AVX-512 products share with the codec's kernels (avx512-codec.cpp): a product's terms, its input rounded
// for the weight's format, the thread's scratch and the runs of tiles.

#include <immintrin.h>

#include <algorithm>
#include <memory>
#include <vector>

#include "avx512.h"
#include "parallel.h"

#if defined(__clang__)
#define UNROLL _Pragma("unroll")
#else
#define UNROLL _Pragma("GCC unroll 16")
#endif

namespace irodori {
namespace avx512 {

// A tile is 12 output rows by 32 output channels for F32/F16/BF16 (24 accumulators, two weight vectors and a
// broadcast input), and 8 output rows by 48 output channels for int8 (24 int32 accumulators, three weight vectors).
constexpr int64_t kRows = 12;
constexpr int64_t kRows8 = 8;
constexpr int64_t kChunk = 96;

/** One input of a product: output row r reads input row r + offset when lo <= r < hi, and zeros otherwise. */
struct Term {
    const void * x;  // the input's rows in the format's form
    int64_t offset, lo, hi;
    int64_t tap;
};

/** y[r * y_stride + o] = bias[o] + sum over terms of x[r + offset] times the tap's weight, for r < rows. */
struct Product {
    float * y;
    int64_t y_stride, rows;
    const Packed * w;
    const float * bias;
    const float * x_scales;  // int8: each input row's scale
    Term terms[8];
    int n_terms;
    int64_t y_from = 0;  // the row y begins at
};

/** Storage kept for the thread and grown as needed, left uninitialized. */
template <typename T> class Scratch {
public:
    T * get(int64_t n) {
        if (n > size_) {
            data_.reset(new T[(size_t) n]);
            size_ = n;
        }
        return data_.get();
    }

private:
    std::unique_ptr<T[]> data_;
    int64_t size_ = 0;
};

// The rounded inputs, one product's at a time on each thread. Allocated for each product, the codec's largest (46 MB
// for 10 s of speech) were mapped and faulted in afresh every time, 1.7% of the codec's time at int8 under 1.5 CPUs
// (2026-12-13).
// Two sets, so that the codec's residual units can round the next unit's input while they read their own.
extern thread_local Scratch<uint16_t> t_bf16[2];
extern thread_local Scratch<uint8_t> t_u8[2];
extern thread_local Scratch<float> t_scales[2];
extern thread_local Scratch<float> t_pre_row;

inline bool rounds_input(const Packed & w) { return w.format == Format::BF16 || w.format == Format::Int8; }

/**
 * The input of a product in the weight's format: float32 as given, or each row by round_row(). With `pre`, of the
 * snake of x, taken a row at a time as it is rounded, which spares writing it out and reading it back.
 */
struct Input {
    uint16_t * bf16 = nullptr;
    uint8_t * u8 = nullptr;
    float * scales = nullptr;
    const void * x = nullptr;
    int64_t row = 0;

    /** Room for t rows of a rounding product's input in the thread's scratch `set`, each filled by round(). */
    Input(const Packed & w, int64_t t, int set) {
        if (w.format == Format::BF16) {
            row = even(w.in);
            bf16 = t_bf16[set].get(t * row);
            x = bf16;
        } else {
            row = blocks(w.in) * kBlock;
            u8 = t_u8[set].get(t * row);
            scales = t_scales[set].get(t);
            x = u8;
        }
    }

    Input(const Packed & w, const float * x_in, int64_t t, const Snake * pre = nullptr, const RmsModulate * mod = nullptr)
        : x(x_in) {
        if (!rounds_input(w)) return;
        *this = Input(w, t, 0);
        const int64_t in = w.in;
        // Rows in chunks of up to 96, at least four for each thread, so that a DiT of 54 to 240 frames keeps every
        // thread busy.
        const int64_t chunk = std::max<int64_t>(1, std::min<int64_t>(kChunk, (t + 4 * threads() - 1) / (4 * threads())));
        parallel_for((t + chunk - 1) / chunk, [&](int64_t c) {
            float * tmp = ((pre || mod) && w.format == Format::Int8) ? t_pre_row.get(in) : nullptr;
            for (int64_t r = c * chunk; r < std::min(t, (c + 1) * chunk); r++) {
                if (mod) {
                    round_modulated_row(w, x_in + r * in, *mod, tmp, bf16 ? bf16 + r * row : nullptr,
                                        u8 ? u8 + r * row : nullptr, scales ? scales + r : nullptr);
                } else if (pre) {
                    snake_round_row(w, x_in + r * in, *pre, tmp, bf16 ? bf16 + r * row : nullptr,
                                    u8 ? u8 + r * row : nullptr, scales ? scales + r : nullptr);
                } else {
                    round(w, r, x_in + r * in);
                }
            }
        });
    }

    /** Row r from the values xr. */
    void round(const Packed & w, int64_t r, const float * xr) const {
        round_row(w, xr, bf16 ? bf16 + r * row : nullptr, u8 ? u8 + r * row : nullptr, scales ? scales + r : nullptr);
    }
};

inline int64_t row_bytes(const Packed & w) {
    switch (w.format) {
        case Format::F32: return w.in * 4;
        case Format::F16: return w.in * 4;  // its input is float32
        case Format::BF16: return even(w.in) * 2;
        case Format::Int8: return blocks(w.in) * kBlock;
    }
    return 0;
}

/** A tile's input rows of a term: rows of the input, or `zeros` where a row falls outside it. */
template <int64_t R>
void term_rows(const Term & term, int64_t r0, int64_t nr, int64_t bytes, const void * zeros, const uint8_t * xr[R],
               const float * scales = nullptr, const float * zero_scale = nullptr, const float ** xs = nullptr) {
    if (nr == R && r0 >= term.lo && r0 + R <= term.hi) {
        const int64_t first = r0 + term.offset;
        const auto * x = static_cast<const uint8_t *>(term.x) + first * bytes;
        UNROLL for (int64_t rr = 0; rr < R; rr++) {
            xr[rr] = x + rr * bytes;
            if (xs) xs[rr] = scales + first + rr;
        }
        return;
    }
    for (int64_t rr = 0; rr < R; rr++) {
        const int64_t r = r0 + rr;
        const bool valid = rr < nr && r >= term.lo && r < term.hi;
        xr[rr] = valid ? static_cast<const uint8_t *>(term.x) + (r + term.offset) * bytes : static_cast<const uint8_t *>(zeros);
        if (xs) xs[rr] = valid ? scales + (r + term.offset) : zero_scale;
    }
}

inline int64_t output_tiles(const Packed & w) { return w.format == Format::Int8 ? tiles8(w.out) : tiles(w.out); }

/** The tiles of p's output columns t_begin to t_end over rows r_begin to r_end. */
void run_rows(const Product & p, int64_t r_begin, int64_t r_end, int64_t t_begin, int64_t t_end, const void * zeros,
              const float * zero_scale);

/** A product with a single output channel, codec.dec.conv_out's (avx512-codec.cpp). */
void run_rows_out1(const Product & p, int64_t r_begin, int64_t r_end, const void * zeros, const float * zero_scale);

/** The products, shared out to the threads by rows and output tiles. */
void run(const std::vector<Product> & ps);

/** conv1d's product: output row r of tap j reads input row r + j d - (k - 1) d / 2, zero beyond the input. */
Product convolution(const Input & in, int64_t t, const Packed & w, const float * bias, int64_t dilation, float * y);

}  // namespace avx512
}  // namespace irodori
