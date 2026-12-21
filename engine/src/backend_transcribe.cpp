// Real transcribe.cpp v0.6.0 backend.
//
// Compiled in one of two modes selected by build-engine.sh / CMakeLists.txt:
//   * static:    include/transcribe.h + statically linked transcribe/ggml libs
//                (the source build path)
//   * dlopen:    include/transcribe.h + dlopen("libtranscribe.dylib") with the
//                pinned precompiled libraries placed next to the executable
//                (keeps the executable's otool -L limited to system libraries)
#include "backend.h"
#include "transcribe.h"

#include <atomic>
#include <climits>
#include <cstddef>
#include <cstring>
#include <string>
#include <sys/stat.h>
#include <vector>

#if defined(PCM2TEXT_TRANSCRIBE_DLOPEN)
#include <dlfcn.h>
#endif

extern "C" void pcm2text_discard_log(transcribe_log_level level,
                                     const char* message, void* userdata) {
    (void)level;
    (void)message;
    (void)userdata;
}

extern "C" bool pcm2text_abort_callback(void* user_data) {
    const std::atomic<bool>* flag =
        static_cast<const std::atomic<bool>*>(user_data);
    return flag != nullptr && flag->load();
}

namespace pcm2text {
namespace {

struct TranscribeApi {
    const char* (*version)(void) = nullptr;
    const char* (*version_commit)(void) = nullptr;
    size_t (*abi_struct_size)(transcribe_abi_struct) = nullptr;
    void (*log_set)(transcribe_log_callback, void*) = nullptr;
    const char* (*status_string)(int) = nullptr;
    void (*model_load_params_init)(transcribe_model_load_params*) = nullptr;
    transcribe_status (*model_load_file)(
        const char*, const transcribe_model_load_params*,
        transcribe_model**) = nullptr;
    void (*model_free)(transcribe_model*) = nullptr;
    const char* (*model_backend)(const transcribe_model*) = nullptr;
    transcribe_status (*model_get_capabilities)(
        const transcribe_model*, transcribe_capabilities*) = nullptr;
    void (*capabilities_init)(transcribe_capabilities*) = nullptr;
    void (*session_params_init)(transcribe_session_params*) = nullptr;
    transcribe_status (*session_init)(
        transcribe_model*, const transcribe_session_params*,
        transcribe_session**) = nullptr;
    void (*session_free)(transcribe_session*) = nullptr;
    void (*run_params_init)(transcribe_run_params*) = nullptr;
    transcribe_status (*run)(transcribe_session*, const float*, int,
                             const transcribe_run_params*) = nullptr;
    const char* (*full_text)(const transcribe_session*) = nullptr;
    bool (*was_truncated)(const transcribe_session*) = nullptr;
    void (*set_abort_callback)(transcribe_session*, transcribe_abort_callback,
                               void*) = nullptr;
};

#if defined(PCM2TEXT_TRANSCRIBE_DLOPEN)
bool regular_file_exists(const std::string& path) {
    struct stat st;
    return ::stat(path.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}

template <typename T>
bool resolve_symbol(void* handle, const char* name, T& out,
                    std::string& error) {
    void* symbol = ::dlsym(handle, name);
    if (symbol == nullptr) {
        error = std::string("missing symbol ") + name;
        return false;
    }
    out = reinterpret_cast<T>(symbol);
    return true;
}

std::string find_transcribe_library(const BackendConfig& config,
                                    std::string& error) {
    std::vector<std::string> dirs;
    if (!config.lib_dir.empty()) dirs.push_back(config.lib_dir);
    if (!config.exe_dir.empty()) {
        dirs.push_back(config.exe_dir + "/pcm2text-libs");
        dirs.push_back(config.exe_dir);
        dirs.push_back(config.exe_dir + "/../Resources/pcm2text-libs");
        dirs.push_back(config.exe_dir + "/../Resources");
    }
    for (const std::string& dir : dirs) {
        const std::string candidate = dir + "/libtranscribe.dylib";
        if (regular_file_exists(candidate)) return candidate;
    }
    error = "libtranscribe.dylib not found (expected pcm2text-libs next to the executable or --lib-dir)";
    return std::string();
}
#endif

class TranscribeBackend : public Backend {
 public:
    explicit TranscribeBackend(const BackendConfig& config) : config_(config) {}
    ~TranscribeBackend() override { unload(); }

    bool load(std::string& error) override {
        if (session_ != nullptr) {
            error = "already loaded";
            return false;
        }
        if (!resolve_api(error)) return false;
        if (!verify_abi(error)) {
            close_library();
            return false;
        }
        api_.log_set(&pcm2text_discard_log, nullptr);

        transcribe_model_load_params load_params;
        api_.model_load_params_init(&load_params);
        load_params.backend = TRANSCRIBE_BACKEND_AUTO;
        transcribe_model* model = nullptr;
        transcribe_status status = api_.model_load_file(
            config_.model_path.c_str(), &load_params, &model);
        if (status != TRANSCRIBE_OK || model == nullptr) {
            error = std::string("model load failed: ") +
                    api_.status_string(static_cast<int>(status));
            if (model != nullptr) api_.model_free(model);
            close_library();
            return false;
        }
        model_ = model;

        transcribe_session_params session_params;
        api_.session_params_init(&session_params);
        session_params.n_threads = config_.threads;
        transcribe_session* session = nullptr;
        status = api_.session_init(model_, &session_params, &session);
        if (status != TRANSCRIBE_OK || session == nullptr) {
            error = std::string("session init failed: ") +
                    api_.status_string(static_cast<int>(status));
            if (session != nullptr) api_.session_free(session);
            unload();
            return false;
        }
        session_ = session;
        if (config_.shutdown != nullptr) {
            api_.set_abort_callback(session_, &pcm2text_abort_callback,
                                    config_.shutdown);
        }

        transcribe_capabilities caps;
        api_.capabilities_init(&caps);
        const transcribe_status caps_status =
            api_.model_get_capabilities(model_, &caps);
        info_.caps_ok = (caps_status == TRANSCRIBE_OK);
        if (info_.caps_ok) {
            info_.max_audio_ms = caps.max_audio_ms;
        }
        const char* backend_name = api_.model_backend(model_);
        info_.name = (backend_name != nullptr && *backend_name != '\0')
                         ? backend_name
                         : "unknown";
        return true;
    }

    bool transcribe(const float* pcm, size_t count,
                    const std::string& language, std::string& text,
                    std::string& error) override {
        last_notice_.clear();
        if (session_ == nullptr) {
            error = "backend not loaded";
            return false;
        }
        if (pcm == nullptr || count == 0) {
            error = "empty input";
            return false;
        }
        if (count > static_cast<size_t>(INT_MAX)) {
            error = "input too long";
            return false;
        }
        transcribe_run_params params;
        api_.run_params_init(&params);
        params.language = language.empty() ? nullptr : language.c_str();
        const transcribe_status status =
            api_.run(session_, pcm, static_cast<int>(count), &params);
        if (status == TRANSCRIBE_ERR_OUTPUT_TRUNCATED ||
            status == TRANSCRIBE_ERR_OUTPUT_REPETITION) {
            // These two statuses are result-bearing: the library documents
            // that partial text is readable through full_text(). Keep it so
            // the caller can return it and mark the response as incomplete.
            const char* result = api_.full_text(session_);
            text = result != nullptr ? result : "";
            last_notice_ = status == TRANSCRIBE_ERR_OUTPUT_TRUNCATED
                               ? "output-truncated"
                               : "output-repetition";
            return true;
        }
        if (status != TRANSCRIBE_OK) {
            if (status == TRANSCRIBE_ERR_ABORTED &&
                config_.shutdown != nullptr && config_.shutdown->load()) {
                error = "aborted";
            } else {
                error = std::string("transcription failed: ") +
                        api_.status_string(static_cast<int>(status));
            }
            return false;
        }
        const char* result = api_.full_text(session_);
        text = result != nullptr ? result : "";
        return true;
    }

    std::string last_transcription_notice() const override {
        return last_notice_;
    }

    BackendInfo info() const override { return info_; }

 private:
    bool resolve_api(std::string& error) {
#if defined(PCM2TEXT_TRANSCRIBE_DLOPEN)
        const std::string path = find_transcribe_library(config_, error);
        if (path.empty()) return false;
        void* handle = ::dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
        if (handle == nullptr) {
            const char* reason = ::dlerror();
            error = "dlopen libtranscribe.dylib failed";
            if (reason != nullptr) error += std::string(": ") + reason;
            return false;
        }
        handle_ = handle;
        bool ok = true;
        ok = ok && resolve_symbol(handle_, "transcribe_version", api_.version, error);
        ok = ok && resolve_symbol(handle_, "transcribe_version_commit", api_.version_commit, error);
        ok = ok && resolve_symbol(handle_, "transcribe_abi_struct_size", api_.abi_struct_size, error);
        ok = ok && resolve_symbol(handle_, "transcribe_log_set", api_.log_set, error);
        ok = ok && resolve_symbol(handle_, "transcribe_status_string", api_.status_string, error);
        ok = ok && resolve_symbol(handle_, "transcribe_model_load_params_init", api_.model_load_params_init, error);
        ok = ok && resolve_symbol(handle_, "transcribe_model_load_file", api_.model_load_file, error);
        ok = ok && resolve_symbol(handle_, "transcribe_model_free", api_.model_free, error);
        ok = ok && resolve_symbol(handle_, "transcribe_model_backend", api_.model_backend, error);
        ok = ok && resolve_symbol(handle_, "transcribe_model_get_capabilities", api_.model_get_capabilities, error);
        ok = ok && resolve_symbol(handle_, "transcribe_capabilities_init", api_.capabilities_init, error);
        ok = ok && resolve_symbol(handle_, "transcribe_session_params_init", api_.session_params_init, error);
        ok = ok && resolve_symbol(handle_, "transcribe_session_init", api_.session_init, error);
        ok = ok && resolve_symbol(handle_, "transcribe_session_free", api_.session_free, error);
        ok = ok && resolve_symbol(handle_, "transcribe_run_params_init", api_.run_params_init, error);
        ok = ok && resolve_symbol(handle_, "transcribe_run", api_.run, error);
        ok = ok && resolve_symbol(handle_, "transcribe_full_text", api_.full_text, error);
        ok = ok && resolve_symbol(handle_, "transcribe_was_truncated", api_.was_truncated, error);
        ok = ok && resolve_symbol(handle_, "transcribe_set_abort_callback", api_.set_abort_callback, error);
        if (!ok) {
            close_library();
            return false;
        }
        return true;
#else
        (void)error;
        api_.version = &transcribe_version;
        api_.version_commit = &transcribe_version_commit;
        api_.abi_struct_size = &transcribe_abi_struct_size;
        api_.log_set = &transcribe_log_set;
        api_.status_string = &transcribe_status_string;
        api_.model_load_params_init = &transcribe_model_load_params_init;
        api_.model_load_file = &transcribe_model_load_file;
        api_.model_free = &transcribe_model_free;
        api_.model_backend = &transcribe_model_backend;
        api_.model_get_capabilities = &transcribe_model_get_capabilities;
        api_.capabilities_init = &transcribe_capabilities_init;
        api_.session_params_init = &transcribe_session_params_init;
        api_.session_init = &transcribe_session_init;
        api_.session_free = &transcribe_session_free;
        api_.run_params_init = &transcribe_run_params_init;
        api_.run = &transcribe_run;
        api_.full_text = &transcribe_full_text;
        api_.was_truncated = &transcribe_was_truncated;
        api_.set_abort_callback = &transcribe_set_abort_callback;
        return true;
#endif
    }

    bool verify_abi(std::string& error) {
        const char* runtime_version = api_.version();
        if (runtime_version == nullptr ||
            std::strcmp(runtime_version, TRANSCRIBE_VERSION) != 0) {
            error = std::string("library version mismatch (need ") +
                    TRANSCRIBE_VERSION + ")";
            return false;
        }
        const size_t load_size =
            api_.abi_struct_size(TRANSCRIBE_ABI_MODEL_LOAD_PARAMS);
        const size_t session_size =
            api_.abi_struct_size(TRANSCRIBE_ABI_SESSION_PARAMS);
        const size_t run_size =
            api_.abi_struct_size(TRANSCRIBE_ABI_RUN_PARAMS);
        const size_t caps_size =
            api_.abi_struct_size(TRANSCRIBE_ABI_CAPABILITIES);
        if (load_size != sizeof(transcribe_model_load_params) ||
            session_size != sizeof(transcribe_session_params) ||
            run_size != sizeof(transcribe_run_params) ||
            caps_size != sizeof(transcribe_capabilities)) {
            error = "library ABI struct size mismatch";
            return false;
        }
        const char* commit = api_.version_commit();
        info_.version = runtime_version;
        info_.commit = (commit != nullptr && *commit != '\0') ? commit : "unknown";
        return true;
    }

    void close_library() {
#if defined(PCM2TEXT_TRANSCRIBE_DLOPEN)
        if (handle_ != nullptr) {
            ::dlclose(handle_);
            handle_ = nullptr;
        }
#endif
    }

    void unload() {
        if (session_ != nullptr && api_.session_free != nullptr) {
            api_.session_free(session_);
        }
        session_ = nullptr;
        if (model_ != nullptr && api_.model_free != nullptr) {
            api_.model_free(model_);
        }
        model_ = nullptr;
        close_library();
    }

    BackendConfig config_;
    BackendInfo info_;
    TranscribeApi api_;
    std::string last_notice_;
    transcribe_model* model_ = nullptr;
    transcribe_session* session_ = nullptr;
#if defined(PCM2TEXT_TRANSCRIBE_DLOPEN)
    void* handle_ = nullptr;
#endif
};

}  // namespace

std::unique_ptr<Backend> create_backend(const BackendConfig& config,
                                        std::string& error) {
    (void)error;
    return std::unique_ptr<Backend>(new TranscribeBackend(config));
}

}  // namespace pcm2text
