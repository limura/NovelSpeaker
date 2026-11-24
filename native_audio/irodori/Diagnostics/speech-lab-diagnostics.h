#pragma once

#include "ggml-backend.h"
#include <functional>

namespace speech_lab {
/** Clears load durations on the caller's thread before a new load. */
void load_begin();
/** Records one elapsed load stage and starts the next stage. */
void load_mark(int stage);
/** Whether graph diagnostics are enabled on the caller's thread. */
bool profile_enabled();
/** Times each executable graph node, synchronizing its backend before recording the result. */
void profile_graph(ggml_backend_t backend, ggml_cgraph * graph,
                   const std::function<void(ggml_cgraph *)> & compute);
}

namespace speech_lab {
/** Prints one bounded ownership sample without retaining models or allocating buffers. */
void memory_mark(const char * phase);
}
