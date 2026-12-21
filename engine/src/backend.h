#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>

namespace pcm2text {

struct BackendInfo {
    std::string name = "unknown";
    std::string version = "unknown";
    std::string commit = "unknown";
    int64_t max_audio_ms = 0;  // 0: no published limit
    bool caps_ok = false;
};

struct BackendConfig {
    std::string model_path;
    int threads = 0;
    std::string lib_dir;   // optional explicit library search directory
    std::string exe_dir;   // directory containing the executable
    std::atomic<bool>* shutdown = nullptr;
};

// Transcription backend boundary. Everything outside backend_*.cpp (CLI,
// HTTP server, lifecycle, WAV parsing, VAD) talks to the engine only through
// this interface; only the real backend includes transcribe.h.
class Backend {
 public:
    virtual ~Backend() = default;

    // Loads the model. Called once on a dedicated loader thread; on failure
    // fills `error` with a short message containing no audio or token data.
    virtual bool load(std::string& error) = 0;

    // Transcribes 16 kHz mono float PCM. Called on the server thread after a
    // successful load. Returns false with `error` on failure.
    virtual bool transcribe(const float* pcm, size_t count,
                            const std::string& language, std::string& text,
                            std::string& error) = 0;

    // Optional annotation for the most recent successful/partial transcribe
    // call (for example "output-truncated" or "output-repetition"). Empty
    // means the result is complete.
    virtual std::string last_transcription_notice() const { return std::string(); }

    virtual BackendInfo info() const = 0;
};

// Build-time selection: exactly one backend_*.cpp is linked. `stub` needs no
// libraries or model weights; the real backend calls transcribe.cpp v0.6.0.
std::unique_ptr<Backend> create_backend(const BackendConfig& config,
                                        std::string& error);

}  // namespace pcm2text
