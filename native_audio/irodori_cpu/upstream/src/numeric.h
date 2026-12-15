#pragma once

#include <cmath>
#include <cstdint>
#include <cstring>

namespace irodori {

/**
 * float32 to BF16 as vcvtne2ps2bf16 rounds it: to nearest, ties to even, a denormal input to a zero of its sign. Every
 * set rounds activations with this, so the plain kernels compute on the values the AVX-512 ones do.
 */
inline uint16_t bf16_bits(float f) {
    uint32_t u;
    std::memcpy(&u, &f, 4);
    if ((u & 0x7f800000u) == 0) return (uint16_t) ((u >> 16) & 0x8000u);
    if ((u & 0x7fffffffu) > 0x7f800000u) return (uint16_t) ((u >> 16) | 0x40u);
    return (uint16_t) ((u + 0x7fffu + ((u >> 16) & 1u)) >> 16);
}

inline float bf16_value(uint16_t b) {
    const uint32_t u = (uint32_t) b << 16;
    float f;
    std::memcpy(&f, &u, 4);
    return f;
}

/** float32 to IEEE half precision, to nearest, ties to even; past the half's range to infinity. */
inline uint16_t f16_bits(float f) {
    uint32_t u;
    std::memcpy(&u, &f, 4);
    const uint16_t sign = (uint16_t) ((u >> 16) & 0x8000u);
    const uint32_t a = u & 0x7fffffffu;
    if (a > 0x7f800000u) return (uint16_t) (sign | 0x7e00u);
    if (a >= 0x477ff000u) return (uint16_t) (sign | 0x7c00u);  // 65520 and above
    if (a >= 0x38800000u) {  // a normal half
        const uint32_t r = a - 0x38000000u;
        const uint32_t h = (r + 0x0fffu + ((r >> 13) & 1u)) >> 13;
        return (uint16_t) (sign | h);
    }
    if (a < 0x33000000u) return sign;  // below half the least subnormal
    const uint32_t exponent = a >> 23, mantissa = (a & 0x7fffffu) | 0x800000u;
    const uint32_t shift = 126 - exponent;  // 14 to 24: the subnormal's bits
    const uint32_t h = mantissa >> shift, rest = mantissa & ((1u << shift) - 1), halfway = 1u << (shift - 1);
    return (uint16_t) (sign | (h + (rest > halfway || (rest == halfway && (h & 1u)))));
}

/** An int8 product's rows are padded with zeros to a multiple of this many values, which its kernels take at once. */
constexpr int64_t kBlock = 32;

/**
 * n values as int8 and the scale that gives them back: q = round(v * 127 / max |v|), ties to even, and scale
 * max |v| / 127; zeros alone have scale 0. An int8 product takes one scale for each row of a weight (an output channel
 * of a tap) and one for each row of its input, so that a row's integer sum is converted to float32 once.
 */
inline float quantize(const float * v, int64_t n, int8_t * q) {
    float most = 0;
    for (int64_t i = 0; i < n; i++) most = std::fmax(most, std::fabs(v[i]));
    const float inverse = most > 0 ? 127.0f / most : 0.0f;
    for (int64_t i = 0; i < n; i++) q[i] = (int8_t) std::nearbyint(v[i] * inverse);
    return most / 127.0f;
}

}  // namespace irodori
