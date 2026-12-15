#pragma once

#include <optional>
#include <string>

namespace irodori {

/**
 * The text as Irodori-TTS v5's normalize_text(preserve_tags=True) and the runtime's strip() after it write it: every
 * annotation tag ([...] and <...>) kept as it is written, and around them symbol replacements, tabs and U+3000 made
 * spaces, dashes made "-" or "—" or removed by their kind, wave dashes made "ー", runs of ellipses shortened, brackets
 * that enclose the whole text removed, NFKC by Unicode 15.0 (the official runtime's Python 3.12), "..." and ".." made
 * "…". Throws on text that is not UTF-8.
 */
std::string normalize_text(const std::string & text);

/**
 * Normalized `text` without its annotation tags, as v5's tag_dropout_text() writes it for the guidance's branch without
 * them, or none where it has no tag or nothing but spaces remains.
 */
std::optional<std::string> strip_tags(const std::string & text);

/**
 * What the model encodes of a caption: nothing for one that Python's str.strip() makes empty, otherwise the caption as it
 * is written after `prefix` ("Voice: " or "Style: "), as encode_text_conditions() writes it.
 */
std::string caption_text(const std::string & caption, const std::string & prefix);

}  // namespace irodori
