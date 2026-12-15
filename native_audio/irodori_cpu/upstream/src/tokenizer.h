#pragma once

#include <cstdint>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

#include "gguf.h"

namespace irodori {

/**
 * ModernBERT-ja's SentencePiece Unigram tokenizer, as Hugging Face tokenizers runs its tokenizer.json: the added tokens
 * are split out of the text first, spaces become "▁", and the Viterbi path over the pieces' scores cuts the rest, a
 * character no piece covers becoming its UTF-8 bytes.
 */
class Tokenizer {
public:
    /** Borrows the token and score arrays from `model`, so `model` must outlive the Tokenizer. */
    explicit Tokenizer(const Gguf & model);

    /** The ids of normalized text after <s>, with no end token, as the runtime's batch_encode() gives them. */
    std::vector<int32_t> encode(const std::string & text) const;

private:
    void encode_piece(const std::string & piece, std::vector<int32_t> & ids) const;

    const std::vector<std::string> & tokens_;
    const std::vector<double> & scores_;
    std::unordered_map<std::string_view, int32_t> ids_;
    std::vector<int32_t> added_[256];  // the added tokens by their first byte
    size_t longest_ = 0;
    double unknown_score_ = 0;
    int32_t bos_ = 0, unknown_ = 0;
    int32_t bytes_[256];
};

}  // namespace irodori
