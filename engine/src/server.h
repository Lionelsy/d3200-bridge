#pragma once

#include <atomic>
#include <memory>

#include "args.h"
#include "backend.h"

namespace pcm2text {

// Installs SIGTERM/SIGINT handlers (flag only, async-signal-safe) and ignores
// SIGPIPE.
void install_signal_handlers();

// Process-wide flag set by signals and by the parent watchdog; the real
// backend's abort callback polls it so an in-flight run stops promptly.
std::atomic<bool>& shutdown_flag();

// Binds 127.0.0.1:<port>, loads the model on a background thread, serves
// requests and returns the process exit code (0 on clean lifecycle exit,
// non-zero on startup/model failure).
int run_server(const Options& options, std::unique_ptr<Backend> backend);

}  // namespace pcm2text
