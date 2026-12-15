#include "text-normalizer.h"

#include <algorithm>
#include <cstdint>
#include <optional>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "unicode.h"

namespace irodori {

namespace {

using Text = std::vector<uint32_t>;

/** Every occurrence of `from`, the leftmost first and without overlap, replaced by `to`, as Python's str.replace(). */
void replace_all(Text & text, const Text & from, const Text & to) {
    Text out;
    for (size_t i = 0; i < text.size();) {
        if (i + from.size() <= text.size() && std::equal(from.begin(), from.end(), text.begin() + (std::ptrdiff_t) i)) {
            out.insert(out.end(), to.begin(), to.end());
            i += from.size();
        } else {
            out.push_back(text[i++]);
        }
    }
    text = std::move(out);
}

Text u32(const char * utf8) { return decode_utf8(utf8); }

/** A run of three or more ellipses becomes two, as re.sub("…{3,}", "……"). */
void shorten_ellipses(Text & text) {
    Text out;
    for (size_t i = 0; i < text.size();) {
        size_t j = i;
        while (j < text.size() && text[j] == 0x2026) j++;
        if (j - i >= 3) {
            out.insert(out.end(), {0x2026, 0x2026});
        } else if (j == i) {
            j = i + 1;
            out.push_back(text[i]);
        } else {
            out.insert(out.end(), text.begin() + (std::ptrdiff_t) i, text.begin() + (std::ptrdiff_t) j);
        }
        i = j;
    }
    text = std::move(out);
}

/** strip_outer_brackets(): removes a pair of brackets as long as it encloses the whole text. */
void strip_outer_brackets(Text & text) {
    static const std::pair<uint32_t, uint32_t> pairs[] = {{0x300C, 0x300D}, {0x300E, 0x300F}, {0xFF08, 0xFF09}, {0x3010, 0x3011}, {'(', ')'}};
    while (text.size() >= 2) {
        const uint32_t open = text.front(), close = text.back();
        const auto * pair = std::find_if(std::begin(pairs), std::end(pairs), [&](const auto & p) { return p.first == open; });
        if (pair == std::end(pairs) || pair->second != close) return;
        int depth = 0;
        for (size_t i = 0; i < text.size(); i++) {
            if (text[i] == open) depth++;
            else if (text[i] == close) depth--;
            if (depth == 0 && i + 1 < text.size()) return;
        }
        if (depth != 0) return;
        text = Text(text.begin() + 1, text.end() - 1);
    }
}

/** Where the annotation tag that starts at `at` ends, past it: a [ to the first ] with no [ between, or a < to the first > with no < between; 0 for none. */
size_t tag_end(const Text & text, size_t at) {
    const uint32_t open = text[at];
    if (open != '[' && open != '<') return 0;
    const uint32_t close = open == '[' ? ']' : '>';
    for (size_t j = at + 1; j < text.size(); j++) {
        if (text[j] == close) return j + 1;
        if (text[j] == open) return 0;
    }
    return 0;
}

void remove_all(Text & text, const Text & chars) {
    text.erase(std::remove_if(text.begin(), text.end(), [&](uint32_t c) { return std::find(chars.begin(), chars.end(), c) != chars.end(); }),
               text.end());
}

Text tag_key(uint32_t marker, size_t index) {
    Text key = {marker};
    const Text digits = u32(std::to_string(index).c_str());
    key.insert(key.end(), digits.begin(), digits.end());
    key.push_back(marker);
    return key;
}

/** Python's str.strip(): the characters Python counts as whitespace, U+3000 among them, removed from both ends. */
Text strip(const Text & text) {
    size_t begin = 0, end = text.size();
    while (begin < end && python_space(text[begin])) begin++;
    while (end > begin && python_space(text[end - 1])) end--;
    return Text(text.begin() + (std::ptrdiff_t) begin, text.begin() + (std::ptrdiff_t) end);
}

}  // namespace

std::string normalize_text(const std::string & raw) {
    Text text = decode_utf8(raw);
    // Each tag is set aside behind a marker, the first private-use character from U+E000 that the text lacks, and put
    // back last, as the official code does, so that the rules act on the text around the tags alone.
    uint32_t marker = 0xE000;
    while (std::find(text.begin(), text.end(), marker) != text.end()) marker++;
    std::vector<Text> tags;
    Text marked;
    for (size_t i = 0; i < text.size();) {
        const size_t end = tag_end(text, i);
        if (end == 0) {
            marked.push_back(text[i++]);
            continue;
        }
        tags.emplace_back(text.begin() + (std::ptrdiff_t) i, text.begin() + (std::ptrdiff_t) end);
        const Text key = tag_key(marker, tags.size() - 1);
        marked.insert(marked.end(), key.begin(), key.end());
        i = end;
    }
    text = std::move(marked);

    // In the order of the official map: "\[n\]" goes before "[n]".
    static const std::pair<Text, Text> simple[] = {
        {u32("\t"), u32(" ")}, {u32("\\[n\\]"), {}}, {u32("[n]"), {}}, {u32("　"), u32(" ")}, {u32("？"), u32("?")},
        {u32("！"), u32("!")}, {u32("♥"), u32("♡")}, {u32("●"), u32("○")}, {u32("◯"), u32("○")}, {u32("〇"), u32("○")}};
    for (const auto & [from, to] : simple) replace_all(text, from, to);
    remove_all(text, u32("▼♀♂《》≪≫①②③④⑤⑥"));
    for (uint32_t & c : text) {
        if (c == 0x02D7 || (c >= 0x2010 && c <= 0x2012) || c == 0x2043 || c == 0x2212) c = '-';
        else if (c == 0x2015 || c == 0x2E3A || c == 0x2E3B) c = 0x2014;
    }
    remove_all(text, {0x23AF, 0x23E4, 0x2500, 0x2501});
    for (uint32_t & c : text) {
        if (c == 0xFF5E || c == 0x301C) c = 0x30FC;
    }
    shorten_ellipses(text);
    strip_outer_brackets(text);
    text = nfkc(text);
    replace_all(text, u32("..."), {0x2026});
    replace_all(text, u32(".."), {0x2026});
    for (size_t k = 0; k < tags.size(); k++) replace_all(text, tag_key(marker, k), tags[k]);

    return encode_utf8(strip(text));
}

std::optional<std::string> strip_tags(const std::string & raw) {
    const Text text = decode_utf8(raw);
    Text out;
    for (size_t i = 0; i < text.size();) {
        const size_t end = tag_end(text, i);
        if (end == 0) out.push_back(text[i++]);
        else i = end;
    }
    if (out.size() == text.size() || strip(out).empty()) return std::nullopt;
    return encode_utf8(out);
}

std::string caption_text(const std::string & caption, const std::string & prefix) {
    return strip(decode_utf8(caption)).empty() ? "" : prefix + caption;
}

}  // namespace irodori
