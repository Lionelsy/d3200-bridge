#include "args.h"

#include <cerrno>
#include <climits>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>

namespace pcm2text {
namespace {

bool parse_unsigned(const std::string& text, long min_value, long max_value, long& out) {
    if (text.empty() || text.size() > 18) return false;
    for (char c : text) {
        if (c < '0' || c > '9') return false;
    }
    errno = 0;
    char* end = nullptr;
    long value = std::strtol(text.c_str(), &end, 10);
    if (errno != 0 || end == text.c_str() || *end != '\0') return false;
    if (value < min_value || value > max_value) return false;
    out = value;
    return true;
}

bool valid_language(const std::string& lang) {
    if (lang == "auto") return true;
    if (lang.empty() || lang.size() > 32) return false;
    for (char c : lang) {
        const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                        (c >= '0' && c <= '9') || c == '_' || c == '-';
        if (!ok) return false;
    }
    return true;
}

bool valid_token_chars(const std::string& token, size_t min_length) {
    if (token.size() < min_length || token.size() > 4096) return false;
    for (unsigned char c : token) {
        if (c < 0x21 || c > 0x7e) return false;
    }
    return true;
}

bool valid_token(const std::string& token) {
    return valid_token_chars(token, 32);
}

bool is_option_name(const std::string& name) {
    if (name.size() < 3 || name.size() > 64) return false;
    if (name.compare(0, 2, "--") != 0) return false;
    for (size_t i = 2; i < name.size(); ++i) {
        const char c = name[i];
        const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                        (c >= '0' && c <= '9') || c == '-';
        if (!ok) return false;
    }
    return true;
}

}  // namespace

ParseResult parse_args(int argc, char** argv, Options& out, std::string& error) {
    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        if (arg == "--help" || arg == "-h") {
            out.show_help = true;
            return ParseResult::Help;
        }
    }

    Options parsed;
    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        std::string name = arg;
        std::string inline_value;
        bool has_inline = false;
        if (arg.compare(0, 2, "--") == 0) {
            const size_t eq = arg.find('=');
            if (eq != std::string::npos) {
                name = arg.substr(0, eq);
                inline_value = arg.substr(eq + 1);
                has_inline = true;
            }
        }
        auto take_value = [&](std::string& dest) -> bool {
            if (has_inline) {
                dest = inline_value;
                return true;
            }
            if (i + 1 >= argc) {
                error = "missing value for " + name;
                return false;
            }
            dest = argv[++i];
            return true;
        };

        if (!is_option_name(name)) {
            error = "unexpected argument";
            return ParseResult::Error;
        }

        std::string value;
        if (name == "--parent-pid") {
            if (!take_value(value)) return ParseResult::Error;
            long n = 0;
            if (!parse_unsigned(value, 1, INT_MAX, n)) {
                error = "invalid --parent-pid";
                return ParseResult::Error;
            }
            parsed.parent_pid = n;
        } else if (name == "--host") {
            if (!take_value(value)) return ParseResult::Error;
            parsed.host = value;
        } else if (name == "--port") {
            if (!take_value(value)) return ParseResult::Error;
            long n = 0;
            if (!parse_unsigned(value, 0, 65535, n)) {
                error = "invalid --port";
                return ParseResult::Error;
            }
            parsed.port = (int)n;
        } else if (name == "--token") {
            if (!take_value(value)) return ParseResult::Error;
            if (parsed.token_stdin) {
                error = "--token and --token-stdin are mutually exclusive";
                return ParseResult::Error;
            }
            parsed.token = value;
        } else if (name == "--token-stdin") {
            if (has_inline) {
                error = "--token-stdin does not take a value";
                return ParseResult::Error;
            }
            if (!parsed.token.empty()) {
                error = "--token and --token-stdin are mutually exclusive";
                return ParseResult::Error;
            }
            parsed.token_stdin = true;
        } else if (name == "--model") {
            if (!take_value(value)) return ParseResult::Error;
            parsed.model = value;
        } else if (name == "--language") {
            if (!take_value(value)) return ParseResult::Error;
            parsed.language = value;
        } else if (name == "--idle-timeout") {
            if (!take_value(value)) return ParseResult::Error;
            long n = 0;
            if (!parse_unsigned(value, 0, 86400, n)) {
                error = "invalid --idle-timeout";
                return ParseResult::Error;
            }
            parsed.idle_timeout_s = (int)n;
        } else if (name == "--threads") {
            if (!take_value(value)) return ParseResult::Error;
            long n = 0;
            if (!parse_unsigned(value, 0, 1024, n)) {
                error = "invalid --threads";
                return ParseResult::Error;
            }
            parsed.threads = (int)n;
        } else if (name == "--lib-dir") {
            if (!take_value(value)) return ParseResult::Error;
            parsed.lib_dir = value;
        } else {
            error = "unknown option " + name;
            return ParseResult::Error;
        }
    }

    if (parsed.host != "127.0.0.1") {
        error = "invalid --host (only 127.0.0.1 is allowed)";
        return ParseResult::Error;
    }
    if (parsed.token_stdin) {
        if (!parsed.token.empty()) {
            error = "--token and --token-stdin are mutually exclusive";
            return ParseResult::Error;
        }
    } else if (!valid_token(parsed.token)) {
        error = "--token is required (at least 32 printable ASCII bytes, no whitespace)";
        return ParseResult::Error;
    }
    if (parsed.model.empty()) {
        error = "--model is required";
        return ParseResult::Error;
    }
    if (!valid_language(parsed.language)) {
        error = "invalid --language";
        return ParseResult::Error;
    }
    if (!parsed.lib_dir.empty()) {
        for (char c : parsed.lib_dir) {
            if (static_cast<unsigned char>(c) < 0x20) {
                error = "invalid --lib-dir";
                return ParseResult::Error;
            }
        }
    }

    out = parsed;
    out.show_help = false;
    return ParseResult::Ok;
}

bool read_token_line(FILE* in, std::string& token, std::string& error) {
    token.clear();
    if (in == nullptr) {
        error = "invalid --token-stdin input";
        return false;
    }
    char buffer[4098];
    if (std::fgets(buffer, static_cast<int>(sizeof(buffer)), in) == nullptr) {
        error = "--token-stdin is empty";
        return false;
    }
    size_t length = std::strlen(buffer);
    if (length == sizeof(buffer) - 1 && buffer[length - 1] != '\n') {
        error = "--token-stdin token too long";
        return false;
    }
    while (length > 0 && (buffer[length - 1] == '\n' || buffer[length - 1] == '\r')) {
        buffer[--length] = '\0';
    }
    token.assign(buffer, length);
    if (!valid_token_chars(token, 32)) {
        error = "--token-stdin requires at least 32 printable ASCII bytes, no whitespace";
        token.clear();
        return false;
    }
    return true;
}

std::string usage_text() {
    return
        "pcm2text - local transcription helper (loopback only)\n"
        "\n"
        "Usage:\n"
        "  pcm2text (--token-stdin | --token <token>) --model <path> [options]\n"
        "\n"
        "Options:\n"
        "  --parent-pid <pid>          exit when the parent process disappears\n"
        "  --host <addr>               bind address; only 127.0.0.1 is accepted (default 127.0.0.1)\n"
        "  --port <n|0>                TCP port; 0 picks a free port (default 0)\n"
        "  --token-stdin               read the required X-D3200-Token value as one line from stdin\n"
        "  --token <token>             required X-D3200-Token value (compatibility; prefer --token-stdin)\n"
        "  --model <path>              required model file path\n"
        "  --language <auto|zh|en|..>  default transcription language (default auto)\n"
        "  --idle-timeout <seconds>    exit after this much idle time; 0 disables (default 120)\n"
        "  --threads <n>               backend CPU threads; 0 lets the backend choose (default 0)\n"
        "  --lib-dir <dir>             optional search directory for precompiled backend libraries\n"
        "  -h, --help                  show this help and exit\n"
        "\n"
        "Endpoints (all require X-D3200-Token):\n"
        "  GET  /health                200 {\"status\":\"ok\"} or 503 {\"status\":\"loading model\"}\n"
        "  POST /inference             16 kHz mono PCM16 WAV multipart (file, language) -> {\"text\":\"...\"}\n"
        "  POST /v1/audio/transcriptions   same as /inference\n"
        "\n"
        "stderr markers:\n"
        "  pcm2text starting | model-loading | ready {\"port\":N} | inference {\"ms\":M} |\n"
        "  idle-exit | failed {\"reason\":\"...\"}\n";
}

}  // namespace pcm2text
