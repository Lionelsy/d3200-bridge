#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <limits.h>
#include <string>

#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

#include "args.h"
#include "backend.h"
#include "log.h"
#include "server.h"

namespace {

std::string executable_directory() {
#ifdef __APPLE__
    char raw[PATH_MAX * 4];
    uint32_t size = static_cast<uint32_t>(sizeof(raw));
    std::string path;
    if (_NSGetExecutablePath(raw, &size) == 0) {
        char resolved[PATH_MAX];
        if (realpath(raw, resolved) != nullptr) {
            path = resolved;
        } else {
            path = raw;
        }
    }
    const size_t slash = path.rfind('/');
    if (slash != std::string::npos) return path.substr(0, slash);
#endif
    return std::string();
}

}  // namespace

int main(int argc, char** argv) {
    pcm2text::Options options;
    std::string error;
    const pcm2text::ParseResult parsed =
        pcm2text::parse_args(argc, argv, options, error);
    if (parsed == pcm2text::ParseResult::Help) {
        const std::string usage = pcm2text::usage_text();
        std::fwrite(usage.data(), 1, usage.size(), stdout);
        return 0;
    }
    if (parsed == pcm2text::ParseResult::Error) {
        pcm2text::log_line("pcm2text failed {\"reason\":\"" +
                           pcm2text::json_escape(error) + "\"}");
        return 2;
    }

    if (options.token_stdin) {
        std::string token_error;
        if (!pcm2text::read_token_line(stdin, options.token, token_error)) {
            pcm2text::log_line("pcm2text failed {\"reason\":\"" +
                               pcm2text::json_escape(token_error) + "\"}");
            return 2;
        }
        std::fclose(stdin);
        options.token_stdin = false;
    }

    pcm2text::install_signal_handlers();
    pcm2text::log_line("pcm2text starting");

    pcm2text::BackendConfig config;
    config.model_path = options.model;
    config.threads = options.threads;
    config.lib_dir = options.lib_dir;
    config.exe_dir = executable_directory();
    config.shutdown = &pcm2text::shutdown_flag();

    std::string backend_error;
    std::unique_ptr<pcm2text::Backend> backend =
        pcm2text::create_backend(config, backend_error);
    if (!backend) {
        pcm2text::log_line("pcm2text failed {\"reason\":\"" +
                           pcm2text::json_escape(
                               backend_error.empty() ? "backend unavailable"
                                                     : backend_error) +
                           "\"}");
        return 1;
    }
    return pcm2text::run_server(options, std::move(backend));
}
