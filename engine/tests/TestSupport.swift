// Offline test support for the Swift MLX pcm2text helper.
//
// Everything here is test-only: raw loopback HTTP clients, deterministic WAV
// and multipart builders, a weight-free fake backend that implements the
// production TranscriptionBackend seam, and helpers to spawn the compiled
// test harness as a standalone helper process. No test reads model weights,
// talks to external hosts, or binds anything except 127.0.0.1:0.

import Darwin
import Foundation

// MARK: - Test errors and assertions

enum TestError: Error, CustomStringConvertible {
    case failed(String)
    case timeout(String)

    var description: String {
        switch self {
        case .failed(let message):
            return message
        case .timeout(let message):
            return message
        }
    }
}

final class TestReporter: @unchecked Sendable {
    static let shared = TestReporter()

    private let lock = NSLock()
    private var currentName = ""
    private var currentChecks = 0
    private var currentFailures: [String] = []
    private var totalPassed = 0
    private var totalFailed = 0
    private var totalChecks = 0

    func begin(_ name: String) {
        lock.lock()
        currentName = name
        currentChecks = 0
        currentFailures = []
        lock.unlock()
    }

    func check(
        _ condition: Bool,
        _ label: String,
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        lock.lock()
        currentChecks += 1
        if !condition {
            currentFailures.append("\(label) (\(file):\(line))")
        }
        lock.unlock()
    }

    func end() -> Bool {
        lock.lock()
        let name = currentName
        let checks = currentChecks
        let failures = currentFailures
        currentFailures = []
        totalChecks += checks
        if failures.isEmpty {
            totalPassed += 1
        } else {
            totalFailed += 1
        }
        lock.unlock()
        if failures.isEmpty {
            print("PASS  \(name) (\(checks) checks)")
        } else {
            print("FAIL  \(name) (\(checks) checks, \(failures.count) failure(s))")
            for failure in failures.prefix(20) {
                print("      - \(failure)")
            }
            if failures.count > 20 {
                print("      - ... \(failures.count - 20) more")
            }
        }
        fflush(stdout)
        return failures.isEmpty
    }

    func summary() -> (passed: Int, failed: Int, checks: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (totalPassed, totalFailed, totalChecks)
    }
}

func CHECK(
    _ condition: @autoclosure () -> Bool,
    _ label: String,
    file: StaticString = #fileID,
    line: UInt = #line
) {
    TestReporter.shared.check(condition(), label, file: file, line: line)
}

func CHECK_EQUAL<T: Equatable>(
    _ actual: T,
    _ expected: T,
    _ label: String,
    file: StaticString = #fileID,
    line: UInt = #line
) {
    if actual != expected {
        TestReporter.shared.check(
            false,
            "\(label): got \(String(describing: actual)), expected \(String(describing: expected))",
            file: file,
            line: line
        )
    } else {
        TestReporter.shared.check(true, label, file: file, line: line)
    }
}

func CHECK_CONTAINS(
    _ haystack: String,
    _ needle: String,
    _ label: String,
    file: StaticString = #fileID,
    line: UInt = #line
) {
    TestReporter.shared.check(
        haystack.contains(needle),
        "\(label): missing '\(needle)' in \(preview(haystack))",
        file: file,
        line: line
    )
}

func CHECK_NOT_CONTAINS(
    _ haystack: String,
    _ needle: String,
    _ label: String,
    file: StaticString = #fileID,
    line: UInt = #line
) {
    TestReporter.shared.check(
        !haystack.contains(needle),
        "\(label): unexpectedly found '\(needle)' in \(preview(haystack))",
        file: file,
        line: line
    )
}

func preview(_ value: String, limit: Int = 300) -> String {
    if value.count <= limit {
        return String(reflecting: value)
    }
    return String(reflecting: String(value.prefix(limit)) + "...")
}

func preview(_ bytes: [UInt8], limit: Int = 300) -> String {
    return preview(String(decoding: bytes.prefix(limit), as: UTF8.self))
}

// MARK: - Temporary workspace and model directories

final class TestWorkspace {
    let root: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
        let name = "pcm2text-swift-tests-\(getpid())-\(UUID().uuidString)"
        let url = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        root = url
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func directory(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func model(
        _ name: String = "model",
        modelType: String = "qwen3_asr",
        quantBits: Int? = nil,
        quantKey: String = "quantization_config",
        extraFiles: [String: Data] = [:]
    ) throws -> URL {
        let dir = try directory(name)
        var config: [String: Any] = ["model_type": modelType]
        if let quantBits = quantBits {
            config[quantKey] = ["bits": quantBits]
        }
        let data = try JSONSerialization.data(withJSONObject: config, options: [])
        try data.write(to: dir.appendingPathComponent("config.json"))
        for (relative, contents) in extraFiles {
            let url = dir.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try contents.write(to: url)
        }
        return dir
    }

    func emptyDirectory(_ name: String) throws -> URL {
        return try directory(name)
    }

    func write(_ name: String, data: Data) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url)
        return url
    }
}

func readFile(_ url: URL) throws -> Data {
    return try Data(contentsOf: url)
}

// MARK: - Fake backend (production TranscriptionBackend seam)

func testEnv(_ key: String) -> String? {
    guard let value = ProcessInfo.processInfo.environment[key], !value.isEmpty else {
        return nil
    }
    return value
}

func testEnvInt(_ key: String) -> Int? {
    guard let raw = testEnv(key) else { return nil }
    return Int(raw)
}

func testEnvFlag(_ key: String) -> Bool {
    guard let raw = testEnv(key) else { return false }
    return raw != "0"
}

func waitForCondition(timeout: Double = 5.0, _ predicate: () -> Bool) -> Bool {
    let deadline = Date().timeIntervalSince1970 + timeout
    while Date().timeIntervalSince1970 < deadline {
        if predicate() {
            return true
        }
        usleep(2_000)
    }
    return predicate()
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ value: Value) {
        lock.lock()
        storage = value
        lock.unlock()
    }
}

func sleepMilliseconds(_ milliseconds: Int) {
    guard milliseconds > 0 else { return }
    var request = timespec(tv_sec: milliseconds / 1000, tv_nsec: (milliseconds % 1000) * 1_000_000)
    var remaining = timespec()
    while nanosleep(&request, &remaining) != 0 && errno == EINTR {
        request = remaining
    }
}

private func emitTestTrace(_ text: String) {
    let line = "pcm2text \(text)\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

final class FakeBackend: TranscriptionBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var infoValue = BackendInfo()
    private var callCount = 0
    private var startCount = 0

    var info: BackendInfo {
        lock.lock()
        defer { lock.unlock() }
        return infoValue
    }

    func load(modelPath: String) throws {
        if let delay = testEnvInt("PCM2TEXT_TEST_LOAD_DELAY_MS") {
            sleepMilliseconds(delay)
        }
        let descriptor: ModelDescriptor
        switch inspectModelDirectory(modelPath) {
        case .success(let value):
            descriptor = value
        case .failure(let error):
            throw error.backendError
        }
        if testEnvFlag("PCM2TEXT_TEST_LOAD_FAIL") {
            let reason = testEnv("PCM2TEXT_TEST_LOAD_FAIL_REASON") ?? "requested load failure"
            throw BackendError.loadFailed(reason)
        }
        let maxAudioMs = Int64(testEnvInt("PCM2TEXT_TEST_MAX_AUDIO_MS") ?? 0)
        lock.lock()
        infoValue = BackendInfo(
            family: descriptor.family.rawValue,
            quant: descriptor.quant,
            source: "mlx",
            contextSupported: descriptor.family.supportsContext,
            maxAudioMs: maxAudioMs
        )
        lock.unlock()
    }

    func warmup() throws {
        if let delay = testEnvInt("PCM2TEXT_TEST_WARMUP_DELAY_MS") {
            sleepMilliseconds(delay)
        }
        if testEnvFlag("PCM2TEXT_TEST_WARMUP_FAIL") {
            throw BackendError.warmupFailed
        }
    }

    func releaseCaches() {
        if testEnvFlag("PCM2TEXT_TEST_TRACE_RELEASE") {
            emitTestTrace("backend-cache-release")
        }
    }

    func transcribe(
        samples: [Float],
        language: String?,
        context: String
    ) throws -> BackendTranscription {
        if testEnvFlag("PCM2TEXT_TEST_TRACE_START") {
            lock.lock()
            startCount += 1
            let start = startCount
            lock.unlock()
            emitTestTrace("backend-start \(start)")
        }
        if let delay = testEnvInt("PCM2TEXT_TEST_TRANSCRIBE_DELAY_MS") {
            sleepMilliseconds(delay)
        }
        if testEnvFlag("PCM2TEXT_TEST_TRANSCRIBE_FAIL") {
            let reason = testEnv("PCM2TEXT_TEST_TRANSCRIBE_FAIL_REASON")
                ?? "requested transcribe failure"
            throw BackendError.transcriptionFailed(reason)
        }
        if samples.isEmpty {
            throw BackendError.transcriptionFailed("empty input")
        }
        lock.lock()
        callCount += 1
        let call = callCount
        lock.unlock()
        let resolvedLanguage = language ?? "auto"
        var text: String
        if let custom = testEnv("PCM2TEXT_TEST_TRANSCRIPT_TEXT") {
            text = custom
        } else {
            text = "seg\(call)_\(samples.count)_\(resolvedLanguage)"
            if !context.isEmpty {
                text += "|ctx=\(context)"
            }
        }
        if let partial = testEnv("PCM2TEXT_TEST_TRANSCRIBE_PARTIAL") {
            let notice = partial == "repetition" ? "output-repetition" : "output-truncated"
            return BackendTranscription(
                text: text.isEmpty ? "partial-before-stop" : text,
                notice: notice
            )
        }
        if let generation = testEnvInt("PCM2TEXT_TEST_TRANSCRIBE_GENERATION_TOKENS") {
            let maxTokens = testEnvInt("PCM2TEXT_TEST_TRANSCRIBE_MAX_TOKENS") ?? 512
            return BackendTranscription(
                text: text,
                notice: truncationNotice(
                    generationTokens: generation,
                    maxTokens: maxTokens,
                    singleChunk: true
                )
            )
        }
        return BackendTranscription(text: text)
    }
}

// MARK: - WAV and multipart builders

func appendU16LE(_ out: inout [UInt8], _ value: Int) {
    let v = UInt16(truncatingIfNeeded: value)
    out.append(UInt8(v & 0xFF))
    out.append(UInt8((v >> 8) & 0xFF))
}

func appendU32LE(_ out: inout [UInt8], _ value: Int) {
    let v = UInt32(truncatingIfNeeded: value)
    out.append(UInt8(v & 0xFF))
    out.append(UInt8((v >> 8) & 0xFF))
    out.append(UInt8((v >> 16) & 0xFF))
    out.append(UInt8((v >> 24) & 0xFF))
}

func appendASCII(_ out: inout [UInt8], _ text: String) {
    out.append(contentsOf: Array(text.utf8))
}

struct WAVOptions {
    var sampleRate: Int = 16000
    var channels: Int = 1
    var bits: Int = 16
    var audioFormat: Int = 1
    var declaredDataSize: Int? = nil
    var extraChunks: [UInt8] = []
    var fmtExtra: [UInt8] = []
    var blockAlign: Int? = nil
}

func buildWAV(pcm: [UInt8], options: WAVOptions = WAVOptions()) -> [UInt8] {
    let blockAlign = options.blockAlign ?? (options.channels * options.bits / 8)
    let byteRate = options.sampleRate * blockAlign
    var fmt: [UInt8] = []
    appendU16LE(&fmt, options.audioFormat)
    appendU16LE(&fmt, options.channels)
    appendU32LE(&fmt, options.sampleRate)
    appendU32LE(&fmt, byteRate)
    appendU16LE(&fmt, blockAlign)
    appendU16LE(&fmt, options.bits)
    fmt.append(contentsOf: options.fmtExtra)

    let dataSize = options.declaredDataSize ?? pcm.count
    var body: [UInt8] = []
    appendASCII(&body, "fmt ")
    appendU32LE(&body, fmt.count)
    body.append(contentsOf: fmt)
    body.append(contentsOf: options.extraChunks)
    appendASCII(&body, "data")
    appendU32LE(&body, dataSize)
    body.append(contentsOf: pcm)

    var out: [UInt8] = []
    appendASCII(&out, "RIFF")
    appendU32LE(&out, 4 + body.count)
    appendASCII(&out, "WAVE")
    out.append(contentsOf: body)
    return out
}

func pcmSampleBytes(_ sample: Int16, count: Int) -> [UInt8] {
    let low = UInt8(UInt16(bitPattern: sample) & 0xFF)
    let high = UInt8((UInt16(bitPattern: sample) >> 8) & 0xFF)
    var out = [UInt8](repeating: 0, count: count * 2)
    var index = 0
    while index < out.count {
        out[index] = low
        out[index + 1] = high
        index += 2
    }
    return out
}

let toneSample: Int16 = 6553

func tonePCM(seconds: Double) -> [UInt8] {
    let count = Int((seconds * 16000.0).rounded())
    return pcmSampleBytes(toneSample, count: count)
}

func silencePCM(seconds: Double) -> [UInt8] {
    let count = Int((seconds * 16000.0).rounded())
    return [UInt8](repeating: 0, count: count * 2)
}

func repeatCycle(_ cycle: [UInt8], totalBytes: Int) -> [UInt8] {
    var out = [UInt8]()
    out.reserveCapacity(totalBytes)
    while out.count + cycle.count <= totalBytes {
        out.append(contentsOf: cycle)
    }
    if out.count < totalBytes {
        out.append(contentsOf: cycle[0..<(totalBytes - out.count)])
    }
    return out
}

func periodicPCM(seconds: Double) -> [UInt8] {
    let cycle = tonePCM(seconds: 2.0) + silencePCM(seconds: 1.5)
    let totalBytes = Int((seconds * 16000.0).rounded()) * 2
    return repeatCycle(cycle, totalBytes: totalBytes)
}

func shortWAV(seconds: Double) -> [UInt8] {
    return buildWAV(pcm: tonePCM(seconds: seconds))
}

let defaultBoundary = "----pcm2text-swift-boundary-8f3a"

struct MultipartPieces {
    var body: [UInt8]
    var contentType: String
}

func buildMultipart(
    wav: [UInt8]? = nil,
    fields: [(String, String)] = [],
    boundary: String = defaultBoundary,
    includeFile: Bool = true,
    filename: String = "chunk.wav",
    partName: String = "file",
    fileContentType: String = "audio/wav",
    includeClosing: Bool = true,
    preamble: [UInt8] = []
) -> MultipartPieces {
    var out: [UInt8] = []
    out.append(contentsOf: preamble)
    if includeFile {
        appendASCII(&out, "--\(boundary)\r\n")
        appendASCII(
            &out,
            "Content-Disposition: form-data; name=\"\(partName)\"; filename=\"\(filename)\"\r\n"
        )
        appendASCII(&out, "Content-Type: \(fileContentType)\r\n\r\n")
        out.append(contentsOf: wav ?? [])
        appendASCII(&out, "\r\n")
    }
    for (name, value) in fields {
        appendASCII(&out, "--\(boundary)\r\n")
        appendASCII(&out, "Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
        appendASCII(&out, value)
        appendASCII(&out, "\r\n")
    }
    if includeClosing {
        appendASCII(&out, "--\(boundary)--\r\n")
    }
    return MultipartPieces(
        body: out,
        contentType: "multipart/form-data; boundary=\(boundary)"
    )
}

// MARK: - Raw loopback HTTP client

struct RawHTTPResponse {
    var status: Int
    var headers: [String: String]
    var body: [UInt8]
    var raw: [UInt8]

    func header(_ name: String) -> String {
        return headers[name.lowercased()] ?? ""
    }
}

func parseHTTPResponse(_ raw: [UInt8], label: String = "response") throws -> RawHTTPResponse {
    guard let split = findBytes(raw, [0x0D, 0x0A, 0x0D, 0x0A], from: 0) else {
        throw TestError.failed("malformed HTTP \(label): no header terminator in \(preview(raw))")
    }
    let headBytes = Array(raw[0..<split])
    let body = Array(raw[(split + 4)...])
    let headText = String(decoding: headBytes, as: UTF8.self)
    let lines = headText.components(separatedBy: "\r\n")
    guard let statusLine = lines.first else {
        throw TestError.failed("empty HTTP \(label)")
    }
    let fields = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
    guard fields.count >= 2, fields[0].hasPrefix("HTTP/1."), let status = Int(fields[1]) else {
        throw TestError.failed("bad HTTP status line \(label): \(statusLine)")
    }
    var headers: [String: String] = [:]
    for line in lines.dropFirst() where !line.isEmpty {
        guard let colon = line.firstIndex(of: ":") else { continue }
        let name = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value = line[line.index(after: colon)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        headers[name] = value
    }
    return RawHTTPResponse(status: status, headers: headers, body: body, raw: raw)
}

func jsonObject(_ bytes: [UInt8]) throws -> [String: Any] {
    let data = Data(bytes)
    guard let value = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
        throw TestError.failed("JSON response is not an object: \(preview(bytes))")
    }
    return value
}

func jsonObject(_ text: String) throws -> [String: Any] {
    return try jsonObject(Array(text.utf8))
}

func jsonString(_ value: Any?) -> String? {
    return value as? String
}

func jsonInt(_ value: Any?) -> Int? {
    if let number = value as? NSNumber {
        return number.intValue
    }
    return value as? Int
}

final class RawSocket: @unchecked Sendable {
    private var fd: Int32 = -1
    private var pending: [UInt8] = []

    init(port: UInt16) throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        if descriptor < 0 {
            throw TestError.failed("socket failed: \(String(cString: strerror(errno)))")
        }
        fd = descriptor
        var one: Int32 = 1
        _ = withUnsafePointer(to: &one) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: MemoryLayout<Int32>.size) { bytes in
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, bytes, socklen_t(MemoryLayout<Int32>.size))
            }
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        let parsed = withUnsafeMutablePointer(to: &address.sin_addr) { pointer -> Int32 in
            return "127.0.0.1".withCString { cString in
                inet_pton(AF_INET, cString, pointer)
            }
        }
        guard parsed == 1 else {
            close()
            throw TestError.failed("invalid loopback address")
        }
        let result = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            let message = String(cString: strerror(errno))
            close()
            throw TestError.failed("connect to 127.0.0.1:\(port) failed: \(message)")
        }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    deinit {
        close()
    }

    func close() {
        if fd >= 0 {
            _ = Darwin.close(fd)
            fd = -1
        }
    }

    func setLingerZero() {
        var lingerOption = linger(l_onoff: 1, l_linger: 0)
        _ = withUnsafePointer(to: &lingerOption) { pointer in
            pointer.withMemoryRebound(to: UInt8.self, capacity: MemoryLayout<linger>.size) { bytes in
                setsockopt(fd, SOL_SOCKET, SO_LINGER, bytes, socklen_t(MemoryLayout<linger>.size))
            }
        }
    }

    private func wait(events: Int16, deadline: UInt64, label: String) throws {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline {
                throw TestError.timeout("timed out \(label)")
            }
            let remaining = deadline - now
            let milliseconds = Int32(max(1, min(50, remaining / 1_000_000)))
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = Darwin.poll(&descriptor, 1, milliseconds)
            if result < 0 {
                if errno == EINTR {
                    continue
                }
                throw TestError.failed("poll failed: \(String(cString: strerror(errno)))")
            }
            if result > 0 {
                return
            }
        }
    }

    func send(_ bytes: [UInt8], timeout: Double = 20.0) throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
        var offset = 0
        while offset < bytes.count {
            try wait(events: Int16(POLLOUT), deadline: deadline, label: "sending")
            let written = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                let pointer = base.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
                return Darwin.send(fd, pointer, bytes.count - offset, 0)
            }
            if written > 0 {
                offset += written
                continue
            }
            if written < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                continue
            }
            throw TestError.failed("send failed: \(String(cString: strerror(errno)))")
        }
    }

    func shutdownWrite() {
        _ = Darwin.shutdown(fd, SHUT_WR)
    }

    private func readMore(deadline: UInt64, timeout: Double) throws -> Int {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            try wait(events: Int16(POLLIN), deadline: deadline, label: "reading")
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.recv(fd, base, raw.count, 0)
            }
            if count > 0 {
                pending.append(contentsOf: buffer[0..<count])
                return count
            }
            if count == 0 {
                return 0
            }
            if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            }
            throw TestError.failed("recv failed: \(String(cString: strerror(errno)))")
        }
    }

    func readUntil(_ delimiter: [UInt8], timeout: Double = 10.0) throws -> [UInt8] {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
        while true {
            if let position = findBytes(pending, delimiter, from: 0) {
                let end = position + delimiter.count
                let result = Array(pending[0..<end])
                pending.removeFirst(end)
                return result
            }
            let count = try readMore(deadline: deadline, timeout: timeout)
            if count == 0 {
                throw TestError.failed("connection closed before delimiter: \(preview(pending))")
            }
        }
    }

    func readToEOF(timeout: Double = 20.0) throws -> [UInt8] {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
        while true {
            let count = try readMore(deadline: deadline, timeout: timeout)
            if count == 0 {
                let result = pending
                pending = []
                return result
            }
        }
    }

    func readFinalResponse(timeout: Double = 20.0) throws -> RawHTTPResponse {
        let raw = try readToEOF(timeout: timeout)
        return try parseHTTPResponse(raw)
    }
}

func rawExchange(
    port: UInt16,
    payload: [UInt8],
    timeout: Double = 10.0,
    halfClose: Bool = true
) throws -> [UInt8] {
    let socket = try RawSocket(port: port)
    defer { socket.close() }
    try socket.send(payload, timeout: timeout)
    if halfClose {
        socket.shutdownWrite()
    }
    return try socket.readToEOF(timeout: timeout)
}

func rawExchangeResponse(
    port: UInt16,
    payload: [UInt8],
    timeout: Double = 10.0,
    halfClose: Bool = true
) throws -> RawHTTPResponse {
    return try parseHTTPResponse(
        try rawExchange(port: port, payload: payload, timeout: timeout, halfClose: halfClose)
    )
}

func authHeaders(_ token: String, _ extra: [(String, String)] = []) -> [(String, String)] {
    return [("X-D3200-Token", token)] + extra
}

func headerValue(_ headers: [(String, String)], _ name: String) -> String? {
    let lower = name.lowercased()
    for (key, value) in headers where key.lowercased() == lower {
        return value
    }
    return nil
}

func httpRequest(
    port: UInt16,
    method: String,
    path: String,
    headers: [(String, String)] = [],
    body: [UInt8] = [],
    timeout: Double = 20.0
) throws -> RawHTTPResponse {
    var head = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
    for (name, value) in headers {
        head += "\(name): \(value)\r\n"
    }
    let hasFraming = headerValue(headers, "Content-Length") != nil
        || headerValue(headers, "Transfer-Encoding") != nil
    if !hasFraming && (method != "GET" || !body.isEmpty) {
        head += "Content-Length: \(body.count)\r\n"
    }
    head += "\r\n"
    var payload = Array(head.utf8)
    payload.append(contentsOf: body)
    return try rawExchangeResponse(port: port, payload: payload, timeout: timeout)
}

func postInference(
    port: UInt16,
    wav: [UInt8] = shortWAV(seconds: 1.0),
    fields: [(String, String)] = [],
    token: String? = nil,
    path: String = "/inference",
    timeout: Double = 30.0,
    extraHeaders: [(String, String)] = []
) throws -> RawHTTPResponse {
    var tokenValue = token
    if tokenValue == nil && headerValue(extraHeaders, "X-D3200-Token") == nil {
        tokenValue = defaultTestToken
    }
    let pieces = buildMultipart(wav: wav, fields: fields)
    var headers: [(String, String)] = []
    if let tokenValue = tokenValue {
        headers.append(("X-D3200-Token", tokenValue))
    }
    headers.append(("Content-Type", pieces.contentType))
    headers.append(contentsOf: extraHeaders)
    return try httpRequest(
        port: port,
        method: "POST",
        path: path,
        headers: headers,
        body: pieces.body,
        timeout: timeout
    )
}

let defaultTestToken = "tok_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")

func inferenceText(
    _ response: RawHTTPResponse,
    label: String = "inference",
    file: StaticString = #fileID,
    line: UInt = #line
) throws -> String {
    CHECK_EQUAL(response.status, 200, "\(label) status", file: file, line: line)
    let payload: [String: Any]
    do {
        payload = try jsonObject(response.body)
    } catch {
        CHECK(false, "\(label) JSON: \(error) body=\(preview(response.body))", file: file, line: line)
        throw error
    }
    guard let text = payload["text"] as? String else {
        CHECK(false, "\(label) missing text field: \(preview(response.body))", file: file, line: line)
        throw TestError.failed("missing text field")
    }
    return text
}

func requireSuccess(_ response: RawHTTPResponse, label: String) throws {
    if response.status != 200 {
        throw TestError.failed("\(label): expected 200, got \(response.status) body=\(preview(response.body))")
    }
}

struct Segment: Equatable {
    var index: Int
    var samples: Int
    var language: String
}

func parseSegments(_ text: String) -> [Segment]? {
    if text.isEmpty {
        return []
    }
    var segments: [Segment] = []
    for piece in text.split(separator: " ", omittingEmptySubsequences: false) {
        let parts = piece.split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].hasPrefix("seg"),
              let index = Int(parts[0].dropFirst(3)),
              let samples = Int(parts[1])
        else {
            return nil
        }
        segments.append(Segment(index: index, samples: samples, language: String(parts[2])))
    }
    return segments
}

func failedReason(_ stderrText: String) throws -> String {
    let lines = stderrText.components(separatedBy: "\n").filter { !$0.isEmpty }
    guard let line = lines.last(where: { $0.hasPrefix("pcm2text failed ") }) else {
        throw TestError.failed("missing failed marker in stderr: \(preview(stderrText))")
    }
    let payload = try jsonObject(String(line.dropFirst("pcm2text failed ".count)))
    guard let reason = payload["reason"] as? String, !reason.isEmpty else {
        throw TestError.failed("empty failure reason: \(preview(line))")
    }
    return reason
}

func checkCleanStderr(
    _ lines: [String],
    forbidden: [String] = [],
    file: StaticString = #fileID,
    line: UInt = #line
) {
    for entry in lines {
        CHECK(
            entry.hasPrefix("pcm2text "),
            "stderr line lacks pcm2text prefix: \(preview(entry))",
            file: file,
            line: line
        )
        CHECK(
            !entry.contains("\r") && !entry.contains("\n"),
            "stderr line has embedded newline: \(preview(entry))",
            file: file,
            line: line
        )
    }
    let joined = lines.joined(separator: "\n")
    for item in forbidden where !item.isEmpty {
        CHECK(
            !joined.contains(item),
            "leaked \(preview(item)) in stderr",
            file: file,
            line: line
        )
    }
}

// MARK: - Child process helpers

func harnessExecutablePath() -> String {
    let raw = CommandLine.arguments[0]
    if raw.hasPrefix("/") {
        return URL(fileURLWithPath: raw).standardizedFileURL.path
    }
    let cwd = FileManager.default.currentDirectoryPath
    return URL(fileURLWithPath: cwd).appendingPathComponent(raw).standardizedFileURL.path
}

func mergedEnvironment(_ overrides: [String: String]) -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    for key in env.keys where key.hasPrefix("PCM2TEXT_TEST_") {
        env.removeValue(forKey: key)
    }
    for (key, value) in overrides {
        env[key] = value
    }
    return env
}

private final class DataPump: NSObject, @unchecked Sendable {
    private let handle: FileHandle
    private let onLine: ((String) -> Void)?
    private let onData: ((Data) -> Void)?
    private let onDone: (() -> Void)?
    private let lock = NSLock()
    private var pending = [UInt8]()
    private var finished = false

    init(
        handle: FileHandle,
        onLine: ((String) -> Void)? = nil,
        onData: ((Data) -> Void)? = nil,
        onDone: (() -> Void)? = nil
    ) {
        self.handle = handle
        self.onLine = onLine
        self.onData = onData
        self.onDone = onDone
    }

    func start() {
        let thread = Thread(target: self, selector: #selector(run), object: nil)
        thread.start()
    }

    func waitUntilDone(timeout: Double = 2.0) {
        let deadline = Date().timeIntervalSince1970 + timeout
        while true {
            lock.lock()
            let done = finished
            lock.unlock()
            if done || Date().timeIntervalSince1970 >= deadline {
                return
            }
            usleep(5_000)
        }
    }

    @objc private func run() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let fd = handle.fileDescriptor
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                let chunk = Array(buffer[0..<count])
                if let onData = onData {
                    onData(Data(chunk))
                }
                if let onLine = onLine {
                    lock.lock()
                    pending.append(contentsOf: chunk)
                    let lines = extractLinesLocked()
                    lock.unlock()
                    for line in lines {
                        onLine(line)
                    }
                }
                continue
            }
            if count < 0 && errno == EINTR {
                continue
            }
            break
        }
        if let onLine = onLine {
            lock.lock()
            var lines = extractLinesLocked()
            if !pending.isEmpty {
                lines.append(String(decoding: pending, as: UTF8.self))
                pending = []
            }
            lock.unlock()
            for line in lines where !line.isEmpty {
                onLine(line)
            }
        }
        lock.lock()
        finished = true
        lock.unlock()
        try? handle.close()
        onDone?()
    }

    private func extractLinesLocked() -> [String] {
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            var lineBytes = Array(pending[0..<newline])
            if let last = lineBytes.last, last == 0x0D {
                lineBytes.removeLast()
            }
            lines.append(String(decoding: lineBytes, as: UTF8.self))
            pending.removeFirst(newline + 1)
        }
        return lines
    }
}

private final class LineStore: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()

    func append(_ data: Data) {
        lock.lock()
        bytes.append(data)
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return bytes
    }
}

final class TestServer: @unchecked Sendable {
    let process = Process()
    let token: String
    private let stderrPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let store = LineStore()
    private var stderrPump: DataPump?
    private var stdoutPump: DataPump?
    private let stdoutBox = DataBox()

    init(
        model: URL,
        token: String = defaultTestToken,
        arguments: [String] = [],
        environment: [String: String] = [:],
        workingDirectory: URL? = nil,
        stdinText: String? = nil,
        executable: String = harnessExecutablePath()
    ) throws {
        self.token = token
        var argv = [
            "serve",
            "--token-stdin",
            "--model", model.path,
            "--port", "0",
            "--idle-timeout", "0",
        ]
        argv.append(contentsOf: arguments)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = argv
        process.environment = mergedEnvironment(environment)
        if let workingDirectory = workingDirectory {
            process.currentDirectoryURL = workingDirectory
        }
        let inputPipe = Pipe()
        let inputData = Data(((stdinText ?? (token + "\n")).utf8))
        if !inputData.isEmpty {
            try? inputPipe.fileHandleForWriting.write(contentsOf: inputData)
        }
        try? inputPipe.fileHandleForWriting.close()
        process.standardInput = inputPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
    }

    func start() throws {
        try process.run()
        let store = self.store
        let stderrPump = DataPump(handle: stderrPipe.fileHandleForReading) { line in
            store.append(line)
        }
        self.stderrPump = stderrPump
        let stdoutBox = self.stdoutBox
        let stdoutPump = DataPump(
            handle: stdoutPipe.fileHandleForReading,
            onData: { data in
                stdoutBox.append(data)
            }
        )
        self.stdoutPump = stdoutPump
        stderrPump.start()
        stdoutPump.start()
    }

    var isRunning: Bool {
        return process.isRunning
    }

    var pid: Int32 {
        return process.processIdentifier
    }

    func snapshotLines() -> [String] {
        return store.snapshot()
    }

    func stdoutData() -> Data {
        return stdoutBox.snapshot()
    }

    func waitForLine(
        timeout: Double = 10.0,
        matching predicate: (String) -> Bool
    ) -> String? {
        let deadline = Date().timeIntervalSince1970 + timeout
        while Date().timeIntervalSince1970 < deadline {
            if let found = snapshotLines().first(where: predicate) {
                return found
            }
            if !process.isRunning {
                usleep(30_000)
                if let found = snapshotLines().first(where: predicate) {
                    return found
                }
                return nil
            }
            usleep(10_000)
        }
        return snapshotLines().first(where: predicate)
    }

    func waitForLinePrefix(_ prefix: String, timeout: Double = 10.0) -> String? {
        return waitForLine(timeout: timeout) { $0.hasPrefix(prefix) }
    }

    func waitForListening(timeout: Double = 10.0) throws -> UInt16 {
        guard let line = waitForLinePrefix("pcm2text listening ", timeout: timeout) else {
            throw TestError.failed("no listening marker; stderr=\(snapshotLines())")
        }
        let payload = try jsonObject(String(line.dropFirst("pcm2text listening ".count)))
        guard let port = jsonInt(payload["port"]), port > 0, port <= 65535 else {
            throw TestError.failed("bad listening payload: \(line)")
        }
        if port == 17890 {
            throw TestError.failed("helper bound the forbidden bridge port 17890")
        }
        return UInt16(port)
    }

    func waitReady(timeout: Double = 10.0) throws -> UInt16 {
        guard let line = waitForLinePrefix("pcm2text ready ", timeout: timeout) else {
            throw TestError.failed(
                "server did not become ready; running=\(process.isRunning) stderr=\(snapshotLines())"
            )
        }
        let payload = try jsonObject(String(line.dropFirst("pcm2text ready ".count)))
        guard let port = jsonInt(payload["port"]), port > 0, port <= 65535 else {
            throw TestError.failed("bad ready payload: \(line)")
        }
        if port == 17890 {
            throw TestError.failed("helper chose the forbidden bridge port 17890")
        }
        return UInt16(port)
    }

    func waitForExit(timeout: Double = 5.0) throws -> Int32 {
        let deadline = Date().timeIntervalSince1970 + timeout
        while process.isRunning {
            if Date().timeIntervalSince1970 >= deadline {
                throw TestError.timeout(
                    "process did not exit within \(timeout)s; stderr=\(snapshotLines())"
                )
            }
            usleep(5_000)
        }
        process.waitUntilExit()
        stderrPump?.waitUntilDone(timeout: 1.0)
        stdoutPump?.waitUntilDone(timeout: 1.0)
        return process.terminationStatus
    }

    func sendSignal(_ signalNumber: Int32) {
        _ = Darwin.kill(process.processIdentifier, signalNumber)
    }

    func stop() {
        if process.isRunning {
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        stderrPump?.waitUntilDone(timeout: 1.0)
        stdoutPump?.waitUntilDone(timeout: 1.0)
    }
}

func withServer<T>(
    model: URL,
    token: String = defaultTestToken,
    arguments: [String] = [],
    environment: [String: String] = [:],
    workingDirectory: URL? = nil,
    body: (TestServer) throws -> T
) throws -> T {
    let server = try TestServer(
        model: model,
        token: token,
        arguments: arguments,
        environment: environment,
        workingDirectory: workingDirectory
    )
    try server.start()
    defer { server.stop() }
    return try body(server)
}

struct CLIResult {
    var status: Int32
    var stdout: [UInt8]
    var stderr: [UInt8]

    var stdoutText: String {
        return String(decoding: stdout, as: UTF8.self)
    }

    var stderrText: String {
        return String(decoding: stderr, as: UTF8.self)
    }

    var stderrLines: [String] {
        return stderrText.components(separatedBy: "\n").filter { !$0.isEmpty }
    }
}

func runCLI(
    arguments: [String],
    stdin: String? = nil,
    environment: [String: String] = [:],
    workingDirectory: URL? = nil,
    timeout: Double = 10.0,
    executable: String = harnessExecutablePath()
) throws -> CLIResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = ["serve"] + arguments
    process.environment = mergedEnvironment(environment)
    if let workingDirectory = workingDirectory {
        process.currentDirectoryURL = workingDirectory
    }
    let inputPipe = Pipe()
    if let stdin = stdin, !stdin.isEmpty {
        try? inputPipe.fileHandleForWriting.write(contentsOf: Data(stdin.utf8))
    }
    try? inputPipe.fileHandleForWriting.close()
    process.standardInput = inputPipe
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    try process.run()
    let deadline = Date().timeIntervalSince1970 + timeout
    while process.isRunning && Date().timeIntervalSince1970 < deadline {
        usleep(5_000)
    }
    if process.isRunning {
        _ = Darwin.kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        throw TestError.timeout("CLI did not exit within \(timeout)s: \(arguments)")
    }
    process.waitUntilExit()
    let out = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
    let err = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
    return CLIResult(
        status: process.terminationStatus,
        stdout: Array(out),
        stderr: Array(err)
    )
}

func findFreePort() throws -> UInt16 {
    let listener = createLoopbackListener(port: 0)
    guard listener.fd >= 0 else {
        throw TestError.failed("could not create a loopback listener: \(listener.error)")
    }
    _ = Darwin.close(listener.fd)
    return listener.port
}

func lsofPath() -> String? {
    for candidate in ["/usr/sbin/lsof", "/usr/bin/lsof"] {
        if FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
    }
    return nil
}

func runCommand(_ path: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()
    try process.run()
    process.waitUntilExit()
    let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

func engineRootPath() -> String {
    if let root = ProcessInfo.processInfo.environment["PCM2TEXT_ENGINE_ROOT"], !root.isEmpty {
        return root
    }
    let cwd = FileManager.default.currentDirectoryPath
    if FileManager.default.fileExists(atPath: cwd + "/Sources/pcm2text") {
        return cwd
    }
    return cwd + "/engine"
}

func readSource(_ relativePath: String) throws -> String {
    let base = engineRootPath()
    let url = URL(fileURLWithPath: base).appendingPathComponent(relativePath)
    let data = try Data(contentsOf: url)
    return String(decoding: data, as: UTF8.self)
}

func sourceFileNames() throws -> [String] {
    let dir = URL(fileURLWithPath: engineRootPath()).appendingPathComponent("Sources/pcm2text")
    let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
    return names.filter { $0.hasSuffix(".swift") }.sorted()
}

func containsRegex(_ pattern: String, in text: String) throws -> Bool {
    let regex = try NSRegularExpression(pattern: pattern, options: [])
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.firstMatch(in: text, options: [], range: range) != nil
}
