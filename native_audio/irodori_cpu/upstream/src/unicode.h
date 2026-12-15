#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace irodori {

/** The code points of UTF-8 `s`; throws on ill-formed UTF-8 (overlong forms, surrogates, past U+10FFFF). */
std::vector<uint32_t> decode_utf8(const std::string & s);

std::string encode_utf8(const std::vector<uint32_t> & code_points);

/** The NFKC of `text` by Unicode 15.0.0, as Python 3.12's unicodedata.normalize("NFKC") writes it. */
std::vector<uint32_t> nfkc(const std::vector<uint32_t> & text);

/** Whether Python's str.isspace() takes `cp` for whitespace, which str.strip() removes. */
bool python_space(uint32_t cp);

}  // namespace irodori
