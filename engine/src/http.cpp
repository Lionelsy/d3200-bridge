#include "http.h"

#include <algorithm>
#include <arpa/inet.h>
#include <cerrno>
#include <chrono>
#include <cctype>
#include <cstring>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

namespace pcm2text {
namespace {

constexpr size_t kMaxHeaderBytes = 32768;
constexpr size_t kMaxHeaderCount = 128;
constexpr size_t kMaxHeaderLine = 8192;

// Total wall-clock budgets per phase. Socket waits still poll in short slices
// so shutdown, parent loss, idle expiry and EINTR are handled promptly.
constexpr int kPollSliceMs = 100;
constexpr int kHeadTotalTimeoutMs = 1000;
constexpr int kBodyTotalTimeoutMs = 10000;
constexpr int kSendTotalTimeoutMs = 10000;
constexpr int kDrainTotalTimeoutMs = 1000;

using Clock = std::chrono::steady_clock;

Clock::time_point after_ms(int ms) {
    return Clock::now() + std::chrono::milliseconds(ms);
}

std::string trim_ows(const std::string& value) {
    size_t begin = 0;
    size_t end = value.size();
    while (begin < end && (value[begin] == ' ' || value[begin] == '\t')) ++begin;
    while (end > begin && (value[end - 1] == ' ' || value[end - 1] == '\t')) --end;
    return value.substr(begin, end - begin);
}

std::string lower_ascii(std::string value) {
    for (char& c : value) {
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    }
    return value;
}

bool is_token_char(unsigned char c) {
    if (c <= 0x20 || c >= 0x7f) return false;
    switch (c) {
        case '(':
        case ')':
        case '<':
        case '>':
        case '@':
        case ',':
        case ';':
        case ':':
        case '\\':
        case '"':
        case '/':
        case '[':
        case ']':
        case '?':
        case '=':
        case '{':
        case '}':
            return false;
        default:
            return true;
    }
}

bool single_value_header(const std::string& name) {
    return name == "content-length" || name == "transfer-encoding" ||
           name == "content-type" || name == "x-d3200-token" ||
           name == "expect" || name == "host";
}

}  // namespace

std::string Request::header(const std::string& lower_name) const {
    for (const auto& entry : headers) {
        if (entry.first == lower_name) return entry.second;
    }
    return std::string();
}

bool Request::has_header(const std::string& lower_name) const {
    for (const auto& entry : headers) {
        if (entry.first == lower_name) return true;
    }
    return false;
}

Connection::Connection(int fd, const std::atomic<bool>* shutdown,
                       bool has_idle_deadline,
                       std::chrono::steady_clock::time_point idle_deadline)
    : fd_(fd),
      shutdown_(shutdown),
      has_idle_deadline_(has_idle_deadline),
      idle_deadline_(idle_deadline) {
    const int flags = ::fcntl(fd_, F_GETFD, 0);
    if (flags >= 0) ::fcntl(fd_, F_SETFD, flags | FD_CLOEXEC);
    const int status_flags = ::fcntl(fd_, F_GETFL, 0);
    if (status_flags >= 0) {
        ::fcntl(fd_, F_SETFL, status_flags | O_NONBLOCK);
    }
#ifdef SO_NOSIGPIPE
    const int one = 1;
    ::setsockopt(fd_, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
}

Connection::~Connection() {
    if (fd_ >= 0) ::close(fd_);
}

void Connection::mark_authenticated() { authenticated_ = true; }

Connection::WaitStatus Connection::wait_ready(
    short events, std::chrono::steady_clock::time_point deadline,
    bool honor_idle) {
    for (;;) {
        if (shutdown_ != nullptr &&
            shutdown_->load(std::memory_order_relaxed)) {
            cancelled_ = true;
            return WaitStatus::Interrupted;
        }
        const Clock::time_point now = Clock::now();
        if (honor_idle && has_idle_deadline_ && now >= idle_deadline_) {
            cancelled_ = true;
            return WaitStatus::Interrupted;
        }
        if (now >= deadline) {
            timed_out_ = true;
            return WaitStatus::Timeout;
        }
        Clock::time_point wake = deadline;
        if (honor_idle && has_idle_deadline_ && idle_deadline_ < wake) {
            wake = idle_deadline_;
        }
        long long remaining_ms =
            std::chrono::duration_cast<std::chrono::milliseconds>(wake - now)
                .count();
        if (remaining_ms <= 0) remaining_ms = 1;
        if (remaining_ms > kPollSliceMs) remaining_ms = kPollSliceMs;
        struct pollfd descriptor;
        descriptor.fd = fd_;
        descriptor.events = events;
        descriptor.revents = 0;
        const int result =
            ::poll(&descriptor, 1, static_cast<int>(remaining_ms));
        if (result < 0) {
            // EINTR (signal or anything else): re-check flags/deadlines first.
            if (errno == EINTR) continue;
            return WaitStatus::Error;
        }
        if (result == 0) continue;
        // The caller performs a nonblocking recv/send and loops on
        // EINTR/EAGAIN; cancellation/deadlines are re-checked at the top.
        return WaitStatus::Ready;
    }
}

Connection::IoResult Connection::recv_more(
    bool& eof, std::chrono::steady_clock::time_point deadline) {
    eof = false;
    char tmp[65536];
    for (;;) {
        const WaitStatus wait = wait_ready(POLLIN, deadline, true);
        if (wait == WaitStatus::Interrupted) return IoResult::Interrupted;
        if (wait == WaitStatus::Timeout) return IoResult::Timeout;
        if (wait == WaitStatus::Error) return IoResult::Error;
        const ssize_t n = ::recv(fd_, tmp, sizeof(tmp), MSG_DONTWAIT);
        if (n > 0) {
            buffer_.append(tmp, static_cast<size_t>(n));
            return IoResult::Ok;
        }
        if (n == 0) {
            eof = true;
            return IoResult::Eof;
        }
        if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
            continue;
        }
        return IoResult::Error;
    }
}

HeadReadResult Connection::read_head(Request& request) {
    request = Request();
    const Clock::time_point deadline = after_ms(kHeadTotalTimeoutMs);
    size_t header_end = std::string::npos;
    while (true) {
        const size_t found = buffer_.find("\r\n\r\n");
        if (found != std::string::npos) {
            header_end = found;
            break;
        }
        if (buffer_.size() > kMaxHeaderBytes) return HeadReadResult::TooLarge;
        bool eof = false;
        const IoResult io = recv_more(eof, deadline);
        if (io == IoResult::Ok) continue;
        if (io == IoResult::Interrupted) return HeadReadResult::Interrupted;
        if (io == IoResult::Timeout) return HeadReadResult::Timeout;
        return buffer_.empty() ? HeadReadResult::Closed
                               : HeadReadResult::BadRequest;
    }
    if (header_end > kMaxHeaderBytes) return HeadReadResult::TooLarge;
    const std::string head = buffer_.substr(0, header_end);
    buffer_.erase(0, header_end + 4);

    size_t line_start = 0;
    bool first_line = true;
    bool got_request_line = false;
    while (line_start <= head.size()) {
        size_t line_end = head.find("\r\n", line_start);
        const std::string line =
            line_end == std::string::npos
                ? head.substr(line_start)
                : head.substr(line_start, line_end - line_start);
        if (first_line) {
            first_line = false;
            const size_t sp1 = line.find(' ');
            if (sp1 == std::string::npos || sp1 == 0) {
                return HeadReadResult::BadRequest;
            }
            const size_t sp2 = line.find(' ', sp1 + 1);
            if (sp2 == std::string::npos || sp2 == sp1 + 1 ||
                sp2 + 1 >= line.size()) {
                return HeadReadResult::BadRequest;
            }
            if (line.find(' ', sp2 + 1) != std::string::npos) {
                return HeadReadResult::BadRequest;
            }
            request.method = line.substr(0, sp1);
            request.target = line.substr(sp1 + 1, sp2 - sp1 - 1);
            request.version = line.substr(sp2 + 1);
            if (request.method.empty() || request.method.size() > 16) {
                return HeadReadResult::BadRequest;
            }
            for (unsigned char c : request.method) {
                if (c < 'A' || c > 'Z') return HeadReadResult::BadRequest;
            }
            if (request.target.empty() || request.target.size() > 8192 ||
                request.target[0] != '/') {
                return HeadReadResult::BadRequest;
            }
            for (unsigned char c : request.target) {
                if (c < 0x21 || c >= 0x7f) return HeadReadResult::BadRequest;
            }
            if (request.version != "HTTP/1.1" &&
                request.version != "HTTP/1.0") {
                return HeadReadResult::BadRequest;
            }
            got_request_line = true;
        } else {
            if (line.empty() || line.size() > kMaxHeaderLine) {
                return HeadReadResult::BadRequest;
            }
            if (line[0] == ' ' || line[0] == '\t') {
                return HeadReadResult::BadRequest;
            }
            const size_t colon = line.find(':');
            if (colon == std::string::npos || colon == 0) {
                return HeadReadResult::BadRequest;
            }
            const std::string raw_name = line.substr(0, colon);
            for (unsigned char c : raw_name) {
                if (!is_token_char(c)) return HeadReadResult::BadRequest;
            }
            const std::string name = lower_ascii(raw_name);
            const std::string value = trim_ows(line.substr(colon + 1));
            for (unsigned char c : value) {
                if ((c < 0x20 && c != '\t') || c == 0x7f) {
                    return HeadReadResult::BadRequest;
                }
            }
            if (single_value_header(name) && request.has_header(name)) {
                return HeadReadResult::BadRequest;
            }
            if (request.headers.size() >= kMaxHeaderCount) {
                return HeadReadResult::BadRequest;
            }
            request.headers.emplace_back(name, value);
        }
        if (line_end == std::string::npos) break;
        line_start = line_end + 2;
    }
    if (!got_request_line) return HeadReadResult::BadRequest;
    return HeadReadResult::Ok;
}

bool Connection::read_line(std::string& line, size_t max_line, bool& eof,
                           IoResult& status,
                           std::chrono::steady_clock::time_point deadline) {
    line.clear();
    eof = false;
    status = IoResult::Ok;
    while (true) {
        const size_t pos = buffer_.find("\r\n");
        if (pos != std::string::npos) {
            if (pos > max_line) {
                status = IoResult::Error;
                return false;
            }
            line.assign(buffer_, 0, pos);
            buffer_.erase(0, pos + 2);
            return true;
        }
        if (buffer_.size() > max_line) {
            status = IoResult::Error;
            return false;
        }
        const IoResult io = recv_more(eof, deadline);
        if (io != IoResult::Ok) {
            status = io;
            return false;
        }
    }
}

bool Connection::append_exact(std::string& out, size_t count, bool& eof,
                              IoResult& status,
                              std::chrono::steady_clock::time_point deadline) {
    eof = false;
    status = IoResult::Ok;
    size_t remaining = count;
    while (remaining > 0) {
        if (!buffer_.empty()) {
            const size_t take = std::min(remaining, buffer_.size());
            out.append(buffer_, 0, take);
            buffer_.erase(0, take);
            remaining -= take;
            continue;
        }
        const IoResult io = recv_more(eof, deadline);
        if (io != IoResult::Ok) {
            status = io;
            return false;
        }
    }
    return true;
}

bool Connection::read_body(Request& request, int& error_status,
                           std::string& error) {
    error_status = 0;
    error.clear();
    request.body.clear();
    const Clock::time_point deadline = after_ms(kBodyTotalTimeoutMs);
    auto io_failure = [&](IoResult io, const char* timeout_message,
                          const char* bad_message) {
        if (io == IoResult::Interrupted) {
            error_status = 0;
            error.clear();
        } else if (io == IoResult::Timeout) {
            error_status = 408;
            error = timeout_message;
        } else {
            error_status = 400;
            error = bad_message;
        }
        return false;
    };

    const bool has_te = request.has_header("transfer-encoding");
    const bool has_cl = request.has_header("content-length");
    if (has_te && has_cl) {
        error_status = 400;
        error = "both Content-Length and Transfer-Encoding present";
        return false;
    }
    if (has_te) {
        const std::string te =
            lower_ascii(trim_ows(request.header("transfer-encoding")));
        if (te != "chunked") {
            error_status = 400;
            error = "unsupported Transfer-Encoding";
            return false;
        }
        size_t total = 0;
        while (true) {
            std::string line;
            bool eof = false;
            IoResult io = IoResult::Ok;
            if (!read_line(line, 1024, eof, io, deadline)) {
                return io_failure(io, "request body timeout",
                                  "invalid chunked body");
            }
            const size_t semicolon = line.find(';');
            const std::string hex =
                trim_ows(semicolon == std::string::npos
                             ? line
                             : line.substr(0, semicolon));
            if (hex.empty() || hex.size() > 16) {
                error_status = 400;
                error = "invalid chunk size";
                return false;
            }
            size_t chunk_size = 0;
            for (char c : hex) {
                int digit = -1;
                if (c >= '0' && c <= '9') {
                    digit = c - '0';
                } else if (c >= 'a' && c <= 'f') {
                    digit = c - 'a' + 10;
                } else if (c >= 'A' && c <= 'F') {
                    digit = c - 'A' + 10;
                }
                if (digit < 0) {
                    error_status = 400;
                    error = "invalid chunk size";
                    return false;
                }
                if (chunk_size > (kMaxRequestBodyBytes >> 4)) {
                    error_status = 413;
                    error = "request body too large";
                    return false;
                }
                chunk_size = (chunk_size << 4) | static_cast<size_t>(digit);
            }
            if (chunk_size == 0) {
                size_t trailer_bytes = 0;
                while (true) {
                    std::string trailer;
                    if (!read_line(trailer, 4096, eof, io, deadline)) {
                        return io_failure(io, "request body timeout",
                                          "invalid chunked trailer");
                    }
                    if (trailer.empty()) break;
                    trailer_bytes += trailer.size();
                    if (trailer_bytes > 16384) {
                        error_status = 400;
                        error = "chunked trailers too large";
                        return false;
                    }
                }
                return true;
            }
            if (chunk_size > kMaxRequestBodyBytes - total) {
                error_status = 413;
                error = "request body too large";
                return false;
            }
            if (!append_exact(request.body, chunk_size, eof, io, deadline)) {
                return io_failure(io, "request body timeout",
                                  "truncated chunked body");
            }
            total += chunk_size;
            std::string crlf;
            if (!append_exact(crlf, 2, eof, io, deadline)) {
                return io_failure(io, "request body timeout",
                                  "invalid chunk terminator");
            }
            if (crlf != "\r\n") return io_failure(IoResult::Error,
                                                  "request body timeout",
                                                  "invalid chunk terminator");
        }
    }
    if (!has_cl) {
        return true;
    }
    const std::string raw = trim_ows(request.header("content-length"));
    if (raw.empty() || raw.size() > 12) {
        error_status = 400;
        error = "invalid Content-Length";
        return false;
    }
    uint64_t length = 0;
    for (char c : raw) {
        if (c < '0' || c > '9') {
            error_status = 400;
            error = "invalid Content-Length";
            return false;
        }
        length = length * 10 + static_cast<uint64_t>(c - '0');
        if (length > kMaxRequestBodyBytes) {
            error_status = 413;
            error = "request body too large";
            return false;
        }
    }
    if (length == 0) return true;
    request.body.reserve(static_cast<size_t>(
        std::min<uint64_t>(length, 8ull * 1024ull * 1024ull)));
    if (!buffer_.empty()) {
        const size_t take =
            std::min(buffer_.size(), static_cast<size_t>(length));
        request.body.assign(buffer_, 0, take);
        buffer_.erase(0, take);
    }
    while (request.body.size() < length) {
        bool eof = false;
        const IoResult io = recv_more(eof, deadline);
        if (io != IoResult::Ok) {
            return io_failure(io, "request body timeout",
                              "truncated request body");
        }
        const size_t remaining =
            static_cast<size_t>(length) - request.body.size();
        const size_t take = std::min(remaining, buffer_.size());
        if (take > 0) {
            request.body.append(buffer_, 0, take);
            buffer_.erase(0, take);
        }
    }
    return true;
}

bool Connection::send_all(const std::string& data) {
    const Clock::time_point deadline = after_ms(kSendTotalTimeoutMs);
    size_t offset = 0;
    while (offset < data.size()) {
        const WaitStatus wait = wait_ready(POLLOUT, deadline, true);
        if (wait != WaitStatus::Ready) return false;
        const ssize_t n =
            ::send(fd_, data.data() + offset, data.size() - offset,
                   MSG_DONTWAIT);
        if (n > 0) {
            offset += static_cast<size_t>(n);
            continue;
        }
        if (n == 0) return false;
        if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
            continue;
        }
        return false;
    }
    return true;
}

bool Connection::send_100_continue() {
    return send_all("HTTP/1.1 100 Continue\r\n\r\n");
}

bool Connection::send_response(int status_code, const std::string& body,
                               const std::string& extra_headers) {
    std::string head = "HTTP/1.1 " + std::to_string(status_code) + " " +
                       status_text(status_code) + "\r\n";
    head += "Content-Type: application/json\r\n";
    head += "Content-Length: " + std::to_string(body.size()) + "\r\n";
    head += "Connection: close\r\n";
    head += extra_headers;
    head += "\r\n";
    if (!send_all(head)) return false;
    if (!body.empty() && !send_all(body)) return false;
    return true;
}

void Connection::discard_available() {
    buffer_.clear();
    char tmp[8192];
    for (;;) {
        const ssize_t n = ::recv(fd_, tmp, sizeof(tmp), MSG_DONTWAIT);
        if (n > 0) continue;
        if (n < 0 && errno == EINTR) continue;
        break;
    }
}

void Connection::drain_bounded(const Request& request) {
    if (expect_100_continue(request)) return;
    if (request.has_header("transfer-encoding")) return;
    if (!request.has_header("content-length")) return;
    const std::string raw = trim_ows(request.header("content-length"));
    if (raw.empty() || raw.size() > 10) return;
    uint64_t length = 0;
    for (char c : raw) {
        if (c < '0' || c > '9') return;
        length = length * 10 + static_cast<uint64_t>(c - '0');
    }
    if (length == 0 || length > 4ull * 1024ull * 1024ull) return;
    const size_t already = buffer_.size();
    buffer_.clear();
    if (already >= length) return;
    size_t remaining = static_cast<size_t>(length - already);
    const Clock::time_point deadline = after_ms(kDrainTotalTimeoutMs);
    char tmp[8192];
    while (remaining > 0) {
        const WaitStatus wait = wait_ready(POLLIN, deadline, true);
        if (wait != WaitStatus::Ready) break;
        const size_t want = std::min(sizeof(tmp), remaining);
        const ssize_t n = ::recv(fd_, tmp, want, MSG_DONTWAIT);
        if (n > 0) {
            remaining -= static_cast<size_t>(n);
            continue;
        }
        if (n == 0) break;
        if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
            continue;
        }
        break;
    }
}

int create_loopback_listener(int port, int& actual_port, std::string& error) {
    actual_port = 0;
    const int fd = ::socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        error = std::string("socket creation failed: ") + std::strerror(errno);
        return -1;
    }
    const int one = 1;
    ::setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
    ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    sockaddr_in address;
    std::memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_port = htons(static_cast<uint16_t>(port));
    if (::inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) != 1) {
        ::close(fd);
        error = "invalid loopback address";
        return -1;
    }
    if (::bind(fd, reinterpret_cast<sockaddr*>(&address), sizeof(address)) != 0) {
        error = std::string("bind failed: ") + std::strerror(errno);
        ::close(fd);
        return -1;
    }
    if (::listen(fd, 16) != 0) {
        error = std::string("listen failed: ") + std::strerror(errno);
        ::close(fd);
        return -1;
    }
    socklen_t len = sizeof(address);
    if (::getsockname(fd, reinterpret_cast<sockaddr*>(&address), &len) != 0) {
        error = std::string("getsockname failed: ") + std::strerror(errno);
        ::close(fd);
        return -1;
    }
    actual_port = static_cast<int>(ntohs(address.sin_port));
    return fd;
}

bool expect_100_continue(const Request& request) {
    if (request.version != "HTTP/1.1") return false;
    if (!request.has_header("expect")) return false;
    return lower_ascii(trim_ows(request.header("expect"))) == "100-continue";
}

bool constant_time_equals(const std::string& a, const std::string& b) {
    volatile unsigned char diff =
        static_cast<unsigned char>(a.size() != b.size());
    const size_t count = std::max(a.size(), b.size());
    for (size_t i = 0; i < count; ++i) {
        const unsigned char ca =
            i < a.size() ? static_cast<unsigned char>(a[i]) : 0;
        const unsigned char cb =
            i < b.size() ? static_cast<unsigned char>(b[i]) : 0;
        diff = static_cast<unsigned char>(diff | (ca ^ cb));
    }
    return diff == 0;
}

std::string status_text(int code) {
    switch (code) {
        case 200:
            return "OK";
        case 400:
            return "Bad Request";
        case 401:
            return "Unauthorized";
        case 404:
            return "Not Found";
        case 405:
            return "Method Not Allowed";
        case 408:
            return "Request Timeout";
        case 411:
            return "Length Required";
        case 413:
            return "Payload Too Large";
        case 431:
            return "Request Header Fields Too Large";
        case 500:
            return "Internal Server Error";
        case 503:
            return "Service Unavailable";
        default:
            return "Error";
    }
}

}  // namespace pcm2text
