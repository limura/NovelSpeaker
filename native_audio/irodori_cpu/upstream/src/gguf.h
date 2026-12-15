#pragma once

#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <map>
#include <string>
#include <variant>
#include <vector>

namespace irodori {

enum class DType : uint32_t { F32 = 0, F16 = 1, Q8_0 = 8, BF16 = 30 };

/** ggml's Q8_0: each 32 values along ne[0] as a half-precision scale d and 32 signed bytes q, the values d q. */
constexpr int64_t kQ8Block = 32;
struct Q8Block {
    uint16_t d;
    int8_t q[kQ8Block];
};
static_assert(sizeof(Q8Block) == 34, "a Q8_0 block is 34 bytes");

struct Tensor {
    std::string name;
    std::vector<int64_t> ne;  // ne[0] varies fastest, as ggml writes it
    DType type;
    const void * data;
    size_t bytes;

    int64_t elements() const;
    const float * f32() const;
    const uint16_t * f16() const;
    const Q8Block * q8_0() const;
};

using Value = std::variant<uint64_t, int64_t, double, bool, std::string, std::vector<int64_t>, std::vector<double>,
                           std::vector<std::string>>;

class Gguf {
public:
    explicit Gguf(const std::string & path);
    ~Gguf();
    Gguf(const Gguf &) = delete;
    Gguf & operator=(const Gguf &) = delete;

    const Tensor & tensor(const std::string & name) const;
    bool has_tensor(const std::string & name) const { return tensors_.count(name) > 0; }
    bool has(const std::string & key) const { return values_.count(key) > 0; }
    uint64_t u64(const std::string & key) const;
    double f64(const std::string & key) const;
    const std::string & str(const std::string & key) const;
    std::vector<int64_t> ints(const std::string & key) const;
    bool boolean(const std::string & key) const;

    /**
     * Lets the system drop the file's pages of the tensors of 64 KiB or more whose names start with one of `prefixes`,
     * once they are copied for the kernels; a tensor read later is read from the file again.
     */
    void release(std::initializer_list<const char *> prefixes) const;

    /** Starts reading `bytes` at `data`, inside the file, so that the faults on them do not wait one after another. */
    void prefetch(const void * data, size_t bytes) const;

    /** Has a fault in the tensor read only its own pages from the file, for a tensor read a few rows at a time. */
    void read_rows_only(const Tensor & t) const;

    const std::map<std::string, Tensor> & tensors() const { return tensors_; }
    const std::map<std::string, Value> & values() const { return values_; }

private:
    const Value & value(const std::string & key) const;

    std::string path_;
    void * map_ = nullptr;
    size_t size_ = 0;
    std::map<std::string, Value> values_;
    std::map<std::string, Tensor> tensors_;
};

float f16_to_f32(uint16_t h);

}  // namespace irodori
