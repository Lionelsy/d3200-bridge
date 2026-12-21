#pragma once

#include <string>

namespace pcm2text {

// Writes one single-line record to stderr (fd 2). Embedded CR/LF bytes are
// flattened to spaces so callers cannot accidentally split a marker line.
// The write is unbuffered and serialized with an internal mutex.
void log_line(const std::string& line);

// Escapes a UTF-8 string for use inside JSON double quotes. Control bytes are
// emitted as escapes; non-ASCII bytes are passed through unchanged.
std::string json_escape(const std::string& input);

}  // namespace pcm2text
