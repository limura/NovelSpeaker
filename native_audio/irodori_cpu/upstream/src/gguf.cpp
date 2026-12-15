#include "gguf.h"

#include <algorithm>
#include <cstring>
#include <stdexcept>

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

namespace irodori {

namespace {

enum : uint32_t {
    kU8 = 0, kI8, kU16, kI16, kU32, kI32, kF32, kBool, kString, kArray, kU64, kI64, kF64,
};

class Reader {
public:
    Reader(const uint8_t * p, size_t n, const std::string & path) : p_(p), n_(n), path_(path) {}

    template <typename T> T get() {
        need(sizeof(T));
        T v;
        std::memcpy(&v, p_ + at_, sizeof(T));
        at_ += sizeof(T);
        return v;
    }

    std::string string() {
        const uint64_t n = get<uint64_t>();
        need(n);
        std::string s(reinterpret_cast<const char *>(p_ + at_), n);
        at_ += n;
        return s;
    }

    size_t at() const { return at_; }

private:
    void need(size_t n) const {
        if (at_ + n > n_) throw std::runtime_error(path_ + ": the file ends inside its header");
    }

    const uint8_t * p_;
    size_t n_, at_ = 0;
    const std::string & path_;
};

bool is_int(uint32_t t) { return t <= kI32 || t == kU64 || t == kI64; }

int64_t read_int(Reader & r, uint32_t t) {
    switch (t) {
        case kU8: return r.get<uint8_t>();
        case kI8: return r.get<int8_t>();
        case kU16: return r.get<uint16_t>();
        case kI16: return r.get<int16_t>();
        case kU32: return r.get<uint32_t>();
        case kI32: return r.get<int32_t>();
        case kU64: return (int64_t) r.get<uint64_t>();
        case kI64: return r.get<int64_t>();
    }
    throw std::runtime_error("not an integer type: " + std::to_string(t));
}

double read_float(Reader & r, uint32_t t) {
    if (t == kF32) return r.get<float>();
    if (t == kF64) return r.get<double>();
    throw std::runtime_error("not a float type: " + std::to_string(t));
}

Value read_value(Reader & r, uint32_t t) {
    if (t == kU64) return r.get<uint64_t>();
    if (is_int(t)) return read_int(r, t);
    if (t == kF32 || t == kF64) return read_float(r, t);
    if (t == kBool) return r.get<uint8_t>() != 0;
    if (t == kString) return r.string();
    if (t != kArray) throw std::runtime_error("unknown value type " + std::to_string(t));
    const uint32_t item = r.get<uint32_t>();
    const uint64_t n = r.get<uint64_t>();
    if (is_int(item) || item == kBool) {
        std::vector<int64_t> v(n);
        for (auto & x : v) x = item == kBool ? r.get<uint8_t>() : read_int(r, item);
        return v;
    }
    if (item == kF32 || item == kF64) {
        std::vector<double> v(n);
        for (auto & x : v) x = read_float(r, item);
        return v;
    }
    if (item == kString) {
        std::vector<std::string> v(n);
        for (auto & x : v) x = r.string();
        return v;
    }
    throw std::runtime_error("unsupported array item type " + std::to_string(item));
}

size_t element_bytes(DType t) {
    switch (t) {
        case DType::F32: return 4;
        case DType::F16: return 2;
        case DType::BF16: return 2;
        case DType::Q8_0: return 0;
    }
    return 0;
}

size_t tensor_bytes(DType t, int64_t elements) {
    return t == DType::Q8_0 ? (size_t) (elements / kQ8Block) * sizeof(Q8Block) : (size_t) elements * element_bytes(t);
}

}  // namespace

int64_t Tensor::elements() const {
    int64_t n = 1;
    for (int64_t d : ne) n *= d;
    return n;
}

const float * Tensor::f32() const {
    if (type != DType::F32) throw std::runtime_error(name + " is not F32");
    return static_cast<const float *>(data);
}

const uint16_t * Tensor::f16() const {
    if (type != DType::F16) throw std::runtime_error(name + " is not F16");
    return static_cast<const uint16_t *>(data);
}

const Q8Block * Tensor::q8_0() const {
    if (type != DType::Q8_0) throw std::runtime_error(name + " is not Q8_0");
    return static_cast<const Q8Block *>(data);
}

Gguf::Gguf(const std::string & path) : path_(path) {
    const int fd = open(path.c_str(), O_RDONLY);
    if (fd < 0) throw std::runtime_error("cannot open " + path);
    struct stat st;
    if (fstat(fd, &st) != 0) {
        close(fd);
        throw std::runtime_error("cannot stat " + path);
    }
    size_ = (size_t) st.st_size;
    map_ = mmap(nullptr, size_, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (map_ == MAP_FAILED) {
        map_ = nullptr;
        throw std::runtime_error("cannot map " + path);
    }
    const auto * base = static_cast<const uint8_t *>(map_);
    Reader r(base, size_, path_);
    if (r.get<uint32_t>() != 0x46554747) throw std::runtime_error(path + " is not a GGUF file");
    const uint32_t version = r.get<uint32_t>();
    if (version != 3) throw std::runtime_error(path + ": GGUF version " + std::to_string(version) + ", not 3");
    const uint64_t n_tensors = r.get<uint64_t>(), n_values = r.get<uint64_t>();
    for (uint64_t i = 0; i < n_values; i++) {
        std::string key = r.string();
        const uint32_t t = r.get<uint32_t>();
        values_.emplace(std::move(key), read_value(r, t));
    }
    struct Info {
        std::string name;
        std::vector<int64_t> ne;
        uint32_t type;
        uint64_t offset;
    };
    std::vector<Info> infos(n_tensors);
    for (Info & info : infos) {
        info.name = r.string();
        info.ne.resize(r.get<uint32_t>());
        for (int64_t & d : info.ne) d = (int64_t) r.get<uint64_t>();
        info.type = r.get<uint32_t>();
        info.offset = r.get<uint64_t>();
    }
    const uint64_t alignment = has("general.alignment") ? u64("general.alignment") : 32;
    const size_t data = (r.at() + alignment - 1) / alignment * alignment;
    for (Info & info : infos) {
        const auto type = static_cast<DType>(info.type);
        if (type == DType::Q8_0 && info.ne[0] % kQ8Block != 0) throw std::runtime_error(info.name + " is Q8_0 but its rows are not whole blocks");
        if (type != DType::F32 && type != DType::F16 && type != DType::Q8_0 && type != DType::BF16) {
            throw std::runtime_error(info.name + ": tensor type " + std::to_string(info.type) + " is not supported");
        }
        Tensor t{info.name, info.ne, type, base + data + info.offset, 0};
        t.bytes = tensor_bytes(type, t.elements());
        if (data + info.offset + t.bytes > size_) throw std::runtime_error(info.name + " runs past the end of " + path);
        tensors_.emplace(info.name, std::move(t));
    }
}

Gguf::~Gguf() {
    if (map_) munmap(map_, size_);
}

void Gguf::release(std::initializer_list<const char *> prefixes) const {
    // The pages of a private read-only file mapping are dropped and read from the file again on the next access. Kept,
    // they raised the worker's peak resident memory to 4.33 GiB with a model file of 1.92 GB (development machine,
    // 2026-12-10), against Muse's 5.5 GiB in all. Each component releases its own once packed, so that the file's
    // pages and every packed copy are not resident at once; the norms, biases and alphas under 64 KiB, which every
    // request reads, stay.
    const uintptr_t page = (uintptr_t) sysconf(_SC_PAGESIZE);
    std::vector<std::pair<uintptr_t, uintptr_t>> ranges;
    for (const auto & [name, t] : tensors_) {
        if (t.bytes < 64 * 1024) continue;
        for (const char * p : prefixes) {
            if (name.rfind(p, 0) != 0) continue;
            ranges.emplace_back((uintptr_t) t.data, (uintptr_t) t.data + t.bytes);
            break;
        }
    }
    std::sort(ranges.begin(), ranges.end());
    for (size_t i = 0; i < ranges.size();) {
        uintptr_t begin = ranges[i].first, end = ranges[i].second;
        for (i++; i < ranges.size() && ranges[i].first <= end; i++) end = std::max(end, ranges[i].second);
        // Only whole pages, so that a small tensor sharing a page with a large one keeps it.
        begin = (begin + page - 1) & ~(page - 1);
        end &= ~(page - 1);
        if (end > begin && madvise((void *) begin, end - begin, MADV_DONTNEED) != 0) {
            throw std::runtime_error("cannot release the pages of " + path_);
        }
    }
}

void Gguf::prefetch(const void * data, size_t bytes) const {
    const uintptr_t page = (uintptr_t) sysconf(_SC_PAGESIZE);
    const uintptr_t begin = (uintptr_t) data & ~(page - 1);
    const uintptr_t end = ((uintptr_t) data + bytes + page - 1) & ~(page - 1);
    if (madvise((void *) begin, end - begin, MADV_WILLNEED) != 0) throw std::runtime_error("cannot read ahead in " + path_);
}

void Gguf::read_rows_only(const Tensor & t) const {
    // A fault otherwise reads around its page: on Muse's btrfs, whose readahead is 4 MiB, a request's text stage read
    // 115 MB for the embedding rows of one sentence, 816 bytes each, and took 2.17 s at the disk's 55 MB/s
    // (2026-12-14).
    const uintptr_t page = (uintptr_t) sysconf(_SC_PAGESIZE);
    const uintptr_t begin = (uintptr_t) t.data & ~(page - 1);
    const uintptr_t end = ((uintptr_t) t.data + t.bytes + page - 1) & ~(page - 1);
    if (madvise((void *) begin, end - begin, MADV_RANDOM) != 0) throw std::runtime_error("cannot advise the pages of " + t.name);
}

const Tensor & Gguf::tensor(const std::string & name) const {
    const auto it = tensors_.find(name);
    if (it == tensors_.end()) throw std::runtime_error(path_ + " has no tensor " + name);
    return it->second;
}

const Value & Gguf::value(const std::string & key) const {
    const auto it = values_.find(key);
    if (it == values_.end()) throw std::runtime_error(path_ + " has no key " + key);
    return it->second;
}

uint64_t Gguf::u64(const std::string & key) const {
    const Value & v = value(key);
    if (const auto * u = std::get_if<uint64_t>(&v)) return *u;
    if (const auto * i = std::get_if<int64_t>(&v); i && *i >= 0) return (uint64_t) *i;
    throw std::runtime_error(key + " is not an unsigned integer");
}

double Gguf::f64(const std::string & key) const {
    const Value & v = value(key);
    if (const auto * d = std::get_if<double>(&v)) return *d;
    throw std::runtime_error(key + " is not a number");
}

const std::string & Gguf::str(const std::string & key) const {
    const Value & v = value(key);
    if (const auto * s = std::get_if<std::string>(&v)) return *s;
    throw std::runtime_error(key + " is not a string");
}

std::vector<int64_t> Gguf::ints(const std::string & key) const {
    const Value & v = value(key);
    if (const auto * a = std::get_if<std::vector<int64_t>>(&v)) return *a;
    throw std::runtime_error(key + " is not an array of integers");
}

bool Gguf::boolean(const std::string & key) const {
    const Value & v = value(key);
    if (const auto * b = std::get_if<bool>(&v)) return *b;
    throw std::runtime_error(key + " is not a boolean");
}

float f16_to_f32(uint16_t h) {
    const uint32_t sign = (uint32_t) (h & 0x8000) << 16;
    uint32_t exp = (h >> 10) & 0x1f, mant = h & 0x3ff, bits;
    if (exp == 0x1f) {
        bits = sign | 0x7f800000 | (mant << 13);
    } else if (exp != 0) {
        bits = sign | ((exp + 112) << 23) | (mant << 13);
    } else if (mant == 0) {
        bits = sign;
    } else {
        exp = 113;
        while (!(mant & 0x400)) {
            mant <<= 1;
            exp--;
        }
        bits = sign | (exp << 23) | ((mant & 0x3ff) << 13);
    }
    float f;
    std::memcpy(&f, &bits, 4);
    return f;
}

}  // namespace irodori
