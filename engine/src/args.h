#pragma once

#include <cstdio>
#include <string>

namespace pcm2text {

struct Options {
    long parent_pid = -1;      // -1: no parent watchdog
    std::string host = "127.0.0.1";
    int port = 0;              // 0: pick a free port
    std::string token;         // required; never logged
    bool token_stdin = false;  // read one token line from stdin instead of --token
    std::string model;         // required path to the model file
    std::string language = "auto";
    int idle_timeout_s = 120;  // 0 disables the idle exit
    int threads = 0;           // 0: backend default
    std::string lib_dir;       // optional search directory for precompiled libraries
    bool show_help = false;
};

enum class ParseResult { Ok, Help, Error };

// Parses argv. Returns Help when --help/-h is present, Error with a
// token-free message on invalid input.
ParseResult parse_args(int argc, char** argv, Options& out, std::string& error);

// Reads one token line (LF or CRLF terminated) from `in` and validates it with
// the same printable-ASCII >= 32 byte rule as --token. Error messages never
// include the token value.
bool read_token_line(FILE* in, std::string& token, std::string& error);

std::string usage_text();

}  // namespace pcm2text
