#pragma once

#include <cstdint>
#include <map>
#include <stdexcept>
#include <string>
#include <variant>

namespace irodori {

using JsonScalar = std::variant<std::nullptr_t, bool, double, std::string>;

/** A JSON object whose members are all scalars, as the worker's requests are; anything else throws. */
std::map<std::string, JsonScalar> parse_flat_object(const std::string & line);

std::string json_string(const std::string & s);

std::string base64(const uint8_t * data, size_t n);

}  // namespace irodori
