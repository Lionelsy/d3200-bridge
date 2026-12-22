import Foundation

struct MultipartPart: Sendable, Equatable {
    var name: String
    var filename: String
    var contentType: String
    var dataOffset: Int
    var dataSize: Int
}

enum MultipartError: Error, Equatable {
    case message(String)

    var text: String {
        switch self {
        case .message(let text):
            return text
        }
    }
}

private func trimWS(_ value: String) -> String {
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

private func asciiLower(_ value: String) -> String {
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

private func asciiTrimmedLower(_ value: String) -> String {
    return asciiLower(trimWS(value))
}

func findBytes(_ haystack: [UInt8], _ needle: [UInt8], from: Int) -> Int? {
    guard !needle.isEmpty, from >= 0, from <= haystack.count - needle.count else {
        return nil
    }
    let first = needle[0]
    var index = from
    let limit = haystack.count - needle.count
    while index <= limit {
        if haystack[index] == first {
            var matched = true
            if needle.count > 1 {
                for offset in 1..<needle.count {
                    if haystack[index + offset] != needle[offset] {
                        matched = false
                        break
                    }
                }
            }
            if matched {
                return index
            }
        }
        index += 1
    }
    return nil
}

func parseMultipartBoundary(_ contentType: String) -> Result<String, MultipartError> {
    var segments: [String] = []
    var current = ""
    var inQuotes = false
    let chars = Array(contentType.unicodeScalars)
    var index = 0
    while index < chars.count {
        let c = chars[index]
        if c == "\"" {
            inQuotes.toggle()
            current.unicodeScalars.append(c)
        } else if inQuotes && c == "\\" && index + 1 < chars.count {
            current.unicodeScalars.append(c)
            index += 1
            current.unicodeScalars.append(chars[index])
        } else if c == ";" && !inQuotes {
            segments.append(current)
            current = ""
        } else {
            current.unicodeScalars.append(c)
        }
        index += 1
    }
    segments.append(current)

    if segments.isEmpty || asciiTrimmedLower(segments[0]) != "multipart/form-data" {
        return .failure(.message("expected multipart/form-data"))
    }

    var found = false
    var value = ""
    if segments.count > 1 {
        for k in 1..<segments.count {
            let segment = trimWS(segments[k])
            guard let equals = segment.firstIndex(of: "=") else { continue }
            let key = asciiTrimmedLower(String(segment[..<equals]))
            if key != "boundary" {
                continue
            }
            var raw = trimWS(String(segment[segment.index(after: equals)...]))
            if raw.count >= 2 && raw.first == "\"" && raw.last == "\"" {
                var unquoted = ""
                let rawScalars = Array(raw.unicodeScalars)
                var i = 1
                while i + 1 < rawScalars.count {
                    if rawScalars[i] == "\\" && i + 2 < rawScalars.count {
                        i += 1
                        unquoted.unicodeScalars.append(rawScalars[i])
                    } else {
                        unquoted.unicodeScalars.append(rawScalars[i])
                    }
                    i += 1
                }
                raw = unquoted
            }
            value = raw
            found = true
            break
        }
    }

    if !found || value.isEmpty {
        return .failure(.message("multipart boundary missing"))
    }
    if value.utf8.count > 200 {
        return .failure(.message("multipart boundary too long"))
    }
    for byte in value.utf8 {
        if byte == 0x0D || byte == 0x0A || byte == 0x00 {
            return .failure(.message("invalid multipart boundary"))
        }
    }
    return .success(value)
}

func parseMultipartBody(_ body: [UInt8], boundary: String) -> Result<[MultipartPart], MultipartError> {
    if boundary.isEmpty {
        return .failure(.message("empty multipart boundary"))
    }
    let delimiter = Array(("--" + boundary).utf8)
    guard var pos = findBytes(body, delimiter, from: 0) else {
        return .failure(.message("multipart body missing boundary"))
    }
    if pos != 0 && (pos < 2 || body[pos - 2] != 0x0D || body[pos - 1] != 0x0A) {
        return .failure(.message("invalid multipart preamble"))
    }

    let marker = Array(("\r\n--" + boundary).utf8)
    var parts: [MultipartPart] = []

    while true {
        pos += delimiter.count
        if pos + 2 <= body.count && body[pos] == 0x2D && body[pos + 1] == 0x2D {
            return .success(parts)
        }
        if pos + 2 > body.count || body[pos] != 0x0D || body[pos + 1] != 0x0A {
            return .failure(.message("invalid multipart boundary line"))
        }
        pos += 2
        guard let headerEnd = findBytes(body, [0x0D, 0x0A, 0x0D, 0x0A], from: pos) else {
            return .failure(.message("multipart part headers incomplete"))
        }
        if headerEnd - pos > ServerLimits.maxMultipartHeaderBytes {
            return .failure(.message("multipart part headers too large"))
        }
        if parts.count >= ServerLimits.maxMultipartParts {
            return .failure(.message("too many multipart parts"))
        }

        var part = MultipartPart(name: "", filename: "", contentType: "", dataOffset: 0, dataSize: 0)
        var lineStart = pos
        while lineStart < headerEnd {
            var lineEnd = findBytes(body, [0x0D, 0x0A], from: lineStart)
            if lineEnd == nil || lineEnd! > headerEnd {
                lineEnd = headerEnd
            }
            let lineBytes = Array(body[lineStart..<lineEnd!])
            let line = String(decoding: lineBytes, as: UTF8.self)
            guard let colon = line.firstIndex(of: ":") , colon != line.startIndex else {
                return .failure(.message("invalid multipart part header"))
            }
            let name = asciiTrimmedLower(String(line[..<colon]))
            let value = trimWS(String(line[line.index(after: colon)...]))
            if name == "content-disposition" {
                let semi = value.firstIndex(of: ";")
                let disposition = asciiTrimmedLower(semi == nil ? value : String(value[..<semi!]))
                if disposition != "form-data" {
                    return .failure(.message("unsupported content-disposition"))
                }
                let params = semi == nil ? "" : String(value[value.index(after: semi!)...])
                let paramBytes = Array(params.utf8)
                var p = 0
                while p < paramBytes.count {
                    while p < paramBytes.count && (paramBytes[p] == 0x20 || paramBytes[p] == 0x09 || paramBytes[p] == 0x3B) {
                        p += 1
                    }
                    if p >= paramBytes.count {
                        break
                    }
                    let keyStart = p
                    while p < paramBytes.count && paramBytes[p] != 0x3D && paramBytes[p] != 0x3B {
                        p += 1
                    }
                    let key = asciiTrimmedLower(String(decoding: paramBytes[keyStart..<p], as: UTF8.self))
                    var paramValue = ""
                    if p < paramBytes.count && paramBytes[p] == 0x3D {
                        p += 1
                        while p < paramBytes.count && (paramBytes[p] == 0x20 || paramBytes[p] == 0x09) {
                            p += 1
                        }
                        if p < paramBytes.count && paramBytes[p] == 0x22 {
                            p += 1
                            var valueBytes: [UInt8] = []
                            while p < paramBytes.count && paramBytes[p] != 0x22 {
                                if paramBytes[p] == 0x5C && p + 1 < paramBytes.count {
                                    p += 1
                                    valueBytes.append(paramBytes[p])
                                    p += 1
                                } else {
                                    valueBytes.append(paramBytes[p])
                                    p += 1
                                }
                            }
                            if p < paramBytes.count && paramBytes[p] == 0x22 {
                                p += 1
                            }
                            paramValue = String(decoding: valueBytes, as: UTF8.self)
                        } else {
                            let valueStart = p
                            while p < paramBytes.count && paramBytes[p] != 0x3B {
                                p += 1
                            }
                            paramValue = trimWS(String(decoding: paramBytes[valueStart..<p], as: UTF8.self))
                        }
                    }
                    if key == "name" {
                        part.name = paramValue
                    } else if key == "filename" {
                        part.filename = paramValue
                    }
                    while p < paramBytes.count && paramBytes[p] != 0x3B {
                        p += 1
                    }
                }
            } else if name == "content-type" {
                part.contentType = value
            }
            lineStart = lineEnd! + 2
        }

        let dataStart = headerEnd + 4
        var search = dataStart
        var next: Int?
        while true {
            guard let found = findBytes(body, marker, from: search) else {
                return .failure(.message("multipart missing closing boundary"))
            }
            let after = found + marker.count
            let terminator = after + 2 <= body.count
                && ((body[after] == 0x2D && body[after + 1] == 0x2D)
                    || (body[after] == 0x0D && body[after + 1] == 0x0A))
            if terminator {
                next = found
                break
            }
            search = found + 2
        }
        part.dataOffset = dataStart
        part.dataSize = next! - dataStart
        parts.append(part)
        pos = next! + 2
        if pos + delimiter.count > body.count
            || body[pos..<(pos + delimiter.count)].elementsEqual(delimiter) == false
        {
            return .failure(.message("multipart internal boundary mismatch"))
        }
    }
}
