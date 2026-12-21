#include "multipart.h"

#include <cctype>
#include <vector>

namespace pcm2text {
namespace {

std::string trim_ws(const std::string& value) {
    size_t begin = 0;
    size_t end = value.size();
    while (begin < end && (value[begin] == ' ' || value[begin] == '\t')) ++begin;
    while (end > begin && (value[end - 1] == ' ' || value[end - 1] == '\t')) --end;
    return value.substr(begin, end - begin);
}

std::string to_lower(std::string value) {
    for (char& c : value) {
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    }
    return value;
}

bool iequals(const std::string& a, const std::string& b) {
    return to_lower(a) == to_lower(b);
}

}  // namespace

bool parse_multipart_boundary(const std::string& content_type,
                              std::string& boundary, std::string& error) {
    boundary.clear();
    std::vector<std::string> segments;
    std::string current;
    bool in_quotes = false;
    for (size_t i = 0; i < content_type.size(); ++i) {
        const char c = content_type[i];
        if (c == '"') {
            in_quotes = !in_quotes;
            current.push_back(c);
        } else if (in_quotes && c == '\\' && i + 1 < content_type.size()) {
            current.push_back(c);
            current.push_back(content_type[++i]);
        } else if (c == ';' && !in_quotes) {
            segments.push_back(current);
            current.clear();
        } else {
            current.push_back(c);
        }
    }
    segments.push_back(current);

    if (segments.empty() ||
        !iequals(trim_ws(segments[0]), "multipart/form-data")) {
        error = "expected multipart/form-data";
        return false;
    }

    bool found = false;
    std::string value;
    for (size_t k = 1; k < segments.size(); ++k) {
        const std::string segment = trim_ws(segments[k]);
        const size_t eq = segment.find('=');
        if (eq == std::string::npos) continue;
        const std::string key = to_lower(trim_ws(segment.substr(0, eq)));
        if (key != "boundary") continue;
        std::string raw = trim_ws(segment.substr(eq + 1));
        if (raw.size() >= 2 && raw.front() == '"' && raw.back() == '"') {
            std::string unquoted;
            for (size_t i = 1; i + 1 < raw.size(); ++i) {
                if (raw[i] == '\\' && i + 2 < raw.size()) {
                    ++i;
                    unquoted.push_back(raw[i]);
                } else {
                    unquoted.push_back(raw[i]);
                }
            }
            raw = unquoted;
        }
        value = raw;
        found = true;
        break;
    }

    if (!found || value.empty()) {
        error = "multipart boundary missing";
        return false;
    }
    if (value.size() > 200) {
        error = "multipart boundary too long";
        return false;
    }
    for (char c : value) {
        if (c == '\r' || c == '\n' || c == '\0') {
            error = "invalid multipart boundary";
            return false;
        }
    }
    boundary = value;
    return true;
}

bool parse_multipart_body(const std::string& body, const std::string& boundary,
                          std::vector<MultipartPart>& parts, std::string& error) {
    parts.clear();
    if (boundary.empty()) {
        error = "empty multipart boundary";
        return false;
    }
    const std::string delimiter = "--" + boundary;
    size_t pos = body.find(delimiter);
    if (pos == std::string::npos) {
        error = "multipart body missing boundary";
        return false;
    }
    if (pos != 0 && (pos < 2 || body.compare(pos - 2, 2, "\r\n") != 0)) {
        error = "invalid multipart preamble";
        return false;
    }

    const std::string marker = "\r\n" + delimiter;
    while (true) {
        pos += delimiter.size();
        if (pos + 2 <= body.size() && body.compare(pos, 2, "--") == 0) {
            return true;
        }
        if (pos + 2 > body.size() || body.compare(pos, 2, "\r\n") != 0) {
            error = "invalid multipart boundary line";
            return false;
        }
        pos += 2;
        const size_t header_end = body.find("\r\n\r\n", pos);
        if (header_end == std::string::npos) {
            error = "multipart part headers incomplete";
            return false;
        }
        if (header_end - pos > 16384) {
            error = "multipart part headers too large";
            return false;
        }
        if (parts.size() >= 64) {
            error = "too many multipart parts";
            return false;
        }

        MultipartPart part;
        size_t line_start = pos;
        while (line_start < header_end) {
            size_t line_end = body.find("\r\n", line_start);
            if (line_end == std::string::npos || line_end > header_end) {
                line_end = header_end;
            }
            const std::string line =
                body.substr(line_start, line_end - line_start);
            const size_t colon = line.find(':');
            if (colon == std::string::npos || colon == 0) {
                error = "invalid multipart part header";
                return false;
            }
            const std::string name = to_lower(trim_ws(line.substr(0, colon)));
            const std::string value = trim_ws(line.substr(colon + 1));
            if (name == "content-disposition") {
                const size_t semi = value.find(';');
                const std::string disposition =
                    to_lower(trim_ws(semi == std::string::npos
                                         ? value
                                         : value.substr(0, semi)));
                if (disposition != "form-data") {
                    error = "unsupported content-disposition";
                    return false;
                }
                const std::string params =
                    semi == std::string::npos ? std::string() : value.substr(semi + 1);
                size_t p = 0;
                while (p < params.size()) {
                    while (p < params.size() &&
                           (params[p] == ' ' || params[p] == '\t' || params[p] == ';')) {
                        ++p;
                    }
                    if (p >= params.size()) break;
                    const size_t key_start = p;
                    while (p < params.size() && params[p] != '=' && params[p] != ';') {
                        ++p;
                    }
                    const std::string key =
                        to_lower(trim_ws(params.substr(key_start, p - key_start)));
                    std::string param_value;
                    if (p < params.size() && params[p] == '=') {
                        ++p;
                        while (p < params.size() &&
                               (params[p] == ' ' || params[p] == '\t')) {
                            ++p;
                        }
                        if (p < params.size() && params[p] == '"') {
                            ++p;
                            while (p < params.size() && params[p] != '"') {
                                if (params[p] == '\\' && p + 1 < params.size()) {
                                    ++p;
                                    param_value.push_back(params[p]);
                                    ++p;
                                } else {
                                    param_value.push_back(params[p]);
                                    ++p;
                                }
                            }
                            if (p < params.size() && params[p] == '"') ++p;
                        } else {
                            const size_t vstart = p;
                            while (p < params.size() && params[p] != ';') ++p;
                            param_value = trim_ws(params.substr(vstart, p - vstart));
                        }
                    }
                    if (key == "name") {
                        part.name = param_value;
                    } else if (key == "filename") {
                        part.filename = param_value;
                    }
                    while (p < params.size() && params[p] != ';') ++p;
                }
            } else if (name == "content-type") {
                part.content_type = value;
            }
            line_start = line_end + 2;
        }

        const size_t data_start = header_end + 4;
        size_t search = data_start;
        size_t next = std::string::npos;
        while (true) {
            const size_t found = body.find(marker, search);
            if (found == std::string::npos) {
                error = "multipart missing closing boundary";
                return false;
            }
            const size_t after = found + marker.size();
            const bool terminator =
                after + 2 <= body.size() &&
                (body.compare(after, 2, "--") == 0 ||
                 body.compare(after, 2, "\r\n") == 0);
            if (terminator) {
                next = found;
                break;
            }
            search = found + 2;
        }
        part.data_offset = data_start;
        part.data_size = next - data_start;
        parts.push_back(std::move(part));
        pos = next + 2;  // points at the next "--boundary"
        if (body.compare(pos, delimiter.size(), delimiter) != 0) {
            error = "multipart internal boundary mismatch";
            return false;
        }
    }
}

}  // namespace pcm2text
