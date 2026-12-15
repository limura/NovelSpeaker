#include "json.h"

#include <cstdio>
#include <cstdlib>

namespace irodori {

namespace {

class Parser {
public:
    explicit Parser(const std::string & s) : s_(s) {}

    std::map<std::string, JsonScalar> object() {
        std::map<std::string, JsonScalar> out;
        expect('{');
        if (peek() == '}') {
            at_++;
            return end(out);
        }
        while (true) {
            std::string key = string();
            expect(':');
            out[key] = scalar();
            const char c = next();
            if (c == '}') return end(out);
            if (c != ',') fail("expected , or }");
        }
    }

private:
    std::map<std::string, JsonScalar> end(std::map<std::string, JsonScalar> & out) {
        space();
        if (at_ != s_.size()) fail("text after the object");
        return std::move(out);
    }

    [[noreturn]] void fail(const char * what) const {
        throw std::runtime_error(std::string("not a flat JSON object: ") + what + " at " + std::to_string(at_));
    }

    void space() {
        while (at_ < s_.size() && (s_[at_] == ' ' || s_[at_] == '\t' || s_[at_] == '\r' || s_[at_] == '\n')) at_++;
    }
    char peek() {
        space();
        if (at_ >= s_.size()) fail("the line ends");
        return s_[at_];
    }
    char next() {
        const char c = peek();
        at_++;
        return c;
    }
    void expect(char c) {
        if (next() != c) fail((std::string("expected ") + c).c_str());
    }

    JsonScalar scalar() {
        const char c = peek();
        if (c == '"') return string();
        if (c == '{' || c == '[') fail("a nested object or array");
        for (const char * word : {"true", "false", "null"}) {
            if (s_.compare(at_, std::char_traits<char>::length(word), word) == 0) {
                at_ += std::char_traits<char>::length(word);
                if (word[0] == 'n') return nullptr;
                return word[0] == 't';
            }
        }
        char * end = nullptr;
        const double v = std::strtod(s_.c_str() + at_, &end);
        if (end == s_.c_str() + at_) fail("a value");
        at_ = (size_t) (end - s_.c_str());
        return v;
    }

    void utf8(std::string & out, uint32_t cp) {
        if (cp < 0x80) {
            out += (char) cp;
        } else if (cp < 0x800) {
            out += (char) (0xc0 | (cp >> 6));
            out += (char) (0x80 | (cp & 0x3f));
        } else if (cp < 0x10000) {
            out += (char) (0xe0 | (cp >> 12));
            out += (char) (0x80 | ((cp >> 6) & 0x3f));
            out += (char) (0x80 | (cp & 0x3f));
        } else {
            out += (char) (0xf0 | (cp >> 18));
            out += (char) (0x80 | ((cp >> 12) & 0x3f));
            out += (char) (0x80 | ((cp >> 6) & 0x3f));
            out += (char) (0x80 | (cp & 0x3f));
        }
    }

    uint32_t hex4() {
        if (at_ + 4 > s_.size()) fail("a short \\u escape");
        const uint32_t v = (uint32_t) std::strtoul(s_.substr(at_, 4).c_str(), nullptr, 16);
        at_ += 4;
        return v;
    }

    std::string string() {
        expect('"');
        std::string out;
        while (true) {
            if (at_ >= s_.size()) fail("an unterminated string");
            const char c = s_[at_++];
            if (c == '"') return out;
            if (c != '\\') {
                out += c;
                continue;
            }
            if (at_ >= s_.size()) fail("an unterminated escape");
            const char e = s_[at_++];
            switch (e) {
                case '"': out += '"'; break;
                case '\\': out += '\\'; break;
                case '/': out += '/'; break;
                case 'b': out += '\b'; break;
                case 'f': out += '\f'; break;
                case 'n': out += '\n'; break;
                case 'r': out += '\r'; break;
                case 't': out += '\t'; break;
                case 'u': {
                    uint32_t cp = hex4();
                    if (cp >= 0xd800 && cp < 0xdc00 && s_.compare(at_, 2, "\\u") == 0) {
                        at_ += 2;
                        cp = 0x10000 + ((cp - 0xd800) << 10) + (hex4() - 0xdc00);
                    }
                    utf8(out, cp);
                    break;
                }
                default: fail("an unknown escape");
            }
        }
    }

    const std::string & s_;
    size_t at_ = 0;
};

}  // namespace

std::map<std::string, JsonScalar> parse_flat_object(const std::string & line) { return Parser(line).object(); }

std::string json_string(const std::string & s) {
    std::string out = "\"";
    for (const char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if ((unsigned char) c < 0x20) {
                    char u[8];
                    std::snprintf(u, sizeof u, "\\u%04x", (unsigned) (unsigned char) c);
                    out += u;
                } else {
                    out += c;
                }
        }
    }
    return out + "\"";
}

std::string base64(const uint8_t * data, size_t n) {
    static const char * k = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string out;
    out.reserve((n + 2) / 3 * 4);
    for (size_t i = 0; i < n; i += 3) {
        const uint32_t v = (uint32_t) data[i] << 16 | (i + 1 < n ? (uint32_t) data[i + 1] << 8 : 0) | (i + 2 < n ? data[i + 2] : 0);
        out += k[(v >> 18) & 63];
        out += k[(v >> 12) & 63];
        out += i + 1 < n ? k[(v >> 6) & 63] : '=';
        out += i + 2 < n ? k[v & 63] : '=';
    }
    return out;
}

}  // namespace irodori
