// Independent test-only backend for offline pcm2text contract tests.
//
// It implements the pcm2text::Backend boundary without linking a model library
// or reading model weights. Behavior is deterministic and controlled through
// PCM2TEXT_TEST_* environment variables so tests can exercise loading states,
// load failures, transcript escaping and backend failures.
#include "backend.h"

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <string>
#include <sys/stat.h>
#include <thread>

namespace pcm2text {
namespace {

long long env_int(const char* name, long long min_value, long long max_value) {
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

bool env_flag(const char* name) {
    const char* raw = std::getenv(name);
    if (raw == nullptr || *raw == '\0') return false;
    return std::string(raw) != "0";
}

class ContractBackend : public Backend {
 public:
    explicit ContractBackend(const BackendConfig& config)
        : model_path_(config.model_path) {}

    bool load(std::string& error) override {
        if (model_path_.empty()) {
            error = "model path is empty";
            return false;
        }
        struct stat st;
        if (::stat(model_path_.c_str(), &st) != 0) {
            error = "model file not found";
            return false;
        }
        if (S_ISDIR(st.st_mode)) {
            error = "model path is a directory";
            return false;
        }
        const long long delay_ms =
            env_int("PCM2TEXT_TEST_LOAD_DELAY_MS", 0, 600000);
        if (delay_ms > 0) {
            std::this_thread::sleep_for(std::chrono::milliseconds(delay_ms));
        }
        if (env_flag("PCM2TEXT_TEST_LOAD_FAIL")) {
            error = "requested load failure";
            return false;
        }
        info_.name = "contract";
        info_.version = "1.0-test";
        info_.commit = "test";
        info_.max_audio_ms = 0;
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
        if (env_flag("PCM2TEXT_TEST_TRANSCRIBE_FAIL")) {
            error = "requested transcribe failure";
            return false;
        }
        const char* partial = std::getenv("PCM2TEXT_TEST_TRANSCRIBE_PARTIAL");
        if (partial != nullptr && *partial != '\0') {
            const char* custom = std::getenv("PCM2TEXT_TEST_TRANSCRIPT_TEXT");
            text = custom != nullptr ? custom : "partial-before-stop";
            notice_ = std::string(partial) == "repetition"
                          ? "output-repetition"
                          : "output-truncated";
            return true;
        }
        const char* custom = std::getenv("PCM2TEXT_TEST_TRANSCRIPT_TEXT");
        if (custom != nullptr) {
            text = custom;
            return true;
        }
        const long long call =
            calls_.fetch_add(1, std::memory_order_relaxed) + 1;
        const std::string lang = language.empty() ? "auto" : language;
        text = "  seg" + std::to_string(call) + "_" + std::to_string(count) +
               "_" + lang + "  ";
        return true;
    }

    std::string last_transcription_notice() const override { return notice_; }

    BackendInfo info() const override { return info_; }

 private:
    std::string model_path_;
    BackendInfo info_;
    std::string notice_;
    std::atomic<long long> calls_{0};
};

}  // namespace

std::unique_ptr<Backend> create_backend(const BackendConfig& config,
                                        std::string& error) {
    (void)error;
    return std::unique_ptr<Backend>(new ContractBackend(config));
}

}  // namespace pcm2text
