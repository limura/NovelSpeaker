#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "gguf.h"
#include "kernels.h"
#include "linear.h"
#include "tokenizer.h"

namespace irodori {

enum class Condition { Text, Caption, Style };

/**
 * Irodori-TTS v5's text, voice caption and style conditions: ModernBERT-ja on the tokens, the text's own or the one the
 * two captions share, then the condition's residual projector and norm that map its 768 channels to the DiT's.
 *
 * The official runtime pads the tokens to the longest it takes and masks the padding out of every attention; a padded position never
 * reaches a real one, so this runs on the real tokens alone.
 */
class TextEncoder {
public:
    TextEncoder(const Gguf & model, const Kernels & kernels);

    /** The ids of `text` normalized, <s> first; throws when it normalizes to nothing or is longer than max_tokens(). */
    std::vector<int32_t> tokens(const std::string & text) const;

    /** The ids of `text` as it is, <s> first; throws, naming it as `what`, when there are more than `most`. */
    std::vector<int32_t> ids(const std::string & text, int64_t most, const std::string & what) const;

    /** Called with the backbone's hidden states [T, 768]: the embeddings, then each layer's output, the last normed. */
    using Hidden = std::function<void(int index, const std::vector<float> & x)>;

    /** The condition [T, dim()] of `ids`. */
    std::vector<float> encode(const std::vector<int32_t> & ids, Condition condition = Condition::Text, const Hidden & hidden = nullptr) const;

    /** Whether the model holds the encoder of `condition`. */
    bool has(Condition condition) const { return has_[(int) condition]; }

    int64_t dim() const { return dim_; }
    int64_t max_tokens() const { return max_tokens_; }

private:
    static const char * projector(Condition c);
    /** Adds the layers of the backbone of `c` and of the projectors on it. */
    void add(Linears & linears, Condition c) const;
    const Linears & linears(Condition c) const;
    void layer_norm(std::vector<float> & x, int64_t rows, const std::string & weight) const;
    void rms_scaled(std::vector<float> & x, int64_t rows, const std::string & weight) const;

    const Gguf & m_;
    const Kernels & k_;
    Tokenizer tokenizer_;
    Linears linears_;                           // the text's
    mutable std::unique_ptr<Linears> captions_;  // the captions', on first use
    int64_t hidden_, heads_, layers_, dim_, max_tokens_, window_;
    float eps_, norm_eps_, theta_global_, theta_local_;
    std::vector<int64_t> global_;
    bool has_[3] = {};
};

}  // namespace irodori
