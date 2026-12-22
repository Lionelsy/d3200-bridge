import Darwin
import Foundation

func jsonErrorBody(_ message: String) -> String {
    return "{\"error\":\(jsonString(message))}"
}

private func trimFieldWS(_ value: String) -> String {
    let scalars = value.unicodeScalars
    var start = scalars.startIndex
    var end = scalars.endIndex
    func isTrimmed(_ scalar: UnicodeScalar) -> Bool {
        return scalar == " " || scalar == "\t" || scalar == "\r" || scalar == "\n"
    }
    while start < end && isTrimmed(scalars[start]) {
        start = scalars.index(after: start)
    }
    while end > start {
        let previous = scalars.index(before: end)
        if isTrimmed(scalars[previous]) {
            end = previous
        } else {
            break
        }
    }
    return String(scalars[start..<end])
}

private func lowerASCIIField(_ value: String) -> String {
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

final class RuntimeState: @unchecked Sendable {
    enum Step {
        case loading
        case ready
        case failed
    }

    private let lock = NSLock()
    private var step: Step = .loading
    private var errorText = ""
    private var info = BackendInfo()
    private var loadMs: Int64 = 0
    private var readyTimeNs: UInt64 = 0

    func stepValue() -> Step {
        lock.lock()
        defer { lock.unlock() }
        return step
    }

    func isLoading() -> Bool {
        return stepValue() == .loading
    }

    func isReady() -> Bool {
        return stepValue() == .ready
    }

    func backendInfo() -> BackendInfo {
        lock.lock()
        defer { lock.unlock() }
        return info
    }

    func maxAudioMs() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return step == .ready ? info.maxAudioMs : 0
    }

    func failureReason() -> String {
        lock.lock()
        defer { lock.unlock() }
        return errorText
    }

    func stepAndReadyTime() -> (Step, UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (step, readyTimeNs)
    }

    func setReady(info: BackendInfo, loadMs: Int, readyTimeNs: UInt64) {
        lock.lock()
        self.info = info
        self.loadMs = Int64(loadMs)
        self.readyTimeNs = readyTimeNs
        self.errorText = ""
        self.step = .ready
        lock.unlock()
    }

    func setFailed(reason: String) {
        lock.lock()
        self.errorText = reason
        self.step = .failed
        lock.unlock()
    }
}

struct InferenceResult {
    var status: Int
    var body: String
    var aborted: Bool

    static func badRequest(_ message: String) -> InferenceResult {
        return InferenceResult(status: 400, body: jsonErrorBody(message), aborted: false)
    }

    static func abortedResult() -> InferenceResult {
        return InferenceResult(status: 500, body: "", aborted: true)
    }
}

private func fieldString(_ body: [UInt8], _ part: MultipartPart) -> String {
    guard part.dataOffset >= 0, part.dataSize >= 0 else { return "" }
    guard part.dataOffset <= body.count, part.dataSize <= body.count - part.dataOffset else {
        return ""
    }
    return String(decoding: body[part.dataOffset..<(part.dataOffset + part.dataSize)], as: UTF8.self)
}

func processInference(
    request: Request,
    options: Options,
    backend: any TranscriptionBackend,
    runtime: RuntimeState
) -> InferenceResult {
    let start = DispatchTime.now().uptimeNanoseconds
    func elapsedMs() -> Int {
        return Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }

    let boundaryResult = parseMultipartBoundary(request.header("content-type"))
    let boundary: String
    switch boundaryResult {
    case .success(let value):
        boundary = value
    case .failure(let error):
        return .badRequest(error.text)
    }
    let bodyResult = parseMultipartBody(request.body, boundary: boundary)
    let parts: [MultipartPart]
    switch bodyResult {
    case .success(let value):
        parts = value
    case .failure(let error):
        return .badRequest(error.text)
    }

    var filePart: MultipartPart?
    var haveLanguageField = false
    var languageText = ""
    var responseFormatText = ""
    var haveContextField = false
    var contextText = ""
    var haveNormalizeField = false
    var normalizeText = ""
    for part in parts {
        switch part.name {
        case "file":
            if filePart == nil {
                filePart = part
            }
        case "language":
            haveLanguageField = true
            languageText = fieldString(request.body, part)
        case "response_format":
            responseFormatText = fieldString(request.body, part)
        case "context":
            haveContextField = true
            contextText = fieldString(request.body, part)
        case "normalize_punctuation":
            haveNormalizeField = true
            normalizeText = fieldString(request.body, part)
        default:
            break
        }
    }

    let format = lowerASCIIField(trimFieldWS(responseFormatText))
    if !format.isEmpty && format != "json" {
        return .badRequest("unsupported response_format")
    }
    guard let filePart, filePart.dataSize > 0 else {
        return .badRequest("missing file field")
    }
    guard filePart.dataOffset >= 0,
          filePart.dataOffset <= request.body.count,
          filePart.dataSize <= request.body.count - filePart.dataOffset
    else {
        return .badRequest("missing file field")
    }

    var effectiveLanguage = options.language
    if haveLanguageField {
        let candidate = trimFieldWS(languageText)
        if !candidate.isEmpty {
            effectiveLanguage = candidate
        }
    }
    if !isValidLanguageToken(effectiveLanguage) {
        return .badRequest("invalid language")
    }
    let info = runtime.backendInfo()
    let mappedLanguage: String?
    switch LanguageMapper.resolve(effectiveLanguage, family: info.family) {
    case .success(let value):
        mappedLanguage = value
    case .failure(let error):
        return .badRequest(error.message)
    }

    let normalizePunctuation: Bool
    switch PunctuationNormalizer.resolveOption(
        haveNormalizeField ? normalizeText : nil,
        family: info.family
    ) {
    case .success(let value):
        normalizePunctuation = value
    case .failure(let error):
        return .badRequest(error.message)
    }

    if options.context.utf8.count > ServerLimits.maxContextBytes {
        return .badRequest("context too long")
    }
    let multipartContext = haveContextField ? trimFieldWS(contextText) : ""
    if multipartContext.utf8.count > ServerLimits.maxContextBytes {
        return .badRequest("context too long")
    }
    var effectiveContext = ""
    if info.contextSupported {
        effectiveContext = options.context
        if haveContextField, !multipartContext.isEmpty {
            effectiveContext = multipartContext
        }
    }

    let samples: [Float]
    switch parseWav16kMonoPCM16(
        request.body,
        offset: filePart.dataOffset,
        count: filePart.dataSize
    ) {
    case .success(let value):
        samples = value
    case .failure(let error):
        return .badRequest(error.text)
    }

    if options.maxSeconds > 0
        && Int64(samples.count) > Int64(options.maxSeconds) * 16000
    {
        return .badRequest("audio too long")
    }

    let kDefaultSplitThresholdMs: Int64 = 600000
    var vadConfig = VadConfig(
        sampleRate: 16000,
        frameMs: 20,
        rmsThreshold: 0.01,
        minGapMs: 200,
        minIslandMs: 100,
        hangoverMs: 100,
        splitThresholdMs: kDefaultSplitThresholdMs,
        maxChunkMs: 180000,
        splitWindowMs: 2000
    )
    let modelMaxMs = runtime.maxAudioMs()
    if modelMaxMs > 0 && modelMaxMs < kDefaultSplitThresholdMs {
        var clamped = (modelMaxMs * 9) / 10
        if clamped < 1000 {
            clamped = 1000
        }
        if clamped < Int64(vadConfig.maxChunkMs) {
            vadConfig.maxChunkMs = Int(clamped)
        }
        vadConfig.splitThresholdMs = min(kDefaultSplitThresholdMs, Int64(vadConfig.maxChunkMs))
    }

    let vad = splitAudio(samples, config: vadConfig)
    if vad.applied {
        var line = "{\"chunks\":\(vad.chunks.count)"
        line += ",\"duration_ms\":\(vad.durationMs)"
        line += ",\"threshold_ms\":\(vadConfig.splitThresholdMs)"
        line += ",\"max_chunk_ms\":\(vadConfig.maxChunkMs)"
        line += ",\"chunk_ms\":["
        for (index, chunk) in vad.chunks.enumerated() {
            if index > 0 {
                line += ","
            }
            line += "\(chunk.count * 1000 / 16000)"
        }
        line += "]}"
        logMarker("vad", line)
    }

    var joined = ""
    var partialNotice = ""
    for chunk in vad.chunks {
        if isShutdownRequested() {
            return .abortedResult()
        }
        if chunk.count == 0 || chunk.start < 0 || chunk.start + chunk.count > samples.count {
            continue
        }
        let chunkSamples = Array(samples[chunk.start..<(chunk.start + chunk.count)])
        let result: BackendTranscription
        do {
            result = try backend.transcribe(
                samples: chunkSamples,
                language: mappedLanguage,
                context: effectiveContext
            )
        } catch {
            if isShutdownRequested() {
                return .abortedResult()
            }
            let ms = elapsedMs()
            let reason = backendTranscriptionReason(error)
            logMarker(
                "inference-error",
                "{\"ms\":\(ms),\"reason\":\(jsonString(reason))}"
            )
            return InferenceResult(
                status: 500,
                body: jsonErrorBody(reason),
                aborted: false
            )
        }
        if let notice = result.notice, !notice.isEmpty, partialNotice.isEmpty {
            partialNotice = notice
        }
        let trimmed = trimFieldWS(result.text)
        if !trimmed.isEmpty {
            if !joined.isEmpty {
                joined += " "
            }
            joined += trimmed
        }
    }
    if isShutdownRequested() {
        return .abortedResult()
    }
    if normalizePunctuation {
        joined = PunctuationNormalizer.normalizeChinese(joined)
    }
    let ms = elapsedMs()
    if !partialNotice.isEmpty {
        logMarker(
            "inference",
            "{\"ms\":\(ms),\"truncated\":true,\"notice\":\(jsonString(partialNotice))}"
        )
        let body = "{\"text\":\(jsonString(joined)),\"truncated\":true,\"notice\":\(jsonString(partialNotice))}"
        return InferenceResult(status: 200, body: body, aborted: false)
    }
    logMarker("inference", "{\"ms\":\(ms)}")
    let body = "{\"text\":\(jsonString(joined))}"
    return InferenceResult(status: 200, body: body, aborted: false)
}

func handleConnection(
    connection: Connection,
    token: String,
    options: Options,
    backend: any TranscriptionBackend,
    runtime: RuntimeState,
    inferenceLock: NSLock,
    idle: IdleState
) {
    if isShutdownRequested() {
        return
    }
    var request = Request()
    let head = connection.readHead(&request)
    switch head {
    case .closed, .interrupted:
        return
    case .timeout:
        _ = connection.sendResponse(status: 408, body: jsonErrorBody("request timeout"))
        return
    case .tooLarge:
        _ = connection.sendResponse(status: 431, body: jsonErrorBody("request headers too large"))
        return
    case .badRequest:
        _ = connection.sendResponse(status: 400, body: jsonErrorBody("bad request"))
        return
    case .ok:
        break
    }

    let presentedToken = request.header("x-d3200-token")
    if presentedToken.isEmpty || !constantTimeEquals(presentedToken, token) {
        _ = connection.sendResponse(status: 401, body: jsonErrorBody("unauthorized"))
        connection.discardAvailable()
        return
    }
    connection.markAuthenticated()
    let activeRequest = ActiveRequestGuard(
        idle: idle,
        timeoutSeconds: options.idleTimeoutSeconds,
        refreshIdleDeadline: {
            connection.refreshIdleDeadline(timeoutSeconds: options.idleTimeoutSeconds)
        },
        isCompleted: {
            connection.authenticated && !connection.cancelled && !connection.timedOut
        }
    )
    defer {
        activeRequest.finish()
    }

    var path = request.target
    if let query = path.firstIndex(of: "?") {
        path = String(path[..<query])
    }

    if request.method == "GET" && path == "/health" {
        let ready = runtime.isReady()
        _ = connection.sendResponse(
            status: ready ? 200 : 503,
            body: ready ? "{\"status\":\"ok\"}" : "{\"status\":\"loading model\"}"
        )
        connection.drainBounded(request)
        return
    }

    if path == "/inference" || path == "/v1/audio/transcriptions" {
        if request.method != "POST" {
            _ = connection.sendResponse(
                status: 405,
                body: jsonErrorBody("method not allowed"),
                extraHeaders: "Allow: POST\r\n"
            )
            connection.drainBounded(request)
            return
        }
        if !runtime.isReady() {
            _ = connection.sendResponse(status: 503, body: jsonErrorBody("loading model"))
            connection.drainBounded(request)
            return
        }
        if expect100Continue(request) {
            if !connection.send100Continue() {
                return
            }
        }
        let bodyResult = connection.readBody(&request)
        if !bodyResult.ok {
            if connection.cancelled {
                return
            }
            let status = bodyResult.status != 0 ? bodyResult.status : 400
            let message = bodyResult.error.isEmpty ? "bad request" : bodyResult.error
            _ = connection.sendResponse(status: status, body: jsonErrorBody(message))
            return
        }
        if connection.cancelled || isShutdownRequested() {
            return
        }
        inferenceLock.lock()
        let result = processInference(
            request: request,
            options: options,
            backend: backend,
            runtime: runtime
        )
        inferenceLock.unlock()
        if result.aborted {
            return
        }
        connection.refreshIdleDeadline(timeoutSeconds: options.idleTimeoutSeconds)
        _ = connection.sendResponse(status: result.status, body: result.body)
        return
    }

    if path == "/health" {
        _ = connection.sendResponse(
            status: 405,
            body: jsonErrorBody("method not allowed"),
            extraHeaders: "Allow: GET\r\n"
        )
        connection.drainBounded(request)
        return
    }

    _ = connection.sendResponse(status: 404, body: jsonErrorBody("not found"))
    connection.drainBounded(request)
}

final class ServerContext: @unchecked Sendable {
    let options: Options
    let token: String
    let backend: any TranscriptionBackend
    let runtime: RuntimeState
    let idle: IdleState
    let inferenceLock = NSLock()

    init(
        options: Options,
        token: String,
        backend: any TranscriptionBackend,
        runtime: RuntimeState,
        idle: IdleState
    ) {
        self.options = options
        self.token = token
        self.backend = backend
        self.runtime = runtime
        self.idle = idle
    }
}

final class ConnectionQueue: @unchecked Sendable {
    private let condition = NSCondition()
    private var fds: [Int32] = []
    private var stopping = false
    private let maxQueued = 64

    func enqueue(_ fd: Int32) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if stopping || fds.count >= maxQueued {
            return false
        }
        fds.append(fd)
        condition.signal()
        return true
    }

    func dequeue() -> Int32? {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if !fds.isEmpty {
                return fds.removeFirst()
            }
            if stopping {
                return nil
            }
            condition.wait()
        }
    }

    func stop() {
        condition.lock()
        stopping = true
        let remaining = fds
        fds.removeAll()
        condition.broadcast()
        condition.unlock()
        for fd in remaining {
            _ = Darwin.close(fd)
        }
    }
}

final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

private func workerLoop(context: ServerContext, queue: ConnectionQueue) {
    while true {
        guard let fd = queue.dequeue() else {
            return
        }
        let snapshot = context.idle.snapshot()
        let connection = Connection(
            fd: fd,
            shutdown: { isShutdownRequested() },
            hasIdleDeadline: snapshot.armed,
            idleDeadlineNs: snapshot.deadlineNs
        )
        handleConnection(
            connection: connection,
            token: context.token,
            options: context.options,
            backend: context.backend,
            runtime: context.runtime,
            inferenceLock: context.inferenceLock,
            idle: context.idle
        )
        connection.close()
    }
}

private func modelLoadedPayload(loadMs: Int, info: BackendInfo) -> String {
    var payload = "{\"load_ms\":\(loadMs)"
    payload += ",\"family\":\(jsonString(info.family))"
    payload += ",\"quant\":\(jsonString(info.quant))"
    payload += ",\"source\":\(jsonString(info.source))"
    payload += ",\"context\":\(info.contextSupported ? "true" : "false")}"
    return payload
}

func runServer(options: Options, token: String, backend: any TranscriptionBackend) -> Int32 {
    if let parentPID = options.parentPID, parentPID > 0 {
        if Darwin.kill(pid_t(parentPID), 0) != 0 && errno == ESRCH {
            logMarker("parent-exit")
            return 0
        }
    }

    let listener = createLoopbackListener(port: options.port)
    if listener.fd < 0 {
        logFailed("listener setup failed: \(listener.error)")
        return 1
    }
    let actualPort = listener.port
    logMarker("listening", "{\"port\":\(actualPort)}")

    let runtime = RuntimeState()
    let idle = IdleState()
    let context = ServerContext(
        options: options,
        token: token,
        backend: backend,
        runtime: runtime,
        idle: idle
    )
    let queue = ConnectionQueue()
    let loaderGroup = DispatchGroup()
    let workerGroup = DispatchGroup()
    let watchdogGroup = DispatchGroup()

    let watchdogStop = StopFlag()
    var watchdogStarted = false
    if let parentPID = options.parentPID, parentPID > 0 {
        watchdogStarted = true
        watchdogGroup.enter()
        let thread = Thread {
            defer { watchdogGroup.leave() }
            while !watchdogStop.isStopped() {
                if Darwin.kill(pid_t(parentPID), 0) != 0 && errno == ESRCH {
                    markParentGone()
                    return
                }
                usleep(100_000)
            }
        }
        thread.start()
    }

    logMarker("model-loading")
    let loadStart = DispatchTime.now().uptimeNanoseconds
    loaderGroup.enter()
    let loaderThread = Thread {
        defer { loaderGroup.leave() }
        do {
            try context.backend.load(modelPath: context.options.modelPath)
            let loadEnd = DispatchTime.now().uptimeNanoseconds
            let loadMs = Int((loadEnd - loadStart) / 1_000_000)
            let info = context.backend.info
            logMarker("model-loaded", modelLoadedPayload(loadMs: loadMs, info: info))
            do {
                try context.backend.warmup()
            } catch {
                context.runtime.setFailed(reason: "warmup-failed")
                logFailed("warmup-failed")
                return
            }
            let readyTime = DispatchTime.now().uptimeNanoseconds
            context.runtime.setReady(info: info, loadMs: loadMs, readyTimeNs: readyTime)
            logMarker("ready", "{\"port\":\(actualPort)}")
        } catch {
            let reason = backendLoadReason(error)
            context.runtime.setFailed(reason: reason)
            logFailed(reason)
        }
    }
    loaderThread.start()

    for _ in 0..<16 {
        workerGroup.enter()
        let thread = Thread {
            defer { workerGroup.leave() }
            workerLoop(context: context, queue: queue)
        }
        thread.start()
    }

    var exitCode: Int32 = 0
    var readyActive = false
    var loaderPromoted = false

    func promoteReady() -> Int32 {
        if loaderPromoted {
            return 0
        }
        let (step, readyTime) = runtime.stepAndReadyTime()
        if step == .loading {
            return 0
        }
        loaderGroup.wait()
        loaderPromoted = true
        if step == .failed {
            return 1
        }
        readyActive = true
        idle.arm(readyTimeNs: readyTime, timeoutSeconds: options.idleTimeoutSeconds)
        return 0
    }

    while true {
        if promoteReady() != 0 {
            exitCode = 1
            requestShutdown()
            break
        }
        if isParentGone() {
            logMarker("parent-exit")
            if runtime.isLoading() {
                Darwin._exit(0)
            }
            exitCode = 0
            requestShutdown()
            break
        }
        if requestedSignalNumber() != 0 {
            let signalNumber = requestedSignalNumber()
            logMarker("signal-exit", "{\"signal\":\(signalNumber)}")
            if runtime.isLoading() {
                Darwin._exit(0)
            }
            exitCode = 0
            requestShutdown()
            break
        }
        if readyActive && options.idleTimeoutSeconds > 0
            && idle.expireIfIdle(timeoutSeconds: options.idleTimeoutSeconds)
        {
            logMarker("idle-exit")
            exitCode = 0
            break
        }

        var timeoutMs: Int32 = 100
        if readyActive && options.idleTimeoutSeconds > 0 {
            timeoutMs = idle.pollTimeoutMs(
                timeoutSeconds: options.idleTimeoutSeconds,
                fallbackMs: 100
            )
        }
        var descriptor = pollfd(fd: listener.fd, events: Int16(POLLIN), revents: 0)
        let pollResult = Darwin.poll(&descriptor, 1, timeoutMs)
        if pollResult <= 0 {
            continue
        }
        if (descriptor.revents & Int16(POLLIN)) == 0 {
            continue
        }
        if promoteReady() != 0 {
            exitCode = 1
            requestShutdown()
            break
        }
        let clientFD = Darwin.accept(listener.fd, nil, nil)
        if clientFD < 0 {
            continue
        }
        if !queue.enqueue(clientFD) {
            _ = Darwin.close(clientFD)
            continue
        }
    }

    queue.stop()
    workerGroup.wait()
    loaderGroup.wait()
    if watchdogStarted {
        watchdogStop.stop()
        watchdogGroup.wait()
    }
    _ = Darwin.close(listener.fd)
    return exitCode
}
