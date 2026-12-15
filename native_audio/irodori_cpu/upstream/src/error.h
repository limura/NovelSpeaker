#pragma once

#include <stdexcept>
#include <string>

namespace irodori {

/**
 * A request the runtime refuses, with the worker's error code (invalid_argument, out_of_range or unsupported) and the
 * option or member it concerns, as speech.cpp's worker names them.
 */
struct RequestError : std::runtime_error {
    RequestError(std::string code, const std::string & message, std::string option)
        : std::runtime_error(message), code(std::move(code)), option(std::move(option)) {}
    std::string code, option;
};

}  // namespace irodori
