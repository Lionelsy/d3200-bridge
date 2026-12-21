#pragma once

#include <cstddef>
#include <string>
#include <vector>

namespace pcm2text {

struct MultipartPart {
    std::string name;
    std::string filename;
    std::string content_type;
    size_t data_offset = 0;  // offset into the multipart body
    size_t data_size = 0;    // byte length of the part payload
};

// Extracts the boundary from a Content-Type header value. Only
// multipart/form-data is accepted.
bool parse_multipart_boundary(const std::string& content_type,
                              std::string& boundary, std::string& error);

// Parses a multipart/form-data body. Part payloads are reported as offsets
// into `body` rather than copied. Enforces a bounded part count and bounded
// header block per part.
bool parse_multipart_body(const std::string& body, const std::string& boundary,
                          std::vector<MultipartPart>& parts, std::string& error);

}  // namespace pcm2text
