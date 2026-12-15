#include <cstdlib>
#include <stdexcept>
#include <thread>

#include "kernels.h"

namespace irodori {

#if defined(__x86_64__)
const Kernels & avx512_kernels();
#endif

const char * precision_name(Precision p) {
    switch (p) {
        case Precision::F32: return "f32";
        case Precision::BF16: return "bf16";
        case Precision::Int8: return "int8";
    }
    return "?";
}

Precision parse_precision(const std::string & name) {
    if (name == "f32") return Precision::F32;
    if (name == "bf16") return Precision::BF16;
    if (name == "int8") return Precision::Int8;
    throw std::runtime_error("the precisions are f32, bf16 and int8, not " + name);
}

Format format_for(Precision p, DType type, const std::string & name) {
    if (type != DType::F32 && type != DType::F16 && type != DType::Q8_0) throw std::runtime_error(name + " is neither F32, F16 nor Q8_0");
    switch (p) {
        // A Q8_0 weight's values d q, rounded to half precision: 11 bits of the 18 their product may take.
        case Precision::F32: return type == DType::F32 ? Format::F32 : Format::F16;
        case Precision::BF16: return Format::BF16;
        case Precision::Int8: return Format::Int8;
    }
    return Format::F32;
}

Kernels select_kernels(Precision p, const char ** why) {
    Kernels k = plain_kernels();
#if defined(__x86_64__)
    __builtin_cpu_init();
    if (__builtin_cpu_supports("avx512f") && __builtin_cpu_supports("avx512bw") && __builtin_cpu_supports("avx512vl")) {
        if (p == Precision::BF16 && !__builtin_cpu_supports("avx512bf16")) {
            throw std::runtime_error("--precision bf16 runs on AVX512_BF16, which this CPU lacks; run f32 or int8");
        }
        if (p == Precision::Int8 && !__builtin_cpu_supports("avx512vnni")) {
            throw std::runtime_error("--precision int8 runs on AVX512_VNNI, which this CPU lacks; run f32 or bf16");
        }
        if (why) *why = p == Precision::F32 ? "the CPU has AVX-512F, BW and VL"
                        : p == Precision::BF16 ? "the CPU has AVX-512F, BW, VL and BF16"
                                               : "the CPU has AVX-512F, BW, VL and VNNI";
        k = avx512_kernels();
    } else if (why) {
        *why = "the CPU lacks AVX-512F, BW or VL, so the plain kernels run, far slower";
    }
#else
    if (why) *why = "no kernels for this ISA yet, so the plain kernels run, far slower";
#endif
    k.precision = p;
    return k;
}

Kernels kernels_from_env(const char ** why) {
    const char * forced = std::getenv("IRODORI_KERNELS");
    const char * precision = std::getenv("IRODORI_PRECISION");
    const Precision p = precision ? parse_precision(precision) : Precision::F32;
    if (forced && std::string(forced) == "plain") {
        if (why) *why = "IRODORI_KERNELS=plain";
        Kernels k = plain_kernels();
        k.precision = p;
        return k;
    }
    return select_kernels(p, why);
}

namespace {

int g_threads = 0;

}  // namespace

void set_threads(int n) { g_threads = n; }

int threads() {
    if (g_threads > 0) return g_threads;
    const unsigned n = std::thread::hardware_concurrency();
    return n > 0 ? (int) n : 1;
}

}  // namespace irodori
