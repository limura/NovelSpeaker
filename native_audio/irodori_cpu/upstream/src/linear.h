#pragma once

#include <cmath>
#include <map>
#include <string>
#include <vector>

#include "gguf.h"
#include "kernels.h"

namespace irodori {

/** A model's linear layers, each packed once for the kernels at their precision and applied to rows of activations. */
class Linears {
public:
    Linears(const Gguf & model, const Kernels & kernels, Precision precision) : m_(model), k_(kernels), precision_(precision) {}

    /** The layer whose weight, ne = [in, out], is the tensor `weight`, with the tensor `bias` or none. */
    void add(const std::string & weight, const std::string & bias = "");

    /** y[rows, out] = x[rows, in] W^T + bias, for the layer added by its weight's name. */
    std::vector<float> apply(const std::string & weight, const std::vector<float> & x, int64_t rows) const;

    /** Same product into a reusable output buffer, separate from x. */
    void apply_into(const std::string & weight, const std::vector<float> & x, int64_t rows, std::vector<float> & y) const;

    /** Several linear layers sharing one input x[rows, in], optionally fused with RMSNorm + AdaLN modulation. */
    void apply_group(const std::vector<float> & x, int64_t rows,
                     std::initializer_list<std::pair<std::string, std::vector<float> *>> targets,
                     const RmsModulate * mod = nullptr, std::vector<float> * work = nullptr) const;

    int64_t out(const std::string & weight) const { return get(weight).out; }

private:
    struct Layer {
        Packed w;
        std::vector<float> bias;  // zeros when the layer has none
        int64_t in = 0, out = 0;
    };
    const Layer & get(const std::string & weight) const;

    const Gguf & m_;
    const Kernels & k_;
    Precision precision_;
    std::map<std::string, Layer> layers_;
};

std::vector<float> to_f32(const Tensor & t);

/** Each row of x[rows, n] divided by its root mean square, as ggml_rms_norm, the sum in double. */
inline void rms_norm(float * x, int64_t rows, int64_t n, float eps) {
    for (int64_t r = 0; r < rows; r++) {
        float * xr = x + r * n;
        double sum = 0;
        for (int64_t i = 0; i < n; i++) sum += (double) xr[i] * xr[i];
        const float scale = 1.0f / std::sqrt((float) (sum / n) + eps);
        for (int64_t i = 0; i < n; i++) xr[i] *= scale;
    }
}

inline float silu(float x) { return x / (1.0f + std::exp(-x)); }

}  // namespace irodori
