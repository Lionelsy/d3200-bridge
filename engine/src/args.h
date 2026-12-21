#pragma once

#include <string>

namespace pcm2text {

struct Options {
    long parent_pid = -1;      // -1: no parent watchdog
    std::string host = "127.0.0.1";
    int port = 0;              // 0: pick a free port
    std::string token;         // required; never logged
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

std::string usage_text();

}  // namespace pcm2text
