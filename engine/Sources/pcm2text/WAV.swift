import Foundation

enum WAVParseError: Error, Equatable {
    case message(String)

    var text: String {
        switch self {
        case .message(let text):
            return text
        }
    }
}

private func readU16(_ data: [UInt8], _ offset: Int) -> UInt16 {
    return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
}

private func readU32(_ data: [UInt8], _ offset: Int) -> UInt32 {
    return UInt32(data[offset])
        | (UInt32(data[offset + 1]) << 8)
        | (UInt32(data[offset + 2]) << 16)
        | (UInt32(data[offset + 3]) << 24)
}

func parseWav16kMonoPCM16(_ data: [UInt8]) -> Result<[Float], WAVParseError> {
    return parseWav16kMonoPCM16(data, offset: 0, count: data.count)
}

func parseWav16kMonoPCM16(
    _ data: [UInt8],
    offset baseOffset: Int,
    count: Int
) -> Result<[Float], WAVParseError> {
    if baseOffset < 0 || count < 0 || baseOffset > data.count || count > data.count - baseOffset {
        return .failure(.message("WAV is too short"))
    }
    if count < 12 {
        return .failure(.message("WAV is too short"))
    }
    func byte(_ index: Int) -> UInt8 {
        return data[baseOffset + index]
    }
    func u16(_ index: Int) -> UInt16 {
        return readU16(data, baseOffset + index)
    }
    func u32(_ index: Int) -> UInt32 {
        return readU32(data, baseOffset + index)
    }

    if !(byte(0) == 0x52 && byte(1) == 0x49 && byte(2) == 0x46 && byte(3) == 0x46)
        || !(byte(8) == 0x57 && byte(9) == 0x41 && byte(10) == 0x56 && byte(11) == 0x45)
    {
        return .failure(.message("expected RIFF/WAVE container"))
    }

    var haveFmt = false
    var haveData = false
    var dataOffset = 0
    var dataSize = 0
    var offset = 12
    let totalSize = count

    while offset + 8 <= totalSize {
        let chunkSize = Int(u32(offset + 4))
        let payload = offset + 8
        if payload + chunkSize > totalSize {
            return .failure(.message("truncated WAV chunk"))
        }
        let isFmt = byte(offset) == 0x66 && byte(offset + 1) == 0x6D
            && byte(offset + 2) == 0x74 && byte(offset + 3) == 0x20
        let isData = byte(offset) == 0x64 && byte(offset + 1) == 0x61
            && byte(offset + 2) == 0x74 && byte(offset + 3) == 0x61

        if isFmt {
            if chunkSize < 16 {
                return .failure(.message("invalid WAV fmt chunk"))
            }
            let audioFormat = u16(payload)
            let channels = u16(payload + 2)
            let sampleRate = u32(payload + 4)
            let blockAlign = u16(payload + 12)
            let bits = u16(payload + 14)
            if audioFormat != 1 {
                return .failure(.message("expected PCM WAV (format 1)"))
            }
            if channels != 1 {
                return .failure(.message("expected mono WAV"))
            }
            if sampleRate != 16000 {
                return .failure(.message("expected 16 kHz WAV"))
            }
            if bits != 16 || blockAlign != 2 {
                return .failure(.message("expected 16-bit PCM WAV"))
            }
            haveFmt = true
        } else if isData {
            if chunkSize == 0 {
                return .failure(.message("empty WAV data"))
            }
            if (chunkSize & 1) != 0 {
                return .failure(.message("invalid WAV data size"))
            }
            dataOffset = payload
            dataSize = chunkSize
            haveData = true
        }

        var advance = 8 + chunkSize
        if (chunkSize & 1) != 0 {
            advance += 1
        }
        if offset + advance > totalSize {
            if (chunkSize & 1) != 0 && offset + 8 + chunkSize == totalSize {
                break
            }
            return .failure(.message("truncated WAV chunk"))
        }
        offset += advance
    }

    if !haveFmt {
        return .failure(.message("missing WAV fmt chunk"))
    }
    if !haveData {
        return .failure(.message("missing WAV data chunk"))
    }
    let sampleCount = dataSize / 2
    if sampleCount == 0 {
        return .failure(.message("empty WAV data"))
    }
    var samples = [Float](repeating: 0, count: sampleCount)
    for index in 0..<sampleCount {
        let raw = u16(dataOffset + index * 2)
        let value = Int16(bitPattern: raw)
        samples[index] = Float(value) / 32768.0
    }
    return .success(samples)
}
