import Darwin
import Foundation

struct Request {
    var method: String = ""
    var target: String = ""
    var version: String = ""
    var headers: [(String, String)] = []
    var body: [UInt8] = []

    func header(_ lowerName: String) -> String {
        for entry in headers {
            if entry.0 == lowerName {
                return entry.1
            }
        }
        return ""
    }

    func hasHeader(_ lowerName: String) -> Bool {
        for entry in headers {
            if entry.0 == lowerName {
                return true
            }
        }
        return false
    }
}

enum HeadReadResult {
    case ok
    case closed
    case badRequest
    case tooLarge
    case timeout
    case interrupted
}

enum HTTPTimeouts {
    static let pollSliceMs = 100
    static let headTotalMs = 1000
    static let bodyTotalMs = 10000
    static let sendTotalMs = 10000
    static let drainTotalMs = 1000
}

private enum WaitStatus {
    case ready
    case timeout
    case interrupted
    case error
}

private enum IoResult {
    case ok
    case eof
    case timeout
    case interrupted
    case error
}

private func nowNs() -> UInt64 {
    return DispatchTime.now().uptimeNanoseconds
}

private func afterMs(_ milliseconds: Int) -> UInt64 {
    return nowNs() + UInt64(max(0, milliseconds)) * 1_000_000
}

private func trimOWS(_ value: String) -> String {
    let scalars = value.unicodeScalars
    var start = scalars.startIndex
    var end = scalars.endIndex
    while start < end && (scalars[start] == " " || scalars[start] == "\t") {
        start = scalars.index(after: start)
    }
    while end > start {
        let previous = scalars.index(before: end)
        if scalars[previous] == " " || scalars[previous] == "\t" {
            end = previous
        } else {
            break
        }
    }
    return String(scalars[start..<end])
}

private func asciiLowerHTTP(_ value: String) -> String {
    var out = ""
    out.reserveCapacity(value.utf8.count)
    for scalar in value.unicodeScalars {
        let v = scalar.value
        if v >= 0x41 && v <= 0x5A {
            out.unicodeScalars.append(UnicodeScalar(v + 0x20)!)
        } else {
            out.unicodeScalars.append(scalar)
        }
    }
    return out
}

private func isTokenChar(_ byte: UInt8) -> Bool {
    if byte <= 0x20 || byte >= 0x7F {
        return false
    }
    switch byte {
    case 0x28, 0x29, 0x3C, 0x3E, 0x40, 0x2C, 0x3B, 0x3A,
         0x5C, 0x22, 0x2F, 0x5B, 0x5D, 0x3F, 0x3D, 0x7B, 0x7D:
        return false
    default:
        return true
    }
}

private func isSingleValueHeader(_ name: String) -> Bool {
    return name == "content-length" || name == "transfer-encoding"
        || name == "content-type" || name == "x-d3200-token"
        || name == "x-d3200-priority"
        || name == "expect" || name == "host"
}

final class Connection {
    private let fd: Int32
    private var buffer: [UInt8] = []
    private let shutdownCheck: () -> Bool
    private var hasIdleDeadline: Bool
    private var idleDeadlineNs: UInt64
    private(set) var authenticated = false
    private(set) var cancelled = false
    private(set) var timedOut = false
    private var closed = false

    init(
        fd: Int32,
        shutdown: @escaping () -> Bool = { isShutdownRequested() },
        hasIdleDeadline: Bool = false,
        idleDeadlineNs: UInt64 = 0
    ) {
        self.fd = fd
        self.shutdownCheck = shutdown
        self.hasIdleDeadline = hasIdleDeadline
        self.idleDeadlineNs = idleDeadlineNs
        let flags = fcntl(fd, F_GETFD, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
        }
        let statusFlags = fcntl(fd, F_GETFL, 0)
        if statusFlags >= 0 {
            _ = fcntl(fd, F_SETFL, statusFlags | O_NONBLOCK)
        }
        setSocketOption(fd: fd, level: SOL_SOCKET, name: SO_NOSIGPIPE, value: 1)
    }

    deinit {
        close()
    }

    func close() {
        if !closed {
            closed = true
            if fd >= 0 {
                _ = Darwin.close(fd)
            }
        }
    }

    func markAuthenticated() {
        authenticated = true
    }

    func refreshIdleDeadline(timeoutSeconds: Int) {
        if timeoutSeconds > 0 {
            idleDeadlineNs = nowNs() + UInt64(timeoutSeconds) * 1_000_000_000
        }
    }

    private func waitReady(
        events: Int16,
        deadlineNs: UInt64,
        honorIdle: Bool
    ) -> WaitStatus {
        while true {
            if shutdownCheck() {
                cancelled = true
                return .interrupted
            }
            let now = nowNs()
            if honorIdle && hasIdleDeadline && now >= idleDeadlineNs {
                cancelled = true
                return .interrupted
            }
            if now >= deadlineNs {
                timedOut = true
                return .timeout
            }
            var wake = deadlineNs
            if honorIdle && hasIdleDeadline && idleDeadlineNs < wake {
                wake = idleDeadlineNs
            }
            var remainingMs = (wake - now) / 1_000_000
            if remainingMs == 0 {
                remainingMs = 1
            }
            if remainingMs > UInt64(HTTPTimeouts.pollSliceMs) {
                remainingMs = UInt64(HTTPTimeouts.pollSliceMs)
            }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = Darwin.poll(&descriptor, 1, Int32(remainingMs))
            if result < 0 {
                if errno == EINTR {
                    continue
                }
                return .error
            }
            if result == 0 {
                continue
            }
            return .ready
        }
    }

    private func recvMore(deadlineNs: UInt64) -> (IoResult, Bool) {
        var tmp = [UInt8](repeating: 0, count: 65536)
        while true {
            let wait = waitReady(events: Int16(POLLIN), deadlineNs: deadlineNs, honorIdle: true)
            switch wait {
            case .interrupted:
                return (.interrupted, false)
            case .timeout:
                return (.timeout, false)
            case .error:
                return (.error, false)
            case .ready:
                break
            }
            let count = tmp.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.recv(fd, base, raw.count, MSG_DONTWAIT)
            }
            if count > 0 {
                buffer.append(contentsOf: tmp[0..<count])
                return (.ok, false)
            }
            if count == 0 {
                return (.eof, true)
            }
            if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            }
            return (.error, false)
        }
    }

    func readHead(_ request: inout Request) -> HeadReadResult {
        request = Request()
        let deadline = afterMs(HTTPTimeouts.headTotalMs)
        var headerEnd: Int?
        while true {
            if let found = findBytes(buffer, [0x0D, 0x0A, 0x0D, 0x0A], from: 0) {
                headerEnd = found
                break
            }
            if buffer.count > ServerLimits.maxHeaderBytes {
                return .tooLarge
            }
            let (io, eof) = recvMore(deadlineNs: deadline)
            if io == .ok {
                continue
            }
            if io == .interrupted {
                return .interrupted
            }
            if io == .timeout {
                return .timeout
            }
            let _ = eof
            return buffer.isEmpty ? .closed : .badRequest
        }
        guard let headerEnd else {
            return .badRequest
        }
        if headerEnd > ServerLimits.maxHeaderBytes {
            return .tooLarge
        }
        let headBytes = Array(buffer[0..<headerEnd])
        buffer.removeFirst(headerEnd + 4)

        var lineStart = 0
        var firstLine = true
        var gotRequestLine = false
        while lineStart <= headBytes.count {
            let lineEnd = findBytes(headBytes, [0x0D, 0x0A], from: lineStart)
            let slice: ArraySlice<UInt8>
            if let lineEnd {
                slice = headBytes[lineStart..<lineEnd]
            } else {
                slice = headBytes[lineStart..<headBytes.count]
            }
            let line = Array(slice)

            if firstLine {
                firstLine = false
                guard let sp1 = line.firstIndex(of: 0x20), sp1 > 0 else {
                    return .badRequest
                }
                guard let sp2 = line[(sp1 + 1)...].firstIndex(of: 0x20) else {
                    return .badRequest
                }
                if sp2 == sp1 + 1 || sp2 + 1 >= line.count {
                    return .badRequest
                }
                if line[(sp2 + 1)...].contains(0x20) {
                    return .badRequest
                }
                let methodBytes = Array(line[0..<sp1])
                let targetBytes = Array(line[(sp1 + 1)..<sp2])
                let versionBytes = Array(line[(sp2 + 1)...])
                if methodBytes.isEmpty || methodBytes.count > 16 {
                    return .badRequest
                }
                for byte in methodBytes {
                    if byte < 0x41 || byte > 0x5A {
                        return .badRequest
                    }
                }
                if targetBytes.isEmpty || targetBytes.count > 8192 || targetBytes[0] != 0x2F {
                    return .badRequest
                }
                for byte in targetBytes {
                    if byte < 0x21 || byte >= 0x7F {
                        return .badRequest
                    }
                }
                guard let version = String(bytes: versionBytes, encoding: .utf8),
                      version == "HTTP/1.1" || version == "HTTP/1.0"
                else {
                    return .badRequest
                }
                request.method = String(decoding: methodBytes, as: UTF8.self)
                request.target = String(decoding: targetBytes, as: UTF8.self)
                request.version = version
                gotRequestLine = true
            } else {
                if line.isEmpty || line.count > ServerLimits.maxHeaderLineBytes {
                    return .badRequest
                }
                if line[0] == 0x20 || line[0] == 0x09 {
                    return .badRequest
                }
                guard let colon = line.firstIndex(of: 0x3A), colon > 0 else {
                    return .badRequest
                }
                let rawName = line[0..<colon]
                for byte in rawName {
                    if !isTokenChar(byte) {
                        return .badRequest
                    }
                }
                let name = asciiLowerHTTP(String(decoding: rawName, as: UTF8.self))
                var valueStart = colon + 1
                var valueEnd = line.count
                while valueStart < valueEnd && (line[valueStart] == 0x20 || line[valueStart] == 0x09) {
                    valueStart += 1
                }
                while valueEnd > valueStart && (line[valueEnd - 1] == 0x20 || line[valueEnd - 1] == 0x09) {
                    valueEnd -= 1
                }
                let valueBytes = line[valueStart..<valueEnd]
                for byte in valueBytes {
                    if (byte < 0x20 && byte != 0x09) || byte == 0x7F {
                        return .badRequest
                    }
                }
                if isSingleValueHeader(name) && request.hasHeader(name) {
                    return .badRequest
                }
                if request.headers.count >= ServerLimits.maxHeaders {
                    return .badRequest
                }
                let value = String(decoding: valueBytes, as: UTF8.self)
                request.headers.append((name, value))
            }

            if let lineEnd {
                lineStart = lineEnd + 2
            } else {
                break
            }
        }
        if !gotRequestLine {
            return .badRequest
        }
        return .ok
    }

    private func readLine(
        maxLine: Int,
        deadlineNs: UInt64
    ) -> (ok: Bool, line: String, status: IoResult) {
        while true {
            if let pos = findBytes(buffer, [0x0D, 0x0A], from: 0) {
                if pos > maxLine {
                    return (false, "", .error)
                }
                let line = String(decoding: buffer[0..<pos], as: UTF8.self)
                buffer.removeFirst(pos + 2)
                return (true, line, .ok)
            }
            if buffer.count > maxLine {
                return (false, "", .error)
            }
            let (io, _) = recvMore(deadlineNs: deadlineNs)
            if io != .ok {
                return (false, "", io)
            }
        }
    }

    private func appendExact(
        to out: inout [UInt8],
        count: Int,
        deadlineNs: UInt64
    ) -> (ok: Bool, status: IoResult) {
        var remaining = count
        while remaining > 0 {
            if !buffer.isEmpty {
                let take = min(remaining, buffer.count)
                out.append(contentsOf: buffer[0..<take])
                buffer.removeFirst(take)
                remaining -= take
                continue
            }
            let (io, _) = recvMore(deadlineNs: deadlineNs)
            if io != .ok {
                return (false, io)
            }
        }
        return (true, .ok)
    }

    func readBody(_ request: inout Request) -> (ok: Bool, status: Int, error: String) {
        request.body = []
        let deadline = afterMs(HTTPTimeouts.bodyTotalMs)

        func ioFailure(_ io: IoResult, _ timeoutMessage: String, _ badMessage: String) -> (Bool, Int, String) {
            if io == .interrupted {
                return (false, 0, "")
            }
            if io == .timeout {
                return (false, 408, timeoutMessage)
            }
            return (false, 400, badMessage)
        }

        let hasTE = request.hasHeader("transfer-encoding")
        let hasCL = request.hasHeader("content-length")
        if hasTE && hasCL {
            return (false, 400, "both Content-Length and Transfer-Encoding present")
        }
        if hasTE {
            let te = asciiLowerHTTP(trimOWS(request.header("transfer-encoding")))
            if te != "chunked" {
                return (false, 400, "unsupported Transfer-Encoding")
            }
            var total = 0
            while true {
                let read = readLine(maxLine: 1024, deadlineNs: deadline)
                if !read.ok {
                    return ioFailure(read.status, "request body timeout", "invalid chunked body")
                }
                let line = read.line
                let hex: String
                if let semicolon = line.firstIndex(of: ";") {
                    hex = trimOWS(String(line[..<semicolon]))
                } else {
                    hex = trimOWS(line)
                }
                let hexBytes = Array(hex.utf8)
                if hexBytes.isEmpty || hexBytes.count > 16 {
                    return (false, 400, "invalid chunk size")
                }
                var chunkSize: UInt64 = 0
                for byte in hexBytes {
                    let digit: UInt64
                    if byte >= 0x30 && byte <= 0x39 {
                        digit = UInt64(byte - 0x30)
                    } else if byte >= 0x61 && byte <= 0x66 {
                        digit = UInt64(byte - 0x61 + 10)
                    } else if byte >= 0x41 && byte <= 0x46 {
                        digit = UInt64(byte - 0x41 + 10)
                    } else {
                        return (false, 400, "invalid chunk size")
                    }
                    if chunkSize > (UInt64(ServerLimits.maxRequestBodyBytes) >> 4) {
                        return (false, 413, "request body too large")
                    }
                    chunkSize = (chunkSize << 4) | digit
                }
                if chunkSize == 0 {
                    var trailerBytes = 0
                    while true {
                        let trailerRead = readLine(maxLine: 4096, deadlineNs: deadline)
                        if !trailerRead.ok {
                            return ioFailure(trailerRead.status, "request body timeout", "invalid chunked trailer")
                        }
                        if trailerRead.line.isEmpty {
                            break
                        }
                        trailerBytes += trailerRead.line.utf8.count
                        if trailerBytes > 16384 {
                            return (false, 400, "chunked trailers too large")
                        }
                    }
                    return (true, 0, "")
                }
                if chunkSize > UInt64(ServerLimits.maxRequestBodyBytes - total) {
                    return (false, 413, "request body too large")
                }
                let append = appendExact(to: &request.body, count: Int(chunkSize), deadlineNs: deadline)
                if !append.ok {
                    return ioFailure(append.status, "request body timeout", "truncated chunked body")
                }
                total += Int(chunkSize)
                var crlf: [UInt8] = []
                let terminator = appendExact(to: &crlf, count: 2, deadlineNs: deadline)
                if !terminator.ok {
                    return ioFailure(terminator.status, "request body timeout", "invalid chunk terminator")
                }
                if crlf != [0x0D, 0x0A] {
                    return ioFailure(.error, "request body timeout", "invalid chunk terminator")
                }
            }
        }
        if !hasCL {
            return (true, 0, "")
        }
        let raw = trimOWS(request.header("content-length"))
        if raw.isEmpty || raw.utf8.count > 12 {
            return (false, 400, "invalid Content-Length")
        }
        var length: UInt64 = 0
        for byte in raw.utf8 {
            if byte < 0x30 || byte > 0x39 {
                return (false, 400, "invalid Content-Length")
            }
            length = length * 10 + UInt64(byte - 0x30)
            if length > UInt64(ServerLimits.maxRequestBodyBytes) {
                return (false, 413, "request body too large")
            }
        }
        if length == 0 {
            return (true, 0, "")
        }
        request.body.reserveCapacity(Int(min(length, 8 * 1024 * 1024)))
        if !buffer.isEmpty {
            let take = min(buffer.count, Int(length))
            request.body = Array(buffer[0..<take])
            buffer.removeFirst(take)
        }
        while request.body.count < Int(length) {
            let (io, _) = recvMore(deadlineNs: deadline)
            if io != .ok {
                return ioFailure(io, "request body timeout", "truncated request body")
            }
            let remaining = Int(length) - request.body.count
            let take = min(remaining, buffer.count)
            if take > 0 {
                request.body.append(contentsOf: buffer[0..<take])
                buffer.removeFirst(take)
            }
        }
        return (true, 0, "")
    }

    private func sendAll(_ bytes: [UInt8]) -> Bool {
        let deadline = afterMs(HTTPTimeouts.sendTotalMs)
        var offset = 0
        while offset < bytes.count {
            let wait = waitReady(events: Int16(POLLOUT), deadlineNs: deadline, honorIdle: true)
            if wait != .ready {
                return false
            }
            let count = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                let pointer = base.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
                return Darwin.send(fd, pointer, bytes.count - offset, MSG_DONTWAIT)
            }
            if count > 0 {
                offset += count
                continue
            }
            if count == 0 {
                return false
            }
            if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            }
            return false
        }
        return true
    }

    func send100Continue() -> Bool {
        return sendAll(Array("HTTP/1.1 100 Continue\r\n\r\n".utf8))
    }

    func sendResponse(
        status: Int,
        body: String,
        extraHeaders: String = ""
    ) -> Bool {
        var head = "HTTP/1.1 \(status) \(statusText(status))\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(body.utf8.count)\r\n"
        head += "Connection: close\r\n"
        head += extraHeaders
        head += "\r\n"
        if !sendAll(Array(head.utf8)) {
            return false
        }
        if !body.isEmpty && !sendAll(Array(body.utf8)) {
            return false
        }
        return true
    }

    func discardAvailable() {
        buffer.removeAll(keepingCapacity: false)
        var tmp = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = tmp.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.recv(fd, base, raw.count, MSG_DONTWAIT)
            }
            if count > 0 {
                continue
            }
            if count < 0 && errno == EINTR {
                continue
            }
            break
        }
    }

    func drainBounded(_ request: Request) {
        if expect100Continue(request) {
            return
        }
        if request.hasHeader("transfer-encoding") {
            return
        }
        if !request.hasHeader("content-length") {
            return
        }
        let raw = trimOWS(request.header("content-length"))
        if raw.isEmpty || raw.utf8.count > 10 {
            return
        }
        var length: UInt64 = 0
        for byte in raw.utf8 {
            if byte < 0x30 || byte > 0x39 {
                return
            }
            length = length * 10 + UInt64(byte - 0x30)
        }
        if length == 0 || length > 4 * 1024 * 1024 {
            return
        }
        let already = buffer.count
        buffer.removeAll(keepingCapacity: false)
        if UInt64(already) >= length {
            return
        }
        var remaining = Int(length) - already
        let deadline = afterMs(HTTPTimeouts.drainTotalMs)
        var tmp = [UInt8](repeating: 0, count: 8192)
        while remaining > 0 {
            let wait = waitReady(events: Int16(POLLIN), deadlineNs: deadline, honorIdle: true)
            if wait != .ready {
                break
            }
            let want = min(tmp.count, remaining)
            let count = tmp.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.recv(fd, base, want, MSG_DONTWAIT)
            }
            if count > 0 {
                remaining -= count
                continue
            }
            if count == 0 {
                break
            }
            if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            }
            break
        }
    }
}

struct ListenerResult {
    let fd: Int32
    let port: UInt16
    let error: String
}

@discardableResult
private func setSocketOption(fd: Int32, level: Int32, name: Int32, value: Int32) -> Int32 {
    var option = value
    return withUnsafePointer(to: &option) { pointer in
        pointer.withMemoryRebound(to: UInt8.self, capacity: MemoryLayout<Int32>.size) { bytes in
            setsockopt(fd, level, name, bytes, socklen_t(MemoryLayout<Int32>.size))
        }
    }
}

func createLoopbackListener(port: UInt16) -> ListenerResult {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    if fd < 0 {
        return ListenerResult(fd: -1, port: 0, error: "socket creation failed: \(String(cString: strerror(errno)))")
    }
    setSocketOption(fd: fd, level: SOL_SOCKET, name: SO_REUSEADDR, value: 1)
    setSocketOption(fd: fd, level: SOL_SOCKET, name: SO_NOSIGPIPE, value: 1)

    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    let parsed = withUnsafeMutablePointer(to: &address.sin_addr) { pointer -> Int32 in
        return "127.0.0.1".withCString { cString in
            inet_pton(AF_INET, cString, pointer)
        }
    }
    if parsed != 1 {
        _ = Darwin.close(fd)
        return ListenerResult(fd: -1, port: 0, error: "invalid loopback address")
    }
    let bindResult = withUnsafePointer(to: &address) { pointer -> Int32 in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
            Darwin.bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    if bindResult != 0 {
        let message = String(cString: strerror(errno))
        _ = Darwin.close(fd)
        return ListenerResult(fd: -1, port: 0, error: "bind failed: \(message)")
    }
    if Darwin.listen(fd, 16) != 0 {
        let message = String(cString: strerror(errno))
        _ = Darwin.close(fd)
        return ListenerResult(fd: -1, port: 0, error: "listen failed: \(message)")
    }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameResult = withUnsafeMutablePointer(to: &address) { pointer -> Int32 in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
            Darwin.getsockname(fd, sockaddrPointer, &length)
        }
    }
    if nameResult != 0 {
        let message = String(cString: strerror(errno))
        _ = Darwin.close(fd)
        return ListenerResult(fd: -1, port: 0, error: "getsockname failed: \(message)")
    }
    return ListenerResult(fd: fd, port: UInt16(bigEndian: address.sin_port), error: "")
}

func expect100Continue(_ request: Request) -> Bool {
    if request.version != "HTTP/1.1" {
        return false
    }
    if !request.hasHeader("expect") {
        return false
    }
    return asciiLowerHTTP(trimOWS(request.header("expect"))) == "100-continue"
}

@inline(never)
func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let aBytes = Array(a.utf8)
    let bBytes = Array(b.utf8)
    var diff: UInt8 = aBytes.count == bBytes.count ? 0 : 1
    let count = max(aBytes.count, bBytes.count)
    for index in 0..<count {
        let ca: UInt8 = index < aBytes.count ? aBytes[index] : 0
        let cb: UInt8 = index < bBytes.count ? bBytes[index] : 0
        diff |= ca ^ cb
    }
    return diff == 0
}

func statusText(_ code: Int) -> String {
    switch code {
    case 200:
        return "OK"
    case 400:
        return "Bad Request"
    case 401:
        return "Unauthorized"
    case 404:
        return "Not Found"
    case 405:
        return "Method Not Allowed"
    case 408:
        return "Request Timeout"
    case 411:
        return "Length Required"
    case 413:
        return "Payload Too Large"
    case 431:
        return "Request Header Fields Too Large"
    case 500:
        return "Internal Server Error"
    case 503:
        return "Service Unavailable"
    default:
        return "Error"
    }
}
