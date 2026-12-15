#include "unicode.h"

#include <algorithm>
#include <iterator>
#include <stdexcept>

namespace irodori {

namespace {

/** One level of a character's decomposition: `length` code points of kDecompositionPool from `offset`. */
struct Decomposition {
    uint32_t code_point, offset;
    uint8_t length;
    bool compatibility;
};

struct CombiningClass {
    uint32_t first, last;
    uint8_t combining_class;
};

struct Composition {
    uint32_t first, second, composite;
};

struct CodepointRange {
    uint32_t first, last;
};

#include "unicode-data.inc"

// Hangul syllables decompose and compose by arithmetic rather than by table.
constexpr uint32_t kHangulFirst = 0xAC00, kLeadFirst = 0x1100, kVowelFirst = 0x1161, kTrailFirst = 0x11A7;
constexpr uint32_t kLeads = 19, kVowels = 21, kTrails = 28, kSyllables = kLeads * kVowels * kTrails;

int combining_class(uint32_t cp) {
    const auto * it = std::upper_bound(std::begin(kCombiningClasses), std::end(kCombiningClasses), cp,
                                       [](uint32_t c, const CombiningClass & r) { return c < r.first; });
    if (it == std::begin(kCombiningClasses)) return 0;
    --it;
    return cp <= it->last ? it->combining_class : 0;
}

/** The full compatibility decomposition of `cp`, before canonical ordering. */
void decompose(uint32_t cp, std::vector<uint32_t> & out) {
    if (cp >= kHangulFirst && cp < kHangulFirst + kSyllables) {
        const uint32_t s = cp - kHangulFirst;
        out.push_back(kLeadFirst + s / (kVowels * kTrails));
        out.push_back(kVowelFirst + s % (kVowels * kTrails) / kTrails);
        if (s % kTrails) out.push_back(kTrailFirst + s % kTrails);
        return;
    }
    const auto * end = std::end(kDecompositions);
    const auto * it = std::lower_bound(std::begin(kDecompositions), end, cp,
                                       [](const Decomposition & d, uint32_t c) { return d.code_point < c; });
    if (it == end || it->code_point != cp) {
        out.push_back(cp);
        return;
    }
    for (uint32_t i = it->offset; i < it->offset + it->length; i++) decompose(kDecompositionPool[i], out);
}

/** The canonical composite of a starter and the character after it, or 0 when they do not compose. */
uint32_t compose(uint32_t a, uint32_t b) {
    if (a >= kLeadFirst && a < kLeadFirst + kLeads && b >= kVowelFirst && b < kVowelFirst + kVowels) {
        return kHangulFirst + ((a - kLeadFirst) * kVowels + (b - kVowelFirst)) * kTrails;
    }
    if (a >= kHangulFirst && a < kHangulFirst + kSyllables && (a - kHangulFirst) % kTrails == 0 && b > kTrailFirst &&
        b < kTrailFirst + kTrails) {
        return a + (b - kTrailFirst);
    }
    const auto * end = std::end(kCompositions);
    const auto * it = std::lower_bound(std::begin(kCompositions), end, std::make_pair(a, b),
                                       [](const Composition & c, const std::pair<uint32_t, uint32_t> & k) {
                                           return c.first < k.first || (c.first == k.first && c.second < k.second);
                                       });
    return it != end && it->first == a && it->second == b ? it->composite : 0;
}

}  // namespace

std::vector<uint32_t> decode_utf8(const std::string & s) {
    std::vector<uint32_t> out;
    const auto * p = reinterpret_cast<const unsigned char *>(s.data());
    const size_t n = s.size();
    for (size_t i = 0; i < n;) {
        const unsigned char c = p[i];
        size_t len;
        uint32_t cp, low;
        if (c < 0x80) len = 1, cp = c, low = 0;
        else if (c >= 0xC2 && c < 0xE0) len = 2, cp = c & 0x1F, low = 0x80;
        else if (c >= 0xE0 && c < 0xF0) len = 3, cp = c & 0x0F, low = 0x800;
        else if (c >= 0xF0 && c < 0xF5) len = 4, cp = c & 0x07, low = 0x10000;
        else throw std::runtime_error("the text is not valid UTF-8");
        if (i + len > n) throw std::runtime_error("the text is not valid UTF-8");
        for (size_t j = 1; j < len; j++) {
            if ((p[i + j] & 0xC0) != 0x80) throw std::runtime_error("the text is not valid UTF-8");
            cp = cp << 6 | (p[i + j] & 0x3F);
        }
        if (cp < low || cp > 0x10FFFF || (cp >= 0xD800 && cp < 0xE000)) throw std::runtime_error("the text is not valid UTF-8");
        out.push_back(cp);
        i += len;
    }
    return out;
}

std::string encode_utf8(const std::vector<uint32_t> & code_points) {
    std::string s;
    for (uint32_t cp : code_points) {
        if (cp < 0x80) {
            s += (char) cp;
        } else if (cp < 0x800) {
            s += (char) (0xC0 | cp >> 6);
            s += (char) (0x80 | (cp & 0x3F));
        } else if (cp < 0x10000) {
            s += (char) (0xE0 | cp >> 12);
            s += (char) (0x80 | (cp >> 6 & 0x3F));
            s += (char) (0x80 | (cp & 0x3F));
        } else {
            s += (char) (0xF0 | cp >> 18);
            s += (char) (0x80 | (cp >> 12 & 0x3F));
            s += (char) (0x80 | (cp >> 6 & 0x3F));
            s += (char) (0x80 | (cp & 0x3F));
        }
    }
    return s;
}

std::vector<uint32_t> nfkc(const std::vector<uint32_t> & text) {
    std::vector<uint32_t> d;
    for (uint32_t cp : text) decompose(cp, d);
    // Canonical ordering: each run of non-starters sorted by combining class, keeping the order of equals.
    for (size_t i = 0; i < d.size();) {
        if (combining_class(d[i]) == 0) {
            i++;
            continue;
        }
        size_t j = i;
        while (j < d.size() && combining_class(d[j]) != 0) j++;
        std::stable_sort(d.begin() + (std::ptrdiff_t) i, d.begin() + (std::ptrdiff_t) j,
                         [](uint32_t a, uint32_t b) { return combining_class(a) < combining_class(b); });
        i = j;
    }
    std::vector<uint32_t> out;
    size_t starter = SIZE_MAX;
    // The combining class of the last character kept after the starter, -1 when the starter is the last.
    int last_class = -1;
    for (uint32_t cp : d) {
        const int cc = combining_class(cp);
        if (starter != SIZE_MAX && (last_class == -1 || last_class < cc)) {
            if (const uint32_t composite = compose(out[starter], cp)) {
                out[starter] = composite;
                continue;
            }
        }
        if (cc == 0) {
            starter = out.size();
            last_class = -1;
        } else {
            last_class = cc;
        }
        out.push_back(cp);
    }
    return out;
}

bool python_space(uint32_t cp) {
    return std::any_of(std::begin(kSpaces), std::end(kSpaces), [cp](const CodepointRange & r) { return cp >= r.first && cp <= r.last; });
}

}  // namespace irodori
