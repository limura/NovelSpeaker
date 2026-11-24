#include "speech-lab-diagnostics.h"
#include "speech.h"
#include "ggml-impl.h"
#include "error.h"

#include <algorithm>
#include <array>
#include <chrono>
#include <iomanip>
#include <map>
#include <sstream>
#include <string>

namespace {
using Clock = std::chrono::steady_clock;
thread_local std::array<double, 5> load_stages{{-1, -1, -1, -1, -1}};
thread_local Clock::time_point load_start;
thread_local bool enabled = false;
struct Duration {
    int calls = 0;
    double seconds = 0;
    double maximum = 0;
    void add(double value) {
        ++calls;
        seconds += value;
        maximum = std::max(maximum, value);
    }
};
thread_local std::map<std::string, Duration> operations;
thread_local std::map<std::string, Duration> shapes;
thread_local std::string operation_json;
thread_local std::string shape_json;

std::string json_string(const std::string & value) {
    std::ostringstream out;
    out << '"';
    for (unsigned char c : value) {
        switch (c) {
            case '"': out << "\\\""; break;
            case '\\': out << "\\\\"; break;
            case '\n': out << "\\n"; break;
            case '\r': out << "\\r"; break;
            case '\t': out << "\\t"; break;
            default:
                if (c < 32) out << "\\u" << std::hex << std::setw(4) << std::setfill('0') << int(c) << std::dec;
                else out << c;
        }
    }
    out << '"';
    return out.str();
}

std::string tensor_fields(const char * name, const ggml_tensor * tensor) {
    if (!tensor) return {};
    std::ostringstream out;
    out << ",\"" << name << "_shape\":[";
    for (int d = 0; d < 4; ++d) out << (d ? "," : "") << tensor->ne[d];
    out << "],\"" << name << "_strides\":[";
    for (int d = 0; d < 4; ++d) out << (d ? "," : "") << tensor->nb[d];
    out << ']';
    return out.str();
}

bool has_dispatch(const ggml_tensor * node) {
    switch (node->op) {
        case GGML_OP_NONE:
        case GGML_OP_VIEW:
        case GGML_OP_RESHAPE:
        case GGML_OP_PERMUTE:
        case GGML_OP_TRANSPOSE: return false;
        default: return true;
    }
}
}

namespace speech_lab {
void load_begin() {
    load_stages.fill(-1);
    load_start = Clock::now();
}

void load_mark(int stage) {
    const auto now = Clock::now();
    if (stage >= 0 && stage < int(load_stages.size()))
        load_stages[stage] = std::chrono::duration<double>(now - load_start).count();
    load_start = now;
}

bool profile_enabled() { return enabled; }

void profile_graph(ggml_backend_t backend, ggml_cgraph * graph,
                   const std::function<void(ggml_cgraph *)> & compute) {
    ggml_backend_synchronize(backend);
    for (int i = 0; i < ggml_graph_n_nodes(graph); ++i) {
        const auto * node = ggml_graph_node(graph, i);
        if (!has_dispatch(node)) continue;
        const std::string key = std::string(ggml_op_name(node->op)) + "/" +
            (node->src[0] ? ggml_type_name(node->src[0]->type) : "none") + "/" + ggml_backend_name(backend);
        ggml_cgraph part = ggml_graph_view(graph, i, i + 1);
        const auto start = Clock::now();
        try {
            compute(&part);
            ggml_backend_synchronize(backend);
        } catch (const Error & error) {
            throw Error(error.fault(), std::string(error.what()) + "; profiling " + key +
                tensor_fields("weights", node->src[0]) + tensor_fields("input", node->src[1]), error.input());
        }
        const double seconds = std::chrono::duration<double>(Clock::now() - start).count();
        operations[key].add(seconds);
        if (node->op == GGML_OP_MUL_MAT) {
            const std::string fields = "\"operation\":" + json_string(key) +
                tensor_fields("weights", node->src[0]) + tensor_fields("input", node->src[1]) + tensor_fields("output", node);
            shapes[fields].add(seconds);
        }
    }
}
}

extern "C" SPEECH_API double speech_lab_load_stage_seconds(int index) {
    return index >= 0 && index < int(load_stages.size()) ? load_stages[index] : -1;
}

extern "C" SPEECH_API void speech_lab_profile_reset(int value) {
    enabled = value != 0;
    operations.clear();
    shapes.clear();
}

extern "C" SPEECH_API const char * speech_lab_profile_json() {
    std::ostringstream out;
    out << std::setprecision(17) << '[';
    bool first = true;
    for (const auto & item : operations) {
        out << (first ? "" : ",") << "{\"operation\":" << json_string(item.first)
            << ",\"calls\":" << item.second.calls << ",\"wall_seconds\":" << item.second.seconds << '}';
        first = false;
    }
    out << ']';
    operation_json = out.str();
    return operation_json.c_str();
}

extern "C" SPEECH_API const char * speech_lab_shape_profile_json() {
    std::ostringstream out;
    out << std::setprecision(17) << '[';
    bool first = true;
    for (const auto & item : shapes) {
        out << (first ? "" : ",") << '{' << item.first << ",\"calls\":" << item.second.calls
            << ",\"wall_seconds\":" << item.second.seconds << ",\"max_call_seconds\":" << item.second.maximum << '}';
        first = false;
    }
    out << ']';
    shape_json = out.str();
    return shape_json.c_str();
}

#if defined(__APPLE__) && defined(GGML_USE_METAL)
#include <cstdint>
#include <cstdio>
#include <atomic>
extern "C" void ggml_metal_host_memory_stats(uint64_t *, uint64_t *, uint64_t *, uint64_t *);
#endif
namespace speech_lab {
void memory_mark(const char * phase) {
#if defined(__APPLE__) && defined(GGML_USE_METAL)
    static std::atomic<uint64_t> sequence{0};
    uint64_t allocated = 0, freed = 0, allocations = 0, frees = 0;
    ggml_metal_host_memory_stats(&allocated, &freed, &allocations, &frees);
    const double time = std::chrono::duration<double>(std::chrono::system_clock::now().time_since_epoch()).count();
    std::fprintf(stderr, "[IrodoriFlow] allocation.native phase=%s t=%.6f sequence=%llu host_scope=ggml_metal_owned_shared allocated_bytes=%llu freed_api_bytes=%llu live_bytes=%llu allocations=%llu frees=%llu\n",
        phase, time, (unsigned long long)++sequence, (unsigned long long)allocated,
        (unsigned long long)freed, (unsigned long long)(allocated >= freed ? allocated - freed : 0),
        (unsigned long long)allocations, (unsigned long long)frees);
#else
    (void) phase;
#endif
}
}
