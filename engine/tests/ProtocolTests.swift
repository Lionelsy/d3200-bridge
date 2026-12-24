// Offline protocol, auth and inference tests for the Swift MLX pcm2text helper.
//
// Every server is the compiled test harness running as a child process with
// the weight-free FakeBackend and an ephemeral 127.0.0.1:0 listener.

import Darwin
import Foundation

private func expectUnauthorized(
    _ response: RawHTTPResponse,
    _ label: String,
    forbidden: [String] = []
) {
    CHECK_EQUAL(response.status, 401, "\(label) status")
    CHECK_EQUAL(response.body, Array("{\"error\":\"unauthorized\"}".utf8), "\(label) body")
    CHECK_EQUAL(response.header("content-type"), "application/json", "\(label) content type")
    let bodyText = String(decoding: response.body, as: UTF8.self)
    for item in forbidden where !item.isEmpty {
        CHECK_NOT_CONTAINS(bodyText, item, "\(label) response leak")
    }
}

private func expectJSONError(
    _ response: RawHTTPResponse,
    status: Int,
    message: String? = nil,
    _ label: String
) {
    CHECK_EQUAL(response.status, status, "\(label) status")
    do {
        let payload = try jsonObject(response.body)
        guard let error = payload["error"] as? String, !error.isEmpty else {
            CHECK(false, "\(label) missing error string: \(preview(response.body))")
            return
        }
        if let message = message {
            CHECK_EQUAL(error, message, "\(label) error message")
        }
    } catch {
        CHECK(false, "\(label) invalid JSON error: \(error)")
    }
}

func testHelpAndCLIValidationProcess() throws {
    do {
        let result = try runCLI(arguments: ["--help"])
        CHECK_EQUAL(result.status, 0, "help exit code")
        CHECK(result.stderr.isEmpty, "help writes nothing to stderr")
        for token in [
            "pcm2text - local transcription helper (loopback only)",
            "--token-stdin",
            "--model <dir>",
            "--parent-pid",
            "--host",
            "--port",
            "--language",
            "--idle-timeout",
            "--context",
            "--max-seconds",
            "127.0.0.1",
            "/health",
            "/inference",
            "/v1/audio/transcriptions",
        ] {
            CHECK_CONTAINS(result.stdoutText, token, "help stdout has \(token)")
        }
        CHECK_NOT_CONTAINS(result.stdoutText, "--threads", "help omits --threads")
        CHECK_NOT_CONTAINS(result.stdoutText, "--lib-dir", "help omits --lib-dir")
    }
    do {
        let result = try runCLI(arguments: ["-h", "--token", "x"])
        CHECK_EQUAL(result.status, 0, "-h exit code")
        CHECK_CONTAINS(result.stdoutText, "Usage:", "-h prints usage")
        CHECK(result.stderr.isEmpty, "-h stderr empty")
    }

    let workspace = try TestWorkspace()
    let model = try workspace.model("valid-model")
    let secret = "CLI_SECRET_SENTINEL_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    let cases: [([String], String)] = [
        ([], "--token-stdin is required"),
        (["--token-stdin"], "--model is required"),
        (["--token-stdin", "--model", ""], "--model is required"),
        (["--token", secret, "--token-stdin", "--model", model.path], "--token is not supported"),
        (["--token", secret, "--model", model.path], "--token is not supported"),
        (["--token-stdin=abc", "--model", model.path], "--token-stdin does not take a value"),
        (["--token-stdin", "--model", model.path, "--host", "0.0.0.0"], "invalid --host (only 127.0.0.1 is allowed)"),
        (["--token-stdin", "--model", model.path, "--host", "localhost"], "invalid --host (only 127.0.0.1 is allowed)"),
        (["--token-stdin", "--model", model.path, "--host", "127.0.0.2"], "invalid --host (only 127.0.0.1 is allowed)"),
        (["--token-stdin", "--model", model.path, "--port", "70000"], "invalid --port"),
        (["--token-stdin", "--model", model.path, "--port", "-1"], "invalid --port"),
        (["--token-stdin", "--model", model.path, "--parent-pid", "0"], "invalid --parent-pid"),
        (["--token-stdin", "--model", model.path, "--idle-timeout", "86401"], "invalid --idle-timeout"),
        (["--token-stdin", "--model", model.path, "--max-seconds", "86401"], "invalid --max-seconds"),
        (["--token-stdin", "--model", model.path, "--language", "bad lang"], "invalid --language"),
        (["--token-stdin", "--model", model.path, "--threads", "1"], "unknown option --threads"),
        (["--token-stdin", "--model", model.path, "--lib-dir", "/tmp"], "unknown option --lib-dir"),
        (["--token-stdin", "--model", model.path, "--no-such-option"], "unknown option --no-such-option"),
        (["--token-stdin", "--model", model.path, "positional"], "unexpected argument"),
        (["--token-stdin", "--model"], "missing value for --model"),
    ]
    for (arguments, needle) in cases {
        let result = try runCLI(arguments: arguments)
        let label = "cli \(arguments)"
        CHECK_EQUAL(result.status, 2, "\(label) exit code")
        CHECK(result.stdout.isEmpty, "\(label) stdout empty")
        CHECK_CONTAINS(result.stderrText, "pcm2text failed ", "\(label) failed marker")
        CHECK_CONTAINS(result.stderrText, needle, "\(label) reason")
        CHECK_NOT_CONTAINS(result.stderrText, "pcm2text starting", "\(label) does not start")
        CHECK_NOT_CONTAINS(result.stderrText, "pcm2text ready", "\(label) never ready")
        CHECK_NOT_CONTAINS(result.stderrText, secret, "\(label) does not leak token")
        checkCleanStderr(result.stderrLines, forbidden: [secret])
        do {
            _ = try failedReason(result.stderrText)
        } catch {
            CHECK(false, "\(label) failed reason: \(error)")
        }
    }

    let tokenFailures: [(String, String)] = [
        ("", "--token-stdin is empty"),
        ("\n", "--token-stdin requires at least 32 printable ASCII bytes, no whitespace"),
        ("short\n", "--token-stdin requires at least 32 printable ASCII bytes, no whitespace"),
        (String(repeating: "a", count: 31) + "\n", "--token-stdin requires at least 32 printable ASCII bytes, no whitespace"),
        (String(repeating: "a", count: 30) + " b\n", "--token-stdin requires at least 32 printable ASCII bytes, no whitespace"),
        (String(repeating: "a", count: 4097) + "\n", "--token-stdin token too long"),
        ("SENTINEL_TOKEN_WITH_SPACE extra\n", "--token-stdin requires at least 32 printable ASCII bytes, no whitespace"),
    ]
    for (stdin, needle) in tokenFailures {
        let result = try runCLI(
            arguments: ["--token-stdin", "--model", model.path],
            stdin: stdin
        )
        let label = "token stdin failure (\(stdin.count) bytes)"
        CHECK_EQUAL(result.status, 2, "\(label) exit code")
        CHECK(result.stdout.isEmpty, "\(label) stdout empty")
        CHECK_CONTAINS(result.stderrText, needle, "\(label) reason")
        CHECK_NOT_CONTAINS(result.stderrText, "pcm2text starting", "\(label) does not start")
        CHECK_NOT_CONTAINS(result.stderrText, "SENTINEL_TOKEN_WITH_SPACE", "\(label) token not leaked")
        checkCleanStderr(result.stderrLines)
    }
}

func testTokenStdinProcess() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("stdin-model")
    let token = "STDIN_TOKEN_" + String(repeating: "Z", count: 20)
    CHECK_EQUAL(token.count, 32, "test token is 32 bytes")
    let server = try TestServer(model: model, token: token, stdinText: token + "\r\n")
    try server.start()
    defer { server.stop() }
    let port = try server.waitReady()
    let ok = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
    CHECK_EQUAL(ok.status, 200, "CRLF-trimmed stdin token authenticates")
    let inferred = try inferenceText(
        try postInference(port: port, wav: shortWAV(seconds: 1.0), token: token)
    )
    CHECK_EQUAL(inferred, "seg1_16000_auto", "stdin token inference")
    let bad = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token + "\n"))
    expectJSONError(bad, status: 400, message: "bad request", "newline token header rejected")
    let lines = server.snapshotLines()
    checkCleanStderr(lines, forbidden: [token])
    CHECK(server.stdoutData().isEmpty, "server stdout empty")
    CHECK(server.isRunning, "server still running")

    // A token with two words split by stdin is rejected before listening.
    let twoWords = try runCLI(
        arguments: ["--token-stdin", "--model", model.path],
        stdin: "word1 word2" + "\n"
    )
    CHECK_EQUAL(twoWords.status, 2, "two-word token rejected")
    CHECK_NOT_CONTAINS(twoWords.stderrText, "pcm2text listening", "two-word token never listens")
}

func testModelLoadFailures() throws {
    let workspace = try TestWorkspace()
    let goodModel = try workspace.model("good-model")
    let token = "LOAD_TOKEN_" + String(repeating: "L", count: 22)
    let missing = workspace.root.appendingPathComponent("no-such-model")
    let fileModel = try workspace.write("model-file.bin", data: Data("placeholder\n".utf8))
    let noConfig = try workspace.emptyDirectory("no-config")

    let invalidConfig = try workspace.directory("invalid-config")
    try Data("{broken".utf8).write(to: invalidConfig.appendingPathComponent("config.json"))

    let unknownType = try workspace.directory("unknown-type")
    try Data("{\"model_type\":\"llama\"}".utf8).write(to: unknownType.appendingPathComponent("config.json"))

    let missingType = try workspace.directory("missing-type")
    try Data("{}".utf8).write(to: missingType.appendingPathComponent("config.json"))

    let removedGLM = try workspace.directory("removed-glm")
    try Data("{\"model_type\":\"glmasr\"}".utf8)
        .write(to: removedGLM.appendingPathComponent("config.json"))
    let removedCohere = try workspace.directory("removed-cohere")
    try Data("{\"model_type\":\"cohere_asr_v2\"}".utf8)
        .write(to: removedCohere.appendingPathComponent("config.json"))

    let cases: [(String, String, [String: String], String)] = [
        ("missing model", missing.path, [:], "model load failed: model directory not found"),
        ("file model", fileModel.path, [:], "model load failed: model path is not a directory"),
        ("missing config", noConfig.path, [:], "model load failed: config.json not found"),
        ("invalid config", invalidConfig.path, [:], "model load failed: invalid config.json"),
        ("unknown model_type", unknownType.path, [:], "unsupported-model-type"),
        ("missing model_type", missingType.path, [:], "unsupported-model-type"),
        ("removed GLM model_type", removedGLM.path, [:], "unsupported-model-type"),
        ("removed Cohere model_type", removedCohere.path, [:], "unsupported-model-type"),
        (
            "backend load failure",
            goodModel.path,
            ["PCM2TEXT_TEST_LOAD_FAIL": "1"],
            "requested load failure"
        ),
        (
            "warmup failure",
            goodModel.path,
            ["PCM2TEXT_TEST_WARMUP_FAIL": "1"],
            "warmup-failed"
        ),
    ]
    for (label, modelPath, environment, expectedReason) in cases {
        let result = try runCLI(
            arguments: [
                "--token-stdin",
                "--model", modelPath,
                "--port", "0",
                "--idle-timeout", "0",
            ],
            stdin: token + "\n",
            environment: environment,
            timeout: 10
        )
        CHECK_EQUAL(result.status, 1, "\(label) exit code")
        CHECK(result.stdout.isEmpty, "\(label) stdout empty")
        CHECK_CONTAINS(result.stderrText, "pcm2text starting", "\(label) logged starting")
        CHECK_CONTAINS(result.stderrText, "pcm2text model-loading", "\(label) logged model-loading")
        CHECK_NOT_CONTAINS(result.stderrText, "pcm2text ready", "\(label) never ready")
        CHECK_NOT_CONTAINS(result.stderrText, token, "\(label) token not leaked")
        checkCleanStderr(result.stderrLines, forbidden: [token])
        do {
            let reason = try failedReason(result.stderrText)
            CHECK_EQUAL(reason, expectedReason, "\(label) reason")
        } catch {
            CHECK(false, "\(label) missing failed reason: \(error)")
        }
        if label == "unknown model_type" || label == "missing model_type"
            || label == "removed GLM model_type" || label == "removed Cohere model_type" {
            CHECK_CONTAINS(
                result.stderrText,
                "pcm2text failed {\"reason\":\"unsupported-model-type\"}",
                "\(label) exact failed marker"
            )
        }
        if label == "warmup failure" {
            CHECK_CONTAINS(result.stderrText, "pcm2text model-loaded ", "\(label) logs model-loaded before warmup")
        } else {
            CHECK_NOT_CONTAINS(result.stderrText, "pcm2text model-loaded ", "\(label) no model-loaded")
        }
    }

    // Binding a port that is already in use fails closed.
    try withServer(model: goodModel, arguments: ["--idle-timeout", "30"]) { server in
        let port = try server.waitReady()
        let result = try runCLI(
            arguments: [
                "--token-stdin",
                "--model", goodModel.path,
                "--port", "\(port)",
                "--idle-timeout", "0",
            ],
            stdin: token + "\n",
            timeout: 8
        )
        CHECK_EQUAL(result.status, 1, "port in use exit code")
        CHECK(result.stdout.isEmpty, "port in use stdout empty")
        CHECK_NOT_CONTAINS(result.stderrText, "pcm2text listening", "port in use never listens")
        CHECK_NOT_CONTAINS(result.stderrText, "pcm2text model-loading", "port in use never loads")
        CHECK_NOT_CONTAINS(result.stderrText, token, "port in use token not leaked")
        do {
            let reason = try failedReason(result.stderrText)
            CHECK_CONTAINS(reason, "listener setup failed", "port in use reason")
            CHECK_CONTAINS(reason, "bind failed", "port in use bind reason")
        } catch {
            CHECK(false, "port in use failed reason: \(error)")
        }
    }
}

private func parseModelLoaded(_ line: String) throws -> [String: Any] {
    return try jsonObject(String(line.dropFirst("pcm2text model-loaded ".count)))
}

func testStartupMarkersAndModelLoaded() throws {
    let workspace = try TestWorkspace()
    let qwen = try workspace.model("qwen-model", modelType: "qwen3_asr", quantBits: 8)
    let token = defaultTestToken
    try withServer(model: qwen, token: token, arguments: ["--idle-timeout", "30"]) { server in
        let port = try server.waitReady()
        let lines = server.snapshotLines()
        CHECK_EQUAL(lines.first, "pcm2text starting", "first marker is starting")
        checkCleanStderr(lines, forbidden: [token])
        CHECK(server.stdoutData().isEmpty, "stdout empty")

        guard let listeningLine = lines.first(where: { $0.hasPrefix("pcm2text listening ") }),
              let modelLoadingIndex = lines.firstIndex(of: "pcm2text model-loading"),
              let modelLoadedLine = lines.first(where: { $0.hasPrefix("pcm2text model-loaded ") }),
              let readyLine = lines.first(where: { $0.hasPrefix("pcm2text ready ") })
        else {
            CHECK(false, "lifecycle markers present: \(lines)")
            return
        }
        let listeningPayload = try jsonObject(String(listeningLine.dropFirst("pcm2text listening ".count)))
        CHECK_EQUAL(jsonInt(listeningPayload["port"]), Int(port), "listening port matches")
        let readyPayload = try jsonObject(String(readyLine.dropFirst("pcm2text ready ".count)))
        CHECK_EQUAL(Set(readyPayload.keys), Set(["port"]), "ready payload keys")
        CHECK_EQUAL(jsonInt(readyPayload["port"]), Int(port), "ready port matches")

        let payload = try parseModelLoaded(modelLoadedLine)
        CHECK_EQUAL(
            Set(payload.keys),
            Set(["load_ms", "family", "quant", "source", "context"]),
            "model-loaded payload keys"
        )
        CHECK((jsonInt(payload["load_ms"]) ?? -1) >= 0, "model-loaded load_ms non-negative")
        CHECK_EQUAL(payload["family"] as? String, "qwen3_asr", "model-loaded family")
        CHECK_EQUAL(payload["quant"] as? String, "8bit", "model-loaded quant")
        CHECK_EQUAL(payload["source"] as? String, "mlx", "model-loaded source")
        CHECK_EQUAL(payload["context"] as? Bool, true, "model-loaded context true")
        for legacy in ["transcribe_version", "abi", "caps_ok", "max_audio_ms", "version", "commit"] {
            CHECK(payload[legacy] == nil, "model-loaded omits legacy field \(legacy)")
        }

        let indices = [
            "starting": 0,
            "listening": lines.firstIndex(of: listeningLine)!,
            "model-loading": modelLoadingIndex,
            "model-loaded": lines.firstIndex(of: modelLoadedLine)!,
            "ready": lines.firstIndex(of: readyLine)!,
        ]
        CHECK(indices["listening"]! < indices["model-loading"]!, "listening before model-loading")
        CHECK(indices["model-loading"]! < indices["model-loaded"]!, "model-loading before model-loaded")
        CHECK(indices["model-loaded"]! < indices["ready"]!, "model-loaded before ready")

        let response = try postInference(port: port, wav: shortWAV(seconds: 0.25), token: token)
        let text = try inferenceText(response)
        CHECK_EQUAL(text, "seg1_4000_auto", "inference works after ready")
        let after = server.snapshotLines()
        let inferenceLine = after.last(where: { $0.hasPrefix("pcm2text inference ") })
        CHECK(inferenceLine != nil, "inference marker logged")
        if let inferenceLine = inferenceLine {
            let logged = try jsonObject(String(inferenceLine.dropFirst("pcm2text inference ".count)))
            CHECK_EQUAL(Set(logged.keys), Set(["ms"]), "inference payload keys")
            CHECK((jsonInt(logged["ms"]) ?? -1) >= 0, "inference ms non-negative")
        }
        CHECK_NOT_CONTAINS(after.joined(separator: "\n"), "seg1_", "transcript not logged")
        CHECK(server.isRunning, "server running after inference")
    }

    let families: [(String, String, Int?, String, Bool, String)] = [
        ("qwen", "qwen3_asr", 8, "qwen3_asr", true, "8bit"),
        ("whisper", "whisper", nil, "whisper", false, "none"),
    ]
    for (name, type, bits, expectedFamily, context, expectedQuant) in families {
        var extra: [String: Data] = [:]
        if type == "whisper" {
            extra["tokenizer.json"] = Data("{}".utf8)
        }
        let dir = try workspace.model(
            "\(name)-model",
            modelType: type,
            quantBits: bits,
            extraFiles: extra
        )
        try withServer(model: dir, arguments: ["--idle-timeout", "30"]) { server in
            _ = try server.waitReady()
            guard let line = server.snapshotLines().first(where: { $0.hasPrefix("pcm2text model-loaded ") }) else {
                CHECK(false, "\(name) model-loaded marker")
                return
            }
            let payload = try parseModelLoaded(line)
            CHECK_EQUAL(payload["family"] as? String, expectedFamily, "\(name) family")
            CHECK_EQUAL(payload["quant"] as? String, expectedQuant, "\(name) quant")
            CHECK_EQUAL(payload["source"] as? String, "mlx", "\(name) source")
            CHECK_EQUAL(payload["context"] as? Bool, context, "\(name) context flag")
        }
    }
}

func testLoadingAndWarmup503() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("delayed-model")
    let token = defaultTestToken
    let server = try TestServer(
        model: model,
        token: token,
        arguments: ["--idle-timeout", "30"],
        environment: [
            "PCM2TEXT_TEST_LOAD_DELAY_MS": "1200",
            "PCM2TEXT_TEST_WARMUP_DELAY_MS": "1200",
        ]
    )
    try server.start()
    defer { server.stop() }

    let port = try server.waitForListening(timeout: 5)
    CHECK_EQUAL(
        server.waitForLinePrefix("pcm2text model-loading", timeout: 2) != nil,
        true,
        "model-loading marker observed"
    )
    let linesWhileLoading = server.snapshotLines()
    CHECK(!linesWhileLoading.contains(where: { $0.hasPrefix("pcm2text ready ") }), "not ready while loading")

    let unauth = try httpRequest(port: port, method: "GET", path: "/health")
    expectUnauthorized(unauth, "health while loading unauth")
    let wrong = try httpRequest(
        port: port,
        method: "GET",
        path: "/health",
        headers: authHeaders("wrong-token")
    )
    expectUnauthorized(wrong, "health while loading wrong token")
    let loadingHealth = try httpRequest(
        port: port,
        method: "GET",
        path: "/health",
        headers: authHeaders(token)
    )
    CHECK_EQUAL(loadingHealth.status, 503, "health 503 while loading")
    CHECK_EQUAL(loadingHealth.body, Array("{\"status\":\"loading model\"}".utf8), "health 503 body")
    CHECK_EQUAL(loadingHealth.header("content-type"), "application/json", "health 503 content type")

    let unauthInference = try postInference(port: port, wav: shortWAV(seconds: 0.2), token: "")
    expectUnauthorized(unauthInference, "inference while loading unauth")
    let loadingInference = try postInference(port: port, wav: shortWAV(seconds: 0.3), token: token)
    expectJSONError(loadingInference, status: 503, message: "loading model", "inference 503 while loading")

    CHECK(
        server.waitForLinePrefix("pcm2text model-loaded ", timeout: 10) != nil,
        "model-loaded marker observed"
    )
    let duringWarmup = try httpRequest(
        port: port,
        method: "GET",
        path: "/health",
        headers: authHeaders(token)
    )
    CHECK_EQUAL(duringWarmup.status, 503, "health 503 during warmup")
    CHECK_EQUAL(duringWarmup.body, Array("{\"status\":\"loading model\"}".utf8), "warmup 503 body")

    let readyPort = try server.waitReady(timeout: 10)
    CHECK_EQUAL(readyPort, port, "ready port equals listening port")
    let health = try httpRequest(
        port: port,
        method: "GET",
        path: "/health",
        headers: authHeaders(token)
    )
    CHECK_EQUAL(health.status, 200, "health 200 after ready")
    CHECK_EQUAL(health.body, Array("{\"status\":\"ok\"}".utf8), "health 200 body")
    let text = try inferenceText(try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token))
    CHECK_EQUAL(text, "seg1_8000_auto", "inference after ready")

    let lines = server.snapshotLines()
    CHECK_EQUAL(lines.first, "pcm2text starting", "starting first")
    CHECK(lines.firstIndex(where: { $0.hasPrefix("pcm2text listening ") })! < lines.firstIndex(of: "pcm2text model-loading")!, "listening before model-loading")
    CHECK(lines.firstIndex(of: "pcm2text model-loading")! < lines.firstIndex(where: { $0.hasPrefix("pcm2text model-loaded ") })!, "model-loading before model-loaded")
    CHECK(lines.firstIndex(where: { $0.hasPrefix("pcm2text model-loaded ") })! < lines.firstIndex(where: { $0.hasPrefix("pcm2text ready ") })!, "model-loaded before ready")
    checkCleanStderr(lines, forbidden: [token])
    CHECK(server.stdoutData().isEmpty, "loading test stdout empty")
}

func testHealthAuthAndRouting() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("routing-model")
    let token = "health_token_" + String(repeating: "h", count: 20)
    let wrongSentinel = "WRONG_TOKEN_SENTINEL_" + String(repeating: "W", count: 12)
    try withServer(model: model, token: token, arguments: ["--idle-timeout", "30"]) { server in
        let port = try server.waitReady()

        let health = try httpRequest(
            port: port,
            method: "GET",
            path: "/health",
            headers: authHeaders(token)
        )
        CHECK_EQUAL(health.status, 200, "health 200")
        CHECK_EQUAL(health.body, Array("{\"status\":\"ok\"}".utf8), "health body exact")
        CHECK_EQUAL(health.header("content-type"), "application/json", "health content type")
        CHECK_EQUAL(health.header("content-length"), "\(health.body.count)", "health content length")
        CHECK_EQUAL(health.header("connection"), "close", "health connection close")
        CHECK_NOT_CONTAINS(String(decoding: health.body, as: UTF8.self), token, "health body has no token")

        let lowerHeader = try httpRequest(
            port: port,
            method: "GET",
            path: "/health",
            headers: [("x-d3200-token", token)]
        )
        CHECK_EQUAL(lowerHeader.status, 200, "lowercase token header accepted")
        let queried = try httpRequest(
            port: port,
            method: "GET",
            path: "/health?probe=1",
            headers: authHeaders(token)
        )
        CHECK_EQUAL(queried.status, 200, "health query ignored")

        let variants: [(String, String?)] = [
            ("missing", nil),
            ("empty", ""),
            ("wrong", "wrong"),
            ("prefix", String(token.dropLast())),
            ("suffix", token + "x"),
            ("prefixed", "x" + token),
            ("changed_case", token.uppercased()),
            ("wrong_sentinel", wrongSentinel),
        ]
        for (label, presented) in variants {
            let headers = presented.map { authHeaders($0) } ?? []
            let response = try httpRequest(
                port: port,
                method: "GET",
                path: "/health",
                headers: headers
            )
            expectUnauthorized(response, "health \(label)", forbidden: [token, wrongSentinel])
        }
        let bearer = try httpRequest(
            port: port,
            method: "GET",
            path: "/health",
            headers: [("Authorization", "Bearer " + token)]
        )
        expectUnauthorized(bearer, "bearer auth rejected")
        let queryToken = try httpRequest(
            port: port,
            method: "GET",
            path: "/health?token=" + token
        )
        expectUnauthorized(queryToken, "query token rejected")

        let unknown = try httpRequest(
            port: port,
            method: "GET",
            path: "/unknown",
            headers: authHeaders(token)
        )
        expectJSONError(unknown, status: 404, message: "not found", "unknown path 404")
        let unknownUnauth = try httpRequest(port: port, method: "GET", path: "/unknown")
        expectUnauthorized(unknownUnauth, "unknown path requires auth")
        let unknownWrong = try httpRequest(
            port: port,
            method: "GET",
            path: "/unknown",
            headers: authHeaders(wrongSentinel)
        )
        expectUnauthorized(unknownWrong, "unknown path wrong token")

        let unauthInference = try postInference(
            port: port,
            wav: shortWAV(seconds: 0.2),
            token: "wrong"
        )
        expectUnauthorized(unauthInference, "unauthorized inference fails auth first")
        let unauthV1 = try postInference(
            port: port,
            wav: shortWAV(seconds: 0.2),
            token: "",
            path: "/v1/audio/transcriptions"
        )
        expectUnauthorized(unauthV1, "unauthorized /v1 fails auth first")
        let unauthBadType = try httpRequest(
            port: port,
            method: "POST",
            path: "/inference",
            headers: [
                ("X-D3200-Token", wrongSentinel),
                ("Content-Type", "text/plain"),
            ],
            body: Array("garbage".utf8)
        )
        expectUnauthorized(unauthBadType, "unauthorized malformed content type fails auth first")

        let postHealth = try httpRequest(
            port: port,
            method: "POST",
            path: "/health",
            headers: authHeaders(token),
            body: []
        )
        expectJSONError(postHealth, status: 405, message: "method not allowed", "POST /health 405")
        CHECK_EQUAL(postHealth.header("allow"), "GET", "POST /health Allow GET")
        let getInference = try httpRequest(
            port: port,
            method: "GET",
            path: "/inference",
            headers: authHeaders(token)
        )
        expectJSONError(getInference, status: 405, message: "method not allowed", "GET /inference 405")
        CHECK_EQUAL(getInference.header("allow"), "POST", "GET /inference Allow POST")
        let getTranscriptions = try httpRequest(
            port: port,
            method: "GET",
            path: "/v1/audio/transcriptions",
            headers: authHeaders(token)
        )
        expectJSONError(getTranscriptions, status: 405, message: "method not allowed", "GET /v1 405")
        CHECK_EQUAL(getTranscriptions.header("allow"), "POST", "GET /v1 Allow POST")
        let putHealth = try httpRequest(
            port: port,
            method: "PUT",
            path: "/health",
            headers: authHeaders(token)
        )
        expectJSONError(putHealth, status: 405, message: "method not allowed", "PUT /health 405")
        CHECK_EQUAL(putHealth.header("allow"), "GET", "PUT /health Allow GET")
        let postUnknown = try httpRequest(
            port: port,
            method: "POST",
            path: "/unknown",
            headers: authHeaders(token),
            body: []
        )
        expectJSONError(postUnknown, status: 404, message: "not found", "POST /unknown 404")
        let wrongCasePath = try httpRequest(
            port: port,
            method: "GET",
            path: "/Health",
            headers: authHeaders(token)
        )
        expectJSONError(wrongCasePath, status: 404, message: "not found", "path case sensitive")
        let trailingSlash = try httpRequest(
            port: port,
            method: "GET",
            path: "/health/",
            headers: authHeaders(token)
        )
        expectJSONError(trailingSlash, status: 404, message: "not found", "trailing slash not health")

        // Duplicate single-value headers are rejected by the HTTP parser.
        let duplicateToken = (
            "GET /health HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "X-D3200-Token: \(token)\r\n" +
            "X-D3200-Token: \(token)\r\n\r\n"
        )
        let duplicateTokenResponse = try rawExchangeResponse(port: port, payload: Array(duplicateToken.utf8))
        expectJSONError(duplicateTokenResponse, status: 400, message: "bad request", "duplicate token header")
        let duplicateType = (
            "POST /inference HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "X-D3200-Token: \(token)\r\n" +
            "Content-Type: multipart/form-data; boundary=x\r\n" +
            "Content-Type: multipart/form-data; boundary=x\r\n" +
            "Content-Length: 0\r\n\r\n"
        )
        let duplicateTypeResponse = try rawExchangeResponse(port: port, payload: Array(duplicateType.utf8))
        expectJSONError(duplicateTypeResponse, status: 400, message: "bad request", "duplicate content-type header")

        // Auth is checked before reading a declared 2 MB body.
        let authSocket = try RawSocket(port: port)
        defer { authSocket.close() }
        let head = (
            "POST /inference HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "X-D3200-Token: \(wrongSentinel)\r\n" +
            "Content-Type: multipart/form-data; boundary=x\r\n" +
            "Content-Length: 2000000\r\n\r\n"
        )
        try authSocket.send(Array(head.utf8))
        let started = Date()
        let raw401 = try authSocket.readToEOF(timeout: 3.0)
        let elapsed = Date().timeIntervalSince(started)
        let parsed401 = try parseHTTPResponse(raw401)
        CHECK_EQUAL(parsed401.status, 401, "early 401 status")
        CHECK_EQUAL(parsed401.header("connection"), "close", "early 401 closes connection")
        CHECK(elapsed < 0.5, "early 401 does not wait for body (\(elapsed)s)")

        // Both inference routes and query stripping work.
        let text1 = try inferenceText(
            try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token)
        )
        CHECK_EQUAL(text1, "seg1_8000_auto", "POST /inference")
        let text2 = try inferenceText(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.25),
                fields: [("language", "en")],
                token: token,
                path: "/v1/audio/transcriptions"
            )
        )
        CHECK_EQUAL(text2, "seg2_4000_English", "POST /v1/audio/transcriptions")
        let text3 = try inferenceText(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.25),
                token: token,
                path: "/inference?x=1"
            )
        )
        CHECK_EQUAL(text3, "seg3_4000_auto", "POST /inference with query")

        if let lsof = lsofPath() {
            let listing = try runCommand(lsof, ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"])
            CHECK_CONTAINS(listing, "127.0.0.1:\(port)", "listener is loopback only (lsof)")
            CHECK_NOT_CONTAINS(listing, "*:\(port)", "listener is not wildcard (lsof)")
            CHECK_NOT_CONTAINS(listing, "0.0.0.0:\(port)", "listener is not all interfaces (lsof)")
        }

        let lines = server.snapshotLines()
        checkCleanStderr(lines, forbidden: [token, wrongSentinel, "seg1_"])
        let inferenceLines = lines.filter { $0.hasPrefix("pcm2text inference ") }
        CHECK(!inferenceLines.isEmpty, "inference markers logged")
        for line in inferenceLines {
            let payload = try jsonObject(String(line.dropFirst("pcm2text inference ".count)))
            CHECK((jsonInt(payload["ms"]) ?? -1) >= 0, "inference ms int")
        }
        CHECK(server.stdoutData().isEmpty, "auth test stdout empty")
        CHECK(server.isRunning, "auth test server alive")
    }
}

func testInferenceLanguageAndContext() throws {
    let workspace = try TestWorkspace()
    let qwen = try workspace.model("qwen-lang", modelType: "qwen3_asr", quantBits: 8)
    let token = defaultTestToken
    try withServer(
        model: qwen,
        token: token,
        arguments: ["--language", "zh", "--context", "hot words", "--idle-timeout", "30"]
    ) { server in
        let port = try server.waitReady()
        let text1 = try inferenceText(try postInference(port: port, wav: shortWAV(seconds: 1.0), token: token))
        CHECK_EQUAL(text1, "seg1_16000_Chinese|ctx=hot words", "default language and context")
        let text2 = try inferenceText(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 2.5),
                fields: [("language", "en"), ("response_format", "json")],
                token: token
            )
        )
        CHECK_EQUAL(text2, "seg2_40000_English|ctx=hot words", "multipart language overrides default")
        let text3 = try inferenceText(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.5),
                fields: [("language", "auto"), ("response_format", "json")],
                token: token
            )
        )
        CHECK_EQUAL(text3, "seg3_8000_auto|ctx=hot words", "language auto maps to nil")
        let text4 = try inferenceText(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.5),
                fields: [("language", "   "), ("response_format", "JSON")],
                token: token
            )
        )
        CHECK_EQUAL(text4, "seg4_8000_Chinese|ctx=hot words", "blank language uses default and JSON case accepted")
        let text5 = try inferenceText(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.5),
                fields: [("language", "\u{4E2D}\u{6587}")],
                token: token
            )
        )
        CHECK_EQUAL(text5, "seg5_8000_Chinese|ctx=hot words", "unicode Chinese language maps to Chinese")
        let text6 = try inferenceText(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.5),
                fields: [("context", " override ")],
                token: token
            )
        )
        CHECK_EQUAL(text6, "seg6_8000_Chinese|ctx=override", "multipart context overrides CLI context")
        let text7 = try inferenceText(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.5),
                fields: [("context", "   ")],
                token: token
            )
        )
        CHECK_EQUAL(text7, "seg7_8000_Chinese|ctx=hot words", "blank multipart context falls back")
        let text8 = try inferenceText(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.5),
                fields: [("context", "")],
                token: token
            )
        )
        CHECK_EQUAL(text8, "seg8_8000_Chinese|ctx=hot words", "empty multipart context falls back")

        expectJSONError(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.5),
                fields: [("context", String(repeating: "a", count: 2049))],
                token: token
            ),
            status: 400,
            message: "context too long",
            "oversized multipart context"
        )
        expectJSONError(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.5),
                fields: [("context", String(repeating: "\u{4E2D}", count: 683))],
                token: token
            ),
            status: 400,
            message: "context too long",
            "oversized multibyte multipart context"
        )

        expectJSONError(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.5),
                fields: [("response_format", "text")],
                token: token
            ),
            status: 400,
            message: "unsupported response_format",
            "unsupported response_format"
        )
        expectJSONError(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.5),
                fields: [("response_format", "verbose_json")],
                token: token
            ),
            status: 400,
            message: "unsupported response_format",
            "verbose response_format"
        )
        expectJSONError(
            try postInference(
                port: port,
                wav: shortWAV(seconds: 0.5),
                fields: [("language", "bad lang!")],
                token: token
            ),
            status: 400,
            message: "invalid language",
            "language syntax error"
        )

        let extra = Array("JUNK".utf8) + [3, 0, 0, 0] + Array("abc".utf8) + [0]
        let wav = buildWAV(pcm: tonePCM(seconds: 0.5), options: WAVOptions(extraChunks: extra, fmtExtra: [0, 0]))
        let text9 = try inferenceText(try postInference(port: port, wav: wav, token: token))
        CHECK_EQUAL(text9, "seg9_8000_Chinese|ctx=hot words", "WAV with extra chunks")

        let lines = server.snapshotLines()
        let inferenceLines = lines.filter { $0.hasPrefix("pcm2text inference ") }
        CHECK_EQUAL(inferenceLines.count, 9, "one inference marker per successful request")
        for line in inferenceLines {
            let payload = try jsonObject(String(line.dropFirst("pcm2text inference ".count)))
            CHECK((jsonInt(payload["ms"]) ?? -1) >= 0, "inference ms")
        }
        checkCleanStderr(lines, forbidden: [token, "seg1_", "hot words"])
        CHECK(server.stdoutData().isEmpty, "language test stdout empty")
    }


}

func testPunctuationIntegration() throws {
    let workspace = try TestWorkspace()
    let raw = "\u{4F60}\u{597D}, \u{4E16}\u{754C}. \u{4EF7}\u{683C}2.5%."
    let normalized = "\u{4F60}\u{597D}\u{FF0C} \u{4E16}\u{754C}\u{3002} \u{4EF7}\u{683C}2.5%\u{3002}"
    let env = ["PCM2TEXT_TEST_TRANSCRIPT_TEXT": raw]
    let token = defaultTestToken

    let qwen = try workspace.model("qwen-punct", modelType: "qwen3_asr", quantBits: 8)
    try withServer(
        model: qwen,
        token: token,
        arguments: ["--idle-timeout", "30"],
        environment: env
    ) { server in
        let port = try server.waitReady()
        let defaults = try inferenceText(try postInference(port: port, token: token))
        CHECK_EQUAL(defaults, raw, "qwen default keeps model punctuation")
        let zh = try inferenceText(
            try postInference(port: port, fields: [("normalize_punctuation", "zh")], token: token)
        )
        CHECK_EQUAL(zh, normalized, "qwen normalize_punctuation=zh")
        let on = try inferenceText(
            try postInference(port: port, fields: [("normalize_punctuation", "on")], token: token)
        )
        CHECK_EQUAL(on, normalized, "qwen normalize_punctuation=on")
        let defaultKeyword = try inferenceText(
            try postInference(
                port: port,
                fields: [("normalize_punctuation", "default")],
                token: token
            )
        )
        CHECK_EQUAL(defaultKeyword, raw, "qwen normalize_punctuation=default")
        expectJSONError(
            try postInference(
                port: port,
                fields: [("normalize_punctuation", "yes")],
                token: token
            ),
            status: 400,
            message: "invalid normalize_punctuation",
            "invalid normalize_punctuation qwen"
        )
    }

    let whisper = try workspace.model(
        "whisper-punct",
        modelType: "whisper",
        extraFiles: ["tokenizer.json": Data("{}".utf8)]
    )
    try withServer(
        model: whisper,
        token: token,
        arguments: ["--idle-timeout", "30"],
        environment: env
    ) { server in
        let port = try server.waitReady()
        let defaults = try inferenceText(try postInference(port: port, token: token))
        CHECK_EQUAL(defaults, normalized, "whisper default normalizes Chinese punctuation")
        let none = try inferenceText(
            try postInference(port: port, fields: [("normalize_punctuation", "none")], token: token)
        )
        CHECK_EQUAL(none, raw, "whisper none disables normalization")
    }
}

func testMultipartAndWAVIntegration() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("malformed-model")
    let token = defaultTestToken
    try withServer(model: model, token: token, arguments: ["--idle-timeout", "30"]) { server in
        let port = try server.waitReady()

        let pcm = tonePCM(seconds: 0.2)
        var wrongForm = buildWAV(pcm: pcm)
        wrongForm[8] = UInt8(ascii: "A")
        wrongForm[9] = UInt8(ascii: "V")
        wrongForm[10] = UInt8(ascii: "I")
        wrongForm[11] = UInt8(ascii: " ")
        let fmtOnly: [UInt8] = {
            var out: [UInt8] = []
            appendASCII(&out, "RIFF")
            appendU32LE(&out, 4 + 8 + 16)
            appendASCII(&out, "WAVE")
            appendASCII(&out, "fmt ")
            appendU32LE(&out, 16)
            appendU16LE(&out, 1)
            appendU16LE(&out, 1)
            appendU32LE(&out, 16000)
            appendU32LE(&out, 32000)
            appendU16LE(&out, 2)
            appendU16LE(&out, 16)
            return out
        }()
        var dataOnly: [UInt8] = []
        appendASCII(&dataOnly, "RIFF")
        appendU32LE(&dataOnly, 4 + 12 + 2)
        appendASCII(&dataOnly, "WAVE")
        appendASCII(&dataOnly, "data")
        appendU32LE(&dataOnly, 2)
        dataOnly.append(contentsOf: [0, 0])

        let badWAVs: [(String, [UInt8], String)] = [
            ("not_riff", Array("not a wav file at all".utf8), "expected RIFF/WAVE container"),
            ("short_header", Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WAV".utf8), "WAV is too short"),
            ("wrong_form", wrongForm, "expected RIFF/WAVE container"),
            ("missing_fmt", dataOnly, "missing WAV fmt chunk"),
            ("missing_data", fmtOnly, "missing WAV data chunk"),
            ("sample_rate_44100", buildWAV(pcm: pcm, options: WAVOptions(sampleRate: 44100)), "expected 16 kHz WAV"),
            ("sample_rate_8000", buildWAV(pcm: pcm, options: WAVOptions(sampleRate: 8000)), "expected 16 kHz WAV"),
            ("sample_rate_48000", buildWAV(pcm: pcm, options: WAVOptions(sampleRate: 48000)), "expected 16 kHz WAV"),
            ("stereo", buildWAV(pcm: pcm, options: WAVOptions(channels: 2)), "expected mono WAV"),
            ("bits_8", buildWAV(pcm: pcm, options: WAVOptions(bits: 8)), "expected 16-bit PCM WAV"),
            ("bits_24", buildWAV(pcm: pcm, options: WAVOptions(bits: 24)), "expected 16-bit PCM WAV"),
            ("block_align", buildWAV(pcm: pcm, options: WAVOptions(blockAlign: 4)), "expected 16-bit PCM WAV"),
            ("float_format", buildWAV(pcm: pcm, options: WAVOptions(audioFormat: 3)), "expected PCM WAV (format 1)"),
            ("empty_data", buildWAV(pcm: []), "empty WAV data"),
            ("odd_data_size", buildWAV(pcm: [1, 2, 3]), "invalid WAV data size"),
            ("declared_too_large", buildWAV(pcm: pcm, options: WAVOptions(declaredDataSize: 1_000_000)), "truncated WAV chunk"),
        ]
        for (label, wav, needle) in badWAVs {
            let path = label.hasSuffix("stereo") ? "/v1/audio/transcriptions" : "/inference"
            let response = try postInference(port: port, wav: wav, token: token, path: path)
            expectJSONError(response, status: 400, "bad WAV \(label)")
            do {
                let payload = try jsonObject(response.body)
                if let error = payload["error"] as? String {
                    CHECK_CONTAINS(error, needle, "bad WAV \(label) message")
                }
            } catch {
                CHECK(false, "bad WAV \(label) JSON error \(error)")
            }
        }

        let wavOK = shortWAV(seconds: 0.2)
        let multipartCases: [(String, [(String, String)], [UInt8])] = [
            (
                "wrong_content_type",
                [("Content-Type", "application/json")],
                Array("{\"file\":\"none\"}".utf8)
            ),
            (
                "no_boundary",
                [("Content-Type", "multipart/form-data")],
                Array("--x--\r\n".utf8)
            ),
            (
                "missing_file_field",
                [("Content-Type", "multipart/form-data; boundary=\(defaultBoundary)")],
                buildMultipart(wav: nil, fields: [("language", "en")], includeFile: false).body
            ),
            (
                "wrong_part_name",
                [("Content-Type", "multipart/form-data; boundary=\(defaultBoundary)")],
                buildMultipart(wav: wavOK, partName: "audio").body
            ),
            (
                "empty_file_part",
                [("Content-Type", "multipart/form-data; boundary=\(defaultBoundary)")],
                buildMultipart(wav: []).body
            ),
            (
                "missing_closing_boundary",
                [("Content-Type", "multipart/form-data; boundary=\(defaultBoundary)")],
                buildMultipart(wav: wavOK, includeClosing: false).body
            ),
            (
                "boundary_mismatch",
                [("Content-Type", "multipart/form-data; boundary=other")],
                buildMultipart(wav: wavOK).body
            ),
            (
                "truncated_part_headers",
                [("Content-Type", "multipart/form-data; boundary=\(defaultBoundary)")],
                Array(("--" + defaultBoundary + "\r\nContent-Disposition: form-data; name=\"file\"").utf8)
            ),
            (
                "empty_body",
                [("Content-Type", "multipart/form-data; boundary=\(defaultBoundary)")],
                []
            ),
            (
                "no_content_type",
                [],
                Array("some bytes".utf8)
            ),
        ]
        for (label, extraHeaders, body) in multipartCases {
            let headers = authHeaders(token, extraHeaders)
            let response = try httpRequest(
                port: port,
                method: "POST",
                path: "/inference",
                headers: headers,
                body: body
            )
            expectJSONError(response, status: 400, "multipart \(label)")
        }

        // Attachment disposition, too many parts and oversized part headers.
        let attachment = Array(
            "--b\r\nContent-Disposition: attachment; name=\"file\"\r\n\r\nx\r\n--b--\r\n".utf8
        )
        let attachResponse = try httpRequest(
            port: port,
            method: "POST",
            path: "/inference",
            headers: authHeaders(token, [("Content-Type", "multipart/form-data; boundary=b")]),
            body: attachment
        )
        expectJSONError(attachResponse, status: 400, message: "unsupported content-disposition", "attachment disposition")

        var manyParts = ""
        for index in 0..<65 {
            manyParts += "--b\r\nContent-Disposition: form-data; name=\"f\(index)\"\r\n\r\nx\r\n"
        }
        manyParts += "--b--\r\n"
        let manyResponse = try httpRequest(
            port: port,
            method: "POST",
            path: "/inference",
            headers: authHeaders(token, [("Content-Type", "multipart/form-data; boundary=b")]),
            body: Array(manyParts.utf8)
        )
        expectJSONError(manyResponse, status: 400, message: "too many multipart parts", "too many parts")

        let bigHeader = "--b\r\nContent-Disposition: form-data; name=\"file\"\r\nX-Pad: "
            + String(repeating: "a", count: 17000) + "\r\n\r\nx\r\n--b--\r\n"
        let bigHeaderResponse = try httpRequest(
            port: port,
            method: "POST",
            path: "/inference",
            headers: authHeaders(token, [("Content-Type", "multipart/form-data; boundary=b")]),
            body: Array(bigHeader.utf8)
        )
        expectJSONError(bigHeaderResponse, status: 400, message: "multipart part headers too large", "oversized part headers")

        // Unauthorized bad WAV must still be 401, not 400.
        let unauthorizedBad = try postInference(
            port: port,
            wav: Array("not a wav".utf8),
            token: "wrong"
        )
        expectUnauthorized(unauthorizedBad, "unauthorized bad WAV")

        let health = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
        CHECK_EQUAL(health.status, 200, "server healthy after malformed inputs")
        let text = try inferenceText(try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token))
        CHECK_EQUAL(text, "seg1_8000_auto", "valid inference after malformed inputs")
        checkCleanStderr(server.snapshotLines(), forbidden: [token, "seg1_"])
        CHECK(server.stdoutData().isEmpty, "malformed test stdout empty")
    }
}

private func chunkedBody(_ body: [UInt8], sizes: [Int], extensionFirst: Bool = false) -> [UInt8] {
    var out: [UInt8] = []
    var offset = 0
    var index = 0
    while offset < body.count {
        let size = sizes[index % sizes.count]
        index += 1
        let piece = Array(body[offset..<min(body.count, offset + size)])
        offset += piece.count
        var line = String(piece.count, radix: 16)
        if extensionFirst && index == 1 {
            line += ";ext=1"
        }
        appendASCII(&out, line + "\r\n")
        out.append(contentsOf: piece)
        appendASCII(&out, "\r\n")
    }
    appendASCII(&out, "0\r\n\r\n")
    return out
}

func testRawProtocolAndLimits() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("raw-model")
    let token = defaultTestToken
    try withServer(model: model, token: token, arguments: ["--idle-timeout", "30"]) { server in
        let port = try server.waitReady()

        func expectRaw(
            _ payload: String,
            _ status: Int,
            _ label: String,
            contains needle: String? = nil,
            halfClose: Bool = true
        ) throws {
            let response = try rawExchangeResponse(
                port: port,
                payload: Array(payload.utf8),
                timeout: 15,
                halfClose: halfClose
            )
            CHECK_EQUAL(response.status, status, "\(label) status")
            if let needle = needle {
                let bodyText = String(decoding: response.body, as: UTF8.self)
                CHECK_CONTAINS(bodyText, needle, "\(label) body")
            }
        }

        try expectRaw("NOT-HTTP\r\n\r\n", 400, "bad request line")
        try expectRaw("get /health HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\n\r\n", 400, "lowercase method")
        try expectRaw("GET health HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\n\r\n", 400, "target without slash")
        try expectRaw("GET /health HTTP/2.0\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\n\r\n", 400, "unsupported HTTP version")
        try expectRaw("GET  /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", 400, "double space request line")
        try expectRaw("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nX-A: 1\r\n continued\r\n\r\n", 400, "header continuation")
        try expectRaw("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nNoColon\r\n\r\n", 400, "header without colon")
        try expectRaw("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nBad Name: x\r\n\r\n", 400, "invalid header name")
        try expectRaw(
            "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\n\r\n",
            400,
            "duplicate host header"
        )
        let longLine = "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Pad: "
            + String(repeating: "a", count: 9000) + "\r\n\r\n"
        try expectRaw(longLine, 400, "header line too long")
        let oversizedHead = "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Pad: "
            + String(repeating: "a", count: 40000) + "\r\n\r\n"
        try expectRaw(oversizedHead, 431, "headers too large")
        var manyHeaders = "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        for index in 0..<129 {
            manyHeaders += "X-N\(index): 1\r\n"
        }
        manyHeaders += "\r\n"
        try expectRaw(manyHeaders, 400, "too many headers")

        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=x\r\n\r\n",
            400,
            "POST without framing headers"
        )
        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nA",
            400,
            "duplicate content-length",
            contains: "bad request"
        )
        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
            400,
            "content-length and transfer-encoding",
            contains: "both Content-Length and Transfer-Encoding present"
        )
        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nTransfer-Encoding: gzip\r\n\r\n",
            400,
            "unsupported transfer-encoding",
            contains: "unsupported Transfer-Encoding"
        )
        for (label, value, needle) in [
            ("non-numeric content-length", "abc", "invalid Content-Length"),
            ("empty content-length", "", "invalid Content-Length"),
            ("negative content-length", "-1", "invalid Content-Length"),
            ("too many digits content-length", "1000000000000", "invalid Content-Length"),
        ] {
            try expectRaw(
                "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Length: \(value)\r\n\r\n",
                400,
                label,
                contains: needle
            )
        }
        // 256 MiB boundary: max+1 is rejected immediately with 413, while the
        // exact max is accepted as a framing length and then fails on EOF.
        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=x\r\nContent-Length: 268435457\r\n\r\n",
            413,
            "content-length max+1",
            contains: "request body too large"
        )
        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=x\r\nContent-Length: 300000000\r\n\r\n",
            413,
            "content-length 300MB",
            contains: "request body too large"
        )
        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=x\r\nContent-Length: 268435456\r\n\r\n",
            400,
            "content-length exact max EOF",
            contains: "truncated request body"
        )
        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=x\r\nContent-Length: 100\r\n\r\nabcde",
            400,
            "truncated content-length body",
            contains: "truncated request body"
        )

        // Chunked request with extensions and mixed chunk sizes.
        let wav = shortWAV(seconds: 1.0)
        let pieces = buildMultipart(wav: wav, fields: [("language", "en")])
        let chunkedHead = (
            "POST /inference HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "X-D3200-Token: \(token)\r\n" +
            "Content-Type: \(pieces.contentType)\r\n" +
            "Transfer-Encoding: chunked\r\n\r\n"
        )
        var chunkedPayload = Array(chunkedHead.utf8)
        chunkedPayload.append(contentsOf: chunkedBody(pieces.body, sizes: [1, 7, 512, 4096], extensionFirst: true))
        let chunkedResponse = try rawExchangeResponse(port: port, payload: chunkedPayload)
        CHECK_EQUAL(chunkedResponse.status, 200, "chunked inference status")
        let chunkedText = try inferenceText(chunkedResponse, label: "chunked")
        CHECK_EQUAL(chunkedText, "seg1_16000_English", "chunked inference text")

        // Chunked request with a trailer.
        var trailerPayload = Array(chunkedHead.utf8)
        trailerPayload.append(contentsOf: chunkedBody(pieces.body, sizes: [1024]))
        trailerPayload.removeLast(5) // drop 0\r\n\r\n
        trailerPayload.append(contentsOf: Array("0\r\nX-Trailer: y\r\n\r\n".utf8))
        let trailerResponse = try rawExchangeResponse(port: port, payload: trailerPayload)
        CHECK_EQUAL(trailerResponse.status, 200, "chunked trailer status")
        let trailerText = try inferenceText(trailerResponse, label: "chunked trailer")
        CHECK_EQUAL(trailerText, "seg2_16000_English", "chunked trailer text")

        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=x\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n",
            400,
            "bad chunk size",
            contains: "invalid chunk size"
        )
        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=x\r\nTransfer-Encoding: chunked\r\n\r\n16\r\nabc",
            400,
            "truncated chunked body",
            contains: "truncated chunked body"
        )
        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=x\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nA\n\n",
            400,
            "invalid chunk terminator",
            contains: "invalid chunk terminator"
        )
        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=x\r\nTransfer-Encoding: chunked\r\n\r\n10000001\r\n",
            413,
            "chunk size over 256 MiB",
            contains: "request body too large"
        )
        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=x\r\nTransfer-Encoding: chunked\r\n\r\n00000000000000001\r\n",
            400,
            "chunk size too many digits",
            contains: "invalid chunk size"
        )
        try expectRaw(
            "POST /inference HTTP/1.1\r\nHost: 127.0.0.1\r\nX-D3200-Token: \(token)\r\nContent-Type: multipart/form-data; boundary=x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
            400,
            "empty chunked body",
            contains: "multipart body missing boundary"
        )

        // Expect: 100-continue on an authorized request.
        let body = buildMultipart(wav: shortWAV(seconds: 0.5), fields: [("language", "en")])
        let expectHead = (
            "POST /inference HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "X-D3200-Token: \(token)\r\n" +
            "Content-Type: \(body.contentType)\r\n" +
            "Content-Length: \(body.body.count)\r\n" +
            "Expect: 100-continue\r\n\r\n"
        )
        let expectSocket = try RawSocket(port: port)
        defer { expectSocket.close() }
        try expectSocket.send(Array(expectHead.utf8))
        let interim = try expectSocket.readUntil([0x0D, 0x0A, 0x0D, 0x0A], timeout: 5)
        CHECK_EQUAL(String(decoding: interim, as: UTF8.self), "HTTP/1.1 100 Continue\r\n\r\n", "100 Continue interim response")
        try expectSocket.send(body.body)
        let expectFinal = try expectSocket.readFinalResponse(timeout: 15)
        CHECK_EQUAL(expectFinal.status, 200, "expect 100 final status")
        let expectText = try inferenceText(expectFinal, label: "expect")
        CHECK_EQUAL(expectText, "seg3_8000_English", "expect 100 final text")

        // Unauthorized Expect request gets a final 401 and no 100 Continue.
        let unauthExpect = (
            "POST /inference HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "Content-Type: \(body.contentType)\r\n" +
            "Content-Length: \(body.body.count)\r\n" +
            "Expect: 100-continue\r\n\r\n"
        )
        let unauthExpectRaw = try rawExchange(port: port, payload: Array(unauthExpect.utf8), timeout: 5)
        let unauthExpectText = String(decoding: unauthExpectRaw, as: UTF8.self)
        CHECK(unauthExpectText.hasPrefix("HTTP/1.1 401 "), "unauthorized expect starts 401")
        CHECK_NOT_CONTAINS(unauthExpectText, "100 Continue", "unauthorized expect has no 100 Continue")

        // GET /health with Expect never emits 100 Continue.
        let healthExpect = try httpRequest(
            port: port,
            method: "GET",
            path: "/health",
            headers: authHeaders(token, [("Expect", "100-continue")])
        )
        CHECK_EQUAL(healthExpect.status, 200, "health with Expect 200")
        CHECK_NOT_CONTAINS(String(decoding: healthExpect.raw, as: UTF8.self), "100 Continue", "health has no interim response")

        // Request head timeout returns 408 and the server stays healthy.
        let slowHead = try RawSocket(port: port)
        defer { slowHead.close() }
        try slowHead.send(Array("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n".utf8))
        let headStarted = Date()
        let headRaw = try slowHead.readToEOF(timeout: 5)
        let headElapsed = Date().timeIntervalSince(headStarted)
        let headResponse = try parseHTTPResponse(headRaw)
        CHECK_EQUAL(headResponse.status, 408, "head timeout status")
        CHECK_CONTAINS(String(decoding: headResponse.body, as: UTF8.self), "request timeout", "head timeout body")
        CHECK(headElapsed >= 0.5 && headElapsed <= 2.5, "head timeout elapsed \(headElapsed)")

        let healthAfter = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
        CHECK_EQUAL(healthAfter.status, 200, "healthy after head timeout")

        // Empty connection close and client RST do not hurt the server.
        let emptySocket = try RawSocket(port: port)
        emptySocket.close()
        let resetSocket = try RawSocket(port: port)
        let resetHead = (
            "POST /inference HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "X-D3200-Token: \(token)\r\n" +
            "Content-Type: \(body.contentType)\r\n" +
            "Content-Length: \(body.body.count)\r\n\r\n"
        )
        try resetSocket.send(Array(resetHead.utf8) + body.body)
        resetSocket.setLingerZero()
        resetSocket.close()
        sleepMilliseconds(100)
        let healthAfterReset = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
        CHECK_EQUAL(healthAfterReset.status, 200, "healthy after client reset")
        let textAfterReset = try inferenceText(
            try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token)
        )
        let resetSegments = parseSegments(textAfterReset)
        CHECK_EQUAL(resetSegments?.count, 1, "inference after client reset segments")
        CHECK_EQUAL(resetSegments?.first?.samples, 8000, "inference after client reset samples")
        checkCleanStderr(server.snapshotLines(), forbidden: [token, "seg1_"])
        CHECK(server.stdoutData().isEmpty, "raw protocol stdout empty")
    }
}

func testBackendFailureAndPartial() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("failure-model")
    let token = defaultTestToken
    try withServer(
        model: model,
        token: token,
        arguments: ["--idle-timeout", "30"],
        environment: ["PCM2TEXT_TEST_TRANSCRIBE_FAIL": "1"]
    ) { server in
        let port = try server.waitReady()
        let response = try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token)
        expectJSONError(response, status: 500, message: "requested transcribe failure", "backend failure 500")
        let health = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
        CHECK_EQUAL(health.status, 200, "healthy after backend 500")
        let again = try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token)
        expectJSONError(again, status: 500, message: "requested transcribe failure", "repeated backend 500")
        CHECK(server.isRunning, "server alive after backend failures")
        let lines = server.snapshotLines()
        let errorLines = lines.filter { $0.hasPrefix("pcm2text inference-error ") }
        CHECK_EQUAL(errorLines.count, 2, "two inference-error markers")
        for line in errorLines {
            let payload = try jsonObject(String(line.dropFirst("pcm2text inference-error ".count)))
            CHECK((jsonInt(payload["ms"]) ?? -1) >= 0, "inference-error ms")
            CHECK_EQUAL(payload["reason"] as? String, "requested transcribe failure", "inference-error reason")
        }
        CHECK(!lines.contains(where: { $0.hasPrefix("pcm2text inference ") }), "no success inference marker")
        checkCleanStderr(lines, forbidden: [token, "seg1_"])
        CHECK(server.stdoutData().isEmpty, "backend failure stdout empty")
    }

    for (partial, notice) in [("truncated", "output-truncated"), ("repetition", "output-repetition")] {
        try withServer(
            model: model,
            token: token,
            arguments: ["--idle-timeout", "30"],
            environment: [
                "PCM2TEXT_TEST_TRANSCRIBE_PARTIAL": partial,
                "PCM2TEXT_TEST_TRANSCRIPT_TEXT": "partial prefix",
            ]
        ) { server in
            let port = try server.waitReady()
            let response = try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token)
            CHECK_EQUAL(response.status, 200, "partial \(partial) status")
            let payload = try jsonObject(response.body)
            CHECK_EQUAL(payload["text"] as? String, "partial prefix", "partial \(partial) text")
            CHECK_EQUAL(payload["truncated"] as? Bool, true, "partial \(partial) truncated")
            CHECK_EQUAL(payload["notice"] as? String, notice, "partial \(partial) notice")
            let lines = server.snapshotLines()
            let inferenceLine = lines.last(where: { $0.hasPrefix("pcm2text inference ") })
            CHECK(inferenceLine != nil, "partial \(partial) inference marker")
            if let inferenceLine = inferenceLine {
                let logged = try jsonObject(String(inferenceLine.dropFirst("pcm2text inference ".count)))
                CHECK_EQUAL(logged["truncated"] as? Bool, true, "partial \(partial) logged truncated")
                CHECK_EQUAL(logged["notice"] as? String, notice, "partial \(partial) logged notice")
                CHECK((jsonInt(logged["ms"]) ?? -1) >= 0, "partial \(partial) logged ms")
            }
            checkCleanStderr(lines, forbidden: [token, "partial prefix"])
            CHECK(server.stdoutData().isEmpty, "partial \(partial) stdout empty")
        }
    }

    try withServer(
        model: model,
        token: token,
        arguments: ["--idle-timeout", "30"],
        environment: ["PCM2TEXT_TEST_TRANSCRIBE_PARTIAL": "truncated"]
    ) { server in
        let port = try server.waitReady()
        let response = try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token)
        CHECK_EQUAL(response.status, 200, "partial default text status")
        let payload = try jsonObject(response.body)
        let text = payload["text"] as? String ?? ""
        CHECK(text.hasPrefix("seg1_8000_auto"), "partial default text prefix")
        CHECK_EQUAL(payload["truncated"] as? Bool, true, "partial default text truncated")
        CHECK_EQUAL(payload["notice"] as? String, "output-truncated", "partial default text notice")
        checkCleanStderr(server.snapshotLines(), forbidden: [token, "seg1_"])
        CHECK(server.stdoutData().isEmpty, "partial default text stdout empty")
    }

    // Real-backend seam: generation token count at the effective cap must
    // surface as truncated/notice through the server response and log line.
    try withServer(
        model: model,
        token: token,
        arguments: ["--idle-timeout", "30"],
        environment: [
            "PCM2TEXT_TEST_TRANSCRIBE_GENERATION_TOKENS": "512",
            "PCM2TEXT_TEST_TRANSCRIBE_MAX_TOKENS": "512",
        ]
    ) { server in
        let port = try server.waitReady()
        let response = try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token)
        CHECK_EQUAL(response.status, 200, "generation cap status")
        let payload = try jsonObject(response.body)
        CHECK_EQUAL(payload["truncated"] as? Bool, true, "generation cap truncated")
        CHECK_EQUAL(payload["notice"] as? String, "output-truncated", "generation cap notice")
        let lines = server.snapshotLines()
        let inferenceLine = lines.last(where: { $0.hasPrefix("pcm2text inference ") })
        CHECK(inferenceLine != nil, "generation cap inference marker")
        if let inferenceLine = inferenceLine {
            let logged = try jsonObject(String(inferenceLine.dropFirst("pcm2text inference ".count)))
            CHECK_EQUAL(logged["truncated"] as? Bool, true, "generation cap logged truncated")
            CHECK_EQUAL(logged["notice"] as? String, "output-truncated", "generation cap logged notice")
        }
        checkCleanStderr(lines, forbidden: [token])
    }
    try withServer(
        model: model,
        token: token,
        arguments: ["--idle-timeout", "30"],
        environment: [
            "PCM2TEXT_TEST_TRANSCRIBE_GENERATION_TOKENS": "511",
            "PCM2TEXT_TEST_TRANSCRIBE_MAX_TOKENS": "512",
        ]
    ) { server in
        let port = try server.waitReady()
        let response = try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token)
        CHECK_EQUAL(response.status, 200, "generation below cap status")
        let payload = try jsonObject(response.body)
        CHECK_EQUAL(payload["notice"] as? String, nil, "generation below cap has no notice")
        CHECK_EQUAL(payload["truncated"] as? Bool, nil, "generation below cap not truncated")
    }
}

private final class TestBarrier: @unchecked Sendable {
    private let condition = NSCondition()
    private let count: Int
    private var arrived = 0

    init(count: Int) {
        self.count = count
    }

    func wait() {
        condition.lock()
        arrived += 1
        if arrived >= count {
            condition.broadcast()
        } else {
            let deadline = Date().addingTimeInterval(30)
            while arrived < count && condition.wait(until: deadline) {}
        }
        condition.unlock()
    }
}

private struct ConcurrentJob: Sendable {
    enum Kind: Sendable {
        case inference(Double)
        case health
        case badWAV
        case unauthorized
    }

    var index: Int
    var kind: Kind
}

private struct ConcurrentResult: Sendable {
    var index: Int
    var kind: String
    var status: Int
    var segments: [Segment]
    var seconds: Double?
    var error: String?
}

private final class ConcurrentCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [ConcurrentResult] = []

    func append(_ result: ConcurrentResult) {
        lock.lock()
        results.append(result)
        lock.unlock()
    }

    func snapshot() -> [ConcurrentResult] {
        lock.lock()
        defer { lock.unlock() }
        return results
    }
}

func testServerConcurrencyAndLargeResponse() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("concurrency-model")
    let token = defaultTestToken

    // Queue starvation: idle connections plus an unauthorized request with a
    // huge declared body must not block legitimate requests.
    try withServer(model: model, token: token, arguments: ["--idle-timeout", "30"]) { server in
        let port = try server.waitReady()
        var idleSockets: [RawSocket] = []
        defer { for socket in idleSockets { socket.close() } }
        for _ in 0..<12 {
            idleSockets.append(try RawSocket(port: port))
        }
        let raw = try RawSocket(port: port)
        idleSockets.append(raw)
        let head = (
            "POST /inference HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "X-D3200-Token: wrong\r\n" +
            "Content-Type: multipart/form-data; boundary=x\r\n" +
            "Content-Length: 2000000\r\n\r\n"
        )
        try raw.send(Array(head.utf8))
        let started = Date()
        let response = try raw.readFinalResponse(timeout: 3)
        let elapsed401 = Date().timeIntervalSince(started)
        CHECK_EQUAL(response.status, 401, "starvation 401 status")
        CHECK_EQUAL(response.header("connection"), "close", "starvation 401 closes")
        CHECK(elapsed401 < 0.5, "starvation 401 fast (\(elapsed401)s)")
        let healthStart = Date()
        let health = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token), timeout: 3)
        let healthElapsed = Date().timeIntervalSince(healthStart)
        CHECK_EQUAL(health.status, 200, "health not starved")
        CHECK(healthElapsed < 1.5, "health fast under load (\(healthElapsed)s)")

        // Sequential requests first, then a barrier-synchronized batch.
        let a = try inferenceText(try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token))
        let b = try inferenceText(try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token))
        guard let segA = parseSegments(a)?.first, let segB = parseSegments(b)?.first else {
            CHECK(false, "sequential segment parse")
            return
        }
        CHECK_EQUAL(segA.samples, 8000, "sequential A samples")
        CHECK_EQUAL(segB.samples, 8000, "sequential B samples")

        let jobs: [ConcurrentJob] = [
            ConcurrentJob(index: 0, kind: .inference(0.2)),
            ConcurrentJob(index: 1, kind: .inference(0.4)),
            ConcurrentJob(index: 2, kind: .inference(0.6)),
            ConcurrentJob(index: 3, kind: .inference(0.8)),
            ConcurrentJob(index: 4, kind: .health),
            ConcurrentJob(index: 5, kind: .badWAV),
            ConcurrentJob(index: 6, kind: .unauthorized),
            ConcurrentJob(index: 7, kind: .inference(0.3)),
        ]
        let barrier = TestBarrier(count: jobs.count)
        let collector = ConcurrentCollector()
        let group = DispatchGroup()
        for job in jobs {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                barrier.wait()
                do {
                    switch job.kind {
                    case .inference(let seconds):
                        let response = try postInference(
                            port: port,
                            wav: shortWAV(seconds: seconds),
                            token: token,
                            timeout: 40
                        )
                        let kind = "inference"
                        if response.status == 200, let text = try? inferenceText(response) {
                            collector.append(ConcurrentResult(
                                index: job.index,
                                kind: kind,
                                status: response.status,
                                segments: parseSegments(text) ?? [],
                                seconds: seconds,
                                error: nil
                            ))
                        } else {
                            collector.append(ConcurrentResult(
                                index: job.index,
                                kind: kind,
                                status: response.status,
                                segments: [],
                                seconds: seconds,
                                error: "unexpected status \(response.status)"
                            ))
                        }
                    case .health:
                        let response = try httpRequest(
                            port: port,
                            method: "GET",
                            path: "/health",
                            headers: authHeaders(token),
                            timeout: 40
                        )
                        collector.append(ConcurrentResult(
                            index: job.index,
                            kind: "health",
                            status: response.status,
                            segments: [],
                            seconds: nil,
                            error: nil
                        ))
                    case .badWAV:
                        let response = try postInference(
                            port: port,
                            wav: Array("not-a-wav".utf8),
                            token: token,
                            timeout: 40
                        )
                        collector.append(ConcurrentResult(
                            index: job.index,
                            kind: "bad_wav",
                            status: response.status,
                            segments: [],
                            seconds: nil,
                            error: nil
                        ))
                    case .unauthorized:
                        let response = try postInference(
                            port: port,
                            wav: shortWAV(seconds: 0.2),
                            token: "wrong-concurrent",
                            timeout: 40
                        )
                        collector.append(ConcurrentResult(
                            index: job.index,
                            kind: "unauthorized",
                            status: response.status,
                            segments: [],
                            seconds: nil,
                            error: nil
                        ))
                    }
                } catch {
                    collector.append(ConcurrentResult(
                        index: job.index,
                        kind: "error",
                        status: -1,
                        segments: [],
                        seconds: nil,
                        error: "\(error)"
                    ))
                }
            }
        }
        let waitResult = group.wait(timeout: .now() + 50)
        CHECK(waitResult == .success, "concurrent workers finished")
        let results = collector.snapshot().sorted { $0.index < $1.index }
        CHECK_EQUAL(results.count, jobs.count, "concurrent result count")
        var callIndexes: [Int] = [segA.index, segB.index]
        for result in results {
            if let error = result.error {
                CHECK(false, "concurrent job \(result.index) failed: \(error)")
                continue
            }
            switch result.kind {
            case "inference":
                CHECK_EQUAL(result.status, 200, "concurrent inference \(result.index) status")
                CHECK_EQUAL(result.segments.count, 1, "concurrent inference \(result.index) segments")
                if let seconds = result.seconds, let segment = result.segments.first {
                    let expected = Int((seconds * 16000.0).rounded())
                    CHECK_EQUAL(segment.samples, expected, "concurrent inference \(result.index) samples")
                    callIndexes.append(segment.index)
                }
            case "health":
                CHECK_EQUAL(result.status, 200, "concurrent health status")
            case "bad_wav":
                CHECK(result.status >= 400 && result.status < 500, "concurrent bad wav status \(result.status)")
            case "unauthorized":
                CHECK_EQUAL(result.status, 401, "concurrent unauthorized status")
            default:
                CHECK(false, "unexpected concurrent kind \(result.kind)")
            }
        }
        CHECK_EQUAL(callIndexes.sorted(), Array(1...callIndexes.count), "backend call indexes are unique sequential")
        let finalHealth = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
        CHECK_EQUAL(finalHealth.status, 200, "health after concurrency")
        CHECK(server.isRunning, "server alive after concurrency")
        checkCleanStderr(server.snapshotLines(), forbidden: [token, "seg1_", "seg2_"])
        CHECK(server.stdoutData().isEmpty, "concurrency stdout empty")
    }

    // A large response to a client that never reads must not block idle exit.
    let huge = String(repeating: "a", count: 600_000)
    do {
        let server = try TestServer(
            model: model,
            token: token,
            arguments: ["--idle-timeout", "1"],
            environment: ["PCM2TEXT_TEST_TRANSCRIPT_TEXT": huge]
        )
        try server.start()
        defer { server.stop() }
        let port = try server.waitReady()
        let socket = try RawSocket(port: port)
        defer { socket.close() }
        let body = buildMultipart(wav: shortWAV(seconds: 0.5))
        let head = (
            "POST /inference HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "X-D3200-Token: \(token)\r\n" +
            "Content-Type: \(body.contentType)\r\n" +
            "Content-Length: \(body.body.count)\r\n\r\n"
        )
        try socket.send(Array(head.utf8) + body.body)
        sleepMilliseconds(300)
        let started = Date()
        let status = try server.waitForExit(timeout: 4.0)
        let elapsed = Date().timeIntervalSince(started)
        CHECK_EQUAL(status, 0, "large response idle exit code")
        CHECK(elapsed < 3.5, "large unread response idle exit fast (\(elapsed)s)")
        CHECK(server.snapshotLines().contains("pcm2text idle-exit"), "large response idle-exit marker")
    }
    do {
        let server = try TestServer(
            model: model,
            token: token,
            arguments: ["--idle-timeout", "0"],
            environment: ["PCM2TEXT_TEST_TRANSCRIPT_TEXT": huge]
        )
        try server.start()
        defer { server.stop() }
        let port = try server.waitReady()
        let socket = try RawSocket(port: port)
        defer { socket.close() }
        let body = buildMultipart(wav: shortWAV(seconds: 0.5))
        let head = (
            "POST /inference HTTP/1.1\r\n" +
            "Host: 127.0.0.1\r\n" +
            "X-D3200-Token: \(token)\r\n" +
            "Content-Type: \(body.contentType)\r\n" +
            "Content-Length: \(body.body.count)\r\n\r\n"
        )
        try socket.send(Array(head.utf8) + body.body)
        sleepMilliseconds(300)
        let started = Date()
        server.sendSignal(SIGTERM)
        let status = try server.waitForExit(timeout: 3.0)
        let elapsed = Date().timeIntervalSince(started)
        CHECK_EQUAL(status, 0, "large response SIGTERM exit code")
        CHECK(elapsed < 2.0, "large unread response SIGTERM fast (\(elapsed)s)")
        CHECK(
            server.snapshotLines().contains(where: { $0.hasPrefix("pcm2text signal-exit ") }),
            "large response signal-exit marker"
        )
    }
}

func testMaxSecondsLimit() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("max-seconds-model")
    let token = defaultTestToken
    try withServer(
        model: model,
        token: token,
        arguments: ["--max-seconds", "1", "--idle-timeout", "30"]
    ) { server in
        let port = try server.waitReady()
        let first = try inferenceText(
            try postInference(port: port, wav: shortWAV(seconds: 0.5), token: token)
        )
        CHECK_EQUAL(first, "seg1_8000_auto", "0.5s clip accepted under max-seconds 1")
        let exact = try inferenceText(
            try postInference(port: port, wav: shortWAV(seconds: 1.0), token: token)
        )
        CHECK_EQUAL(exact, "seg2_16000_auto", "1.0s clip accepted at boundary")
        let tooLong = try postInference(port: port, wav: shortWAV(seconds: 1.25), token: token)
        expectJSONError(tooLong, status: 400, message: "audio too long", "clip over max-seconds")
        let after = try inferenceText(
            try postInference(port: port, wav: shortWAV(seconds: 0.25), token: token)
        )
        CHECK_EQUAL(after, "seg3_4000_auto", "backend not invoked for audio too long")
        checkCleanStderr(server.snapshotLines(), forbidden: [token, "seg1_"])
    }
    try withServer(
        model: model,
        token: token,
        arguments: ["--max-seconds", "0", "--idle-timeout", "30"]
    ) { server in
        let port = try server.waitReady()
        let text = try inferenceText(
            try postInference(port: port, wav: shortWAV(seconds: 2.0), token: token)
        )
        CHECK_EQUAL(text, "seg1_32000_auto", "max-seconds 0 disables duration check")
    }
}

private func rawInferencePayload(
    wav: [UInt8],
    token: String,
    priority: String?,
    path: String = "/inference"
) -> [UInt8] {
    let pieces = buildMultipart(wav: wav)
    var head = "POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
    head += "X-D3200-Token: \(token)\r\n"
    head += "Content-Type: \(pieces.contentType)\r\n"
    head += "Content-Length: \(pieces.body.count)\r\n"
    if let priority {
        head += "X-D3200-Priority: \(priority)\r\n"
    }
    head += "\r\n"
    var payload = Array(head.utf8)
    payload.append(contentsOf: pieces.body)
    return payload
}

func testInferenceSchedulerIntegration() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("priority-model", modelType: "qwen3_asr", quantBits: 8)
    let token = defaultTestToken

    try withServer(
        model: model,
        token: token,
        arguments: ["--idle-timeout", "30"],
        environment: [
            "PCM2TEXT_TEST_MAX_AUDIO_MS": "30000",
            "PCM2TEXT_TEST_TRANSCRIBE_DELAY_MS": "400",
            "PCM2TEXT_TEST_TRACE_START": "1",
            "PCM2TEXT_TEST_TRACE_RELEASE": "1",
        ]
    ) { server in
        let port = try server.waitReady()
        let longWAV = buildWAV(pcm: tonePCM(seconds: 60.0))
        let shortWAVData = shortWAV(seconds: 0.5)

        // Offline A holds inference ownership across several chunks.
        let socketA = try RawSocket(port: port)
        defer { socketA.close() }
        try socketA.send(rawInferencePayload(wav: longWAV, token: token, priority: "offline"))
        guard server.waitForLine(timeout: 5.0, matching: { $0 == "pcm2text backend-start 1" }) != nil else {
            CHECK(false, "offline A did not start first chunk")
            return
        }

        // Offline B queues first, then live C queues behind it.
        let socketB = try RawSocket(port: port)
        defer { socketB.close() }
        try socketB.send(rawInferencePayload(wav: shortWAVData, token: token, priority: nil))
        sleepMilliseconds(120)
        let socketC = try RawSocket(port: port)
        defer { socketC.close() }
        try socketC.send(rawInferencePayload(wav: shortWAVData, token: token, priority: "live"))

        let responseC = try parseHTTPResponse(try socketC.readToEOF(timeout: 10))
        let textC = try inferenceText(responseC, label: "live C")
        let segmentsC = parseSegments(textC) ?? []
        CHECK_EQUAL(segmentsC.count, 1, "live C single segment")
        CHECK_EQUAL(segmentsC.first?.index, 2, "live C runs in offline A chunk gap")

        let responseA = try parseHTTPResponse(try socketA.readToEOF(timeout: 10))
        let textA = try inferenceText(responseA, label: "offline A")
        let segmentsA = parseSegments(textA) ?? []
        CHECK(segmentsA.count >= 3, "offline A split into at least three chunks (\(segmentsA.count))")
        CHECK_EQUAL(segmentsA.first?.index, 1, "offline A first chunk call")
        if segmentsA.count >= 2 {
            CHECK_EQUAL(segmentsA[1].index, 3, "offline A resumes after live C")
        }

        let responseB = try parseHTTPResponse(try socketB.readToEOF(timeout: 10))
        let textB = try inferenceText(responseB, label: "offline B")
        let segmentsB = parseSegments(textB) ?? []
        CHECK_EQUAL(segmentsB.count, 1, "offline B single segment")
        CHECK_EQUAL(
            segmentsB.first?.index,
            segmentsA.count + 2,
            "queued offline B runs after live C and offline A"
        )
        CHECK(
            waitForCondition(timeout: 3.0) {
                server.snapshotLines().filter { $0 == "pcm2text backend-cache-release" }.count == 2
            },
            "offline A and B release backend cache"
        )

        // A draft request while offline inference owns the backend returns
        // 503 busy quickly and never invokes the backend.
        let beforeOwnerStarts = server.snapshotLines().filter {
            $0.hasPrefix("pcm2text backend-start ")
        }.count
        let ownerSocket = try RawSocket(port: port)
        defer { ownerSocket.close() }
        try ownerSocket.send(rawInferencePayload(wav: shortWAVData, token: token, priority: "offline"))
        guard server.waitForLine(
            timeout: 5.0,
            matching: { $0 == "pcm2text backend-start \(beforeOwnerStarts + 1)" }
        ) != nil else {
            CHECK(false, "draft owner did not start")
            return
        }
        let draftStarted = Date()
        let draftResponse = try postInference(
            port: port,
            wav: shortWAVData,
            token: token,
            timeout: 5,
            extraHeaders: [("X-D3200-Priority", "draft")]
        )
        let draftElapsed = Date().timeIntervalSince(draftStarted)
        CHECK_EQUAL(draftResponse.status, 503, "draft busy status")
        let draftPayload = try jsonObject(draftResponse.body)
        CHECK_EQUAL(draftPayload["error"] as? String, "busy", "draft busy error body")
        CHECK(draftElapsed < 0.3, "draft busy returns fast (\(draftElapsed)s)")
        let ownerResponse = try parseHTTPResponse(try ownerSocket.readToEOF(timeout: 10))
        _ = try inferenceText(ownerResponse, label: "offline draft owner")
        let afterBusyDraftStarts = server.snapshotLines().filter {
            $0.hasPrefix("pcm2text backend-start ")
        }.count
        CHECK_EQUAL(
            afterBusyDraftStarts,
            beforeOwnerStarts + 1,
            "busy draft did not enter backend"
        )

        // Draft works while idle and does not release offline caches.
        let draftIdleResponse = try postInference(
            port: port,
            wav: shortWAV(seconds: 0.4),
            token: token,
            timeout: 5,
            extraHeaders: [("X-D3200-Priority", "draft")]
        )
        let draftIdleText = try inferenceText(draftIdleResponse, label: "idle draft")
        let draftIdleSegments = parseSegments(draftIdleText) ?? []
        CHECK_EQUAL(draftIdleSegments.count, 1, "idle draft single segment")
        CHECK_EQUAL(
            draftIdleSegments.first?.index,
            afterBusyDraftStarts + 1,
            "idle draft backend call index"
        )
        CHECK(
            waitForCondition(timeout: 3.0) {
                server.snapshotLines().filter { $0 == "pcm2text backend-cache-release" }.count == 3
            },
            "only offline requests release backend cache"
        )
        let allStarts = server.snapshotLines().filter { $0.hasPrefix("pcm2text backend-start ") }
        CHECK_EQUAL(allStarts.count, afterBusyDraftStarts + 1, "backend start trace count")
        checkCleanStderr(server.snapshotLines(), forbidden: [token, "seg1_"])
        CHECK(server.stdoutData().isEmpty, "scheduler integration stdout empty")
        CHECK(server.isRunning, "scheduler integration server alive")
    }
}

func testEscapingNoLeakNoFiles() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("leak-model")
    let workdir = try workspace.emptyDirectory("cwd")
    let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    let token = "TOKEN_SENTINEL_" + nonce
    let decorated = "  pad TRANSCRIPT_SENTINEL_\(nonce) \"quote\" back\\slash\nsecond-line\ttab caf\u{E9} tail  "
    let expected = decorated.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
    let audioMarker = "AUDIO_SENTINEL_" + nonce
    var pcm = Array(audioMarker.utf8)
    if pcm.count % 2 == 1 {
        pcm.append(0x5F)
    }
    pcm.append(contentsOf: [UInt8](repeating: 0, count: 8000 * 2))
    let wav = buildWAV(pcm: pcm)

    try withServer(
        model: model,
        token: token,
        arguments: ["--idle-timeout", "30"],
        environment: ["PCM2TEXT_TEST_TRANSCRIPT_TEXT": decorated],
        workingDirectory: workdir
    ) { server in
        let port = try server.waitReady()
        let response = try postInference(port: port, wav: wav, token: token)
        CHECK_EQUAL(response.status, 200, "escaped transcript status")
        let payload = try jsonObject(response.body)
        CHECK_EQUAL(payload["text"] as? String, expected, "escaped transcript text trimmed")
        let rawBody = String(decoding: response.body, as: UTF8.self)
        CHECK_CONTAINS(rawBody, "\\\"", "response escapes quotes")
        CHECK_CONTAINS(rawBody, "\\n", "response escapes newline")
        CHECK_CONTAINS(rawBody, "\\\\", "response escapes backslash")
        CHECK_NOT_CONTAINS(rawBody, "\n", "response has no raw newline")
        CHECK_NOT_CONTAINS(rawBody, "\r", "response has no raw carriage return")
        CHECK_NOT_CONTAINS(rawBody, token, "response has no token")

        let wrong = "WRONG_SENTINEL_" + nonce
        let rejected = try postInference(port: port, wav: shortWAV(seconds: 0.2), token: wrong)
        expectUnauthorized(rejected, "wrong token with sentinel")
        let health = try httpRequest(port: port, method: "GET", path: "/health", headers: authHeaders(token))
        CHECK_EQUAL(health.status, 200, "health ok in leak test")

        let lines = server.snapshotLines()
        let forbidden = [
            token,
            decorated,
            "TRANSCRIPT_SENTINEL_\(nonce)",
            audioMarker,
            Array(audioMarker.utf8).map { String(format: "%02x", $0) }.joined(),
            Data(audioMarker.utf8).base64EncodedString(),
            Data(expected.utf8).base64EncodedString(),
            wrong,
            "pad",
            "quote",
            "backslash",
            "second-line",
            "caf",
        ]
        checkCleanStderr(lines, forbidden: forbidden)
        CHECK(server.stdoutData().isEmpty, "leak test stdout empty")
        CHECK(server.isRunning, "leak test server alive")
    }

    let leftovers = try FileManager.default.contentsOfDirectory(atPath: workdir.path)
    CHECK(leftovers.isEmpty, "helper created no files in cwd: \(leftovers)")
}

func testTimedInferenceIntegration() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("timed-model", modelType: "qwen3_asr", quantBits: 8)
    let token = defaultTestToken
    try withServer(model: model, token: token, arguments: ["--idle-timeout", "30"]) { server in
        let port = try server.waitReady()
        let wav = buildWAV(pcm: periodicPCM(seconds: 6.0))

        let response = try postInference(
            port: port,
            wav: wav,
            fields: [("timestamps", "1")],
            token: token
        )
        CHECK_EQUAL(response.status, 200, "timed status")
        let payload = try jsonObject(response.body)
        let segments = payload["segments"] as? [[String: Any]] ?? []
        CHECK_EQUAL(segments.count, 2, "timed segments count")
        var parts: [String] = []
        var previousEnd = 0
        for (index, segment) in segments.enumerated() {
            let start = jsonInt(segment["start_ms"]) ?? -1
            let end = jsonInt(segment["end_ms"]) ?? -1
            let text = jsonString(segment["text"]) ?? ""
            CHECK(start >= previousEnd, "timed segment \(index) start ordered")
            CHECK(end > start, "timed segment \(index) positive range")
            CHECK(end <= 6000, "timed segment \(index) within duration")
            CHECK(text.hasPrefix("seg\(index + 1)_"), "timed segment \(index) text: \(text)")
            let fields = text.split(separator: "_")
            if fields.count >= 2, let samples = Int(fields[1]) {
                CHECK_EQUAL(end - start, samples * 1000 / 16000, "timed segment \(index) exact range")
            } else {
                CHECK(false, "timed segment \(index) sample count in text: \(text)")
            }
            parts.append(text)
            previousEnd = end
        }
        CHECK_EQUAL(jsonString(payload["text"]), parts.joined(separator: " "), "timed text joins segments")
        CHECK(payload["truncated"] == nil, "timed no truncated flag")

        let plainResponse = try postInference(port: port, wav: wav, token: token)
        let plainPayload = try jsonObject(plainResponse.body)
        CHECK(plainPayload["segments"] == nil, "default response keeps no segments key")
        CHECK_EQUAL(jsonString(plainPayload["text"]), "seg3_96000_auto", "default path stays single request")

        let silentResponse = try postInference(
            port: port,
            wav: buildWAV(pcm: silencePCM(seconds: 1.0)),
            fields: [("timestamps", "1")],
            token: token
        )
        CHECK_EQUAL(silentResponse.status, 200, "timed silence status")
        let silentPayload = try jsonObject(silentResponse.body)
        let silentSegments = silentPayload["segments"] as? [[String: Any]] ?? []
        CHECK_EQUAL(silentSegments.count, 0, "timed silence empty segments")
        CHECK_EQUAL(jsonString(silentPayload["text"]), "", "timed silence empty text")
    }
}

func testTimedInferenceModelMax() throws {
    let workspace = try TestWorkspace()
    let model = try workspace.model("timed-max-model", modelType: "qwen3_asr", quantBits: 8)
    let token = defaultTestToken
    try withServer(
        model: model,
        token: token,
        arguments: ["--idle-timeout", "30"],
        environment: ["PCM2TEXT_TEST_MAX_AUDIO_MS": "12000"]
    ) { server in
        let port = try server.waitReady()
        let wav = buildWAV(pcm: tonePCM(seconds: 25.0))
        let response = try postInference(
            port: port,
            wav: wav,
            fields: [("timestamps", "1")],
            token: token
        )
        CHECK_EQUAL(response.status, 200, "timed max status")
        let payload = try jsonObject(response.body)
        let segments = payload["segments"] as? [[String: Any]] ?? []
        CHECK(segments.count >= 2, "timed max model splits long audio")
        for (index, segment) in segments.enumerated() {
            let start = jsonInt(segment["start_ms"]) ?? -1
            let end = jsonInt(segment["end_ms"]) ?? -1
            CHECK(end - start <= 12000, "timed max segment \(index) within model max: \(end - start)")
        }
    }
}
