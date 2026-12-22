import Darwin
import Foundation

enum ServerLimits {
    static let maxRequestBodyBytes = 256 * 1024 * 1024
    static let maxHeaderBytes = 32 * 1024
    static let maxHeaderLineBytes = 8 * 1024
    static let maxHeaders = 128
    static let maxMultipartParts = 64
    static let maxMultipartHeaderBytes = 16 * 1024
    static let maxContextBytes = 2048
    static let maxRequestSeconds = (maxRequestBodyBytes / 2) / 16_000
}

struct Options: Sendable, Equatable {
    var modelPath: String
    var host: String
    var port: UInt16
    var language: String
    var idleTimeoutSeconds: Int
    var parentPID: Int32?
    var context: String
    var maxSeconds: Int

    init(
        modelPath: String = "",
        host: String = "127.0.0.1",
        port: UInt16 = 0,
        language: String = "auto",
        idleTimeoutSeconds: Int = 120,
        parentPID: Int32? = nil,
        context: String = "",
        maxSeconds: Int = ServerLimits.maxRequestSeconds
    ) {
        self.modelPath = modelPath
        self.host = host
        self.port = port
        self.language = language
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.parentPID = parentPID
        self.context = context
        self.maxSeconds = maxSeconds
    }
}

enum ArgumentParseResult: Equatable {
    case help
    case ok(Options)
    case error(String)
}

private func parseUnsigned(_ text: String, minValue: UInt64, maxValue: UInt64) -> UInt64? {
    guard !text.isEmpty, text.utf8.count <= 18 else { return nil }
    var value: UInt64 = 0
    for byte in text.utf8 {
        guard byte >= 0x30 && byte <= 0x39 else { return nil }
        let digit = UInt64(byte - 0x30)
        if value > (UInt64.max - digit) / 10 {
            return nil
        }
        value = value * 10 + digit
    }
    guard value >= minValue && value <= maxValue else { return nil }
    return value
}

func isValidLanguageToken(_ language: String) -> Bool {
    if language == "auto" {
        return true
    }
    if language.isEmpty || language.utf8.count > 32 {
        return false
    }
    for scalar in language.unicodeScalars {
        let value = scalar.value
        let asciiOK = (value >= 0x30 && value <= 0x39)
            || (value >= 0x41 && value <= 0x5A)
            || (value >= 0x61 && value <= 0x7A)
            || value == 0x5F
            || value == 0x2D
        if asciiOK {
            continue
        }
        if scalar.properties.isAlphabetic {
            continue
        }
        return false
    }
    return true
}

func isValidTokenBytes(_ bytes: [UInt8]) -> Bool {
    guard bytes.count >= 32 && bytes.count <= 4096 else { return false }
    for byte in bytes {
        if byte < 0x21 || byte > 0x7E {
            return false
        }
    }
    return true
}

private func isOptionName(_ name: String) -> Bool {
    let bytes = Array(name.utf8)
    guard bytes.count >= 3 && bytes.count <= 64 else { return false }
    guard bytes[0] == 0x2D && bytes[1] == 0x2D else { return false }
    for index in 2..<bytes.count {
        let byte = bytes[index]
        let ok = (byte >= 0x61 && byte <= 0x7A)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x30 && byte <= 0x39)
            || byte == 0x2D
        if !ok {
            return false
        }
    }
    return true
}

func parseArguments(_ arguments: [String]) -> ArgumentParseResult {
    let args: [String]
    if let first = arguments.first, !first.hasPrefix("-") {
        args = Array(arguments.dropFirst())
    } else {
        args = arguments
    }
    for argument in args {
        if argument == "--help" || argument == "-h" {
            return .help
        }
    }

    var parsed = Options()
    var tokenStdin = false
    var index = 0
    while index < args.count {
        let argument = args[index]
        var name = argument
        var inlineValue = ""
        var hasInline = false
        if argument.hasPrefix("--") {
            if let equals = argument.firstIndex(of: "=") {
                name = String(argument[..<equals])
                inlineValue = String(argument[argument.index(after: equals)...])
                hasInline = true
            }
        }

        if !isOptionName(name) {
            return .error("unexpected argument")
        }

        func takeValue() -> String? {
            if hasInline {
                return inlineValue
            }
            if index + 1 >= args.count {
                return nil
            }
            index += 1
            return args[index]
        }

        switch name {
        case "--parent-pid":
            guard let value = takeValue() else {
                return .error("missing value for \(name)")
            }
            guard let number = parseUnsigned(value, minValue: 1, maxValue: UInt64(Int32.max)) else {
                return .error("invalid --parent-pid")
            }
            parsed.parentPID = Int32(number)
        case "--host":
            guard let value = takeValue() else {
                return .error("missing value for \(name)")
            }
            parsed.host = value
        case "--port":
            guard let value = takeValue() else {
                return .error("missing value for \(name)")
            }
            guard let number = parseUnsigned(value, minValue: 0, maxValue: 65535) else {
                return .error("invalid --port")
            }
            parsed.port = UInt16(number)
        case "--token":
            return .error("--token is not supported; provide the token with --token-stdin")
        case "--token-stdin":
            if hasInline {
                return .error("--token-stdin does not take a value")
            }
            tokenStdin = true
        case "--model":
            guard let value = takeValue() else {
                return .error("missing value for \(name)")
            }
            parsed.modelPath = value
        case "--language":
            guard let value = takeValue() else {
                return .error("missing value for \(name)")
            }
            parsed.language = value
        case "--idle-timeout":
            guard let value = takeValue() else {
                return .error("missing value for \(name)")
            }
            guard let number = parseUnsigned(value, minValue: 0, maxValue: 86400) else {
                return .error("invalid --idle-timeout")
            }
            parsed.idleTimeoutSeconds = Int(number)
        case "--context":
            guard let value = takeValue() else {
                return .error("missing value for \(name)")
            }
            guard value.utf8.count <= ServerLimits.maxContextBytes else {
                return .error("context too long")
            }
            parsed.context = value
        case "--max-seconds":
            guard let value = takeValue() else {
                return .error("missing value for \(name)")
            }
            guard let number = parseUnsigned(value, minValue: 0, maxValue: 86400) else {
                return .error("invalid --max-seconds")
            }
            parsed.maxSeconds = Int(number)
        default:
            return .error("unknown option \(name)")
        }
        index += 1
    }

    if parsed.host != "127.0.0.1" {
        return .error("invalid --host (only 127.0.0.1 is allowed)")
    }
    if !tokenStdin {
        return .error("--token-stdin is required")
    }
    if parsed.modelPath.isEmpty {
        return .error("--model is required")
    }
    if !isValidLanguageToken(parsed.language) {
        return .error("invalid --language")
    }
    return .ok(parsed)
}

enum TokenLineError: Error, Equatable {
    case empty
    case tooLong
    case invalidCharacters

    var message: String {
        switch self {
        case .empty:
            return "--token-stdin is empty"
        case .tooLong:
            return "--token-stdin token too long"
        case .invalidCharacters:
            return "--token-stdin requires at least 32 printable ASCII bytes, no whitespace"
        }
    }
}

func readTokenLine(fd: Int32 = STDIN_FILENO) -> Result<String, TokenLineError> {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(64)
    var sawAnyByte = false
    var tooLong = false

    while true {
        var byte: UInt8 = 0
        let count = withUnsafeMutablePointer(to: &byte) { pointer -> Int in
            pointer.withMemoryRebound(to: UInt8.self, capacity: 1) { raw in
                Darwin.read(fd, raw, 1)
            }
        }
        if count == 1 {
            sawAnyByte = true
            bytes.append(byte)
            if byte == 0x0A {
                break
            }
            if bytes.count >= 4097 {
                tooLong = true
                break
            }
            continue
        }
        if count == 0 {
            break
        }
        if errno == EINTR {
            continue
        }
        if errno == EAGAIN || errno == EWOULDBLOCK {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            _ = poll(&descriptor, 1, 1000)
            continue
        }
        break
    }

    if tooLong {
        return .failure(.tooLong)
    }
    if !sawAnyByte || bytes.isEmpty {
        return .failure(.empty)
    }
    while let last = bytes.last, last == 0x0A || last == 0x0D {
        bytes.removeLast()
    }
    if bytes.isEmpty {
        return .failure(.invalidCharacters)
    }
    if !isValidTokenBytes(bytes) {
        return .failure(.invalidCharacters)
    }
    let token = String(decoding: bytes, as: UTF8.self)
    return .success(token)
}

func usageText() -> String {
    return """
    pcm2text - local transcription helper (loopback only)

    Usage:
      pcm2text --token-stdin --model <dir> [options]

    Options:
      --token-stdin               read the required X-D3200-Token value as one line from stdin
      --model <dir>               required local model directory (config.json model_type selects family)
      --parent-pid <pid>          exit when the parent process disappears
      --host <addr>               bind address; only 127.0.0.1 is accepted (default 127.0.0.1)
      --port <n|0>                TCP port; 0 picks a free port (default 0)
      --language <auto|zh|en|..>  default transcription language (default auto)
      --idle-timeout <seconds>    exit after this much idle time; 0 disables (default 120)
      --context <text>            default context/prompt for Qwen3-ASR only (max 2048 UTF-8 bytes)
      --max-seconds <n>           per-request audio limit; 0 disables (default \(ServerLimits.maxRequestSeconds))
      -h, --help                  show this help and exit

    Endpoints (all require X-D3200-Token):
      GET  /health                200 {"status":"ok"} or 503 {"status":"loading model"}
      POST /inference             16 kHz mono PCM16 WAV multipart (file, language, context) -> {"text":"..."}
      POST /v1/audio/transcriptions   same as /inference

    """
}
