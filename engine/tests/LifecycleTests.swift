// Offline lifecycle, signal, idle-timeout and VAD end-to-end tests for the
// Swift MLX pcm2text helper harness (weight-free FakeBackend).

import Darwin
import Dispatch
import Foundation

private func spawnParentSleep() throws -> Process {
    let parent = Process()
    parent.executableURL = URL(fileURLWithPath: "/bin/sleep")
    parent.arguments = ["120"]
    try parent.run()
    return parent
}

private func killAndWait(_ parent: Process) {
    if parent.isRunning {
        _ = Darwin.kill(parent.processIdentifier, SIGKILL)
    }
    parent.waitUntilExit()
}

private func deadParentPID() throws -> pid_t {
    let dead = Process()
    dead.executableURL = URL(fileURLWithPath: "/bin/sh")
    dead.arguments = ["-c", "exit 0"]
    try dead.run()
    dead.waitUntilExit()
    return dead.processIdentifier
}

private func signalPayload(_ line: String) throws -> Int {
    let payload = try jsonObject(String(line.dropFirst("pcm2text signal-exit ".count)))
    guard let signal = jsonInt(payload["signal"]) else {
        throw TestError.failed("signal-exit payload missing signal: \(line)")
    }
    return signal
}

func testParentPidLifecycle() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("parent-model")
    let token = defaultTestToken

    do {
        let deadPID = try deadParentPID()
        let result = try runCLI(
            arguments: [
                "--token-stdin",
                "--model", model.path,
                "--port", "0",
                "--idle-timeout", "0",
                "--parent-pid", "\(deadPID)",
            ],
            stdin: token + "\n",
            timeout: 5
        )
        CHECK_EQUAL(result.status, 0, "dead parent at startup exit code")
        CHECK(result.stdout.isEmpty, "dead parent stdout empty")
        let lines = result.stderrLines
        CHECK_CONTAINS(result.stderrText, "pcm2text starting", "dead parent logged starting")
        CHECK(lines.contains("pcm2text parent-exit"), "dead parent logged parent-exit")
        CHECK(!result.stderrText.contains("pcm2text listening"), "dead parent never listens")
        CHECK(!result.stderrText.contains("pcm2text model-loading"), "dead parent never loads")
        CHECK(!result.stderrText.contains("pcm2text ready"), "dead parent never ready")
        CHECK(!result.stderrText.contains("pcm2text failed"), "dead parent not a failure")
        CHECK_NOT_CONTAINS(result.stderrText, token, "dead parent token not leaked")
        checkCleanStderr(lines, forbidden: [token])
    }

    do {
        let parent = try spawnParentSleep()
        defer { killAndWait(parent) }
        let server = try TestServer(
            model: model,
            token: token,
            arguments: [
                "--host", "127.0.0.1",
                "--language", "en-US",
                "--idle-timeout", "0",
                "--parent-pid", "\(parent.processIdentifier)",
            ]
        )
        try server.start()
        defer { server.stop() }
        let port = try server.waitReady()
        CHECK(port > 0 && port != 17890, "valid CLI port is ephemeral and not 17890")
        let health = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
        CHECK_EQUAL(health.status, 200, "parent alive health 200")
        let text = try inferenceText(try postInference(port: port, wav: shortWAV(seconds: 1.0), token: token))
        CHECK_EQUAL(text, "seg1_16000_English", "language en-US maps to English")
        sleepMilliseconds(300)
        CHECK(server.isRunning, "helper stays alive while parent lives")
        let linesBefore = server.snapshotLines()
        CHECK(linesBefore.first == "pcm2text starting", "valid CLI first marker")
        checkCleanStderr(linesBefore, forbidden: [token])

        killAndWait(parent)
        let started = Date()
        let status = try server.waitForExit(timeout: 4.0)
        let elapsed = Date().timeIntervalSince(started)
        CHECK_EQUAL(status, 0, "parent death exit code")
        CHECK(elapsed < 2.0, "parent death exit is prompt (\(elapsed)s)")
        let lines = server.snapshotLines()
        CHECK(lines.contains("pcm2text parent-exit"), "parent death logged parent-exit")
        CHECK(!lines.contains("pcm2text idle-exit"), "parent death not idle-exit")
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text failed ") }), "parent death not failed")
        checkCleanStderr(lines, forbidden: [token])
        CHECK(server.stdoutData().isEmpty, "parent death stdout empty")
    }

    do {
        let parent = try spawnParentSleep()
        defer { killAndWait(parent) }
        let server = try TestServer(
            model: model,
            token: token,
            arguments: [
                "--idle-timeout", "0",
                "--parent-pid", "\(parent.processIdentifier)",
            ],
            environment: ["PCM2TEXT_TEST_LOAD_DELAY_MS": "3000"]
        )
        try server.start()
        defer { server.stop() }
        _ = try server.waitForListening(timeout: 5)
        CHECK(server.waitForLinePrefix("pcm2text model-loading", timeout: 2) != nil, "loading marker before parent death")
        CHECK(!server.snapshotLines().contains(where: { $0.hasPrefix("pcm2text ready ") }), "not ready while parent dies")

        killAndWait(parent)
        let started = Date()
        let status = try server.waitForExit(timeout: 2.0)
        let elapsed = Date().timeIntervalSince(started)
        CHECK_EQUAL(status, 0, "parent death while loading exit code")
        CHECK(elapsed < 2.0, "parent death while loading is prompt (\(elapsed)s)")
        let lines = server.snapshotLines()
        CHECK(lines.contains("pcm2text parent-exit"), "loading parent-exit marker")
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text ready ") }), "no ready during loading parent death")
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text signal-exit ") }), "no signal-exit on parent death")
        checkCleanStderr(lines, forbidden: [token])
        CHECK(server.stdoutData().isEmpty, "loading parent death stdout empty")
    }
}

func testSignalExit() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("signal-model")
    let token = defaultTestToken

    for (signalName, signalNumber) in [("SIGTERM", SIGTERM), ("SIGINT", SIGINT)] {
        let server = try TestServer(model: model, token: token, arguments: ["--idle-timeout", "0"])
        try server.start()
        defer { server.stop() }
        let port = try server.waitReady()
        let health = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
        CHECK_EQUAL(health.status, 200, "\(signalName) server ready")
        server.sendSignal(signalNumber)
        let status = try server.waitForExit(timeout: 3.0)
        CHECK_EQUAL(status, 0, "\(signalName) exit code")
        let lines = server.snapshotLines()
        guard let line = lines.first(where: { $0.hasPrefix("pcm2text signal-exit ") }) else {
            CHECK(false, "\(signalName) missing signal-exit marker")
            continue
        }
        do {
            let logged = try signalPayload(line)
            CHECK_EQUAL(logged, Int(signalNumber), "\(signalName) signal number")
        } catch {
            CHECK(false, "\(signalName) signal payload: \(error)")
        }
        CHECK(!lines.contains("pcm2text idle-exit"), "\(signalName) not idle-exit")
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text failed ") }), "\(signalName) not failed")
        checkCleanStderr(lines, forbidden: [token])
        CHECK(server.stdoutData().isEmpty, "\(signalName) stdout empty")
    }

    do {
        let server = try TestServer(
            model: model,
            token: token,
            arguments: ["--idle-timeout", "0"],
            environment: ["PCM2TEXT_TEST_LOAD_DELAY_MS": "3000"]
        )
        try server.start()
        defer { server.stop() }
        _ = try server.waitForListening(timeout: 5)
        CHECK(server.waitForLinePrefix("pcm2text model-loading", timeout: 2) != nil, "loading marker before signal")
        CHECK(!server.snapshotLines().contains(where: { $0.hasPrefix("pcm2text ready ") }), "not ready before signal")
        let started = Date()
        server.sendSignal(SIGTERM)
        let status = try server.waitForExit(timeout: 2.0)
        let elapsed = Date().timeIntervalSince(started)
        CHECK_EQUAL(status, 0, "signal while loading exit code")
        CHECK(elapsed < 2.0, "signal while loading is prompt (\(elapsed)s)")
        let lines = server.snapshotLines()
        guard let line = lines.first(where: { $0.hasPrefix("pcm2text signal-exit ") }) else {
            CHECK(false, "loading signal-exit marker missing")
            return
        }
        do {
            let logged = try signalPayload(line)
            CHECK_EQUAL(logged, Int(SIGTERM), "loading signal-exit number")
        } catch {
            CHECK(false, "loading signal payload: \(error)")
        }
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text ready ") }), "loading signal no ready")
        CHECK(!lines.contains("pcm2text idle-exit"), "loading signal no idle-exit")
        checkCleanStderr(lines, forbidden: [token])
        CHECK(server.stdoutData().isEmpty, "loading signal stdout empty")
    }
}

func testIdleTimeoutLifecycle() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("idle-model")
    let token = defaultTestToken

    do {
        let server = try TestServer(model: model, token: token, arguments: ["--idle-timeout", "1"])
        try server.start()
        defer { server.stop() }
        let started = Date()
        _ = try server.waitReady()
        let status = try server.waitForExit(timeout: 5.0)
        let elapsed = Date().timeIntervalSince(started)
        CHECK_EQUAL(status, 0, "idle-exit code")
        CHECK(elapsed >= 0.7, "idle exit not early (\(elapsed)s)")
        CHECK(elapsed < 5.0, "idle exit within timeout (\(elapsed)s)")
        let lines = server.snapshotLines()
        CHECK(lines.contains("pcm2text idle-exit"), "idle-exit marker")
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text failed ") }), "idle exit not failed")
        checkCleanStderr(lines, forbidden: [token])
        CHECK(server.stdoutData().isEmpty, "idle exit stdout empty")
    }

    do {
        let server = try TestServer(model: model, token: token, arguments: ["--idle-timeout", "2"])
        try server.start()
        defer { server.stop() }
        let port = try server.waitReady()
        sleepMilliseconds(700)
        let health = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
        CHECK_EQUAL(health.status, 200, "activity health 200")
        sleepMilliseconds(1000)
        CHECK(server.isRunning, "authenticated activity reset the idle timer")
        let status = try server.waitForExit(timeout: 5.0)
        CHECK_EQUAL(status, 0, "idle-exit after activity code")
        CHECK(server.snapshotLines().contains("pcm2text idle-exit"), "idle-exit after activity marker")
        checkCleanStderr(server.snapshotLines(), forbidden: [token])
        CHECK(server.stdoutData().isEmpty, "idle reset stdout empty")
    }

    do {
        let server = try TestServer(
            model: model,
            token: token,
            arguments: ["--idle-timeout", "1"],
            environment: ["PCM2TEXT_TEST_TRANSCRIBE_DELAY_MS": "1500"]
        )
        try server.start()
        defer { server.stop() }
        let port = try server.waitReady()
        let requestStart = Date()
        let response = try postInference(port: port, wav: shortWAV(seconds: 0.2), token: token, timeout: 10)
        let finished = Date()
        let text = try inferenceText(response, label: "in-flight idle")
        CHECK_EQUAL(text, "seg1_3200_auto", "in-flight transcription result")
        let requestElapsed = finished.timeIntervalSince(requestStart)
        CHECK(requestElapsed >= 1.4, "request crossed the idle timeout (\(requestElapsed)s)")
        CHECK(server.isRunning, "server stays alive while request is in flight")
        CHECK(!server.snapshotLines().contains("pcm2text idle-exit"), "no idle-exit during request")
        let status = try server.waitForExit(timeout: 5.0)
        let exited = Date()
        CHECK_EQUAL(status, 0, "post-request idle exit code")
        let lines = server.snapshotLines()
        CHECK(lines.contains("pcm2text idle-exit"), "post-request idle-exit marker")
        let idleAfter = exited.timeIntervalSince(finished)
        CHECK(idleAfter >= 0.5 && idleAfter <= 3.5, "idle wait after completion (\(idleAfter)s)")
        checkCleanStderr(lines, forbidden: [token, "seg1_"])
        CHECK(server.stdoutData().isEmpty, "in-flight idle stdout empty")
    }

    do {
        let server = try TestServer(model: model, token: token, arguments: ["--idle-timeout", "0"])
        try server.start()
        defer { server.stop() }
        _ = try server.waitReady()
        sleepMilliseconds(1200)
        CHECK(server.isRunning, "idle timeout 0 disables exit")
        CHECK(!server.snapshotLines().contains("pcm2text idle-exit"), "no idle-exit when disabled")
        server.sendSignal(SIGTERM)
        let status = try server.waitForExit(timeout: 4.0)
        CHECK_EQUAL(status, 0, "disabled idle SIGTERM code")
        let lines = server.snapshotLines()
        CHECK(lines.contains(where: { $0.hasPrefix("pcm2text signal-exit ") }), "disabled idle signal-exit")
        CHECK(!lines.contains("pcm2text idle-exit"), "disabled idle never idle-exits")
        checkCleanStderr(lines, forbidden: [token])
    }
}

private final class SlowResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var raw: [UInt8]?
    private var failure: String?

    func setRaw(_ value: [UInt8]) {
        lock.lock()
        raw = value
        lock.unlock()
    }

    func setFailure(_ value: String) {
        lock.lock()
        failure = value
        lock.unlock()
    }

    var hasResult: Bool {
        lock.lock()
        defer { lock.unlock() }
        return raw != nil || failure != nil
    }

    func result() -> Result<[UInt8], TestError> {
        lock.lock()
        defer { lock.unlock() }
        if let raw = raw {
            return .success(raw)
        }
        return .failure(TestError.failed(failure ?? "slow reader failed"))
    }
}

private func startSlowReader(
    socket: RawSocket,
    timeout: Double,
    box: SlowResponseBox
) -> DispatchGroup {
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        defer { group.leave() }
        do {
            let raw = try socket.readToEOF(timeout: timeout)
            box.setRaw(raw)
        } catch {
            box.setFailure("\(error)")
        }
    }
    return group
}

private func dripAndRead(
    socket: RawSocket,
    initial: [UInt8],
    drip: [UInt8],
    intervalMs: Int,
    maxDuration: Double,
    readTimeout: Double
) throws -> (raw: [UInt8], elapsed: Double) {
    let box = SlowResponseBox()
    let group = startSlowReader(socket: socket, timeout: readTimeout, box: box)
    let started = Date()
    try socket.send(initial)
    while !box.hasResult && Date().timeIntervalSince(started) < maxDuration {
        sleepMilliseconds(intervalMs)
        try? socket.send(drip)
    }
    _ = group.wait(timeout: .now() + 2.0)
    let elapsed = Date().timeIntervalSince(started)
    switch box.result() {
    case .success(let raw):
        return (raw, elapsed)
    case .failure(let error):
        throw error
    }
}

private func dripUntilExit(
    server: TestServer,
    socket: RawSocket,
    initial: [UInt8],
    intervalMs: Int,
    maxDuration: Double
) throws -> Double {
    let started = Date()
    try? socket.send(initial)
    while server.isRunning && Date().timeIntervalSince(started) < maxDuration {
        try? socket.send([0x58])
        sleepMilliseconds(intervalMs)
    }
    return Date().timeIntervalSince(started)
}

func testBodyTimeout408() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("body-timeout-model")
    let token = defaultTestToken
    try withServer(model: model, token: token, arguments: ["--idle-timeout", "0"]) { server in
        let port = try server.waitReady()
        let socket = try RawSocket(port: port)
        defer { socket.close() }
        let head = (
            "POST /inference HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "X-D3200-Token: \(token)\r\n" +
            "Content-Type: multipart/form-data; boundary=x\r\n" +
            "Content-Length: 100000\r\n\r\n"
        )
        let result = try dripAndRead(
            socket: socket,
            initial: Array(head.utf8),
            drip: [0x7A],
            intervalMs: 250,
            maxDuration: 14.0,
            readTimeout: 15.0
        )
        let response = try parseHTTPResponse(result.raw)
        CHECK_EQUAL(response.status, 408, "body timeout status")
        CHECK_CONTAINS(String(decoding: response.body, as: UTF8.self), "request body timeout", "body timeout error")
        CHECK(
            result.elapsed >= 9.5 && result.elapsed <= 13.5,
            "body timeout elapsed \(result.elapsed)"
        )
        let health = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
        CHECK_EQUAL(health.status, 200, "healthy after body timeout")
        CHECK_EQUAL(health.body, Array("{\"status\":\"ok\"}".utf8), "health body after body timeout")
        checkCleanStderr(server.snapshotLines(), forbidden: [token])
        CHECK(server.stdoutData().isEmpty, "body timeout stdout empty")
    }
}

func testSlowDripAndStalledConnections() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("stalled-model")
    let token = defaultTestToken

    // A header drip is cut by the request-head total timeout with idle off.
    try withServer(model: model, token: token, arguments: ["--idle-timeout", "0"]) { server in
        let port = try server.waitReady()
        let socket = try RawSocket(port: port)
        defer { socket.close() }
        let result = try dripAndRead(
            socket: socket,
            initial: Array("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n".utf8),
            drip: [0x58],
            intervalMs: 250,
            maxDuration: 8.0,
            readTimeout: 8.0
        )
        let response = try parseHTTPResponse(result.raw)
        CHECK_EQUAL(response.status, 408, "header timeout status")
        CHECK_CONTAINS(String(decoding: response.body, as: UTF8.self), "request timeout", "header timeout body")
        CHECK(result.elapsed >= 0.5 && result.elapsed <= 2.5, "header timeout elapsed \(result.elapsed)")
        let health = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
        CHECK_EQUAL(health.status, 200, "healthy after header timeout")
        CHECK_EQUAL(health.body, Array("{\"status\":\"ok\"}".utf8), "health body after header timeout")
        checkCleanStderr(server.snapshotLines(), forbidden: [token])
    }

    // Slow drips must not bypass --idle-timeout: partial header.
    do {
        let server = try TestServer(model: model, token: token, arguments: ["--idle-timeout", "1"])
        try server.start()
        defer { server.stop() }
        let port = try server.waitReady()
        let socket = try RawSocket(port: port)
        defer { socket.close() }
        let elapsed = try dripUntilExit(
            server: server,
            socket: socket,
            initial: [0x47],
            intervalMs: 200,
            maxDuration: 4.0
        )
        let status = try server.waitForExit(timeout: 1.5)
        CHECK_EQUAL(status, 0, "idle header drip exit code")
        CHECK(elapsed < 2.0, "idle header drip exit time (\(elapsed)s)")
        let lines = server.snapshotLines()
        CHECK(lines.contains("pcm2text idle-exit"), "idle header drip marker")
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text failed ") }), "idle header drip not failed")
        checkCleanStderr(lines, forbidden: [token])
    }

    // Slow drips must not bypass --idle-timeout: authenticated partial body.
    do {
        let server = try TestServer(model: model, token: token, arguments: ["--idle-timeout", "1"])
        try server.start()
        defer { server.stop() }
        let port = try server.waitReady()
        let socket = try RawSocket(port: port)
        defer { socket.close() }
        let head = (
            "POST /inference HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "X-D3200-Token: \(token)\r\n" +
            "Content-Type: multipart/form-data; boundary=x\r\n" +
            "Content-Length: 100000\r\n\r\n"
        )
        let elapsed = try dripUntilExit(
            server: server,
            socket: socket,
            initial: Array(head.utf8) + [0x61],
            intervalMs: 200,
            maxDuration: 4.0
        )
        let status = try server.waitForExit(timeout: 1.5)
        CHECK_EQUAL(status, 0, "idle body drip exit code")
        CHECK(elapsed < 2.0, "idle body drip exit time (\(elapsed)s)")
        let lines = server.snapshotLines()
        CHECK(lines.contains("pcm2text idle-exit"), "idle body drip marker")
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text failed ") }), "idle body drip not failed")
        checkCleanStderr(lines, forbidden: [token])
    }

    // Parent death while the worker is stalled in a partial header or body.
    let body = shortWAV(seconds: 0.2)
    let partialBody = (
        "POST /inference HTTP/1.1\r\n" +
        "Host: 127.0.0.1\r\n" +
        "X-D3200-Token: \(token)\r\n" +
        "Content-Type: multipart/form-data; boundary=x\r\n" +
        "Content-Length: \(body.count)\r\n\r\n"
    )
    let partialHeaderBytes = Array("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n".utf8)
    for (label, payload) in [
        ("parent half-header", partialHeaderBytes),
        ("parent half-body", Array(partialBody.utf8) + Array("partial-body".utf8)),
    ] {
        let parent = try spawnParentSleep()
        defer { killAndWait(parent) }
        let server = try TestServer(
            model: model,
            token: token,
            arguments: [
                "--idle-timeout", "0",
                "--parent-pid", "\(parent.processIdentifier)",
            ]
        )
        try server.start()
        defer { server.stop() }
        let port = try server.waitReady()
        let socket = try RawSocket(port: port)
        defer { socket.close() }
        try socket.send(payload)
        sleepMilliseconds(200)
        CHECK(server.isRunning, "\(label): server alive while stalled")
        killAndWait(parent)
        let started = Date()
        let status = try server.waitForExit(timeout: 2.0)
        let elapsed = Date().timeIntervalSince(started)
        CHECK_EQUAL(status, 0, "\(label): exit code")
        CHECK(elapsed < 2.0, "\(label): exit time (\(elapsed)s)")
        let lines = server.snapshotLines()
        CHECK(lines.contains("pcm2text parent-exit"), "\(label): parent-exit marker")
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text signal-exit ") }), "\(label): no signal-exit")
        CHECK(!lines.contains("pcm2text idle-exit"), "\(label): no idle-exit")
        checkCleanStderr(lines, forbidden: [token])
        CHECK(server.stdoutData().isEmpty, "\(label): stdout empty")
    }

    // SIGTERM while stalled in partial header, authenticated body, or an
    // unauthenticated body whose declared length is large.
    let unauthPartialBody =
        "POST /inference HTTP/1.1\r\n" +
        "Host: 127.0.0.1\r\n" +
        "Content-Type: multipart/form-data; boundary=x\r\n" +
        "Content-Length: \(body.count)\r\n\r\n"
    for (label, payload) in [
        ("sigterm half-header", partialHeaderBytes),
        ("sigterm half-body", Array(partialBody.utf8) + Array("partial-body".utf8)),
        ("sigterm unauth half-body", Array(unauthPartialBody.utf8) + Array("partial-body".utf8)),
    ] {
        let server = try TestServer(model: model, token: token, arguments: ["--idle-timeout", "0"])
        try server.start()
        defer { server.stop() }
        let port = try server.waitReady()
        let socket = try RawSocket(port: port)
        defer { socket.close() }
        try socket.send(payload)
        sleepMilliseconds(200)
        CHECK(server.isRunning, "\(label): server alive before SIGTERM")
        let started = Date()
        server.sendSignal(SIGTERM)
        let status = try server.waitForExit(timeout: 2.0)
        let elapsed = Date().timeIntervalSince(started)
        CHECK_EQUAL(status, 0, "\(label): exit code")
        CHECK(elapsed < 2.0, "\(label): exit time (\(elapsed)s)")
        let lines = server.snapshotLines()
        CHECK(lines.contains(where: { $0.hasPrefix("pcm2text signal-exit ") }), "\(label): signal-exit marker")
        CHECK(!lines.contains("pcm2text parent-exit"), "\(label): no parent-exit")
        CHECK(!lines.contains("pcm2text idle-exit"), "\(label): no idle-exit")
        checkCleanStderr(lines, forbidden: [token])
        CHECK(server.stdoutData().isEmpty, "\(label): stdout empty")
    }

    // Stalled drip + dead parent + idle timeout: parent-exit wins.
    do {
        let parent = try spawnParentSleep()
        defer { killAndWait(parent) }
        let server = try TestServer(
            model: model,
            token: token,
            arguments: [
                "--idle-timeout", "1",
                "--parent-pid", "\(parent.processIdentifier)",
            ]
        )
        try server.start()
        defer { server.stop() }
        let port = try server.waitReady()
        let socket = try RawSocket(port: port)
        defer { socket.close() }
        try socket.send([0x47])
        killAndWait(parent)
        let started = Date()
        while server.isRunning && Date().timeIntervalSince(started) < 3.0 {
            try? socket.send([0x58])
            sleepMilliseconds(200)
        }
        let elapsed = Date().timeIntervalSince(started)
        let status = try server.waitForExit(timeout: 1.5)
        CHECK_EQUAL(status, 0, "parent + idle combo exit code")
        CHECK(elapsed < 2.0, "parent + idle combo exit time (\(elapsed)s)")
        let lines = server.snapshotLines()
        CHECK(lines.contains("pcm2text parent-exit"), "parent + idle combo parent-exit")
        CHECK(!lines.contains("pcm2text idle-exit"), "parent + idle combo no idle-exit")
        checkCleanStderr(lines, forbidden: [token])
    }
}

private func jsonIntArray(_ value: Any?) -> [Int] {
    guard let array = value as? [Any] else { return [] }
    return array.compactMap { jsonInt($0) }
}

private func expectSegmentList(
    _ text: String,
    _ expected: [Segment],
    _ label: String
) {
    guard let segments = parseSegments(text) else {
        CHECK(false, "\(label): unparseable text \(preview(text))")
        return
    }
    CHECK_EQUAL(segments, expected, label)
}

func testVADEndToEnd() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("vad-model", modelType: "qwen3_asr", quantBits: 8)
    let token = defaultTestToken

    try withServer(model: model, token: token, arguments: ["--idle-timeout", "60"]) { server in
        let port = try server.waitReady()
        let total665 = 665 * 16000

        let fiveSecondWAV = buildWAV(pcm: periodicPCM(seconds: 5.0))
        let fiveText = try inferenceText(
            try postInference(
                port: port,
                wav: fiveSecondWAV,
                fields: [("language", "en")],
                token: token,
                timeout: 30
            ),
            label: "5s periodic"
        )
        expectSegmentList(
            fiveText,
            [Segment(index: 1, samples: 80000, language: "English")],
            "5s periodic stays whole"
        )

        var tenMinutesWAV: [UInt8]? = buildWAV(pcm: tonePCM(seconds: 600.0))
        let tenMinutesText = try inferenceText(
            try postInference(port: port, wav: tenMinutesWAV!, token: token, timeout: 60),
            label: "600s tone"
        )
        tenMinutesWAV = nil
        expectSegmentList(
            tenMinutesText,
            [Segment(index: 2, samples: 9600000, language: "auto")],
            "600s tone at threshold stays whole"
        )

        var longWAV: [UInt8]? = buildWAV(pcm: periodicPCM(seconds: 665.0))
        let longText = try inferenceText(
            try postInference(
                port: port,
                wav: longWAV!,
                fields: [("language", "en")],
                token: token,
                timeout: 60
            ),
            label: "665s periodic"
        )
        longWAV = nil
        guard let segs = parseSegments(longText) else {
            CHECK(false, "665s periodic unparseable text: \(preview(longText))")
            return
        }
        let nChunks = segs.count
        CHECK(nChunks >= 4, "665s periodic split into multiple chunks (\(nChunks))")
        CHECK(segs.allSatisfy { $0.language == "English" }, "665s periodic language English")
        CHECK_EQUAL(segs.map { $0.index }, Array(3..<(3 + nChunks)), "665s periodic segment indexes")
        for segment in segs {
            CHECK(segment.samples > 0 && segment.samples <= total665, "665s periodic segment size \(segment.samples)")
        }
        if let first = segs.first {
            let phase = first.samples % 56000
            CHECK(phase >= 32000 && phase < 56000, "665s periodic first cut lands in silence (phase \(phase))")
        }
        let covered = segs.reduce(0) { $0 + $1.samples }
        CHECK(covered < total665, "665s periodic trims edge audio (\(covered))")
        CHECK(covered > total665 * 9 / 10, "665s periodic covers most audio (\(covered))")

        let linesAfterLong = server.snapshotLines()
        let vadLinesAfterLong = linesAfterLong.filter { $0.hasPrefix("pcm2text vad ") }
        CHECK_EQUAL(vadLinesAfterLong.count, 1, "exactly one VAD diagnostic so far")
        if let vadLine = vadLinesAfterLong.first {
            let vad = try jsonObject(String(vadLine.dropFirst("pcm2text vad ".count)))
            CHECK_EQUAL(jsonInt(vad["chunks"]), nChunks, "VAD chunks match segments")
            CHECK_EQUAL(jsonInt(vad["duration_ms"]), 665000, "VAD duration_ms")
            CHECK_EQUAL(jsonInt(vad["threshold_ms"]), 600000, "VAD threshold_ms")
            CHECK_EQUAL(jsonInt(vad["max_chunk_ms"]), 180000, "VAD max_chunk_ms")
            let chunkMs = jsonIntArray(vad["chunk_ms"])
            CHECK_EQUAL(chunkMs.count, nChunks, "VAD chunk_ms count")
            if chunkMs.count == nChunks {
                for index in 0..<nChunks {
                    CHECK(chunkMs[index] > 0 && chunkMs[index] <= 180000, "VAD chunk_ms \(chunkMs[index])")
                    CHECK(chunkMs[index] != 180000, "VAD chunk is not a hard cut")
                    CHECK_EQUAL(chunkMs[index] * 16, segs[index].samples, "VAD chunk_ms matches segment \(index)")
                }
            }
        }

        var silentWAV: [UInt8]? = buildWAV(pcm: silencePCM(seconds: 620.0))
        let silentText = try inferenceText(
            try postInference(port: port, wav: silentWAV!, token: token, timeout: 60),
            label: "620s silence"
        )
        silentWAV = nil
        CHECK_EQUAL(silentText, "", "620s silence produces empty text")
        let vadLinesAfterSilence = server.snapshotLines().filter { $0.hasPrefix("pcm2text vad ") }
        CHECK_EQUAL(vadLinesAfterSilence.count, 2, "silence logs a VAD diagnostic")
        if let vadLine = vadLinesAfterSilence.last {
            let vad = try jsonObject(String(vadLine.dropFirst("pcm2text vad ".count)))
            CHECK_EQUAL(jsonInt(vad["chunks"]), 0, "silence VAD chunks zero")
            let chunkMs = jsonIntArray(vad["chunk_ms"])
            CHECK(chunkMs.isEmpty, "silence VAD chunk_ms empty")
            CHECK_EQUAL(jsonInt(vad["duration_ms"]), 620000, "silence VAD duration_ms")
        }

        let followText = try inferenceText(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 1.0),
                fields: [("language", "en")],
                token: token
            ),
            label: "follow-up"
        )
        expectSegmentList(
            followText,
            [Segment(index: 3 + nChunks, samples: 16000, language: "English")],
            "follow-up after silence"
        )

        let lines = server.snapshotLines()
        let inferenceLines = lines.filter { $0.hasPrefix("pcm2text inference ") }
        CHECK_EQUAL(inferenceLines.count, 5, "inference marker count for VAD server")
        for line in inferenceLines {
            let payload = try jsonObject(String(line.dropFirst("pcm2text inference ".count)))
            CHECK((jsonInt(payload["ms"]) ?? -1) >= 0, "VAD inference ms")
        }
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text failed ") }), "VAD server no failed")
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text inference-error ") }), "VAD server no inference-error")
        CHECK_EQUAL(lines.filter { $0.hasPrefix("pcm2text vad ") }.count, 2, "follow-up below threshold adds no VAD line")
        checkCleanStderr(lines, forbidden: [token, "seg1_", "seg2_", "seg3_"])
        CHECK(server.stdoutData().isEmpty, "VAD server stdout empty")
        CHECK(server.isRunning, "VAD server alive")
    }

    // Continuous 650 s speech still splits below the 180 s hard cap.
    try withServer(model: model, token: token, arguments: ["--idle-timeout", "60"]) { server in
        let port = try server.waitReady()
        let continuousSamples = 650 * 16000
        var continuousWAV: [UInt8]? = buildWAV(pcm: tonePCM(seconds: 650.0))
        let text = try inferenceText(
            try postInference(port: port, wav: continuousWAV!, token: token, timeout: 60),
            label: "650s continuous"
        )
        continuousWAV = nil
        guard let segs = parseSegments(text) else {
            CHECK(false, "650s continuous unparseable text: \(preview(text))")
            return
        }
        let lines = server.snapshotLines()
        let vadLines = lines.filter { $0.hasPrefix("pcm2text vad ") }
        CHECK_EQUAL(vadLines.count, 1, "650s continuous VAD diagnostic")
        guard let vadLine = vadLines.first else { return }
        let vad = try jsonObject(String(vadLine.dropFirst("pcm2text vad ".count)))
        let chunkMs = jsonIntArray(vad["chunk_ms"])
        CHECK(segs.count >= 4, "650s continuous split count \(segs.count)")
        CHECK_EQUAL(jsonInt(vad["chunks"]), segs.count, "650s continuous VAD chunks")
        CHECK_EQUAL(chunkMs.count, segs.count, "650s continuous chunk_ms count")
        CHECK_EQUAL(segs.map { $0.index }, Array(1...segs.count), "650s continuous indexes")
        for index in 0..<min(chunkMs.count, segs.count) {
            CHECK(chunkMs[index] > 0 && chunkMs[index] <= 180000, "650s chunk_ms \(chunkMs[index])")
            CHECK_EQUAL(chunkMs[index] * 16, segs[index].samples, "650s chunk_ms matches segment \(index)")
        }
        CHECK_EQUAL(segs.reduce(0) { $0 + $1.samples }, continuousSamples, "650s continuous total samples")
        CHECK_EQUAL(chunkMs.reduce(0, +) * 16, continuousSamples, "650s continuous chunk_ms total")
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text failed ") }), "650s continuous no failed")
        checkCleanStderr(lines, forbidden: [token, "seg1_"])
        CHECK(server.stdoutData().isEmpty, "650s continuous stdout empty")
    }

    // Model max audio 30 s clamps the VAD threshold to 27 s.
    try withServer(
        model: model,
        token: token,
        arguments: ["--idle-timeout", "60"],
        environment: ["PCM2TEXT_TEST_MAX_AUDIO_MS": "30000"]
    ) { server in
        let port = try server.waitReady()
        var clip45: [UInt8]? = buildWAV(pcm: tonePCM(seconds: 45.0))
        let text = try inferenceText(
            try postInference(port: port, wav: clip45!, token: token, timeout: 30),
            label: "45s clamp"
        )
        clip45 = nil
        guard let segs = parseSegments(text) else {
            CHECK(false, "45s clamp unparseable text: \(preview(text))")
            return
        }
        let nChunks = segs.count
        let lines = server.snapshotLines()
        let vadLines = lines.filter { $0.hasPrefix("pcm2text vad ") }
        CHECK_EQUAL(vadLines.count, 1, "45s clamp VAD diagnostic")
        if let vadLine = vadLines.first {
            let vad = try jsonObject(String(vadLine.dropFirst("pcm2text vad ".count)))
            CHECK_EQUAL(jsonInt(vad["threshold_ms"]), 27000, "clamped threshold_ms")
            CHECK_EQUAL(jsonInt(vad["max_chunk_ms"]), 27000, "clamped max_chunk_ms")
            CHECK_EQUAL(jsonInt(vad["chunks"]), nChunks, "clamped chunks")
            CHECK(nChunks >= 2, "45s clip split into at least two chunks (\(nChunks))")
            let chunkMs = jsonIntArray(vad["chunk_ms"])
            CHECK_EQUAL(chunkMs.count, nChunks, "clamped chunk_ms count")
            if chunkMs.count == nChunks {
                for index in 0..<nChunks {
                    CHECK(chunkMs[index] > 0 && chunkMs[index] <= 27000, "clamped chunk_ms \(chunkMs[index])")
                    CHECK_EQUAL(chunkMs[index] * 16, segs[index].samples, "clamped chunk_ms matches segment \(index)")
                }
            }
        }
        CHECK_EQUAL(segs.reduce(0) { $0 + $1.samples }, 45 * 16000, "45s clamp total samples")
        let before = server.snapshotLines().filter { $0.hasPrefix("pcm2text vad ") }.count
        let shortWav = buildWAV(pcm: tonePCM(seconds: 10.0))
        let shortText = try inferenceText(
            try postInference(port: port, wav: shortWav, token: token, timeout: 30),
            label: "10s clamp"
        )
        expectSegmentList(
            shortText,
            [Segment(index: nChunks + 1, samples: 160000, language: "auto")],
            "10s clip stays whole below 27s threshold"
        )
        let after = server.snapshotLines().filter { $0.hasPrefix("pcm2text vad ") }.count
        CHECK_EQUAL(after, before, "10s clip below threshold logs no VAD line")
        checkCleanStderr(server.snapshotLines(), forbidden: [token, "seg1_"])
        CHECK(server.stdoutData().isEmpty, "clamp stdout empty")
    }
}

func testRuntimeNetworkIsolation() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("isolation-model")
    let token = defaultTestToken
    let deadProxy = "http://127.0.0.1:9"
    try withServer(
        model: model,
        token: token,
        arguments: ["--idle-timeout", "30"],
        environment: [
            "http_proxy": deadProxy,
            "https_proxy": deadProxy,
            "all_proxy": deadProxy,
            "HTTP_PROXY": deadProxy,
            "HTTPS_PROXY": deadProxy,
            "ALL_PROXY": deadProxy,
            "HF_HUB_OFFLINE": "1",
            "HF_ENDPOINT": deadProxy,
        ]
    ) { server in
        let port = try server.waitReady()
        if let lsof = lsofPath() {
            let listing = try runCommand(lsof, ["-nP", "-a", "-p", "\(server.pid)", "-iTCP"])
            CHECK_CONTAINS(listing, "127.0.0.1:\(port)", "lsof shows loopback listener for helper")
            CHECK_NOT_CONTAINS(listing, "->", "helper has no established TCP connections")
            CHECK_NOT_CONTAINS(listing, "0.0.0.0:\(port)", "helper does not listen on all interfaces")
            CHECK_NOT_CONTAINS(listing, "*:\(port)", "helper does not listen on wildcard")
        }
        let health = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
        CHECK_EQUAL(health.status, 200, "proxy env does not break health")
        let text = try inferenceText(
            try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token)
        )
        CHECK_EQUAL(text, "seg1_8000_auto", "proxy env does not break inference")
        if let lsof = lsofPath() {
            let listing = try runCommand(lsof, ["-nP", "-a", "-p", "\(server.pid)", "-iTCP"])
            CHECK_NOT_CONTAINS(listing, "ESTABLISHED", "helper keeps no established connections after request")
            CHECK_NOT_CONTAINS(listing, "->", "helper keeps no outbound sockets after request")
        }
        CHECK(server.isRunning, "helper alive with dead proxy environment")
        checkCleanStderr(server.snapshotLines(), forbidden: [token, "seg1_"])
        CHECK(server.stdoutData().isEmpty, "isolation stdout empty")
    }
}
