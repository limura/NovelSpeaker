// Packing a weight once for the AVX-512 products, in the layouts their tiles read.

#include <immintrin.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <stdexcept>
#include <vector>

#include "avx512.h"
#include "numeric.h"
#include "parallel.h"

namespace irodori {
namespace avx512 {

namespace {

// Widening half precision is exact, so vcvtph2ps gives f16_to_f32's values; returns max(|row|) for int8 quantization.
float source_row_max(const Source & w, int64_t tap, int64_t o, float * row) {
    const int64_t at = (tap * w.out + o) * w.in;
    __m512 most = _mm512_setzero_ps();
    if (w.type == DType::F32) {
        const float * src = static_cast<const float *>(w.data) + at;
        int64_t i = 0;
        for (; i + 16 <= w.in; i += 16) {
            const __m512 v = _mm512_loadu_ps(src + i);
            _mm512_storeu_ps(row + i, v);
            most = _mm512_max_ps(most, _mm512_abs_ps(v));
        }
        float m = _mm512_reduce_max_ps(most);
        for (; i < w.in; i++) {
            row[i] = src[i];
            m = std::max(m, std::fabs(src[i]));
        }
        return m;
    }
    if (w.type == DType::F16) {
        const uint16_t * h = static_cast<const uint16_t *>(w.data) + at;
        int64_t i = 0;
        for (; i + 16 <= w.in; i += 16) {
            const __m512 v = _mm512_cvtph_ps(_mm256_loadu_si256(reinterpret_cast<const __m256i *>(h + i)));
            _mm512_storeu_ps(row + i, v);
            most = _mm512_max_ps(most, _mm512_abs_ps(v));
        }
        float m = _mm512_reduce_max_ps(most);
        for (; i < w.in; i++) {
            const float v = f16_to_f32(h[i]);
            row[i] = v;
            m = std::max(m, std::fabs(v));
        }
        return m;
    }
    // A Q8_0 row is whole blocks.
    const Q8Block * b = static_cast<const Q8Block *>(w.data) + at / kQ8Block;
    for (int64_t j = 0; j * kQ8Block < w.in; j++) {
        const __m512 scale = _mm512_set1_ps(f16_to_f32(b[j].d));
        for (int64_t i = 0; i < kQ8Block; i += 16) {
            const __m512 q = _mm512_cvtepi32_ps(_mm512_cvtepi8_epi32(_mm_loadu_si128(reinterpret_cast<const __m128i *>(b[j].q + i))));
            const __m512 v = _mm512_mul_ps(scale, q);
            _mm512_storeu_ps(row + j * kQ8Block + i, v);
            most = _mm512_max_ps(most, _mm512_abs_ps(v));
        }
    }
    return _mm512_reduce_max_ps(most);
}

// Convert one source row directly into F16 values in registers (vcvtps2ph matches f16_bits).
void source_row_f16(const Source & w, int64_t tap, int64_t o, uint16_t * dst) {
    const int64_t at = (tap * w.out + o) * w.in;
    if (w.type == DType::F16) {
        std::memcpy(dst, static_cast<const uint16_t *>(w.data) + at, (size_t) w.in * sizeof(uint16_t));
        return;
    }
    if (w.type == DType::F32) {
        const float * src = static_cast<const float *>(w.data) + at;
        int64_t i = 0;
        for (; i + 16 <= w.in; i += 16) {
            _mm256_storeu_si256(reinterpret_cast<__m256i *>(dst + i),
                                _mm512_cvtps_ph(_mm512_loadu_ps(src + i), _MM_FROUND_TO_NEAREST_INT));
        }
        for (; i < w.in; i++) dst[i] = f16_bits(src[i]);
        return;
    }
    const Q8Block * b = static_cast<const Q8Block *>(w.data) + at / kQ8Block;
    for (int64_t j = 0; j * kQ8Block < w.in; j++) {
        const __m512 scale = _mm512_set1_ps(f16_to_f32(b[j].d));
        for (int64_t i = 0; i < kQ8Block; i += 16) {
            const __m512 q = _mm512_cvtepi32_ps(_mm512_cvtepi8_epi32(_mm_loadu_si128(reinterpret_cast<const __m128i *>(b[j].q + i))));
            _mm256_storeu_si256(reinterpret_cast<__m256i *>(dst + j * kQ8Block + i),
                                _mm512_cvtps_ph(_mm512_mul_ps(scale, q), _MM_FROUND_TO_NEAREST_INT));
        }
    }
}

// Convert one source row directly into BF16 values in registers (vcvtneps2bf16 matches bf16_bits, round_row says how).
void source_row_bf16(const Source & w, int64_t tap, int64_t o, uint16_t * dst, int64_t in2) {
    const int64_t at = (tap * w.out + o) * w.in;
    if (w.type == DType::F32) {
        const float * src = static_cast<const float *>(w.data) + at;
        int64_t i = 0;
        for (; i + 16 <= w.in; i += 16) {
            _mm256_storeu_si256(reinterpret_cast<__m256i *>(dst + i), (__m256i) _mm512_cvtneps_pbh(_mm512_loadu_ps(src + i)));
        }
        for (; i < w.in; i++) dst[i] = bf16_bits(src[i]);
    } else if (w.type == DType::F16) {
        const uint16_t * h = static_cast<const uint16_t *>(w.data) + at;
        int64_t i = 0;
        for (; i + 16 <= w.in; i += 16) {
            const __m512 v = _mm512_cvtph_ps(_mm256_loadu_si256(reinterpret_cast<const __m256i *>(h + i)));
            _mm256_storeu_si256(reinterpret_cast<__m256i *>(dst + i), (__m256i) _mm512_cvtneps_pbh(v));
        }
        for (; i < w.in; i++) dst[i] = bf16_bits(f16_to_f32(h[i]));
    } else {
        const Q8Block * b = static_cast<const Q8Block *>(w.data) + at / kQ8Block;
        for (int64_t j = 0; j * kQ8Block < w.in; j++) {
            const __m512 scale = _mm512_set1_ps(f16_to_f32(b[j].d));
            for (int64_t i = 0; i < kQ8Block; i += 16) {
                const __m512 q = _mm512_cvtepi32_ps(_mm512_cvtepi8_epi32(_mm_loadu_si128(reinterpret_cast<const __m128i *>(b[j].q + i))));
                _mm256_storeu_si256(reinterpret_cast<__m256i *>(dst + j * kQ8Block + i),
                                    (__m256i) _mm512_cvtneps_pbh(_mm512_mul_ps(scale, q)));
            }
        }
    }
    if (in2 > w.in) dst[w.in] = 0;
}

// Transpose an 8x8 block of 16-bit elements: src[8][src_stride] -> dst[8][dst_stride].
inline void transpose_u16_8x8(const uint16_t * src, int64_t src_stride, uint16_t * dst, int64_t dst_stride) {
    __m128i pairs[8], quads[8];
    for (int r = 0; r < 8; r += 2) {
        const uint16_t * row = src + r * src_stride;
        const __m128i a = _mm_loadu_si128(reinterpret_cast<const __m128i *>(row));
        const __m128i b = _mm_loadu_si128(reinterpret_cast<const __m128i *>(row + src_stride));
        pairs[r] = _mm_unpacklo_epi16(a, b);
        pairs[r + 1] = _mm_unpackhi_epi16(a, b);
    }
    for (int g : {0, 4}) {
        for (int j = 0; j < 2; j++) {
            quads[g + 2 * j] = _mm_unpacklo_epi32(pairs[g + j], pairs[g + j + 2]);
            quads[g + 2 * j + 1] = _mm_unpackhi_epi32(pairs[g + j], pairs[g + j + 2]);
        }
    }
    for (int j = 0; j < 4; j++) {
        uint16_t * row = dst + (2 * j) * dst_stride;
        _mm_storeu_si128(reinterpret_cast<__m128i *>(row), _mm_unpacklo_epi64(quads[j], quads[j + 4]));
        _mm_storeu_si128(reinterpret_cast<__m128i *>(row + dst_stride), _mm_unpackhi_epi64(quads[j], quads[j + 4]));
    }
}

// Transpose rows x in of 16-bit elements into dst[in][DstStride] in sequential 8-input strips.
template <int64_t DstStride>
void transpose_u16_panel(const uint16_t * src, int64_t src_stride, int64_t rows, int64_t in, uint16_t * dst) {
    const int64_t rows8 = rows & ~int64_t{7}, in8 = in & ~int64_t{7};
    if (rows == DstStride) {
        for (int64_t i = 0; i < in8; i += 8) {
            for (int64_t o = 0; o < DstStride; o += 8) {
                transpose_u16_8x8(src + o * src_stride + i, src_stride, dst + i * DstStride + o, DstStride);
            }
        }
    } else {
        for (int64_t i = 0; i < in8; i += 8) {
            for (int64_t o = 0; o < rows8; o += 8) {
                transpose_u16_8x8(src + o * src_stride + i, src_stride, dst + i * DstStride + o, DstStride);
            }
            for (int64_t o = rows8; o < rows; o++) {
                for (int64_t k = 0; k < 8; k++) dst[(i + k) * DstStride + o] = src[o * src_stride + i + k];
            }
        }
    }
    for (int64_t i = in8; i < in; i++) {
        for (int64_t o = 0; o < rows; o++) dst[i * DstStride + o] = src[o * src_stride + i];
    }
}

// Transpose an 8x8 block of 32-bit elements: src[8][src_stride] -> dst[8][dst_stride].
// Shared by F32 (1 float), BF16 (2 bf16s = 1 uint32) and Int8 (4 int8s = 1 uint32).
inline void transpose_u32_8x8(const uint32_t * src, int64_t src_stride, uint32_t * dst, int64_t dst_stride) {
    __m256i r[8], t[8], u[8];
    for (int i = 0; i < 8; i++) r[i] = _mm256_loadu_si256(reinterpret_cast<const __m256i *>(src + i * src_stride));
    for (int i = 0; i < 8; i += 2) {
        t[i] = _mm256_unpacklo_epi32(r[i], r[i + 1]);
        t[i + 1] = _mm256_unpackhi_epi32(r[i], r[i + 1]);
    }
    for (int g : {0, 4}) {
        for (int j = 0; j < 2; j++) {
            u[g + 2 * j] = _mm256_unpacklo_epi64(t[g + j], t[g + j + 2]);
            u[g + 2 * j + 1] = _mm256_unpackhi_epi64(t[g + j], t[g + j + 2]);
        }
    }
    for (int j = 0; j < 4; j++) {
        _mm256_storeu_si256(reinterpret_cast<__m256i *>(dst + j * dst_stride), _mm256_permute2x128_si256(u[j], u[j + 4], 0x20));
        _mm256_storeu_si256(reinterpret_cast<__m256i *>(dst + (j + 4) * dst_stride), _mm256_permute2x128_si256(u[j], u[j + 4], 0x31));
    }
}

// Transpose rows x cols_u32 of 32-bit elements into dst[cols_u32][DstStride] in sequential 8-column strips. The source
// holds floats, pairs of BF16 or fours of int8, so a single element is copied with memcpy: read through a uint32_t, it
// would break strict aliasing, and GCC may then reorder the read before the staging row's stores.
template <int64_t DstStride>
void transpose_u32_panel(const uint32_t * src, int64_t src_stride, int64_t rows, int64_t cols_u32, uint32_t * dst) {
    const int64_t rows8 = rows & ~int64_t{7}, cols8 = cols_u32 & ~int64_t{7};
    if (rows == DstStride) {
        for (int64_t i = 0; i < cols8; i += 8) {
            for (int64_t o = 0; o < DstStride; o += 8) {
                transpose_u32_8x8(src + o * src_stride + i, src_stride, dst + i * DstStride + o, DstStride);
            }
        }
    } else {
        for (int64_t i = 0; i < cols8; i += 8) {
            for (int64_t o = 0; o < rows8; o += 8) {
                transpose_u32_8x8(src + o * src_stride + i, src_stride, dst + i * DstStride + o, DstStride);
            }
            for (int64_t o = rows8; o < rows; o++) {
                for (int64_t k = 0; k < 8; k++) std::memcpy(dst + (i + k) * DstStride + o, src + o * src_stride + i + k, 4);
            }
        }
    }
    for (int64_t i = cols8; i < cols_u32; i++) {
        for (int64_t o = 0; o < rows; o++) std::memcpy(dst + i * DstStride + o, src + o * src_stride + i, 4);
    }
}

inline __mmask16 lanes(int64_t n) { return n >= 16 ? (__mmask16) 0xffff : n <= 0 ? (__mmask16) 0 : (__mmask16) ((1u << n) - 1); }

/** quantize() of n values given precomputed max(|v|), 16 at a time, and the sum of the int8 values. */
float quantize_row(const float * v, int64_t n, int64_t padded, float m, int8_t * q, int32_t * sum) {
    const __m512 inverse = _mm512_set1_ps(m > 0 ? 127.0f / m : 0.0f);
    __m512i total = _mm512_setzero_si512();
    for (int64_t i = 0; i < n; i += 16) {
        const __mmask16 l = lanes(n - i);
        const __m512i r = _mm512_cvt_roundps_epi32(_mm512_mul_ps(_mm512_maskz_loadu_ps(l, v + i), inverse),
                                                   _MM_FROUND_TO_NEAREST_INT | _MM_FROUND_NO_EXC);
        _mm512_mask_cvtepi32_storeu_epi8(q + i, l, r);
        total = _mm512_add_epi32(total, r);
    }
    if (padded > n) std::memset(q + n, 0, (size_t) (padded - n));
    *sum = _mm512_reduce_add_epi32(total);
    return m / 127.0f;
}

}  // namespace

/*
 * The layouts, so that a tile reads its weights in order, the channels past `out` zero:
 *   F32 and F16: [tap][tile][in][32];
 *   BF16: [tap][tile][in / 2][32][2], an input pair per 32-bit lane as vdpbf16ps takes it, `in` made even;
 *   int8: [tap][tile][in / 4][48][4], four inputs per lane as vpdpbusd takes them, `in` padded with zeros to whole
 *   blocks, with a scale and -128 times the sum of the values for each [tap][tile][48].
 */
void pack(const Source & w, Format format, Packed & p) {
    p.format = format;
    p.in = w.in;
    p.out = w.out;
    p.k = w.k;
    const int64_t col_tile = format == Format::Int8 ? kCols8 : kCols;
    const int64_t ot = format == Format::Int8 ? tiles8(w.out) : tiles(w.out);
    const int64_t in = w.in, nb = blocks(in), in2 = even(in), padded = nb * kBlock;
    if (format == Format::F32 && w.type != DType::F32) throw std::logic_error("an F32 weight is packed from F32 alone");
    const int64_t bytes = format == Format::F32 ? in * 4 : format == Format::F16 ? in * 2 : format == Format::BF16 ? in2 * 2 : padded;
    const size_t panel_bytes = (size_t) (col_tile * bytes);
    p.store.reset(new uint8_t[w.k * ot * panel_bytes]);
    if (format == Format::Int8) {
        p.scales.assign((size_t) (w.k * ot * kCols8), 0.0f);
        p.sums.assign(p.scales.size(), 0);
    }
    // Each tile of output channels goes into a panel of its own, so the tiles are shared out to the threads, and each
    // thread faults in its own panels' pages. Packed on one thread a value at a time, v5-Small-MF's Q8_0 file loaded
    // at int8 in 1.58 s under CPUQuota=150% with 2 threads, and in 0.55 s so (development machine, 2026-12-12). From
    // disk, the page cache dropped, both took 4.55 s: reading the file sets the pace, and asking the system to read it
    // ahead gained nothing.
    parallel_for(w.k * ot, [&](int64_t job) {
        const int64_t tap = job / ot, tile = job % ot;
        const int64_t first = tile * col_tile, cols = std::min(col_tile, w.out - first);
        uint8_t * panel = p.store.get() + job * panel_bytes;
        // A full panel is overwritten, so let its thread fault in the pages. Only padding needs zeros.
        if (cols < col_tile) std::memset(panel, 0, panel_bytes);
        if (format == Format::F32) {
            const auto * src = static_cast<const uint32_t *>(w.data) + (tap * w.out + first) * in;
            transpose_u32_panel<kCols>(src, in, cols, in, reinterpret_cast<uint32_t *>(panel));
            return;
        }
        if (format == Format::F16 && w.type == DType::F16) {
            const auto * src = static_cast<const uint16_t *>(w.data) + (tap * w.out + first) * in;
            transpose_u16_panel<kCols>(src, in, cols, in, reinterpret_cast<uint16_t *>(panel));
            return;
        }
        if (format == Format::F16) {
            thread_local std::vector<uint16_t> stage_u16;
            stage_u16.resize((size_t) (cols * in));
            for (int64_t o = 0; o < cols; o++) source_row_f16(w, tap, first + o, stage_u16.data() + o * in);
            transpose_u16_panel<kCols>(stage_u16.data(), in, cols, in, reinterpret_cast<uint16_t *>(panel));
            return;
        }
        if (format == Format::BF16) {
            thread_local std::vector<uint16_t> stage_bf16;
            stage_bf16.resize((size_t) (cols * in2));
            for (int64_t o = 0; o < cols; o++) source_row_bf16(w, tap, first + o, stage_bf16.data() + o * in2, in2);
            transpose_u32_panel<kCols>(reinterpret_cast<const uint32_t *>(stage_bf16.data()), in2 / 2, cols, in2 / 2,
                                       reinterpret_cast<uint32_t *>(panel));
            return;
        }
        thread_local std::vector<float> row;
        thread_local std::vector<int8_t> stage_q;
        row.resize((size_t) in);
        stage_q.resize((size_t) (cols * padded));
        for (int64_t o = 0; o < cols; o++) {
            const float m = source_row_max(w, tap, first + o, row.data());
            int32_t sum;
            const float scale = quantize_row(row.data(), in, padded, m, stage_q.data() + o * padded, &sum);
            p.scales[(size_t) (job * kCols8 + o)] = scale;
            p.sums[(size_t) (job * kCols8 + o)] = -128 * sum;
        }
        transpose_u32_panel<kCols8>(reinterpret_cast<const uint32_t *>(stage_q.data()), padded / 4, cols, padded / 4,
                                   reinterpret_cast<uint32_t *>(panel));
    });
    p.values = p.store.get();
}

}  // namespace avx512
}  // namespace irodori
