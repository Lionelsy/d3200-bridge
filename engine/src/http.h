#pragma once

#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <string>
#include <utility>
#include <vector>

namespace pcm2text {

// Upper bound on an accepted request body. 256 MiB covers very long audio
// (over 80 minutes of 16 kHz mono PCM16) while bounding memory on a loopback
// service that requires a token.
constexpr uint64_t kMaxRequestBodyBytes = 256ull * 1024ull * 1024ull;

struct Request {
    std::string method;
    std::string target;
    std::string version;
    std::vector<std::pair<std::string, std::string>> headers;
    std::string body;

    // Header names are stored lower-cased.
    std::string header(const std::string& lower_name) const;
    bool has_header(const std::string& lower_name) const;
};

enum class HeadReadResult {
    Ok,
    Closed,
    BadRequest,
    TooLarge,
    Timeout,
    Interrupted,
};

// Minimal HTTP/1.1 connection wrapper over a single accepted socket.
//
// All socket waits are bounded and polled in short slices so that a stalled
// or trickling client cannot pin the single-threaded server: waits stop when
// `shutdown` is set (signal or parent watchdog), when the optional idle
// deadline expires (only on reads), and when the per-phase total deadline
// expires.
class Connection {
 public:
    explicit Connection(
        int fd, const std::atomic<bool>* shutdown = nullptr,
        bool has_idle_deadline = false,
        std::chrono::steady_clock::time_point idle_deadline = {});

    ~Connection();
    Connection(const Connection&) = delete;
    Connection& operator=(const Connection&) = delete;

    // Reads and parses the request line and headers. Any bytes past the
    // header terminator stay buffered for read_body().
    HeadReadResult read_head(Request& request);

    // Reads the request body according to Content-Length or chunked framing.
    // On failure fills error_status (HTTP code) and error (short message).
    // error_status is 0 when cancelled() is true (shutdown or idle expiry).
    bool read_body(Request& request, int& error_status, std::string& error);

    bool send_100_continue();
    bool send_response(int status_code, const std::string& body,
                       const std::string& extra_headers = std::string());

    // After sending an early error response, discard a small unread body so
    // the client reads the response instead of hitting a TCP reset.
    void drain_bounded(const Request& request);

    // Discard only bytes already buffered/available without waiting. Used
    // after 401 so a fast client that already sent its body can still read
    // the response while a slow unauthenticated client cannot block us.
    void discard_available();

    // The server marks the connection once X-D3200-Token was accepted.
    void mark_authenticated();
    bool authenticated() const { return authenticated_; }

    // Resets the connection's read/write idle deadline from now. Used when a
    // request starts or finishes inference so a long in-flight request is not
    // cancelled by the idle timeout that was armed before it arrived.
    void refresh_idle_deadline(int timeout_s) {
        if (timeout_s > 0) {
            idle_deadline_ =
                std::chrono::steady_clock::now() + std::chrono::seconds(timeout_s);
        }
    }

    // True when a wait stopped because of shutdown or the idle deadline.
    bool cancelled() const { return cancelled_; }

    // True when a request-head/body/send/drain deadline expired.
    bool timed_out() const { return timed_out_; }

 private:
    enum class IoResult { Ok, Eof, Timeout, Interrupted, Error };
    enum class WaitStatus { Ready, Timeout, Interrupted, Error };

    WaitStatus wait_ready(short events,
                          std::chrono::steady_clock::time_point deadline,
                          bool honor_idle);
    IoResult recv_more(bool& eof,
                       std::chrono::steady_clock::time_point deadline);
    bool read_line(std::string& line, size_t max_line, bool& eof,
                   IoResult& status,
                   std::chrono::steady_clock::time_point deadline);
    bool append_exact(std::string& out, size_t count, bool& eof,
                      IoResult& status,
                      std::chrono::steady_clock::time_point deadline);
    bool send_all(const std::string& data);

    int fd_;
    std::string buffer_;
    const std::atomic<bool>* shutdown_;
    bool has_idle_deadline_;
    std::chrono::steady_clock::time_point idle_deadline_;
    bool authenticated_ = false;
    bool cancelled_ = false;
    bool timed_out_ = false;
};

// Creates a listening TCP socket bound to 127.0.0.1:<port>. Port 0 asks the
// kernel for a free port; the chosen port is written to actual_port.
int create_loopback_listener(int port, int& actual_port, std::string& error);

bool expect_100_continue(const Request& request);
bool constant_time_equals(const std::string& a, const std::string& b);
std::string status_text(int code);

}  // namespace pcm2text
