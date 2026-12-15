#include "linear.h"

#include <stdexcept>

#include "stages.h"

namespace irodori {

std::vector<float> to_f32(const Tensor & t) {
    std::vector<float> out((size_t) t.elements());
    if (t.type == DType::F32) {
        const float * p = t.f32();
        out.assign(p, p + out.size());
    } else if (t.type == DType::F16) {
        const uint16_t * p = t.f16();
        for (size_t i = 0; i < out.size(); i++) out[i] = f16_to_f32(p[i]);
    } else {
        const Q8Block * b = t.q8_0();
        for (size_t i = 0; i < out.size(); i++) out[i] = f16_to_f32(b[i / kQ8Block].d) * b[i / kQ8Block].q[i % kQ8Block];
    }
    return out;
}

void Linears::add(const std::string & weight, const std::string & bias) {
    const Tensor & w = m_.tensor(weight);
    if (w.ne.size() != 2) throw std::runtime_error(weight + " is not [in, out]");
    Layer & l = layers_[weight];
    l.in = w.ne[0];
    l.out = w.ne[1];
    k_.pack({w.type, w.data, l.in, l.out, 1}, format_for(precision_, w.type, weight), l.w);
    l.bias = bias.empty() ? std::vector<float>((size_t) l.out, 0.0f) : to_f32(m_.tensor(bias));
    if ((int64_t) l.bias.size() != l.out) throw std::runtime_error(bias + " does not fit " + weight);
}

const Linears::Layer & Linears::get(const std::string & weight) const {
    const auto it = layers_.find(weight);
    if (it == layers_.end()) throw std::logic_error(weight + " was not loaded");
    return it->second;
}

std::vector<float> Linears::apply(const std::string & weight, const std::vector<float> & x, int64_t rows) const {
    std::vector<float> y;
    apply_into(weight, x, rows, y);
    return y;
}

void Linears::apply_into(const std::string & weight, const std::vector<float> & x, int64_t rows, std::vector<float> & y) const {
    const Layer & l = get(weight);
    if ((int64_t) x.size() != rows * l.in) throw std::logic_error(weight + " was given input of another width");
    y.resize((size_t) (rows * l.out));
    count_macs((double) rows * l.in * l.out);
    k_.conv1d(x.data(), rows, l.w, l.bias.data(), 1, y.data());
}

void Linears::apply_group(const std::vector<float> & x, int64_t rows,
                          std::initializer_list<std::pair<std::string, std::vector<float> *>> targets,
                          const RmsModulate * mod, std::vector<float> * work) const {
    if (targets.size() == 0) return;
    std::vector<LinearOut> outs;
    outs.reserve(targets.size());
    for (const auto & [weight, y] : targets) {
        const Layer & l = get(weight);
        if ((int64_t) x.size() != rows * l.in) throw std::logic_error(weight + " was given input of another width");
        y->resize((size_t) (rows * l.out));
        count_macs((double) rows * l.in * l.out);
        outs.push_back({&l.w, l.bias.data(), y->data()});
    }
    float * work_ptr = nullptr;
    // A layer that does not round its input takes the modulated rows from work, at any precision.
    if (mod && work) {
        work->resize(x.size());
        work_ptr = work->data();
    }
    k_.linear_group(x.data(), rows, outs.data(), (int) outs.size(), mod, work_ptr);
}

}  // namespace irodori
