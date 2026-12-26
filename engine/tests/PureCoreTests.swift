// Pure-core offline tests for the Swift MLX pcm2text helper.
//
// These tests link directly against the production pure-core sources
// (args, WAV, VAD, multipart, language, punctuation, model config, idle state,
// protocol helpers) and never touch MLX, model weights or external network.

import Darwin
import Foundation

final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    func current() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private func expectParseError(
    _ args: [String],
    _ label: String,
    contains needle: String? = nil
) {
    switch parseArguments(args) {
    case .error(let message):
        CHECK(!message.isEmpty, "\(label): empty error message")
        if let needle = needle {
            CHECK_CONTAINS(message, needle, "\(label) error message")
        }
    case .help:
        CHECK(false, "\(label): unexpected help result")
    case .ok(let options):
        CHECK(false, "\(label): unexpected ok \(options)")
    }
}

private func expectParseOK(_ args: [String], _ label: String) -> Options? {
    switch parseArguments(args) {
    case .ok(let options):
        return options
    case .help:
        CHECK(false, "\(label): unexpected help result")
        return nil
    case .error(let message):
        CHECK(false, "\(label): unexpected error '\(message)'")
        return nil
    }
}

func testArgumentParsing() {
    if case .help = parseArguments(["--help"]) {
        CHECK(true, "help flag accepted")
    } else {
        CHECK(false, "help flag accepted")
    }
    if case .help = parseArguments(["-h"]) {
        CHECK(true, "short help flag accepted")
    } else {
        CHECK(false, "short help flag accepted")
    }
    if case .help = parseArguments(["pcm2text", "--help"]) {
        CHECK(true, "help after argv0 accepted")
    } else {
        CHECK(false, "help after argv0 accepted")
    }
    if case .help = parseArguments(["--help", "--token", "x"]) {
        CHECK(true, "help wins over other arguments")
    } else {
        CHECK(false, "help wins over other arguments")
    }

    let usage = usageText()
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
        "-h, --help",
        "127.0.0.1",
        "/health",
        "/inference",
        "/v1/audio/transcriptions",
        "X-D3200-Token",
        "{\"status\":\"loading model\"}",
    ] {
        CHECK_CONTAINS(usage, token, "usage text documents \(token)")
    }
    CHECK_NOT_CONTAINS(usage, "--threads", "usage does not advertise --threads")
    CHECK_NOT_CONTAINS(usage, "--lib-dir", "usage does not advertise --lib-dir")
    CHECK_CONTAINS(usage, "8388", "usage shows default max-seconds")
    CHECK_CONTAINS(usage, "120", "usage shows default idle timeout")

    CHECK_EQUAL(ServerLimits.maxRequestBodyBytes, 256 * 1024 * 1024, "256 MiB body limit")
    CHECK_EQUAL(ServerLimits.maxRequestBodyBytes, 268435456, "256 MiB body limit value")
    CHECK_EQUAL(ServerLimits.maxRequestSeconds, 8388, "default max-seconds constant")
    CHECK_EQUAL(ServerLimits.maxHeaderBytes, 32768, "max header bytes")
    CHECK_EQUAL(ServerLimits.maxHeaderLineBytes, 8192, "max header line bytes")
    CHECK_EQUAL(ServerLimits.maxHeaders, 128, "max header count")
    CHECK_EQUAL(ServerLimits.maxMultipartParts, 64, "max multipart parts")
    CHECK_EQUAL(ServerLimits.maxMultipartHeaderBytes, 16384, "max multipart header bytes")
    CHECK_EQUAL(ServerLimits.maxContextBytes, 2048, "max context bytes")

    expectParseError(
        ["pcm2text", "--token-stdin", "--model", "/tmp/model", "--context", String(repeating: "a", count: 2049)],
        "oversized context",
        contains: "context too long"
    )
    if let options = expectParseOK(
        ["pcm2text", "--token-stdin", "--model", "/tmp/model", "--context", String(repeating: "a", count: 2048)],
        "context at limit"
    ) {
        CHECK_EQUAL(options.context.utf8.count, 2048, "context at byte limit accepted")
    }

    if let options = expectParseOK(
        ["pcm2text", "--token-stdin", "--model", "/tmp/model"],
        "default options"
    ) {
        CHECK_EQUAL(options.modelPath, "/tmp/model", "model path")
        CHECK_EQUAL(options.host, "127.0.0.1", "default host")
        CHECK_EQUAL(options.port, 0, "default port")
        CHECK_EQUAL(options.language, "auto", "default language")
        CHECK_EQUAL(options.idleTimeoutSeconds, 120, "default idle timeout")
        CHECK_EQUAL(options.parentPID, nil, "default parent pid")
        CHECK_EQUAL(options.context, "", "default context")
        CHECK_EQUAL(options.maxSeconds, 8388, "default max seconds")
    }

    if let options = expectParseOK(
        [
            "--token-stdin",
            "--model=/x/model",
            "--host=127.0.0.1",
            "--port=65535",
            "--parent-pid=2147483647",
            "--language=zh-CN",
            "--idle-timeout=86400",
            "--context=hello world",
            "--max-seconds=86400",
        ],
        "inline option values"
    ) {
        CHECK_EQUAL(options.modelPath, "/x/model", "inline model")
        CHECK_EQUAL(options.port, 65535, "inline port")
        CHECK_EQUAL(options.parentPID, 2147483647, "inline parent pid")
        CHECK_EQUAL(options.language, "zh-CN", "inline language")
        CHECK_EQUAL(options.idleTimeoutSeconds, 86400, "inline idle timeout")
        CHECK_EQUAL(options.context, "hello world", "inline context")
        CHECK_EQUAL(options.maxSeconds, 86400, "inline max seconds")
    }

    let chineseToken = "\u{4E2D}\u{6587}"
    if let options = expectParseOK(
        [
            "--token-stdin",
            "--model", "/m",
            "--language", chineseToken,
            "--context", " ",
            "--port", "1",
            "--port", "2",
        ],
        "unicode language and last-wins options"
    ) {
        CHECK_EQUAL(options.language, chineseToken, "unicode alphabetic language accepted")
        CHECK_EQUAL(options.context, " ", "context preserved verbatim")
        CHECK_EQUAL(options.port, 2, "last repeated option wins")
    }
    _ = expectParseOK(
        ["--token-stdin", "--model", "/m", "--port", "0", "--idle-timeout", "0", "--max-seconds", "0"],
        "zero disables limits"
    )

    let base = ["--token-stdin", "--model", "/m"]
    expectParseError([], "no args", contains: "--token-stdin is required")
    expectParseError(["--model", "/m"], "missing token flag", contains: "--token-stdin is required")
    expectParseError(["--token-stdin"], "missing model", contains: "--model is required")
    expectParseError(["--token-stdin", "--model", ""], "empty model", contains: "--model is required")
    expectParseError(["--token-stdin", "--model"], "model missing value", contains: "missing value for --model")
    expectParseError(
        ["--token", "secret", "--token-stdin", "--model", "/m"],
        "argv token rejected",
        contains: "--token is not supported"
    )
    _ = base
    expectParseError(
        ["--token-stdin=abc", "--model", "/m"],
        "inline token-stdin rejected",
        contains: "--token-stdin does not take a value"
    )
    expectParseError(
        ["--token-stdin", "--model", "/m", "extra"],
        "positional argument rejected",
        contains: "unexpected argument"
    )
    for bad in ["--no-such-option", "--threads", "--lib-dir", "--x"] {
        expectParseError(
            ["--token-stdin", "--model", "/m", bad],
            "unknown option \(bad)",
            contains: "unknown option \(bad)"
        )
    }
    expectParseError(["--token-stdin", "--model", "/m", "--"], "bare double dash rejected", contains: "unexpected argument")
    expectParseError(["--token-stdin", "--model", "/m", "---x"], "triple dash rejected", contains: "unknown option ---x")
    expectParseError(["--token-stdin", "--model", "/m", "-"], "single dash rejected", contains: "unexpected argument")
    expectParseError(["--token-stdin", "foo", "--model", "/m"], "token-stdin value rejected", contains: "unexpected argument")

    let badHosts = ["0.0.0.0", "localhost", "::1", "127.0.0.2", "192.168.1.10", "", "127.0.0.1:8080", "127.0.0.1 "]
    for host in badHosts {
        expectParseError(
            ["--token-stdin", "--model", "/m", "--host", host],
            "invalid host '\(host)'",
            contains: "invalid --host (only 127.0.0.1 is allowed)"
        )
    }
    expectParseError(["--token-stdin", "--model", "/m", "--host"], "host missing value", contains: "missing value for --host")

    let badPorts = ["-1", "65536", "999999", "abc", "0.5", "", "18446744073709551616", "0000000000000000001"]
    for port in badPorts {
        expectParseError(
            ["--token-stdin", "--model", "/m", "--port", port],
            "invalid port '\(port)'",
            contains: "invalid --port"
        )
    }
    expectParseError(["--token-stdin", "--model", "/m", "--port"], "port missing value", contains: "missing value for --port")

    let badParents = ["0", "-5", "abc", "1.5", "2147483648", ""]
    for pid in badParents {
        expectParseError(
            ["--token-stdin", "--model", "/m", "--parent-pid", pid],
            "invalid parent-pid '\(pid)'",
            contains: "invalid --parent-pid"
        )
    }
    expectParseError(["--token-stdin", "--model", "/m", "--parent-pid"], "parent-pid missing value", contains: "missing value for --parent-pid")

    for bad in ["-1", "abc", "1.5", "86401", ""] {
        expectParseError(
            ["--token-stdin", "--model", "/m", "--idle-timeout", bad],
            "invalid idle-timeout '\(bad)'",
            contains: "invalid --idle-timeout"
        )
        expectParseError(
            ["--token-stdin", "--model", "/m", "--max-seconds", bad],
            "invalid max-seconds '\(bad)'",
            contains: "invalid --max-seconds"
        )
    }
    expectParseError(["--token-stdin", "--model", "/m", "--idle-timeout"], "idle missing value", contains: "missing value for --idle-timeout")
    expectParseError(["--token-stdin", "--model", "/m", "--max-seconds"], "max-seconds missing value", contains: "missing value for --max-seconds")

    let badLanguages = ["", "bad lang", "zh!", String(repeating: "x", count: 40), String(repeating: "x", count: 33), "zh.CN", "a\nb"]
    for language in badLanguages {
        expectParseError(
            ["--token-stdin", "--model", "/m", "--language", language],
            "invalid language \(preview(language))",
            contains: "invalid --language"
        )
    }
    expectParseError(["--token-stdin", "--model", "/m", "--language"], "language missing value", contains: "missing value for --language")

    for valid in ["auto", "zh", "en-US", "zh_CN", "Chinese", chineseToken] {
        CHECK(isValidLanguageToken(valid), "isValidLanguageToken accepts \(valid)")
    }
    for invalid in ["", " ", "zh!", String(repeating: "x", count: 33), "a\nb", "\u{1F600}"] {
        CHECK(!isValidLanguageToken(invalid), "isValidLanguageToken rejects \(preview(invalid))")
    }
    CHECK(isValidTokenBytes([UInt8](repeating: 0x21, count: 32)), "token boundary 32 accepted")
    CHECK(isValidTokenBytes([UInt8](repeating: 0x7E, count: 4096)), "token boundary 4096 accepted")
    CHECK(!isValidTokenBytes([UInt8](repeating: 0x21, count: 31)), "token 31 rejected")
    CHECK(!isValidTokenBytes([UInt8](repeating: 0x21, count: 4097)), "token 4097 rejected")
    CHECK(!isValidTokenBytes([UInt8](repeating: 0x20, count: 32)), "token space rejected")
    CHECK(!isValidTokenBytes([UInt8](repeating: 0x7F, count: 32)), "token DEL rejected")
}

private func readTokenFromPipe(_ input: [UInt8]) -> Result<String, TokenLineError> {
    var descriptors: [Int32] = [0, 0]
    guard pipe(&descriptors) == 0 else {
        return .failure(.empty)
    }
    var offset = 0
    while offset < input.count {
        let written = input.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            let pointer = base.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            return Darwin.write(descriptors[1], pointer, input.count - offset)
        }
        if written > 0 {
            offset += written
            continue
        }
        if written < 0 && errno == EINTR {
            continue
        }
        break
    }
    _ = Darwin.close(descriptors[1])
    let result = readTokenLine(fd: descriptors[0])
    _ = Darwin.close(descriptors[0])
    return result
}

func testTokenStdinValidation() {
    CHECK_EQUAL(TokenLineError.empty.message, "--token-stdin is empty", "empty token message")
    CHECK_EQUAL(TokenLineError.tooLong.message, "--token-stdin token too long", "too long token message")
    CHECK_EQUAL(
        TokenLineError.invalidCharacters.message,
        "--token-stdin requires at least 32 printable ASCII bytes, no whitespace",
        "invalid token message"
    )

    func expectSuccess(_ input: [UInt8], _ expected: String, _ label: String) {
        switch readTokenFromPipe(input) {
        case .success(let token):
            CHECK_EQUAL(token, expected, label)
        case .failure(let error):
            CHECK(false, "\(label): unexpected failure \(error)")
        }
    }
    func expectFailure(_ input: [UInt8], _ expected: TokenLineError, _ label: String) {
        switch readTokenFromPipe(input) {
        case .success(let token):
            CHECK(false, "\(label): unexpected success \(preview(token))")
        case .failure(let error):
            CHECK_EQUAL(error, expected, label)
        }
    }

    let token32 = String(repeating: "a", count: 32)
    let token4096 = String(repeating: "b", count: 4096)

    expectFailure([], .empty, "empty stdin")
    expectFailure(Array("\n".utf8), .invalidCharacters, "newline only")
    expectFailure(Array("short".utf8), .invalidCharacters, "short token")
    expectFailure(Array((String(repeating: "a", count: 31) + "\n").utf8), .invalidCharacters, "31 byte token")
    expectSuccess(Array(token32.utf8), token32, "32 byte token without newline")
    expectSuccess(Array((token32 + "\n").utf8), token32, "32 byte token with newline")
    expectSuccess(Array((token32 + "\r\n").utf8), token32, "32 byte token with CRLF")
    expectSuccess(Array((token4096 + "\n").utf8), token4096, "4096 byte token")
    expectSuccess(Array(token4096.utf8), token4096, "4096 byte token at EOF")
    expectFailure(Array((String(repeating: "a", count: 4097) + "\n").utf8), .tooLong, "4097 byte token")
    expectFailure(Array(String(repeating: "a", count: 4097).utf8), .tooLong, "4097 byte token at EOF")
    expectFailure(Array((String(repeating: "a", count: 30) + " b\n").utf8), .invalidCharacters, "space inside token")
    expectFailure(Array((String(repeating: "a", count: 30) + "\tb\n").utf8), .invalidCharacters, "tab inside token")
    expectFailure(Array((String(repeating: "a", count: 30) + "\rb\n").utf8), .invalidCharacters, "CR inside token")
    expectFailure(Array((String(repeating: "a", count: 31) + "\u{7F}").utf8), .invalidCharacters, "DEL rejected")
    expectFailure(Array((String(repeating: "a", count: 31) + "\u{1F}").utf8), .invalidCharacters, "control byte rejected")
    expectFailure([0x80] + [UInt8](repeating: 0x61, count: 31), .invalidCharacters, "non-ASCII byte rejected")
    let printable = String(repeating: "!", count: 16) + String(repeating: "~", count: 16)
    expectSuccess(Array(printable.utf8), printable, "printable ASCII boundaries accepted")
}

func testWAVParser() {
    func errorText(_ bytes: [UInt8], offset: Int = 0, count: Int? = nil) -> String? {
        switch parseWav16kMonoPCM16(bytes, offset: offset, count: count ?? bytes.count) {
        case .success:
            return nil
        case .failure(let error):
            return error.text
        }
    }
    func expectWAVError(_ bytes: [UInt8], _ needle: String, _ label: String) {
        let text = errorText(bytes)
        if let text = text {
            CHECK_CONTAINS(text, needle, "\(label) message")
        } else {
            CHECK(false, "\(label): expected error containing '\(needle)'")
        }
    }

    let rawSamples: [Int16] = [-32768, -1, 0, 1, 16384, 32767]
    var pcm: [UInt8] = []
    for sample in rawSamples {
        appendU16LE(&pcm, Int(UInt16(bitPattern: sample)))
    }
    let valid = buildWAV(pcm: pcm)
    switch parseWav16kMonoPCM16(valid) {
    case .success(let samples):
        CHECK_EQUAL(samples.count, rawSamples.count, "sample count")
        if samples.count == rawSamples.count {
            CHECK(samples[0] == -1.0, "min sample maps to -1")
            CHECK(samples[1] == Float(-1) / 32768.0, "negative one sample")
            CHECK(samples[2] == 0.0, "zero sample")
            CHECK(samples[3] == Float(1) / 32768.0, "one sample")
            CHECK(samples[4] == 0.5, "half sample")
            CHECK(abs(samples[5] - Float(32767) / 32768.0) < 0.000001, "max sample")
        }
    case .failure(let error):
        CHECK(false, "valid WAV rejected: \(error.text)")
    }

    // Extra fmt bytes and an odd-sized unknown chunk (with pad byte) are skipped.
    let extra = Array("JUNK".utf8) + [3, 0, 0, 0] + Array("abc".utf8) + [0]
    let withExtras = buildWAV(pcm: pcm, options: WAVOptions(extraChunks: extra, fmtExtra: [0, 0]))
    switch parseWav16kMonoPCM16(withExtras) {
    case .success(let samples):
        CHECK_EQUAL(samples.count, rawSamples.count, "extra chunks still parse")
    case .failure(let error):
        CHECK(false, "WAV with extra chunks rejected: \(error.text)")
    }

    // Offset/count variants used by multipart part data slices.
    let sliced = buildWAV(pcm: pcm) + [0xAA, 0xBB]
    switch parseWav16kMonoPCM16(sliced, offset: 0, count: sliced.count - 2) {
    case .success(let samples):
        CHECK_EQUAL(samples.count, rawSamples.count, "offset/count slice parses")
    case .failure(let error):
        CHECK(false, "offset/count slice rejected: \(error.text)")
    }
    CHECK_EQUAL(errorText(sliced, offset: -1, count: 10), "WAV is too short", "negative offset")
    CHECK_EQUAL(errorText(sliced, offset: 0, count: -1), "WAV is too short", "negative count")
    CHECK_EQUAL(errorText(sliced, offset: sliced.count + 1, count: 0), "WAV is too short", "offset past end")
    CHECK_EQUAL(errorText(sliced, offset: 0, count: sliced.count + 1), "WAV is too short", "count past end")
    CHECK_EQUAL(errorText(Array("RIFF".utf8)), "WAV is too short", "short header")
    CHECK_EQUAL(errorText(Array("not a wav file at all".utf8)), "expected RIFF/WAVE container", "not RIFF")
    var wrongForm = buildWAV(pcm: [0, 0])
    wrongForm[8] = UInt8(ascii: "A")
    wrongForm[9] = UInt8(ascii: "V")
    wrongForm[10] = UInt8(ascii: "I")
    wrongForm[11] = UInt8(ascii: " ")
    CHECK_EQUAL(errorText(wrongForm), "expected RIFF/WAVE container", "wrong form type")

    // fmt-only and data-only containers.
    var fmt: [UInt8] = []
    appendU16LE(&fmt, 1)
    appendU16LE(&fmt, 1)
    appendU32LE(&fmt, 16000)
    appendU32LE(&fmt, 32000)
    appendU16LE(&fmt, 2)
    appendU16LE(&fmt, 16)
    var fmtOnly: [UInt8] = []
    appendASCII(&fmtOnly, "RIFF")
    appendU32LE(&fmtOnly, 4 + 8 + fmt.count)
    appendASCII(&fmtOnly, "WAVE")
    appendASCII(&fmtOnly, "fmt ")
    appendU32LE(&fmtOnly, fmt.count)
    fmtOnly.append(contentsOf: fmt)
    CHECK_EQUAL(errorText(fmtOnly), "missing WAV data chunk", "missing data chunk")
    var dataOnly: [UInt8] = []
    appendASCII(&dataOnly, "RIFF")
    appendU32LE(&dataOnly, 4 + 12 + 2)
    appendASCII(&dataOnly, "WAVE")
    appendASCII(&dataOnly, "data")
    appendU32LE(&dataOnly, 2)
    dataOnly.append(contentsOf: [0, 0])
    CHECK_EQUAL(errorText(dataOnly), "missing WAV fmt chunk", "missing fmt chunk")

    expectWAVError(buildWAV(pcm: pcm, options: WAVOptions(audioFormat: 3)), "expected PCM WAV (format 1)", "float format")
    expectWAVError(buildWAV(pcm: pcm, options: WAVOptions(channels: 2)), "expected mono WAV", "stereo")
    expectWAVError(buildWAV(pcm: pcm, options: WAVOptions(channels: 0)), "expected mono WAV", "zero channels")
    for rate in [8000, 44100, 48000] {
        expectWAVError(buildWAV(pcm: pcm, options: WAVOptions(sampleRate: rate)), "expected 16 kHz WAV", "sample rate \(rate)")
    }
    expectWAVError(buildWAV(pcm: pcm, options: WAVOptions(bits: 8)), "expected 16-bit PCM WAV", "8-bit")
    expectWAVError(buildWAV(pcm: pcm, options: WAVOptions(bits: 24)), "expected 16-bit PCM WAV", "24-bit")
    expectWAVError(buildWAV(pcm: pcm, options: WAVOptions(blockAlign: 4)), "expected 16-bit PCM WAV", "bad block align")
    expectWAVError(buildWAV(pcm: []), "empty WAV data", "empty data")
    expectWAVError(buildWAV(pcm: [1, 2, 3]), "invalid WAV data size", "odd data size")
    expectWAVError(buildWAV(pcm: pcm, options: WAVOptions(declaredDataSize: 1_000_000)), "truncated WAV chunk", "declared too large")
    var trailingChunk = valid
    trailingChunk.append(contentsOf: Array("JUNK".utf8))
    appendU32LE(&trailingChunk, 10)
    trailingChunk.append(contentsOf: [0, 0])
    expectWAVError(trailingChunk, "truncated WAV chunk", "truncated trailing chunk")
    var shortFmt: [UInt8] = []
    appendASCII(&shortFmt, "RIFF")
    appendU32LE(&shortFmt, 4 + 8 + 14 + 8 + 2)
    appendASCII(&shortFmt, "WAVE")
    appendASCII(&shortFmt, "fmt ")
    appendU32LE(&shortFmt, 14)
    shortFmt.append(contentsOf: [UInt8](repeating: 0, count: 14))
    appendASCII(&shortFmt, "data")
    appendU32LE(&shortFmt, 2)
    shortFmt.append(contentsOf: [0, 0])
    CHECK_EQUAL(errorText(shortFmt), "invalid WAV fmt chunk", "short fmt chunk")

    // data chunk before fmt chunk is accepted.
    var dataFirst: [UInt8] = []
    let fmtPayload = buildWAV(pcm: pcm)
    let fmtStart = 12
    let dataMarker = findBytes(fmtPayload, Array("data".utf8), from: 12)!
    let dataChunk = Array(fmtPayload[dataMarker..<fmtPayload.count])
    let fmtChunk = Array(fmtPayload[fmtStart..<dataMarker])
    let body = dataChunk + fmtChunk
    appendASCII(&dataFirst, "RIFF")
    appendU32LE(&dataFirst, 4 + body.count)
    appendASCII(&dataFirst, "WAVE")
    dataFirst.append(contentsOf: body)
    switch parseWav16kMonoPCM16(dataFirst) {
    case .success(let samples):
        CHECK_EQUAL(samples.count, rawSamples.count, "data before fmt accepted")
    case .failure(let error):
        CHECK(false, "data before fmt rejected: \(error.text)")
    }
}

private let kSampleRate = 16000
private let kCycleSamples = 56000
private let kToneSamples = 32000
private let kSpeechAmp: Float = 0.2

private func periodicAudio(_ seconds: Int) -> [Float] {
    let total = seconds * kSampleRate
    var pcm = [Float](repeating: 0, count: total)
    var start = 0
    while start < total {
        let end = min(total, start + kToneSamples)
        for index in start..<end {
            pcm[index] = kSpeechAmp
        }
        start += kCycleSamples
    }
    return pcm
}

private func continuousAudio(_ seconds: Int) -> [Float] {
    return [Float](repeating: kSpeechAmp, count: seconds * kSampleRate)
}

private func silentAudio(_ seconds: Int) -> [Float] {
    return [Float](repeating: 0, count: seconds * kSampleRate)
}

private func validChunks(_ result: VadResult, total: Int) -> String? {
    if result.chunks.isEmpty {
        return "no chunks"
    }
    var previousEnd = 0
    for (index, chunk) in result.chunks.enumerated() {
        if chunk.count == 0 {
            return "zero count at chunk \(index)"
        }
        if chunk.start >= total || chunk.start + chunk.count > total {
            return "out of range at chunk \(index)"
        }
        if index > 0 && chunk.start < previousEnd {
            return "overlap at chunk \(index)"
        }
        previousEnd = chunk.start + chunk.count
    }
    return nil
}

func testVAD() {
    let config = VadConfig()

    do {
        let pcm = periodicAudio(6)
        let result = splitAudio(pcm, config: config)
        CHECK(!result.applied, "short audio not applied")
        CHECK_EQUAL(result.durationMs, 6000, "short duration")
        CHECK_EQUAL(result.chunks.count, 1, "short single chunk")
        if let chunk = result.chunks.first {
            CHECK(chunk.start == 0 && chunk.count == pcm.count, "short full range")
        }
    }
    do {
        let pcm = periodicAudio(600)
        let result = splitAudio(pcm, config: config)
        CHECK(!result.applied, "ten minutes exactly not applied")
        CHECK_EQUAL(result.durationMs, 600000, "ten minutes duration")
        CHECK_EQUAL(result.chunks.count, 1, "ten minutes single chunk")
        if let chunk = result.chunks.first {
            CHECK(chunk.start == 0 && chunk.count == pcm.count, "ten minutes full range")
        }
    }
    do {
        let pcm = periodicAudio(665)
        let total = pcm.count
        let result = splitAudio(pcm, config: config)
        CHECK(result.applied, "periodic applied")
        CHECK_EQUAL(result.durationMs, 665000, "periodic duration")
        CHECK(result.chunks.count >= 2, "periodic multiple chunks")
        if let why = validChunks(result, total: total) {
            CHECK(false, "periodic valid chunks: \(why)")
        } else {
            CHECK(true, "periodic valid chunks")
        }
        if let first = result.chunks.first {
            CHECK_EQUAL(first.start, 0, "periodic first starts at zero")
        }
        var covered = 0
        for (index, chunk) in result.chunks.enumerated() {
            covered += chunk.count
            let end = chunk.start + chunk.count
            let phase = end % kCycleSamples
            CHECK(
                phase >= kToneSamples && phase < kCycleSamples,
                "periodic cut in silence chunk \(index) phase \(phase) end \(end)"
            )
        }
        CHECK(covered < total, "periodic drops silence")
        CHECK(covered > total / 2, "periodic covers speech")
    }
    do {
        let pcm = continuousAudio(650)
        let total = pcm.count
        let result = splitAudio(pcm, config: config)
        CHECK(result.applied, "continuous applied")
        CHECK_EQUAL(result.durationMs, 650000, "continuous duration")
        CHECK(result.chunks.count >= 2, "continuous multiple chunks")
        if let why = validChunks(result, total: total) {
            CHECK(false, "continuous valid chunks: \(why)")
        } else {
            CHECK(true, "continuous valid chunks")
        }
        var covered = 0
        for (index, chunk) in result.chunks.enumerated() {
            covered += chunk.count
            if index > 0 {
                let previous = result.chunks[index - 1]
                CHECK_EQUAL(previous.start + previous.count, chunk.start, "continuous contiguous \(index)")
            }
        }
        CHECK_EQUAL(covered, total, "continuous keeps all samples")
    }
    do {
        var custom = config
        custom.splitThresholdMs = 27000
        custom.maxChunkMs = 27000
        let pcm = continuousAudio(45)
        let result = splitAudio(pcm, config: custom)
        CHECK(result.applied, "custom limit applied")
        CHECK_EQUAL(result.durationMs, 45000, "custom limit duration")
        CHECK(result.chunks.count >= 2, "custom limit multiple chunks")
        if let why = validChunks(result, total: pcm.count) {
            CHECK(false, "custom limit valid chunks: \(why)")
        } else {
            CHECK(true, "custom limit valid chunks")
        }
        let maxSamples = 27000 * kSampleRate / 1000
        var covered = 0
        for (index, chunk) in result.chunks.enumerated() {
            covered += chunk.count
            CHECK(chunk.count <= maxSamples, "custom limit chunk size \(index) count \(chunk.count)")
        }
        CHECK_EQUAL(covered, pcm.count, "custom limit keeps all samples")
    }
    do {
        let pcm = silentAudio(620)
        let result = splitAudio(pcm, config: config)
        CHECK(result.applied, "silence applied")
        CHECK_EQUAL(result.durationMs, 620000, "silence duration")
        CHECK(result.chunks.isEmpty, "silence empty chunks")
    }
    do {
        let result = splitAudio([], config: config)
        CHECK(!result.applied, "empty audio not applied")
        CHECK_EQUAL(result.durationMs, 0, "empty duration")
        CHECK(result.chunks.isEmpty, "empty chunks")
    }
    do {
        var broken = VadConfig()
        broken.sampleRate = 0
        let result = splitAudio([1, 2, 3], config: broken)
        CHECK(!result.applied, "zero sample rate returns default result")
        CHECK(result.chunks.isEmpty, "zero sample rate no chunks")
    }
    do {
        var broken = VadConfig()
        broken.frameMs = 0
        let result = splitAudio([1, 2, 3], config: broken)
        CHECK(!result.applied, "zero frame ms returns default result")
        CHECK(result.chunks.isEmpty, "zero frame ms no chunks")
    }
}

func testMultipart() {
    func expectBoundarySuccess(_ value: String, _ expected: String, _ label: String) {
        switch parseMultipartBoundary(value) {
        case .success(let boundary):
            CHECK_EQUAL(boundary, expected, label)
        case .failure(let error):
            CHECK(false, "\(label): unexpected failure \(error.text)")
        }
    }
    func expectBoundaryFailure(_ value: String, _ needle: String, _ label: String) {
        switch parseMultipartBoundary(value) {
        case .success:
            CHECK(false, "\(label): unexpected success")
        case .failure(let error):
            CHECK_CONTAINS(error.text, needle, "\(label) message")
        }
    }

    expectBoundarySuccess("multipart/form-data; boundary=abc", "abc", "simple boundary")
    expectBoundarySuccess("Multipart/Form-Data; BOUNDARY=\"a b\"", "a b", "quoted boundary case-insensitive")
    expectBoundarySuccess("multipart/form-data; charset=utf-8; boundary=xyz", "xyz", "extra params before boundary")
    expectBoundarySuccess("multipart/form-data; boundary=\"a\\\"b\"", "a\"b", "escaped quote in boundary")
    expectBoundarySuccess("multipart/form-data; boundary=\"a;b\"", "a;b", "semicolon inside quoted boundary")
    expectBoundarySuccess("multipart/form-data; boundary = spaced ", "spaced", "OWS around boundary")
    expectBoundaryFailure("application/json", "expected multipart/form-data", "wrong content type")
    expectBoundaryFailure("", "expected multipart/form-data", "empty content type")
    expectBoundaryFailure("multipart/form-data", "multipart boundary missing", "missing boundary")
    expectBoundaryFailure("multipart/form-data; charset=utf-8", "multipart boundary missing", "no boundary param")
    expectBoundaryFailure("multipart/form-data; boundary=", "multipart boundary missing", "empty boundary")
    expectBoundaryFailure("multipart/form-data; boundary=\"\"", "multipart boundary missing", "empty quoted boundary")
    expectBoundaryFailure("multipart/form-data; boundary=\(String(repeating: "a", count: 201))", "multipart boundary too long", "long boundary")
    expectBoundaryFailure("multipart/form-data; boundary=a\r\nb", "invalid multipart boundary", "CRLF boundary")
    expectBoundaryFailure("multipart/form-data; boundary=a\u{0}b", "invalid multipart boundary", "NUL boundary")

    func expectBodySuccess(_ body: [UInt8], boundary: String, _ label: String) -> [MultipartPart]? {
        switch parseMultipartBody(body, boundary: boundary) {
        case .success(let parts):
            return parts
        case .failure(let error):
            CHECK(false, "\(label): unexpected failure \(error.text)")
            return nil
        }
    }
    func expectBodyFailure(_ body: [UInt8], boundary: String, _ needle: String, _ label: String) {
        switch parseMultipartBody(body, boundary: boundary) {
        case .success:
            CHECK(false, "\(label): unexpected success")
        case .failure(let error):
            CHECK_CONTAINS(error.text, needle, "\(label) message")
        }
    }

    let wav = shortWAV(seconds: 0.2)
    let pieces = buildMultipart(wav: wav, fields: [("language", "en"), ("context", "a b")])
    if let parts = expectBodySuccess(pieces.body, boundary: defaultBoundary, "multipart file and fields") {
        CHECK_EQUAL(parts.count, 3, "three parts")
        if parts.count == 3 {
            CHECK_EQUAL(parts[0].name, "file", "part zero name")
            CHECK_EQUAL(parts[0].filename, "chunk.wav", "part zero filename")
            CHECK_EQUAL(parts[0].contentType, "audio/wav", "part zero content type")
            let slice = Array(pieces.body[parts[0].dataOffset..<(parts[0].dataOffset + parts[0].dataSize)])
            CHECK_EQUAL(Array(slice), wav, "file part data exact")
            CHECK_EQUAL(parts[1].name, "language", "language field name")
            CHECK_EQUAL(String(decoding: pieces.body[parts[1].dataOffset..<(parts[1].dataOffset + parts[1].dataSize)], as: UTF8.self), "en", "language value")
            CHECK_EQUAL(parts[2].name, "context", "context field name")
            CHECK_EQUAL(String(decoding: pieces.body[parts[2].dataOffset..<(parts[2].dataOffset + parts[2].dataSize)], as: UTF8.self), "a b", "context value")
        }
    }

    // Boundary like bytes inside the payload that are not real terminators.
    let tricky = Array("data\r\n--almost-boundaryX\r\nmore".utf8)
    let trickyPieces = buildMultipart(wav: tricky)
    if let parts = expectBodySuccess(trickyPieces.body, boundary: defaultBoundary, "embedded near-boundary bytes") {
        CHECK_EQUAL(parts.count, 1, "tricky one part")
        if let part = parts.first {
            let slice = Array(trickyPieces.body[part.dataOffset..<(part.dataOffset + part.dataSize)])
            CHECK_EQUAL(slice, tricky, "tricky payload preserved")
        }
    }

    // Preamble ending in CRLF is allowed.
    let preamble = Array("preamble text\r\n".utf8)
    let withPreamble = buildMultipart(wav: [1, 2], preamble: preamble)
    _ = expectBodySuccess(withPreamble.body, boundary: defaultBoundary, "preamble accepted")
    let badPreamble = buildMultipart(wav: [1, 2], preamble: Array("preamble".utf8))
    expectBodyFailure(badPreamble.body, boundary: defaultBoundary, "invalid multipart preamble", "preamble without CRLF")

    // Flexible headers: case-insensitive, quoted names, escaped filename.
    var customText = "--b\r\n"
    customText += "CONTENT-DISPOSITION: form-data; name=\"file\"; filename=\"a\\\"b.wav\"\r\n"
    customText += "Content-Type: audio/wav\r\n\r\n"
    customText += "xyz\r\n"
    customText += "--b--\r\n"
    let customBody = Array(customText.utf8)
    if let parts = expectBodySuccess(customBody, boundary: "b", "custom headers") {
        CHECK_EQUAL(parts.count, 1, "custom headers part count")
        if let part = parts.first {
            CHECK_EQUAL(part.name, "file", "custom header name")
            CHECK_EQUAL(part.filename, "a\"b.wav", "escaped filename")
            CHECK_EQUAL(part.contentType, "audio/wav", "custom content type")
            CHECK_EQUAL(String(decoding: customBody[part.dataOffset..<(part.dataOffset + part.dataSize)], as: UTF8.self), "xyz", "custom data")
        }
    }

    expectBodyFailure([], boundary: "b", "multipart body missing boundary", "empty body")
    expectBodyFailure(Array("--b\r\n".utf8), boundary: "b", "multipart part headers incomplete", "truncated headers")
    expectBodyFailure(Array("--b--\r\n".utf8), boundary: "", "empty multipart boundary", "empty boundary")
    expectBodyFailure(
        Array("--other\r\nContent-Disposition: form-data; name=\"file\"\r\n\r\nx\r\n--other--\r\n".utf8),
        boundary: "b",
        "multipart body missing boundary",
        "boundary mismatch"
    )
    expectBodyFailure(
        Array("--b\r\nContent-Disposition: form-data; name=\"file\"\r\n\r\nabc".utf8),
        boundary: "b",
        "multipart missing closing boundary",
        "missing closing boundary"
    )
    expectBodyFailure(
        Array("--b X\r\nContent-Disposition: form-data; name=\"file\"\r\n\r\nabc\r\n--b--\r\n".utf8),
        boundary: "b",
        "invalid multipart boundary line",
        "invalid boundary line"
    )
    expectBodyFailure(
        Array("--b\r\nNoColonHere\r\n\r\nabc\r\n--b--\r\n".utf8),
        boundary: "b",
        "invalid multipart part header",
        "header without colon"
    )
    expectBodyFailure(
        Array("--b\r\n: value\r\n\r\nabc\r\n--b--\r\n".utf8),
        boundary: "b",
        "invalid multipart part header",
        "header with empty name"
    )
    expectBodyFailure(
        Array("--b\r\nContent-Disposition: attachment; name=\"file\"\r\n\r\nabc\r\n--b--\r\n".utf8),
        boundary: "b",
        "unsupported content-disposition",
        "attachment disposition"
    )

    // Oversized part headers (> 16 KiB).
    let bigHeader = "--b\r\nContent-Disposition: form-data; name=\"file\"\r\nX-Pad: "
        + String(repeating: "a", count: 17000) + "\r\n\r\nabc\r\n--b--\r\n"
    expectBodyFailure(Array(bigHeader.utf8), boundary: "b", "multipart part headers too large", "oversized part headers")

    // More than 64 parts.
    var many = ""
    for index in 0..<65 {
        many += "--b\r\nContent-Disposition: form-data; name=\"f\(index)\"\r\n\r\nx\r\n"
    }
    many += "--b--\r\n"
    expectBodyFailure(Array(many.utf8), boundary: "b", "too many multipart parts", "65 parts rejected")

    // Empty body with just the closing delimiter yields zero parts.
    if let parts = expectBodySuccess(Array("--b--\r\n".utf8), boundary: "b", "closing delimiter only") {
        CHECK(parts.isEmpty, "closing delimiter only yields zero parts")
    }
}

func testModelConfig() {
    do {
        let workspace = try TestWorkspace()
        let missing = workspace.root.appendingPathComponent("missing-model")
        if case .failure(let error) = inspectModelDirectory(missing.path) {
            CHECK_EQUAL(error, .notFound, "missing model directory")
            CHECK_EQUAL(error.backendError.reason, "model load failed: model directory not found", "missing model reason")
        } else {
            CHECK(false, "missing directory should fail")
        }

        let file = try workspace.write("model-file", data: Data("x".utf8))
        if case .failure(let error) = inspectModelDirectory(file.path) {
            CHECK_EQUAL(error, .notDirectory, "file path rejected")
            CHECK_EQUAL(error.backendError.reason, "model load failed: model path is not a directory", "not directory reason")
        } else {
            CHECK(false, "file path should fail")
        }

        let noConfig = try workspace.emptyDirectory("no-config")
        if case .failure(let error) = inspectModelDirectory(noConfig.path) {
            CHECK_EQUAL(error, .missingConfig, "missing config.json")
            CHECK_EQUAL(error.backendError.reason, "model load failed: config.json not found", "missing config reason")
        } else {
            CHECK(false, "missing config should fail")
        }

        let configDirectory = try workspace.directory("config-is-dir")
        try FileManager.default.createDirectory(
            at: configDirectory.appendingPathComponent("config.json"),
            withIntermediateDirectories: true
        )
        if case .failure(let error) = inspectModelDirectory(configDirectory.path) {
            CHECK_EQUAL(error, .missingConfig, "config.json as directory")
        } else {
            CHECK(false, "config.json directory should fail")
        }

        let invalid = try workspace.directory("invalid-config")
        try Data("{not json".utf8).write(to: invalid.appendingPathComponent("config.json"))
        if case .failure(let error) = inspectModelDirectory(invalid.path) {
            CHECK_EQUAL(error, .invalidConfig, "invalid JSON config")
            CHECK_EQUAL(error.backendError.reason, "model load failed: invalid config.json", "invalid config reason")
        } else {
            CHECK(false, "invalid config should fail")
        }

        let arrayConfig = try workspace.directory("array-config")
        try Data("[]".utf8).write(to: arrayConfig.appendingPathComponent("config.json"))
        if case .failure(let error) = inspectModelDirectory(arrayConfig.path) {
            CHECK_EQUAL(error, .invalidConfig, "non-object config")
        } else {
            CHECK(false, "array config should fail")
        }

        let missingType = try workspace.directory("missing-type")
        try Data("{}".utf8).write(to: missingType.appendingPathComponent("config.json"))
        if case .failure(let error) = inspectModelDirectory(missingType.path) {
            CHECK_EQUAL(error, .unsupportedModelType(""), "missing model_type")
            CHECK_EQUAL(error.backendError.reason, "unsupported-model-type", "missing model_type reason")
        } else {
            CHECK(false, "missing model_type should fail")
        }

        let numericType = try workspace.directory("numeric-type")
        try Data("{\"model_type\":123}".utf8).write(to: numericType.appendingPathComponent("config.json"))
        if case .failure(let error) = inspectModelDirectory(numericType.path) {
            CHECK_EQUAL(error, .unsupportedModelType(""), "numeric model_type")
        } else {
            CHECK(false, "numeric model_type should fail")
        }

        let unknown = try workspace.directory("unknown-type")
        try Data("{\"model_type\":\"llama\"}".utf8).write(to: unknown.appendingPathComponent("config.json"))
        if case .failure(let error) = inspectModelDirectory(unknown.path) {
            CHECK_EQUAL(error, .unsupportedModelType("llama"), "unknown model_type")
            CHECK_EQUAL(error.backendError.reason, "unsupported-model-type", "unknown model_type reason")
        } else {
            CHECK(false, "unknown model_type should fail")
        }

        let upper = try workspace.directory("upper-type")
        try Data("{\"model_type\":\" Qwen3_ASR \\n\"}".utf8)
            .write(to: upper.appendingPathComponent("config.json"))
        if case .success(let descriptor) = inspectModelDirectory(upper.path) {
            CHECK_EQUAL(descriptor.family, .qwen3ASR, "case-insensitive model_type")
            CHECK_EQUAL(descriptor.modelType, "qwen3_asr", "normalized model_type")
        } else {
            CHECK(false, "upper-case model_type should parse")
        }

        let familyCases: [(String, ModelFamily, Bool, Bool)] = [
            ("qwen3_asr", .qwen3ASR, true, false),
            ("whisper", .whisper, false, true),
        ]
        for (type, family, contextSupported, punctuationDefault) in familyCases {
            let dir = try workspace.directory("family-\(type)")
            try Data("{\"model_type\":\"\(type)\"}".utf8)
                .write(to: dir.appendingPathComponent("config.json"))
            if case .success(let descriptor) = inspectModelDirectory(dir.path) {
                CHECK_EQUAL(descriptor.family, family, "\(type) family")
                CHECK_EQUAL(descriptor.family.supportsContext, contextSupported, "\(type) context support")
                CHECK_EQUAL(descriptor.family.defaultsChinesePunctuation, punctuationDefault, "\(type) punctuation default")
            } else {
                CHECK(false, "\(type) should parse")
            }
        }

        for removedType in ["glmasr", "cohere_asr_v2"] {
            let dir = try workspace.directory("removed-remote-\(removedType)")
            try Data("{\"model_type\":\"\(removedType)\"}".utf8)
                .write(to: dir.appendingPathComponent("config.json"))
            if case .failure(let error) = inspectModelDirectory(dir.path) {
                CHECK_EQUAL(error, .unsupportedModelType(removedType), "removed \(removedType) rejected")
            } else {
                CHECK(false, "removed family \(removedType) should be rejected")
            }
        }

        let quantCases: [(String, String, Int?, String)] = [
            ("q8", "{\"model_type\":\"qwen3_asr\",\"quantization_config\":{\"bits\":8}}", nil, "8bit"),
            ("q4", "{\"model_type\":\"qwen3_asr\",\"quantization\":{\"bits\":4}}", nil, "4bit"),
            ("bits-zero", "{\"model_type\":\"qwen3_asr\",\"quantization_config\":{\"bits\":0}}", nil, "none"),
            ("bits-negative", "{\"model_type\":\"qwen3_asr\",\"quantization_config\":{\"bits\":-1}}", nil, "none"),
        ]
        for (name, json, _, expected) in quantCases {
            let dir = try workspace.directory(name)
            try Data(json.utf8).write(to: dir.appendingPathComponent("config.json"))
            if case .success(let descriptor) = inspectModelDirectory(dir.path) {
                CHECK_EQUAL(descriptor.quant, expected, "quant \(name)")
            } else {
                CHECK(false, "quant \(name) should parse")
            }
        }
        let suffixCases: [(String, String)] = [
            ("Qwen3-ASR-0.6B-8bit", "8bit"),
            ("model-4bit", "4bit"),
            ("model-0bit", "none"),
            ("model-bit", "none"),
            ("plain", "none"),
        ]
        for (name, expected) in suffixCases {
            let dir = try workspace.directory(name)
            try Data("{\"model_type\":\"qwen3_asr\"}".utf8)
                .write(to: dir.appendingPathComponent("config.json"))
            if case .success(let descriptor) = inspectModelDirectory(dir.path) {
                CHECK_EQUAL(descriptor.quant, expected, "dir suffix quant \(name)")
            } else {
                CHECK(false, "dir suffix \(name) should parse")
            }
        }
        let suffixWinsWhenZero = try workspace.directory("fallback-8bit")
        try Data("{\"model_type\":\"qwen3_asr\",\"quantization_config\":{\"bits\":0}}".utf8)
            .write(to: suffixWinsWhenZero.appendingPathComponent("config.json"))
        if case .success(let descriptor) = inspectModelDirectory(suffixWinsWhenZero.path) {
            CHECK_EQUAL(descriptor.quant, "8bit", "dir suffix fallback when bits is zero")
        } else {
            CHECK(false, "fallback-8bit should parse")
        }
        // Offline preflight is a pure, directly testable contract: remove any
        // required Whisper tokenizer/config file and loading must fail closed
        // before the upstream hub fallback can run.
        let whisperDir = try workspace.directory("whisper-offline")
        try Data("{\"model_type\":\"whisper\"}".utf8)
            .write(to: whisperDir.appendingPathComponent("config.json"))
        if case .success(let descriptor) = inspectModelDirectory(whisperDir.path) {
            if case .failure(let error) = validateOfflineModelFiles(descriptor) {
                CHECK_EQUAL(error, .missingRequiredFile("tokenizer.json"), "whisper missing tokenizer fails preflight")
                CHECK_EQUAL(error.backendError.reason, "model load failed: missing tokenizer.json", "whisper missing tokenizer reason")
            } else {
                CHECK(false, "whisper without tokenizer should fail preflight")
            }
            for name in whisperOfflineRequiredFiles {
                try Data("{}".utf8).write(to: whisperDir.appendingPathComponent(name))
            }
            if case .success = validateOfflineModelFiles(descriptor) {
                CHECK(true, "whisper complete local files pass preflight")
            } else {
                CHECK(false, "whisper complete local files should pass preflight")
            }
            let tokenizerURL = whisperDir.appendingPathComponent("tokenizer.json")
            try FileManager.default.removeItem(at: tokenizerURL)
            switch validateOfflineModelFiles(descriptor) {
            case .failure(let error):
                CHECK_EQUAL(error, .missingRequiredFile("tokenizer.json"), "whisper missing tokenizer caught")
            case .success:
                CHECK(false, "whisper missing tokenizer must fail")
            }
            try Data("{}".utf8).write(to: tokenizerURL)
            for required in whisperOfflineRequiredFiles where required != "tokenizer.json" {
                let url = whisperDir.appendingPathComponent(required)
                try FileManager.default.removeItem(at: url)
                switch validateOfflineModelFiles(descriptor) {
                case .failure(let error):
                    CHECK_EQUAL(error, .missingRequiredFile(required), "whisper missing \(required) caught")
                case .success:
                    CHECK(false, "whisper missing \(required) must fail")
                }
                try Data("{}".utf8).write(to: url)
            }
        } else {
            CHECK(false, "whisper descriptor should parse")
        }
        let qwenDir = try workspace.directory("qwen-offline")
        try Data("{\"model_type\":\"qwen3_asr\"}".utf8)
            .write(to: qwenDir.appendingPathComponent("config.json"))
        if case .success(let descriptor) = inspectModelDirectory(qwenDir.path) {
            if case .success = validateOfflineModelFiles(descriptor) {
                CHECK(true, "non-whisper offline preflight is a no-op")
            } else {
                CHECK(false, "non-whisper offline preflight should pass")
            }
        } else {
            CHECK(false, "qwen descriptor should parse")
        }
        let missingOffline = ModelDescriptor(
            directoryPath: workspace.root.appendingPathComponent("missing-offline").path,
            family: .whisper,
            quant: "none",
            modelType: "whisper"
        )
        if case .failure(let error) = validateOfflineModelFiles(missingOffline) {
            CHECK_EQUAL(error, .notFound, "offline preflight missing directory")
        } else {
            CHECK(false, "offline preflight missing directory should fail")
        }
        let fileOffline = ModelDescriptor(
            directoryPath: file.path,
            family: .whisper,
            quant: "none",
            modelType: "whisper"
        )
        if case .failure(let error) = validateOfflineModelFiles(fileOffline) {
            CHECK_EQUAL(error, .notDirectory, "offline preflight file path")
        } else {
            CHECK(false, "offline preflight file path should fail")
        }
    } catch {
        CHECK(false, "testModelConfig setup failed: \(error)")
    }

    CHECK_EQUAL(
        ModelConfigError.missingRequiredFile("tokenizer.json").backendError.reason,
        "model load failed: missing tokenizer.json",
        "missing required file reason"
    )
    CHECK_EQUAL(BackendError.unsupportedModelType.reason, "unsupported-model-type", "unsupported model type reason")
    CHECK_EQUAL(BackendError.loadFailed("").reason, "model load failed", "empty load failure reason")
    CHECK_EQUAL(BackendError.loadFailed("boom").reason, "boom", "load failure reason")
    CHECK_EQUAL(BackendError.warmupFailed.reason, "warmup-failed", "warmup failure reason")
    CHECK_EQUAL(BackendError.transcriptionFailed("").reason, "transcription failed", "empty transcription failure reason")
    CHECK_EQUAL(BackendError.transcriptionFailed("bad").reason, "bad", "transcription failure reason")
    CHECK_EQUAL(backendLoadReason(BackendError.loadFailed("x")), "x", "backendLoadReason passthrough")
    CHECK_EQUAL(backendTranscriptionReason(BackendError.transcriptionFailed("y")), "y", "backendTranscriptionReason passthrough")
    CHECK_EQUAL(BackendError.unsupportedModelType.errorDescription, "unsupported-model-type", "backend error description")
    CHECK_EQUAL(
        truncationNotice(generationTokens: 512, maxTokens: 512, singleChunk: true),
        "output-truncated",
        "single-chunk truncation at max tokens"
    )
    CHECK_EQUAL(
        truncationNotice(generationTokens: 600, maxTokens: 512, singleChunk: true),
        "output-truncated",
        "single-chunk truncation above max tokens"
    )
    CHECK_EQUAL(
        truncationNotice(generationTokens: 511, maxTokens: 512, singleChunk: true),
        nil,
        "no truncation below max tokens"
    )
    CHECK_EQUAL(
        truncationNotice(generationTokens: 0, maxTokens: 0, singleChunk: true),
        nil,
        "zero max tokens disables truncation notice"
    )
    CHECK_EQUAL(
        truncationNotice(generationTokens: 1024, maxTokens: 512, singleChunk: false),
        nil,
        "multi-chunk summed tokens crossing the per-chunk cap are not truncation"
    )
    CHECK_EQUAL(familySingleChunkSeconds(.whisper), 30, "whisper single-chunk seconds")
    CHECK_EQUAL(familySingleChunkSeconds(.qwen3ASR), 1200, "qwen single-chunk seconds")
    CHECK(isSingleChunkTranscription(family: .whisper, audioDurationSeconds: 30), "whisper at single-chunk boundary")
    CHECK(!isSingleChunkTranscription(family: .whisper, audioDurationSeconds: 30.001), "whisper multi-chunk after boundary")
    CHECK(isSingleChunkTranscription(family: .qwen3ASR, audioDurationSeconds: 1200), "qwen at single-chunk boundary")
    CHECK(!isSingleChunkTranscription(family: .qwen3ASR, audioDurationSeconds: 1200.001), "qwen multi-chunk after boundary")
}

func testLanguageMapper() {
    let chineseAlias = "\u{4E2D}\u{6587}"

    func expectSuccess(_ raw: String, _ family: String, _ expected: String?, _ label: String) {
        switch LanguageMapper.resolve(raw, family: family) {
        case .success(let value):
            CHECK_EQUAL(value, expected, label)
        case .failure(let error):
            CHECK(false, "\(label): unexpected failure \(error.message)")
        }
    }
    func expectFailure(_ raw: String, _ family: String, _ label: String) {
        switch LanguageMapper.resolve(raw, family: family) {
        case .success(let value):
            CHECK(false, "\(label): unexpected success \(String(describing: value))")
        case .failure(let error):
            CHECK_EQUAL(error, .invalidLanguage, "\(label) error")
            CHECK_EQUAL(error.message, "invalid language", "\(label) message")
        }
    }

    for family in ["qwen3_asr", "whisper", "unknown_family"] {
        expectSuccess("auto", family, nil, "\(family) auto")
        expectSuccess(" AUTO ", family, nil, "\(family) auto trimmed case")
        expectFailure("   ", family, "\(family) blank language")
        expectFailure("", family, "\(family) empty language")
        expectSuccess(" Klingon ", family, "Klingon", "\(family) unknown passes through trimmed")
    }
    let mappings: [(String, String, String)] = [
        ("zh", "Chinese", "zh"),
        ("ZH", "Chinese", "zh"),
        ("Chinese", "Chinese", "zh"),
        ("mandarin", "Chinese", "zh"),
        ("cmn", "Chinese", "zh"),
        ("zh-cn", "Chinese", "zh"),
        ("zh-TW", "Chinese", "zh"),
        ("zh-Hans", "Chinese", "zh"),
        ("zh-Hant", "Chinese", "zh"),
        (chineseAlias, "Chinese", "zh"),
        ("yue", "Cantonese", "yue"),
        ("Cantonese", "Cantonese", "yue"),
        ("en", "English", "en"),
        ("en-US", "English", "en"),
        ("en-GB", "English", "en"),
        ("English", "English", "en"),
        ("ja", "Japanese", "ja"),
        ("ja-JP", "Japanese", "ja"),
        ("Japanese", "Japanese", "ja"),
        ("ko", "Korean", "ko"),
        ("ko-KR", "Korean", "ko"),
        ("Korean", "Korean", "ko"),
        ("fr", "French", "fr"),
        ("francais", "French", "fr"),
        ("French", "French", "fr"),
        ("de", "German", "de"),
        ("deutsch", "German", "de"),
        ("german", "German", "de"),
        ("es", "Spanish", "es"),
        ("espanol", "Spanish", "es"),
        ("spanish", "Spanish", "es"),
        ("it", "Italian", "it"),
        ("italian", "Italian", "it"),
        ("pt", "Portuguese", "pt"),
        ("portuguese", "Portuguese", "pt"),
        ("ru", "Russian", "ru"),
        ("russian", "Russian", "ru"),
        ("ar", "Arabic", "ar"),
        ("arabic", "Arabic", "ar"),
        ("el", "Greek", "el"),
        ("greek", "Greek", "el"),
        ("nl", "Dutch", "nl"),
        ("dutch", "Dutch", "nl"),
        ("pl", "Polish", "pl"),
        ("polish", "Polish", "pl"),
        ("tr", "Turkish", "tr"),
        ("turkish", "Turkish", "tr"),
        ("th", "Thai", "th"),
        ("thai", "Thai", "th"),
        ("vi", "Vietnamese", "vi"),
        ("vietnamese", "Vietnamese", "vi"),
        ("id", "Indonesian", "id"),
        ("indonesian", "Indonesian", "id"),
        ("ms", "Malay", "ms"),
        ("malay", "Malay", "ms"),
        ("hi", "Hindi", "hi"),
        ("hindi", "Hindi", "hi"),
        ("uk", "Ukrainian", "uk"),
        ("ukrainian", "Ukrainian", "uk"),
        ("cs", "Czech", "cs"),
        ("czech", "Czech", "cs"),
        ("da", "Danish", "da"),
        ("danish", "Danish", "da"),
        ("fi", "Finnish", "fi"),
        ("finnish", "Finnish", "fi"),
        ("hu", "Hungarian", "hu"),
        ("hungarian", "Hungarian", "hu"),
        ("no", "Norwegian", "no"),
        ("norwegian", "Norwegian", "no"),
        ("sv", "Swedish", "sv"),
        ("swedish", "Swedish", "sv"),
        ("he", "Hebrew", "he"),
        ("hebrew", "Hebrew", "he"),
        ("fa", "Persian", "fa"),
        ("persian", "Persian", "fa"),
        ("bn", "Bengali", "bn"),
        ("bengali", "Bengali", "bn"),
        ("ta", "Tamil", "ta"),
        ("tamil", "Tamil", "ta"),
        ("te", "Telugu", "te"),
        ("telugu", "Telugu", "te"),
        ("ur", "Urdu", "ur"),
        ("urdu", "Urdu", "ur"),
        ("sw", "Swahili", "sw"),
        ("swahili", "Swahili", "sw"),
        ("tl", "Filipino", "tl"),
        ("fil", "Filipino", "tl"),
        ("tagalog", "Filipino", "tl"),
    ]
    for (raw, expectedQwen, expectedWhisper) in mappings {
        expectSuccess(raw, "qwen3_asr", expectedQwen, "qwen3_asr language \(raw)")
        expectSuccess(raw, "whisper", expectedWhisper, "whisper language \(raw)")
    }

    CHECK(LanguageMapper.isAuto(" Auto "), "isAuto trims and lowercases")
    CHECK(!LanguageMapper.isAuto("auto!"), "isAuto rejects prefix")


}

func testPunctuation() {
    func expectOption(_ raw: String?, _ family: String, _ expected: Bool, _ label: String) {
        switch PunctuationNormalizer.resolveOption(raw, family: family) {
        case .success(let value):
            CHECK_EQUAL(value, expected, label)
        case .failure(let error):
            CHECK(false, "\(label): unexpected failure \(error.message)")
        }
    }
    func expectOptionFailure(_ raw: String?, _ family: String, _ label: String) {
        switch PunctuationNormalizer.resolveOption(raw, family: family) {
        case .success(let value):
            CHECK(false, "\(label): unexpected success \(value)")
        case .failure(let error):
            CHECK_EQUAL(error, .invalidValue, "\(label) error")
            CHECK_EQUAL(error.message, "invalid normalize_punctuation", "\(label) message")
        }
    }

    CHECK(PunctuationNormalizer.defaultEnabled(family: "whisper"), "whisper default punctuation on")
    CHECK(!PunctuationNormalizer.defaultEnabled(family: "qwen3_asr"), "qwen default punctuation off")
    CHECK(!PunctuationNormalizer.defaultEnabled(family: "unknown"), "unknown default punctuation off")

    for family in ["whisper", "qwen3_asr"] {
        let expectedDefault = PunctuationNormalizer.defaultEnabled(family: family)
        expectOption(nil, family, expectedDefault, "\(family) nil default")
        expectOption("", family, expectedDefault, "\(family) empty default")
        expectOption("  ", family, expectedDefault, "\(family) whitespace default")
        expectOption("default", family, expectedDefault, "\(family) default keyword")
        expectOption("auto", family, expectedDefault, "\(family) auto keyword")
        for on in ["zh", "ZH", " on ", "true", "1"] {
            expectOption(on, family, true, "\(family) on \(on)")
        }
        for off in ["none", "off", "false", "0", "no", " NONE "] {
            expectOption(off, family, false, "\(family) off \(off)")
        }
        for invalid in ["maybe", "zh-CN", "2", "on,off"] {
            expectOptionFailure(invalid, family, "\(family) invalid \(invalid)")
        }
    }

    CHECK(!PunctuationNormalizer.containsCJK("abc"), "containsCJK false")
    CHECK(PunctuationNormalizer.containsCJK("\u{4E2D}"), "containsCJK true")
    CHECK(!PunctuationNormalizer.containsCJK(",."), "containsCJK punctuation false")

    let comma = "\u{FF0C}"
    let period = "\u{3002}"
    let question = "\u{FF1F}"
    let exclamation = "\u{FF01}"
    let colon = "\u{FF1A}"
    let semicolon = "\u{FF1B}"

    func expectNormalized(_ input: String, _ expected: String, _ label: String) {
        CHECK_EQUAL(PunctuationNormalizer.normalizeChinese(input), expected, label)
    }

    expectNormalized("", "", "empty text")
    expectNormalized("Hello, world. How are you?", "Hello, world. How are you?", "English unchanged")
    expectNormalized("Price is 2.5%, ok. e.g. https://a.b", "Price is 2.5%, ok. e.g. https://a.b", "English numeric and URL unchanged")

    // CJK: comma and full stop become full width.
    expectNormalized(
        "\u{4F60}\u{597D}, \u{4E16}\u{754C}.",
        "\u{4F60}\u{597D}\(comma) \u{4E16}\u{754C}\(period)",
        "Chinese comma and period"
    )
    expectNormalized(
        "\u{4E2D},\u{6587}.\u{95EE}?\u{53F9}!\u{5192}:\u{5206};",
        "\u{4E2D}\(comma)\u{6587}\(period)\u{95EE}\(question)\u{53F9}\(exclamation)\u{5192}\(colon)\u{5206}\(semicolon)",
        "all Chinese punctuation converted"
    )
    expectNormalized(
        "\u{4EF7}\u{683C}2.5%, 1,000, 10:30.",
        "\u{4EF7}\u{683C}2.5%\(comma) 1,000\(comma) 10:30\(period)",
        "ITN punctuation protected in Chinese sentence"
    )
    expectNormalized(
        "\u{7248}\u{672C}e.g.\u{53EF}\u{7528}",
        "\u{7248}\u{672C}e.g.\u{53EF}\u{7528}",
        "ASCII abbreviation dot protected"
    )
    expectNormalized(
        "\u{6253}\u{5F00}https://a.b\u{770B}\u{770B}.",
        "\u{6253}\u{5F00}https://a.b\u{770B}\u{770B}\(period)",
        "URL punctuation protected except sentence end"
    )
    expectNormalized("\u{7B49}\u{7B49}...", "\u{7B49}\u{7B49}...", "ellipsis protected")
    expectNormalized(
        "\u{4EE3}\u{7801}a,b\u{6D4B}\u{8BD5}",
        "\u{4EE3}\u{7801}a,b\u{6D4B}\u{8BD5}",
        "comma inside ASCII token protected"
    )
    expectNormalized(
        "\u{4ECA}\u{5929}\u{4E0B}\u{96E8}. \u{660E}\u{5929}\u{6674}.",
        "\u{4ECA}\u{5929}\u{4E0B}\u{96E8}\(period) \u{660E}\u{5929}\u{6674}\(period)",
        "two Chinese sentences inherit conversion"
    )
    expectNormalized(
        "\u{4ECA}\u{5929}\u{4E0B}\u{96E8}. Tomorrow is fine.",
        "\u{4ECA}\u{5929}\u{4E0B}\u{96E8}\(period) Tomorrow is fine.",
        "English sentence after Chinese stays ASCII"
    )
    expectNormalized(
        "\u{4E2D}\u{6587}!\nHello.",
        "\u{4E2D}\u{6587}\(exclamation)\nHello.",
        "newline resets sentence inheritance"
    )

    // Neighbour-aware conversion keeps English abbreviations, scope operators,
    // spaced operators, leading decimals, and trailing URL query marks intact
    // even when the surrounding segment contains CJK text.
    expectNormalized("\u{4F60}\u{597D},world", "\u{4F60}\u{597D}\(comma)world", "comma with CJK neighbour converts")
    expectNormalized("Dr. Smith", "Dr. Smith", "abbreviation period unchanged standalone")
    expectNormalized("Fig. 3", "Fig. 3", "figure abbreviation period unchanged standalone")
    expectNormalized("Mr. Jones", "Mr. Jones", "title abbreviation period unchanged standalone")
    expectNormalized("std::vector", "std::vector", "scope operator colons unchanged standalone")
    expectNormalized("a ? b : c", "a ? b : c", "spaced ternary operators unchanged standalone")
    expectNormalized(".5 \u{5143}", ".5 \u{5143}", "leading decimal dot unchanged")
    expectNormalized(
        "\u{6253}\u{5F00} https://a.b/path?",
        "\u{6253}\u{5F00} https://a.b/path?",
        "trailing URL question mark unchanged"
    )
    expectNormalized("\u{4E2D}\u{6587} Dr. Smith", "\u{4E2D}\u{6587} Dr. Smith", "abbreviation period unchanged in Chinese context")
    expectNormalized("\u{4E2D}\u{6587} Fig. 3", "\u{4E2D}\u{6587} Fig. 3", "figure abbreviation unchanged in Chinese context")
    expectNormalized("\u{4E2D}\u{6587} Mr. Jones", "\u{4E2D}\u{6587} Mr. Jones", "title abbreviation unchanged in Chinese context")
    expectNormalized("\u{4E2D}\u{6587} std::vector", "\u{4E2D}\u{6587} std::vector", "scope operator unchanged in Chinese context")
    expectNormalized("\u{4E2D}\u{6587} a ? b : c", "\u{4E2D}\u{6587} a ? b : c", "spaced ternary unchanged in Chinese context")
    expectNormalized("\u{4E2D}\u{6587} .5 \u{5143}", "\u{4E2D}\u{6587} .5 \u{5143}", "leading decimal unchanged in Chinese context")
    expectNormalized(
        "\u{6253}\u{5F00} https://a.b/path?\u{770B}\u{770B}",
        "\u{6253}\u{5F00} https://a.b/path?\u{770B}\u{770B}",
        "trailing URL question mark unchanged in Chinese context"
    )
    expectNormalized("\u{4E2D}\u{6587} hello, world", "\u{4E2D}\u{6587} hello, world", "ASCII word comma unchanged in Chinese context")
}

func testIdleStateAndGuard() {
    let counter = LockedCounter()
    let state = IdleState(onExpire: { counter.increment() })

    CHECK_EQUAL(state.activeCount(), 0, "initial active count")
    CHECK_EQUAL(state.snapshot().armed, false, "initially unarmed")
    CHECK(!state.expireIfIdle(timeoutSeconds: 1), "unarmed never expires")
    CHECK(!state.expireIfIdle(timeoutSeconds: 0), "zero timeout never expires")
    CHECK_EQUAL(state.pollTimeoutMs(timeoutSeconds: 1, fallbackMs: 100), 100, "unarmed poll timeout")
    CHECK_EQUAL(state.pollTimeoutMs(timeoutSeconds: 0, fallbackMs: 77), 77, "disabled poll timeout")

    let now = IdleState.nowNs()
    state.arm(readyTimeNs: now, timeoutSeconds: 0)
    CHECK_EQUAL(state.snapshot().armed, false, "arm with zero timeout disables")
    CHECK(!state.expireIfIdle(timeoutSeconds: 1), "disabled state never expires")

    let past = now &- 2_000_000_000
    state.arm(readyTimeNs: past, timeoutSeconds: 1)
    CHECK_EQUAL(state.snapshot().armed, true, "armed true")
    CHECK(!state.expireIfIdle(timeoutSeconds: 0), "disabled check ignores past deadline")
    CHECK(state.expireIfIdle(timeoutSeconds: 1), "past deadline expires")
    CHECK_EQUAL(counter.current(), 1, "expire callback invoked once")

    let future = IdleState(onExpire: { counter.increment() })
    future.arm(readyTimeNs: IdleState.nowNs() &+ 5_000_000_000, timeoutSeconds: 1)
    CHECK(!future.expireIfIdle(timeoutSeconds: 1), "future deadline does not expire")
    CHECK_EQUAL(future.pollTimeoutMs(timeoutSeconds: 1, fallbackMs: 100), 100, "future deadline caps at fallback")
    let longPoll = future.pollTimeoutMs(timeoutSeconds: 1, fallbackMs: 10_000)
    CHECK(longPoll > 0 && longPoll <= 6000, "future deadline poll timeout bounded (\(longPoll))")

    // Active requests block idle expiry even when the deadline has passed.
    let activeCounter = LockedCounter()
    let activeState = IdleState(onExpire: { activeCounter.increment() })
    activeState.arm(readyTimeNs: IdleState.nowNs() &- 3_000_000_000, timeoutSeconds: 1)
    activeState.requestStarted(timeoutSeconds: 0)
    CHECK_EQUAL(activeState.activeCount(), 1, "active count after start")
    CHECK(!activeState.expireIfIdle(timeoutSeconds: 1), "active request blocks idle exit")
    CHECK_EQUAL(activeState.pollTimeoutMs(timeoutSeconds: 1, fallbackMs: 100), 100, "active request poll timeout fallback")
    activeState.requestStarted(timeoutSeconds: 0)
    CHECK_EQUAL(activeState.activeCount(), 2, "nested active request count")
    activeState.requestFinished(timeoutSeconds: 0, completed: true)
    CHECK_EQUAL(activeState.activeCount(), 1, "one request finished still active")
    CHECK(!activeState.expireIfIdle(timeoutSeconds: 1), "still active blocks idle exit")
    activeState.requestFinished(timeoutSeconds: 0, completed: true)
    CHECK_EQUAL(activeState.activeCount(), 0, "all requests finished")
    CHECK(activeState.expireIfIdle(timeoutSeconds: 1), "idle exit allowed after finish")
    CHECK_EQUAL(activeCounter.current(), 1, "active expire callback once")

    // requestFinished without an active request never underflows.
    activeState.requestFinished(timeoutSeconds: 0, completed: true)
    CHECK_EQUAL(activeState.activeCount(), 0, "finished without active does not underflow")

    // requestStarted refreshes the deadline; completed=false does not.
    let refreshState = IdleState()
    refreshState.arm(readyTimeNs: IdleState.nowNs() &- 5_000_000_000, timeoutSeconds: 1)
    let beforeStart = IdleState.nowNs()
    refreshState.requestStarted(timeoutSeconds: 5)
    let afterStart = refreshState.snapshot()
    CHECK(afterStart.deadlineNs >= beforeStart &+ 4_900_000_000, "requestStarted refreshes deadline")
    CHECK(!refreshState.expireIfIdle(timeoutSeconds: 1), "refreshed deadline not expired")
    refreshState.requestFinished(timeoutSeconds: 5, completed: false)
    CHECK_EQUAL(refreshState.snapshot().deadlineNs, afterStart.deadlineNs, "completed=false does not refresh")
    let beforeFinish = IdleState.nowNs()
    refreshState.requestStarted(timeoutSeconds: 5)
    refreshState.requestFinished(timeoutSeconds: 5, completed: true)
    let afterFinish = refreshState.snapshot()
    CHECK(afterFinish.deadlineNs >= beforeFinish &+ 4_900_000_000, "completed=true refreshes deadline")

    // ActiveRequestGuard calls requestStarted + refresh once at creation, and
    // requestFinished once on finish()/deinit.
    let guardCounter = LockedCounter()
    let guardState = IdleState(onExpire: { guardCounter.increment() })
    guardState.arm(readyTimeNs: IdleState.nowNs() &- 2_000_000_000, timeoutSeconds: 1)
    let refreshCounter = LockedCounter()
    let completedCounter = LockedCounter()
    var activeGuard: ActiveRequestGuard? = ActiveRequestGuard(
        idle: guardState,
        timeoutSeconds: 0,
        refreshIdleDeadline: { refreshCounter.increment() },
        isCompleted: {
            completedCounter.increment()
            return true
        }
    )
    CHECK_EQUAL(guardState.activeCount(), 1, "guard marks request active")
    CHECK_EQUAL(refreshCounter.current(), 1, "guard refreshes deadline once at init")
    CHECK(!guardState.expireIfIdle(timeoutSeconds: 1), "guard blocks idle expiry")
    activeGuard?.finish()
    CHECK_EQUAL(guardState.activeCount(), 0, "guard finish clears active request")
    CHECK_EQUAL(completedCounter.current(), 1, "guard evaluates completion once")
    CHECK_EQUAL(refreshCounter.current(), 1, "guard finish does not refresh deadline")
    activeGuard?.finish()
    CHECK_EQUAL(guardState.activeCount(), 0, "guard finish is idempotent")
    activeGuard = nil
    CHECK_EQUAL(guardState.activeCount(), 0, "guard deinit after finish is safe")
    CHECK(guardState.expireIfIdle(timeoutSeconds: 1), "guard finished allows idle exit")
    CHECK_EQUAL(guardCounter.current(), 1, "guard expire callback once")

    // Deinit without explicit finish still releases the active request.
    let deinitState = IdleState()
    deinitState.arm(readyTimeNs: IdleState.nowNs() &- 2_000_000_000, timeoutSeconds: 1)
    var deinitGuard: ActiveRequestGuard? = ActiveRequestGuard(
        idle: deinitState,
        timeoutSeconds: 0,
        refreshIdleDeadline: {},
        isCompleted: { false }
    )
    CHECK_EQUAL(deinitState.activeCount(), 1, "deinit guard active")
    CHECK(deinitGuard != nil, "deinit guard live before release")
    deinitGuard = nil
    CHECK_EQUAL(deinitState.activeCount(), 0, "deinit guard releases request")
    CHECK(deinitState.expireIfIdle(timeoutSeconds: 1), "deinit guard allows idle exit")
}

func testInferenceScheduler() {
    CHECK_EQUAL(InferencePriority.parse("live"), .live, "priority live header")
    CHECK_EQUAL(InferencePriority.parse("  Draft\t"), .draft, "priority draft header")
    CHECK_EQUAL(InferencePriority.parse("offline"), .offline, "priority offline header")
    CHECK_EQUAL(InferencePriority.parse(""), .offline, "priority missing defaults offline")
    CHECK_EQUAL(InferencePriority.parse("unknown"), .offline, "priority unknown defaults offline")
    CHECK(InferencePriority.live < InferencePriority.draft, "live outranks draft")
    CHECK(InferencePriority.draft < InferencePriority.offline, "draft outranks offline")

    let scheduler = InferenceScheduler()
    switch scheduler.acquire(priority: .offline, cancellation: { true }) {
    case .cancelled:
        CHECK(true, "cancelled acquire returns cancelled")
    case .busy, .acquired:
        CHECK(false, "cancelled acquire must not acquire")
    }

    let owner: InferenceLease
    switch scheduler.acquire(priority: .live) {
    case .acquired(let lease):
        owner = lease
        CHECK_EQUAL(lease.priority, .live, "owner keeps requested priority")
        CHECK_EQUAL(scheduler.waitingCounts().live, 0, "no waiters right after acquire")
    case .busy, .cancelled:
        CHECK(false, "idle scheduler acquires live")
        return
    }

    switch scheduler.acquire(priority: .draft) {
    case .busy:
        CHECK(true, "draft fast-busy while owned")
    case .acquired, .cancelled:
        CHECK(false, "draft must be busy while owned")
    }

    let order = LockedBox<[String]>([])
    let offlineDone = DispatchSemaphore(value: 0)
    let liveDone = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        let result = scheduler.acquire(priority: .offline)
        if case .acquired(let lease) = result {
            order.set(order.get() + ["offline"])
            lease.release()
        }
        offlineDone.signal()
    }
    CHECK(
        waitForCondition { scheduler.waitingCounts().offline == 1 },
        "offline waiter queued"
    )
    DispatchQueue.global(qos: .userInitiated).async {
        let result = scheduler.acquire(priority: .live)
        if case .acquired(let lease) = result {
            order.set(order.get() + ["live"])
            lease.release()
        }
        liveDone.signal()
    }
    CHECK(
        waitForCondition { scheduler.waitingCounts().live == 1 },
        "live waiter queued"
    )
    switch scheduler.acquire(priority: .draft) {
    case .busy:
        CHECK(true, "draft fast-busy while live waits")
    case .acquired, .cancelled:
        CHECK(false, "draft must be busy while live waits")
    }
    switch scheduler.acquire(priority: .draft, cancellation: { true }) {
    case .cancelled:
        CHECK(true, "draft cancellation returns cancelled")
    case .busy, .acquired:
        CHECK(false, "cancelled draft must not acquire")
    }

    owner.release()
    CHECK(liveDone.wait(timeout: .now() + 3) == .success, "live waiter acquired first")
    CHECK(offlineDone.wait(timeout: .now() + 3) == .success, "offline waiter acquired after live")
    CHECK_EQUAL(order.get(), ["live", "offline"], "live owned before waiting offline")

    switch scheduler.acquire(priority: .draft) {
    case .acquired(let draftLease):
        CHECK_EQUAL(draftLease.priority, .draft, "draft acquires when idle")
        switch scheduler.acquire(priority: .draft) {
        case .busy:
            CHECK(true, "second draft fast-busy while first draft owns")
        case .acquired, .cancelled:
            CHECK(false, "second draft must be busy")
        }
        draftLease.release()
    case .busy, .cancelled:
        CHECK(false, "draft should acquire when idle")
        return
    }
    switch scheduler.acquire(priority: .offline) {
    case .acquired(let finalLease):
        CHECK_EQUAL(finalLease.priority, .offline, "offline acquires after release")
        finalLease.release()
    case .busy, .cancelled:
        CHECK(false, "offline should acquire after all releases")
    }
}

func testProtocolHelpers() {
    let token = "tok_" + String(repeating: "x", count: 64)
    CHECK(constantTimeEquals(token, token), "constant-time equal tokens")
    CHECK(!constantTimeEquals(token, token + "y"), "constant-time suffix differs")
    CHECK(!constantTimeEquals(token, String(token.dropLast())), "constant-time prefix differs")
    CHECK(!constantTimeEquals(token, String(token.reversed())), "constant-time reordered differs")
    CHECK(constantTimeEquals("", ""), "constant-time empty equal")
    CHECK(!constantTimeEquals("", "a"), "constant-time empty differs")
    CHECK(!constantTimeEquals("a", ""), "constant-time empty differs reversed")

    let input = "a\"b\\c\n\r\t\u{08}\u{0C}\u{01}\u{7F}\u{E9}"
    let expected = "\"a\\\"b\\\\c\\n\\r\\t\\b\\f\\u0001\u{7F}\u{E9}\""
    CHECK_EQUAL(jsonString(input), expected, "jsonString escaping")
    CHECK_EQUAL(
        jsonErrorBody("bad \"x\""),
        "{\"error\":\"bad \\\"x\\\"\"}",
        "jsonErrorBody escaping"
    )

    CHECK_EQUAL(statusText(200), "OK", "status 200")
    CHECK_EQUAL(statusText(400), "Bad Request", "status 400")
    CHECK_EQUAL(statusText(401), "Unauthorized", "status 401")
    CHECK_EQUAL(statusText(404), "Not Found", "status 404")
    CHECK_EQUAL(statusText(405), "Method Not Allowed", "status 405")
    CHECK_EQUAL(statusText(408), "Request Timeout", "status 408")
    CHECK_EQUAL(statusText(411), "Length Required", "status 411")
    CHECK_EQUAL(statusText(413), "Payload Too Large", "status 413")
    CHECK_EQUAL(statusText(431), "Request Header Fields Too Large", "status 431")
    CHECK_EQUAL(statusText(500), "Internal Server Error", "status 500")
    CHECK_EQUAL(statusText(503), "Service Unavailable", "status 503")
    CHECK_EQUAL(statusText(418), "Error", "unknown status text")

    func request(version: String, headers: [(String, String)]) -> Request {
        return Request(method: "POST", target: "/inference", version: version, headers: headers, body: [])
    }
    CHECK(expect100Continue(request(version: "HTTP/1.1", headers: [("expect", "100-continue")])), "expect 100 accepted")
    CHECK(expect100Continue(request(version: "HTTP/1.1", headers: [("expect", " 100-Continue ")])), "expect 100 case whitespace")
    CHECK(!expect100Continue(request(version: "HTTP/1.0", headers: [("expect", "100-continue")])), "HTTP/1.0 expect ignored")
    CHECK(!expect100Continue(request(version: "HTTP/1.1", headers: [])), "missing expect")
    CHECK(!expect100Continue(request(version: "HTTP/1.1", headers: [("expect", "something")])), "unknown expect")
    CHECK(!expect100Continue(request(version: "HTTP/1.1", headers: [("expect", "100-continue, x")])), "combined expect")

    let haystack: [UInt8] = [1, 2, 3, 2, 3]
    CHECK_EQUAL(findBytes(haystack, [2, 3], from: 0), 1, "findBytes first")
    CHECK_EQUAL(findBytes(haystack, [2, 3], from: 2), 3, "findBytes later")
    CHECK_EQUAL(findBytes(haystack, [2, 3], from: 4), nil, "findBytes not found")
    CHECK_EQUAL(findBytes(haystack, [], from: 0), nil, "findBytes empty needle")
    CHECK_EQUAL(findBytes(haystack, [2, 3], from: -1), nil, "findBytes negative start")
    CHECK_EQUAL(findBytes(haystack, [1, 2, 3, 2, 3, 4], from: 0), nil, "findBytes long needle")
    CHECK_EQUAL(findBytes(haystack, [3], from: 0), 2, "findBytes single byte")

    let listener = createLoopbackListener(port: 0)
    CHECK(listener.fd >= 0, "loopback listener created")
    CHECK(listener.error.isEmpty, "loopback listener no error")
    CHECK(listener.port > 0 && listener.port != 17890, "loopback listener port assigned (\(listener.port))")
    if listener.fd >= 0 {
        let second = createLoopbackListener(port: listener.port)
        CHECK(second.fd < 0, "second listener on same port fails")
        CHECK_CONTAINS(second.error, "bind failed", "bind failure message")
        if second.fd >= 0 {
            _ = Darwin.close(second.fd)
        }
        _ = Darwin.close(listener.fd)
    }

    resetProcessState()
    CHECK(!isShutdownRequested(), "reset clears shutdown request")
    CHECK(!isParentGone(), "reset clears parent gone")
    CHECK_EQUAL(requestedSignalNumber(), 0, "reset clears signal number")
    requestShutdown()
    CHECK(isShutdownRequested(), "requestShutdown sets flag")
    clearShutdownRequest()
    CHECK(!isShutdownRequested(), "clearShutdownRequest clears flag")
    markParentGone()
    CHECK(isParentGone() && isShutdownRequested(), "markParentGone sets both flags")
    setSignalNumber(15)
    CHECK_EQUAL(requestedSignalNumber(), 15, "setSignalNumber stores number")
    resetProcessState()
    CHECK(!isShutdownRequested() && !isParentGone() && requestedSignalNumber() == 0, "reset after all flags")

    let pieces = buildMultipart(wav: shortWAV(seconds: 0.1), fields: [("language", "en")])
    let boundaryResult = parseMultipartBoundary(pieces.contentType)
    if case .success(let boundary) = boundaryResult,
       case .success(let parts) = parseMultipartBody(pieces.body, boundary: boundary) {
        CHECK_EQUAL(parts.count, 2, "protocol helper multipart round trip")
    } else {
        CHECK(false, "protocol helper multipart round trip failed")
    }
}

func testSourceOfflineContract() {
    let pureSources = [
        "Args.swift", "Backend.swift", "CLI.swift", "HTTP.swift", "IdleState.swift",
        "Language.swift", "Log.swift", "ModelConfig.swift", "Multipart.swift",
        "ProcessState.swift", "Punctuation.swift", "Server.swift", "VAD.swift",
        "WAV.swift",
    ]
    let mlxSources = ["Main.swift", "MLXBackend.swift"]
    do {
        let names = try sourceFileNames()
        CHECK_EQUAL(names, (pureSources + mlxSources).sorted(), "production source file set matches seam")
        for name in names {
            let text = try readSource("Sources/pcm2text/\(name)")
            let outbound = try containsRegex(
                "\\b(connect|getaddrinfo|gethostbyname|gethostbyaddr|sendto|recvfrom|inet_addr)\\s*\\(",
                in: text
            )
            CHECK(!outbound, "\(name) must not contain outbound network primitives")
            let hubClient = try containsRegex(
                "URLSession|NWConnection|CFSocket|fromPretrained|\\bHub\\(|HubApi",
                in: text
            )
            CHECK(!hubClient, "\(name) has no networking/hub client")
            let urlLiteral = try containsRegex("https?://", in: text)
            CHECK(!urlLiteral, "\(name) has no hardcoded URL")
            let crashPrimitive = try containsRegex("preconditionFailure|fatalError", in: text)
            CHECK(!crashPrimitive, "\(name) has no crash primitives")
        }

        let httpSource = try readSource("Sources/pcm2text/HTTP.swift")
        CHECK_CONTAINS(httpSource, "127.0.0.1", "HTTP listener uses literal loopback address")
        CHECK_CONTAINS(httpSource, "inet_pton(AF_INET", "HTTP listener binds IPv4 loopback")

        let mlxSource = try readSource("Sources/pcm2text/MLXBackend.swift")
        CHECK_CONTAINS(mlxSource, "source: \"mlx\"", "MLX backend reports source mlx")
        CHECK_CONTAINS(mlxSource, "Qwen3ASRModel.fromModelDirectory", "qwen local directory loader")
        CHECK_NOT_CONTAINS(mlxSource, "GLMASRModel", "removed GLM loader is gone")
        CHECK_NOT_CONTAINS(mlxSource, "CohereTranscribe2Model", "removed Cohere loader is gone")
        CHECK_CONTAINS(mlxSource, "WhisperModel.fromDirectory", "whisper local directory loader")
        CHECK_CONTAINS(mlxSource, "validateOfflineModelFiles(descriptor)", "whisper offline preflight call")
        let modelConfigSource = try readSource("Sources/pcm2text/ModelConfig.swift")
        CHECK_CONTAINS(modelConfigSource, "\"tokenizer.json\"", "whisper tokenizer fail-closed check")
        CHECK_CONTAINS(modelConfigSource, "missingRequiredFile(name)", "whisper missing tokenizer error")
        CHECK_CONTAINS(mlxSource, "truncationNotice(", "mlx backend computes truncation notice")
        CHECK_CONTAINS(mlxSource, "singleChunk: singleChunk", "mlx backend passes single-chunk scope")
        CHECK_CONTAINS(mlxSource, "isSingleChunkTranscription(", "mlx backend derives single-chunk scope from duration")
        CHECK_CONTAINS(mlxSource, "output.generationTokens", "mlx backend reads generation token count")
        CHECK_CONTAINS(mlxSource, "MLXArray([Float](repeating: 0, count: 16000))", "warmup uses one second of silence")
        CHECK_CONTAINS(mlxSource, "BackendError.warmupFailed", "warmup failure error")
        CHECK_CONTAINS(mlxSource, "Memory.clearCache()", "mlx backend clears cache pool")
        let serverSource = try readSource("Sources/pcm2text/Server.swift")
        CHECK_CONTAINS(serverSource, "final class InferenceScheduler", "server defines priority scheduler")
        CHECK_CONTAINS(serverSource, "for _ in 0..<4 {", "server uses four workers")
        CHECK_CONTAINS(serverSource, "x-d3200-priority", "server parses priority header")
        CHECK_CONTAINS(serverSource, "scheduler.hasPendingLive()", "offline chunks yield to live")
        if let whisperCheck = mlxSource.range(of: "validateOfflineModelFiles(descriptor)"),
           let loader = mlxSource.range(of: "loaded = try runAsyncBlocking")
        {
            CHECK(whisperCheck.lowerBound < loader.lowerBound, "whisper check runs before model loading")
        } else {
            CHECK(false, "whisper fail-closed ordering")
        }
        // Every release marker required by packaging/verify.sh --deployable must be a
        // literal in the pure-core or MLX sources, and legacy markers must not.
        let requiredMarkers = [
            "pcm2text - local transcription helper (loopback only)",
            "--token-stdin",
            "--max-seconds",
            "X-D3200-Token",
            "/health",
            "/inference",
            "/v1/audio/transcriptions",
            "127.0.0.1",
            "{\"status\":\"loading model\"}",
            "unsupported-model-type",
            "invalid language",
            "expected 16 kHz WAV",
            "normalize_punctuation",
            "model load failed",
            "family",
            "quant",
            "source",
            "context",
        ]
        var allSources = ""
        for name in names {
            allSources += try readSource("Sources/pcm2text/\(name)")
            allSources += "\n"
        }
        for marker in requiredMarkers {
            CHECK_CONTAINS(allSources, marker, "source carries required marker \(marker)")
        }
        let forbiddenMarkers = [
            "PCM2TEXT_STUB_",
            "stub[",
            "transcribe.cpp",
            "transcribe_abi",
            "libtranscribe.dylib",
            "libggml",
            "silero_vad",
            "prebuilt-dlopen",
        ]
        for marker in forbiddenMarkers {
            CHECK_NOT_CONTAINS(allSources, marker, "source does not carry legacy marker \(marker)")
        }

        let package = try readSource("Package.swift")
        CHECK_CONTAINS(package, "// swift-tools-version: 6.3", "Swift tools version 6.3")
        CHECK_CONTAINS(package, ".macOS(.v14)", "macOS 14 minimum")
        CHECK_CONTAINS(package, ".package(path: \".build/mlx-swift\")", "local mlx-swift dependency")
        CHECK_CONTAINS(package, ".package(path: \".build/mlx-audio-swift\")", "local mlx-audio-swift dependency")
        CHECK_NOT_CONTAINS(package, "https://", "manifest has no remote package URL")
        CHECK_NOT_CONTAINS(package, ".metal", "manifest has no metal sources")

        let resolvedData = try readFile(
            URL(fileURLWithPath: engineRootPath()).appendingPathComponent("Package.resolved")
        )
        if let resolved = try JSONSerialization.jsonObject(with: resolvedData) as? [String: Any],
           let pins = resolved["pins"] as? [[String: Any]]
        {
            var versions: [String: String] = [:]
            for pin in pins {
                if let identity = pin["identity"] as? String,
                   let state = pin["state"] as? [String: Any],
                   let version = state["version"] as? String
                {
                    versions[identity] = version
                }
            }
            let expectedPins = [
                "eventsource": "1.6.1",
                "swift-asn1": "1.8.1",
                "swift-collections": "1.7.8",
                "swift-crypto": "4.5.2",
                "swift-huggingface": "1.0.2",
                "swift-jinja": "3.4.0",
                "swift-numerics": "1.1.1",
                "swift-transformers": "1.4.0",
                "yyjson": "0.13.0",
                "zstd": "1.6.0",
            ]
            CHECK_EQUAL(versions, expectedPins, "Package.resolved pins match the audit table")
            CHECK_EQUAL(pins.count, 10, "Package.resolved has 10 remote pins")
        } else {
            CHECK(false, "Package.resolved is not valid JSON with pins")
        }

        let helperScript = try readSource("build-helper.sh")
        CHECK_CONTAINS(
            helperScript,
            "096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d",
            "build-helper pins the official Cmlx SHA-256"
        )
        CHECK_CONTAINS(helperScript, "4838dd67987ffb10bfa75005cdf5f8766171d3e8", "build-helper pins mlx-swift commit")
        CHECK_CONTAINS(helperScript, "ea001a1087a813abd1d73d7267fb9f807bddb319", "build-helper pins mlx-audio-swift commit")
        CHECK_CONTAINS(helperScript, "curl --noproxy '*'", "build-helper downloads without proxy")
        CHECK_CONTAINS(helperScript, "--force-resolved-versions", "build-helper uses the lockfile")
        CHECK_CONTAINS(helperScript, "-thin arm64", "build-helper thins Cmlx to arm64")
        CHECK_CONTAINS(helperScript, "install_name_tool -delete_rpath", "build-helper strips build-machine rpaths")
        let metalInvocation = try containsRegex("xcrun\\s+metal|downloadComponent\\s+MetalToolchain", in: helperScript)
        CHECK(!metalInvocation, "build-helper never invokes Metal tools")

        let patchSwift = try readSource("patches/mlx-swift-0.33.1-prebuilt-cmlx.patch")
        CHECK_CONTAINS(patchSwift, "Target.binaryTarget(", "mlx-swift patch uses a binaryTarget")
        CHECK_CONTAINS(patchSwift, "path: \"../Cmlx.xcframework\"", "mlx-swift patch points at local xcframework")
        CHECK_CONTAINS(patchSwift, "096f91a34e760cf1b255a9c9bcad4131f9a6b856bb2ea0b460ce353d4610531d", "patch records checksum")
        let patchAudio = try readSource("patches/mlx-audio-swift-v0.2.2-local-mlx-swift.patch")
        CHECK_CONTAINS(patchAudio, ".package(path: \"../mlx-swift\")", "mlx-audio patch uses local checkout")
    } catch {
        CHECK(false, "source contract scan failed: \(error)")
    }
}

func testTimedSegments() {
    do {
        let pcm = periodicAudio(6)
        let chunks = splitTimedSegments(pcm)
        CHECK_EQUAL(chunks.count, 2, "timed periodic splits on natural pause")
        var previousEnd = 0
        for (index, chunk) in chunks.enumerated() {
            CHECK(chunk.start >= previousEnd, "timed periodic ordered \(index)")
            CHECK(chunk.count > 0, "timed periodic non-empty \(index)")
            CHECK(chunk.start + chunk.count <= pcm.count, "timed periodic in range \(index)")
            previousEnd = chunk.start + chunk.count
        }
        if let first = chunks.first {
            CHECK(first.start == 0, "timed periodic first starts at zero")
            CHECK(first.count <= 32000 + 200 * 16 + 160 * 16, "timed periodic first keeps short hangover")
        }
        if chunks.count == 2 {
            let second = chunks[1]
            CHECK(second.start >= 32000, "timed periodic second after silence")
            CHECK(second.start <= 56000, "timed periodic second keeps pre-roll near speech")
        }
    }
    do {
        let pcm = continuousAudio(65)
        let chunks = splitTimedSegments(pcm)
        CHECK(chunks.count >= 3, "timed continuous split by max segment")
        let maxSamples = 30000 * kSampleRate / 1000
        var covered = 0
        for (index, chunk) in chunks.enumerated() {
            CHECK(chunk.count <= maxSamples, "timed continuous max size \(index): \(chunk.count)")
            if index > 0 {
                let previous = chunks[index - 1]
                CHECK_EQUAL(previous.start + previous.count, chunk.start, "timed continuous contiguous \(index)")
            }
            covered += chunk.count
        }
        CHECK_EQUAL(covered, pcm.count, "timed continuous keeps all samples")
        if let last = chunks.last {
            CHECK_EQUAL(last.start + last.count, pcm.count, "timed continuous covers tail")
        }
    }
    do {
        var custom = TimedVadConfig()
        custom.maxSegmentMs = 10000
        let chunks = splitTimedSegments(continuousAudio(25), config: custom)
        CHECK(chunks.count >= 3, "timed custom max splits")
        for (index, chunk) in chunks.enumerated() {
            CHECK(chunk.count <= 10000 * kSampleRate / 1000, "timed custom max size \(index)")
        }
    }
    do {
        var blip = [Float](repeating: 0, count: kSampleRate)
        let start = 1000
        let length = kSampleRate * 200 / 1000
        for index in start..<(start + length) {
            blip[index] = kSpeechAmp
        }
        CHECK(splitTimedSegments(blip).isEmpty, "timed drops speech shorter than 300ms")
    }
    do {
        CHECK(splitTimedSegments(silentAudio(5)).isEmpty, "timed silence produces no chunks")
        CHECK(splitTimedSegments([]).isEmpty, "timed empty produces no chunks")
        var broken = TimedVadConfig()
        broken.sampleRate = 0
        CHECK(splitTimedSegments([0.1, 0.2], config: broken).isEmpty, "timed zero sample rate")
    }
}
