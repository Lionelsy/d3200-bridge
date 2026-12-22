import Darwin
import Foundation

enum LogSink {
    private static let lock = NSLock()

    static func writeLine(_ line: String) {
        var bytes = Array("pcm2text ".utf8)
        bytes.append(contentsOf: line.utf8)
        bytes.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        _ = writeAll(fd: STDERR_FILENO, bytes)
    }
}

func logMarker(_ name: String, _ payload: String? = nil) {
    if let payload, !payload.isEmpty {
        LogSink.writeLine("\(name) \(payload)")
    } else {
        LogSink.writeLine(name)
    }
}

func logFailed(_ reason: String) {
    logMarker("failed", "{\"reason\":\(jsonString(reason))}")
}

@discardableResult
func writeAll(fd: Int32, _ bytes: [UInt8]) -> Bool {
    var offset = 0
    while offset < bytes.count {
        let written = bytes.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            let ptr = base.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            return Darwin.write(fd, ptr, bytes.count - offset)
        }
        if written > 0 {
            offset += written
            continue
        }
        if written < 0 && errno == EINTR {
            continue
        }
        return false
    }
    return true
}

func writeAll(fd: Int32, _ string: String) -> Bool {
    writeAll(fd: fd, Array(string.utf8))
}

func jsonString(_ value: String) -> String {
    var out = "\""
    for scalar in value.unicodeScalars {
        switch scalar.value {
        case 0x22:
            out += "\\\""
        case 0x5C:
            out += "\\\\"
        case 0x08:
            out += "\\b"
        case 0x0C:
            out += "\\f"
        case 0x0A:
            out += "\\n"
        case 0x0D:
            out += "\\r"
        case 0x09:
            out += "\\t"
        case 0x00...0x1F:
            out += String(format: "\\u%04x", scalar.value)
        default:
            out.unicodeScalars.append(scalar)
        }
    }
    out += "\""
    return out
}
