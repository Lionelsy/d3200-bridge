#include "log.h"

#include <cerrno>
#include <mutex>
#include <unistd.h>

namespace pcm2text {
namespace {

std::mutex& log_mutex() {
    static std::mutex mutex;
    return mutex;
}

}  // namespace

void log_line(const std::string& line) {
    std::string clean;
    clean.reserve(line.size() + 1);
    for (char c : line) {
        if (c == '\r' || c == '\n') {
            clean.push_back(' ');
        } else if (c != '\0') {
            clean.push_back(c);
        }
    }
    clean.push_back('\n');

    std::lock_guard<std::mutex> lock(log_mutex());
    size_t offset = 0;
    while (offset < clean.size()) {
        const ssize_t written =
            ::write(STDERR_FILENO, clean.data() + offset, clean.size() - offset);
        if (written > 0) {
            offset += static_cast<size_t>(written);
            continue;
        }
        if (written < 0 && errno == EINTR) continue;
        break;
    }
}

std::string json_escape(const std::string& input) {
    static const char kHex[] = "0123456789abcdef";
    std::string out;
    out.reserve(input.size() + 8);
    for (unsigned char c : input) {
        switch (c) {
            case '"':
                out += "\\\"";
                break;
            case '\\':
                out += "\\\\";
                break;
            case '\b':
                out += "\\b";
                break;
            case '\f':
                out += "\\f";
                break;
            case '\n':
                out += "\\n";
                break;
            case '\r':
                out += "\\r";
                break;
            case '\t':
                out += "\\t";
                break;
            default:
                if (c < 0x20) {
                    out += "\\u00";
                    out.push_back(kHex[(c >> 4) & 0x0f]);
                    out.push_back(kHex[c & 0x0f]);
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    return out;
}

}  // namespace pcm2text
