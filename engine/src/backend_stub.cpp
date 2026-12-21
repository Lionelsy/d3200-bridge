// Offline test backend. Links no model library and reads no weights: it only
// accepts a readable model placeholder file and returns deterministic text
// that encodes the sample count and effective language of each run call.
//
// Test-only environment knobs (read only by this backend):
//   PCM2TEXT_STUB_LOAD_DELAY_MS=<n>  delay model load to exercise 503 states
//   PCM2TEXT_STUB_LOAD_FAIL=1        make load fail to exercise failure paths
//   PCM2TEXT_STUB_MAX_AUDIO_MS=<n>   report model max_audio_ms (0 = unlimited)
//   PCM2TEXT_STUB_TRANSCRIBE_DELAY_MS=<n>  delay each transcribe call
#include "backend.h"

#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <sys/stat.h>
#include <thread>

namespace pcm2text {
namespace {

long long stub_env_int(const char* name, long long min_value,
                       long long max_value) {
    const char* raw = std::getenv(name);
    if (raw == nullptr || *raw == '\0') return 0;
    char* end = nullptr;
    errno = 0;
    const long long value = std::strtoll(raw, &end, 10);
    if (errno != 0 || end == raw || *end != '\0') return 0;
    if (value < min_value) return min_value;
    if (value > max_value) return max_value;
    return value;
}

class StubBackend : public Backend {
 public:
    explicit StubBackend(const BackendConfig& config) : config_(config) {}

    bool load(std::string& error) override {
        if (config_.model_path.empty()) {
            error = "model path is empty";
            return false;
        }
        struct stat st;
        if (::stat(config_.model_path.c_str(), &st) != 0) {
            error = "model file not found";
            return false;
        }
        if (S_ISDIR(st.st_mode)) {
            error = "model path is a directory";
            return false;
        }
        const long long delay_ms =
            stub_env_int("PCM2TEXT_STUB_LOAD_DELAY_MS", 0, 600000);
        if (delay_ms > 0) {
            std::this_thread::sleep_for(std::chrono::milliseconds(delay_ms));
        }
        const char* fail = std::getenv("PCM2TEXT_STUB_LOAD_FAIL");
        if (fail != nullptr && *fail != '\0') {
            error = "stub load failure requested";
            return false;
        }
        info_.name = "stub";
        info_.version = "0.0-stub";
        info_.commit = "stub";
        info_.max_audio_ms =
            stub_env_int("PCM2TEXT_STUB_MAX_AUDIO_MS", 0, 86400000);
        info_.caps_ok = true;
        return true;
    }

    bool transcribe(const float* pcm, size_t count,
                    const std::string& language, std::string& text,
                    std::string& error) override {
        (void)pcm;
        notice_.clear();
        if (count == 0) {
            error = "empty input";
            return false;
        }
        const long long delay_ms =
            stub_env_int("PCM2TEXT_STUB_TRANSCRIBE_DELAY_MS", 0, 600000);
        if (delay_ms > 0) {
            std::this_thread::sleep_for(std::chrono::milliseconds(delay_ms));
        }
        const std::string lang = language.empty() ? "auto" : language;
        text = "stub[" + std::to_string(count) + "|" + lang + "]";
        const char* partial = std::getenv("PCM2TEXT_STUB_PARTIAL");
        if (partial != nullptr && std::strcmp(partial, "truncated") == 0) {
            notice_ = "output-truncated";
        } else if (partial != nullptr && std::strcmp(partial, "repetition") == 0) {
            notice_ = "output-repetition";
        }
        return true;
    }

    std::string last_transcription_notice() const override { return notice_; }

    BackendInfo info() const override { return info_; }

 private:
    BackendConfig config_;
    BackendInfo info_;
    std::string notice_;
};

}  // namespace

std::unique_ptr<Backend> create_backend(const BackendConfig& config,
                                        std::string& error) {
    (void)error;
    return std::unique_ptr<Backend>(new StubBackend(config));
}

}  // namespace pcm2text
