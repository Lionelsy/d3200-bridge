#include "server.h"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <csignal>
#include <deque>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <mutex>
#include <netinet/in.h>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>
#include <vector>

#include "http.h"
#include "log.h"
#include "multipart.h"
#include "vad.h"
#include "wav.h"

namespace pcm2text {

namespace {

std::atomic<int> g_signal_number{0};
std::atomic<bool> g_parent_gone{false};
std::atomic<bool> g_shutdown_requested{false};

static_assert(std::atomic<bool>::is_always_lock_free,
              "shutdown flag must be async-signal-safe");

void handle_signal(int signal_number) {
    g_signal_number.store(signal_number, std::memory_order_relaxed);
    g_shutdown_requested.store(true, std::memory_order_relaxed);
}

std::string trim_ws(const std::string& value) {
    size_t begin = 0;
    size_t end = value.size();
    while (begin < end && (value[begin] == ' ' || value[begin] == '\t' ||
                           value[begin] == '\r' || value[begin] == '\n')) {
        ++begin;
    }
    while (end > begin && (value[end - 1] == ' ' || value[end - 1] == '\t' ||
                           value[end - 1] == '\r' || value[end - 1] == '\n')) {
        --end;
    }
    return value.substr(begin, end - begin);
}

std::string lower_ascii(std::string value) {
    for (char& c : value) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return value;
}

bool valid_language_value(const std::string& lang) {
    if (lang == "auto") return true;
    if (lang.empty() || lang.size() > 32) return false;
    for (char c : lang) {
        const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                        (c >= '0' && c <= '9') || c == '_' || c == '-';
        if (!ok) return false;
    }
    return true;
}

std::string json_error_body(const std::string& message) {
    return "{\"error\":\"" + json_escape(message) + "\"}";
}

struct IdleState {
    std::mutex mutex;
    bool enabled = false;
    std::chrono::steady_clock::time_point deadline;
    std::atomic<int> active_requests{0};

    void arm(std::chrono::steady_clock::time_point ready_time, int timeout_s) {
        std::lock_guard<std::mutex> lock(mutex);
        enabled = timeout_s > 0;
        if (timeout_s > 0) {
            deadline = ready_time + std::chrono::seconds(timeout_s);
        }
    }

    void snapshot(bool& armed, std::chrono::steady_clock::time_point& value) {
        std::lock_guard<std::mutex> lock(mutex);
        armed = enabled;
        value = deadline;
    }

    void request_started(int timeout_s) {
        std::lock_guard<std::mutex> lock(mutex);
        active_requests.fetch_add(1, std::memory_order_relaxed);
        if (enabled && timeout_s > 0) {
            deadline = std::chrono::steady_clock::now() +
                       std::chrono::seconds(timeout_s);
        }
    }

    void request_finished(int timeout_s, bool completed) {
        std::lock_guard<std::mutex> lock(mutex);
        if (active_requests.load(std::memory_order_relaxed) > 0) {
            active_requests.fetch_sub(1, std::memory_order_relaxed);
        }
        if (completed && enabled && timeout_s > 0) {
            deadline = std::chrono::steady_clock::now() +
                       std::chrono::seconds(timeout_s);
        }
    }

    bool expire_if_idle(int timeout_s) {
        if (timeout_s <= 0) return false;
        std::lock_guard<std::mutex> lock(mutex);
        if (!enabled || active_requests.load(std::memory_order_relaxed) != 0) {
            return false;
        }
        if (std::chrono::steady_clock::now() < deadline) return false;
        g_shutdown_requested.store(true, std::memory_order_relaxed);
        return true;
    }

    int poll_timeout_ms(int timeout_s, int fallback_ms) {
        if (timeout_s <= 0) return fallback_ms;
        std::lock_guard<std::mutex> lock(mutex);
        if (!enabled || active_requests.load(std::memory_order_relaxed) != 0) {
            return fallback_ms;
        }
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) return 0;
        const auto remaining =
            std::chrono::duration_cast<std::chrono::milliseconds>(deadline -
                                                                  now)
                .count();
        if (remaining < fallback_ms) {
            return remaining <= 0 ? 0 : static_cast<int>(remaining);
        }
        return fallback_ms;
    }
};

class ActiveRequestGuard {
 public:
    ActiveRequestGuard(IdleState& idle, int timeout_s, Connection& connection)
        : idle_(idle), timeout_s_(timeout_s), connection_(connection) {
        idle_.request_started(timeout_s_);
        connection_.refresh_idle_deadline(timeout_s_);
    }

    ~ActiveRequestGuard() {
        idle_.request_finished(
            timeout_s_, connection_.authenticated() &&
                            !connection_.cancelled() &&
                            !connection_.timed_out());
    }

    ActiveRequestGuard(const ActiveRequestGuard&) = delete;
    ActiveRequestGuard& operator=(const ActiveRequestGuard&) = delete;

 private:
    IdleState& idle_;
    int timeout_s_;
    Connection& connection_;
};

struct RuntimeState {
    enum class Step { Loading, Ready, Failed };

    mutable std::mutex mutex;
    Step step = Step::Loading;
    std::string error;
    BackendInfo info;
    long long load_ms = 0;
    std::chrono::steady_clock::time_point ready_time;

    bool is_ready() const {
        std::lock_guard<std::mutex> lock(mutex);
        return step == Step::Ready;
    }

    int64_t max_audio_ms() const {
        std::lock_guard<std::mutex> lock(mutex);
        return step == Step::Ready ? info.max_audio_ms : 0;
    }
};

void process_inference(const Request& request, const Options& options,
                       Backend& backend, const RuntimeState& runtime,
                       int& out_status, std::string& out_body, bool& aborted) {
    aborted = false;
    out_status = 500;
    out_body.clear();
    const auto start = std::chrono::steady_clock::now();
    auto elapsed_ms = [&start]() {
        return std::chrono::duration_cast<std::chrono::milliseconds>(
                   std::chrono::steady_clock::now() - start)
            .count();
    };
    auto fail_bad_request = [&](const std::string& message) {
        out_status = 400;
        out_body = json_error_body(message);
    };

    std::string boundary;
    std::string error;
    if (!parse_multipart_boundary(request.header("content-type"), boundary,
                                  error)) {
        fail_bad_request(error);
        return;
    }
    std::vector<MultipartPart> parts;
    if (!parse_multipart_body(request.body, boundary, parts, error)) {
        fail_bad_request(error);
        return;
    }

    const MultipartPart* file_part = nullptr;
    bool have_language_field = false;
    std::string language_field;
    std::string response_format;
    for (const MultipartPart& part : parts) {
        if (part.name == "file") {
            if (file_part == nullptr) file_part = &part;
        } else if (part.name == "language") {
            have_language_field = true;
            language_field.assign(request.body, part.data_offset,
                                  part.data_size);
        } else if (part.name == "response_format") {
            response_format.assign(request.body, part.data_offset,
                                   part.data_size);
        }
    }
    const std::string format = lower_ascii(trim_ws(response_format));
    if (!format.empty() && format != "json") {
        fail_bad_request("unsupported response_format");
        return;
    }
    if (file_part == nullptr || file_part->data_size == 0) {
        fail_bad_request("missing file field");
        return;
    }

    std::string effective_language = options.language;
    if (have_language_field) {
        const std::string candidate = trim_ws(language_field);
        if (!candidate.empty()) effective_language = candidate;
    }
    if (!valid_language_value(effective_language)) {
        fail_bad_request("invalid language");
        return;
    }

    std::vector<float> samples;
    const uint8_t* wav_bytes =
        reinterpret_cast<const uint8_t*>(request.body.data()) +
        file_part->data_offset;
    if (!parse_wav_16k_mono_pcm16(wav_bytes, file_part->data_size, samples,
                                  error)) {
        fail_bad_request(error);
        return;
    }
    const std::string backend_language =
        effective_language == "auto" ? std::string() : effective_language;

    const int64_t kDefaultSplitThresholdMs = 600000;
    VadConfig vad_config;
    vad_config.sample_rate = 16000;
    vad_config.frame_ms = 20;
    vad_config.rms_threshold = 0.01f;
    vad_config.min_gap_ms = 200;
    vad_config.min_island_ms = 100;
    vad_config.hangover_ms = 100;
    vad_config.split_threshold_ms = kDefaultSplitThresholdMs;
    vad_config.max_chunk_ms = 180000;
    vad_config.split_window_ms = 2000;
    const int64_t model_max_ms = runtime.max_audio_ms();
    if (model_max_ms > 0 && model_max_ms < kDefaultSplitThresholdMs) {
        int64_t clamped = (model_max_ms * 9) / 10;
        if (clamped < 1000) clamped = 1000;
        if (clamped < vad_config.max_chunk_ms) {
            vad_config.max_chunk_ms = static_cast<int>(clamped);
        }
        // A model limit below the normal 10-minute threshold must lower the
        // split threshold as well; otherwise every input up to 10 minutes
        // would bypass VAD and be sent as one chunk exceeding max_chunk_ms.
        vad_config.split_threshold_ms = std::min<int64_t>(
            kDefaultSplitThresholdMs, vad_config.max_chunk_ms);
    }

    const VadResult vad = split_audio(samples, vad_config);
    if (vad.applied) {
        std::string line =
            "pcm2text vad {\"chunks\":" + std::to_string(vad.chunks.size()) +
            ",\"duration_ms\":" + std::to_string(vad.duration_ms) +
            ",\"threshold_ms\":" +
            std::to_string(vad_config.split_threshold_ms) +
            ",\"max_chunk_ms\":" + std::to_string(vad_config.max_chunk_ms) +
            ",\"chunk_ms\":[";
        for (size_t i = 0; i < vad.chunks.size(); ++i) {
            if (i > 0) line += ",";
            line += std::to_string((vad.chunks[i].count * 1000) / 16000);
        }
        line += "]}";
        log_line(line);
    }

    std::string joined;
    std::string partial_notice;
    for (const AudioChunk& chunk : vad.chunks) {
        if (shutdown_flag().load(std::memory_order_relaxed)) {
            aborted = true;
            return;
        }
        if (chunk.count == 0 || chunk.start + chunk.count > samples.size()) {
            continue;
        }
        std::string piece;
        std::string backend_error;
        if (!backend.transcribe(samples.data() + chunk.start, chunk.count,
                                backend_language, piece, backend_error)) {
            if (shutdown_flag().load(std::memory_order_relaxed)) {
                aborted = true;
                return;
            }
            const long long ms = elapsed_ms();
            const std::string reason =
                backend_error.empty() ? "transcription failed" : backend_error;
            log_line("pcm2text inference-error {\"ms\":" + std::to_string(ms) +
                     ",\"reason\":\"" + json_escape(reason) + "\"}");
            out_status = 500;
            out_body = json_error_body(reason);
            return;
        }
        const std::string notice = backend.last_transcription_notice();
        if (!notice.empty() && partial_notice.empty()) {
            partial_notice = notice;
        }
        const std::string trimmed = trim_ws(piece);
        if (!trimmed.empty()) {
            if (!joined.empty()) joined.push_back(' ');
            joined += trimmed;
        }
    }
    if (shutdown_flag().load(std::memory_order_relaxed)) {
        aborted = true;
        return;
    }
    const long long ms = elapsed_ms();
    if (!partial_notice.empty()) {
        log_line("pcm2text inference {\"ms\":" + std::to_string(ms) +
                 ",\"truncated\":true,\"notice\":\"" +
                 json_escape(partial_notice) + "\"}");
        out_status = 200;
        out_body = "{\"text\":\"" + json_escape(joined) +
                   "\",\"truncated\":true,\"notice\":\"" +
                   json_escape(partial_notice) + "\"}";
        return;
    }
    log_line("pcm2text inference {\"ms\":" + std::to_string(ms) + "}");
    out_status = 200;
    out_body = "{\"text\":\"" + json_escape(joined) + "\"}";
}

void handle_connection(Connection& connection, const Options& options,
                       Backend& backend, const RuntimeState& runtime,
                       std::mutex& inference_mutex, IdleState& idle) {
    if (shutdown_flag().load(std::memory_order_relaxed)) return;
    Request request;
    const HeadReadResult head = connection.read_head(request);
    if (head == HeadReadResult::Closed ||
        head == HeadReadResult::Interrupted) {
        return;
    }
    if (head == HeadReadResult::Timeout) {
        connection.send_response(408, json_error_body("request timeout"));
        return;
    }
    if (head == HeadReadResult::TooLarge) {
        connection.send_response(431, json_error_body("request headers too large"));
        return;
    }
    if (head == HeadReadResult::BadRequest) {
        connection.send_response(400, json_error_body("bad request"));
        return;
    }

    // Every request, including /health and unknown paths, must present the
    // token before anything else is decoded or read.
    const std::string token = request.header("x-d3200-token");
    if (token.empty() || !constant_time_equals(token, options.token)) {
        // Never drain an unauthenticated request body: a slow unauthenticated
        // client must not pin the single-threaded server for up to a second.
        connection.send_response(401, "{\"error\":\"unauthorized\"}");
        connection.discard_available();
        return;
    }
    connection.mark_authenticated();
    ActiveRequestGuard active_request(idle, options.idle_timeout_s,
                                      connection);

    std::string path = request.target;
    const size_t query = path.find('?');
    if (query != std::string::npos) path.resize(query);

    if (request.method == "GET" && path == "/health") {
        const bool ready = runtime.is_ready();
        connection.send_response(
            ready ? 200 : 503,
            ready ? "{\"status\":\"ok\"}" : "{\"status\":\"loading model\"}");
        connection.drain_bounded(request);
        return;
    }

    if (path == "/inference" || path == "/v1/audio/transcriptions") {
        if (request.method != "POST") {
            connection.send_response(405, json_error_body("method not allowed"),
                                     "Allow: POST\r\n");
            connection.drain_bounded(request);
            return;
        }
        if (!runtime.is_ready()) {
            connection.send_response(503, json_error_body("loading model"));
            connection.drain_bounded(request);
            return;
        }
        if (expect_100_continue(request)) {
            if (!connection.send_100_continue()) return;
        }
        int body_status = 0;
        std::string body_error;
        if (!connection.read_body(request, body_status, body_error)) {
            if (connection.cancelled()) return;
            connection.send_response(
                body_status != 0 ? body_status : 400,
                json_error_body(body_error.empty() ? "bad request"
                                                   : body_error));
            return;
        }
        if (connection.cancelled() ||
            shutdown_flag().load(std::memory_order_relaxed)) {
            return;
        }
        int status = 500;
        std::string response_body;
        bool aborted = false;
        {
            // Network I/O stays concurrent across connections, while the
            // backend inference itself is serialized because it is not
            // guaranteed to be thread-safe.
            std::lock_guard<std::mutex> lock(inference_mutex);
            process_inference(request, options, backend, runtime, status,
                              response_body, aborted);
        }
        if (aborted) return;
        connection.refresh_idle_deadline(options.idle_timeout_s);
        connection.send_response(status, response_body);
        return;
    }

    if (path == "/health") {
        connection.send_response(405, json_error_body("method not allowed"),
                                 "Allow: GET\r\n");
        connection.drain_bounded(request);
        return;
    }

    connection.send_response(404, json_error_body("not found"));
    connection.drain_bounded(request);
}

}  // namespace

std::atomic<bool>& shutdown_flag() {
    return g_shutdown_requested;
}

void install_signal_handlers() {
    struct sigaction action;
    std::memset(&action, 0, sizeof(action));
    action.sa_handler = &handle_signal;
    sigemptyset(&action.sa_mask);
    action.sa_flags = 0;  // no SA_RESTART: interrupt poll/recv promptly
    ::sigaction(SIGTERM, &action, nullptr);
    ::sigaction(SIGINT, &action, nullptr);

    struct sigaction ignore;
    std::memset(&ignore, 0, sizeof(ignore));
    ignore.sa_handler = SIG_IGN;
    sigemptyset(&ignore.sa_mask);
    ::sigaction(SIGPIPE, &ignore, nullptr);
}

int run_server(const Options& options, std::unique_ptr<Backend> backend) {
    if (options.parent_pid > 0) {
        if (::kill(static_cast<pid_t>(options.parent_pid), 0) != 0 &&
            errno == ESRCH) {
            log_line("pcm2text parent-exit");
            return 0;
        }
    }

    int actual_port = 0;
    std::string listen_error;
    const int listen_fd =
        create_loopback_listener(options.port, actual_port, listen_error);
    if (listen_fd < 0) {
        log_line("pcm2text failed {\"reason\":\"" +
                 json_escape("listener setup failed: " + listen_error) + "\"}");
        return 1;
    }
    log_line("pcm2text listening {\"port\":" + std::to_string(actual_port) + "}");

    std::atomic<bool> watchdog_stop{false};
    std::thread watchdog;
    if (options.parent_pid > 0) {
        const long parent_pid = options.parent_pid;
        watchdog = std::thread([parent_pid, &watchdog_stop]() {
            while (!watchdog_stop.load(std::memory_order_relaxed)) {
                if (::kill(static_cast<pid_t>(parent_pid), 0) != 0 &&
                    errno == ESRCH) {
                    g_parent_gone.store(true, std::memory_order_relaxed);
                    shutdown_flag().store(true, std::memory_order_relaxed);
                    return;
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
            }
        });
    }

    RuntimeState runtime;
    log_line("pcm2text model-loading");
    std::thread loader([&backend, &runtime, actual_port]() {
        const auto load_start = std::chrono::steady_clock::now();
        std::string error;
        const bool ok = backend->load(error);
        const auto load_end = std::chrono::steady_clock::now();
        const long long load_ms =
            std::chrono::duration_cast<std::chrono::milliseconds>(load_end -
                                                                  load_start)
                .count();
        if (ok) {
            const BackendInfo info = backend->info();
            {
                std::lock_guard<std::mutex> lock(runtime.mutex);
                runtime.info = info;
                runtime.load_ms = load_ms;
                runtime.ready_time = load_end;
                runtime.step = RuntimeState::Step::Ready;
            }
            log_line("pcm2text model-loaded {\"ms\":" + std::to_string(load_ms) +
                     ",\"backend\":\"" + json_escape(info.name) +
                     "\",\"version\":\"" + json_escape(info.version) +
                     "\",\"commit\":\"" + json_escape(info.commit) +
                     "\",\"caps_ok\":" + (info.caps_ok ? "true" : "false") +
                     ",\"max_audio_ms\":" + std::to_string(info.max_audio_ms) +
                     "}");
            log_line("pcm2text ready {\"port\":" +
                     std::to_string(actual_port) + "}");
        } else {
            const std::string reason =
                error.empty() ? "model load failed" : error;
            {
                std::lock_guard<std::mutex> lock(runtime.mutex);
                runtime.error = reason;
                runtime.step = RuntimeState::Step::Failed;
            }
            log_line("pcm2text failed {\"reason\":\"" + json_escape(reason) +
                     "\"}");
        }
    });

    int exit_code = 0;
    bool ready_active = false;
    IdleState idle;
    std::mutex inference_mutex;

    // A bounded worker pool keeps unauthenticated or stalled sockets from
    // monopolizing the single accept loop. The backend itself is serialized
    // by inference_mutex above.
    constexpr size_t kWorkerThreads = 16;
    constexpr size_t kMaxQueuedConnections = 64;
    struct ConnectionQueue {
        std::mutex mutex;
        std::condition_variable cv;
        std::deque<int> fds;
        bool stopping = false;
    } queue;
    std::vector<std::thread> workers;
    workers.reserve(kWorkerThreads);
    for (size_t i = 0; i < kWorkerThreads; ++i) {
        workers.emplace_back([&]() {
            for (;;) {
                int client_fd = -1;
                {
                    std::unique_lock<std::mutex> lock(queue.mutex);
                    queue.cv.wait(lock, [&]() {
                        return queue.stopping || !queue.fds.empty();
                    });
                    if (queue.fds.empty()) {
                        if (queue.stopping) return;
                        continue;
                    }
                    client_fd = queue.fds.front();
                    queue.fds.pop_front();
                }
                bool idle_armed = false;
                std::chrono::steady_clock::time_point connection_idle;
                idle.snapshot(idle_armed, connection_idle);
                Connection connection(client_fd, &shutdown_flag(), idle_armed,
                                      connection_idle);
                try {
                    handle_connection(connection, options, *backend, runtime,
                                      inference_mutex, idle);
                } catch (const std::exception&) {
                    // Allocation failure or similar: close this connection;
                    // the process stays alive for the next request.
                }
            }
        });
    }
    auto stop_workers = [&]() {
        {
            std::lock_guard<std::mutex> lock(queue.mutex);
            queue.stopping = true;
            for (int fd : queue.fds) ::close(fd);
            queue.fds.clear();
        }
        queue.cv.notify_all();
        for (std::thread& worker : workers) {
            if (worker.joinable()) worker.join();
        }
        workers.clear();
    };

    // Joins the loader once it finished and arms the idle deadline from the
    // real completion time. Returns non-zero when loading failed.
    auto promote_ready = [&]() -> int {
        if (!loader.joinable()) return 0;
        RuntimeState::Step step;
        std::chrono::steady_clock::time_point ready_time;
        {
            std::lock_guard<std::mutex> lock(runtime.mutex);
            step = runtime.step;
            ready_time = runtime.ready_time;
        }
        if (step == RuntimeState::Step::Loading) return 0;
        loader.join();
        if (step == RuntimeState::Step::Failed) return 1;
        ready_active = true;
        idle.arm(ready_time, options.idle_timeout_s);
        return 0;
    };
    while (true) {
        if (promote_ready() != 0) {
            exit_code = 1;
            shutdown_flag().store(true, std::memory_order_relaxed);
            break;
        }
        if (g_parent_gone.load(std::memory_order_relaxed)) {
            log_line("pcm2text parent-exit");
            if (loader.joinable()) std::_Exit(0);
            exit_code = 0;
            shutdown_flag().store(true, std::memory_order_relaxed);
            break;
        }
        if (g_signal_number.load(std::memory_order_relaxed) != 0) {
            const int signal_number = g_signal_number.load(std::memory_order_relaxed);
            log_line("pcm2text signal-exit {\"signal\":" +
                     std::to_string(signal_number) + "}");
            if (loader.joinable()) std::_Exit(0);
            exit_code = 0;
            shutdown_flag().store(true, std::memory_order_relaxed);
            break;
        }
        if (ready_active && options.idle_timeout_s > 0 &&
            idle.expire_if_idle(options.idle_timeout_s)) {
            log_line("pcm2text idle-exit");
            exit_code = 0;
            break;
        }

        int timeout_ms = 100;
        if (ready_active && options.idle_timeout_s > 0) {
            timeout_ms = idle.poll_timeout_ms(options.idle_timeout_s, timeout_ms);
        }
        struct pollfd descriptor;
        descriptor.fd = listen_fd;
        descriptor.events = POLLIN;
        descriptor.revents = 0;
        const int poll_result = ::poll(&descriptor, 1, timeout_ms);
        if (poll_result <= 0) {
            continue;
        }
        if ((descriptor.revents & POLLIN) == 0) {
            continue;
        }
        // The loader thread logs the ready marker before the main thread
        // reaches the loop top; promote it before accept so a client that
        // connects immediately after ready still gets the armed idle deadline.
        if (promote_ready() != 0) {
            exit_code = 1;
            shutdown_flag().store(true, std::memory_order_relaxed);
            break;
        }
        sockaddr_in peer;
        socklen_t peer_length = sizeof(peer);
        const int client_fd = ::accept(
            listen_fd, reinterpret_cast<sockaddr*>(&peer), &peer_length);
        if (client_fd < 0) {
            continue;
        }
        bool queued = false;
        {
            std::lock_guard<std::mutex> lock(queue.mutex);
            if (!queue.stopping &&
                queue.fds.size() < kMaxQueuedConnections) {
                queue.fds.push_back(client_fd);
                queued = true;
            }
        }
        if (!queued) {
            ::close(client_fd);
            continue;
        }
        queue.cv.notify_one();
    }

    stop_workers();
    if (loader.joinable()) loader.join();
    watchdog_stop.store(true, std::memory_order_relaxed);
    if (watchdog.joinable()) watchdog.join();
    ::close(listen_fd);
    return exit_code;
}

}  // namespace pcm2text
