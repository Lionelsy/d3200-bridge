import Foundation

enum PunctuationOptionError: Error, Equatable {
    case invalidValue

    var message: String {
        return "invalid normalize_punctuation"
    }
}

enum PunctuationNormalizer {
    static func defaultEnabled(family: String) -> Bool {
        return family == "cohere_asr_v2" || family == "whisper"
    }

    static func resolveOption(_ raw: String?, family: String) -> Result<Bool, PunctuationOptionError> {
        guard let raw else {
            return .success(defaultEnabled(family: family))
        }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.isEmpty {
            return .success(defaultEnabled(family: family))
        }
        if value == "zh" || value == "on" || value == "true" || value == "1" {
            return .success(true)
        }
        if value == "default" || value == "auto" {
            return .success(defaultEnabled(family: family))
        }
        if value == "none" || value == "off" || value == "false" || value == "0" || value == "no" {
            return .success(false)
        }
        return .failure(.invalidValue)
    }

    private static func isCJK(_ value: UInt32) -> Bool {
        return (value >= 0x3400 && value <= 0x4DBF)
            || (value >= 0x4E00 && value <= 0x9FFF)
            || (value >= 0xF900 && value <= 0xFAFF)
            || (value >= 0x20000 && value <= 0x2A6DF)
            || (value >= 0x2A700 && value <= 0x2EBEF)
            || (value >= 0x2F800 && value <= 0x2FA1F)
            || (value >= 0x30000 && value <= 0x3134F)
            || (value >= 0x3100 && value <= 0x312F)
    }

    private static func isASCIIDigit(_ value: UInt32) -> Bool {
        return value >= 0x30 && value <= 0x39
    }

    private static func isASCIIAlpha(_ value: UInt32) -> Bool {
        return (value >= 0x41 && value <= 0x5A) || (value >= 0x61 && value <= 0x7A)
    }

    private static func isASCIITokenChar(_ value: UInt32) -> Bool {
        return isASCIIDigit(value) || isASCIIAlpha(value)
    }

    private static func isCJKSentenceEnd(_ value: UInt32) -> Bool {
        return value == 0x3002 || value == 0xFF01 || value == 0xFF1F
    }

    static func containsCJK(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if isCJK(scalar.value) {
                return true
            }
        }
        return false
    }

    static func normalizeChinese(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        if scalars.isEmpty {
            return text
        }

        struct Segment {
            var start: Int
            var end: Int
            var inherit: Bool
        }
        var segments: [Segment] = []
        var segmentStart = 0
        var segmentInherit = false
        var index = 0
        while index < scalars.count {
            let value = scalars[index].value
            if value == 0x0A || value == 0x0D {
                if index > segmentStart {
                    segments.append(Segment(start: segmentStart, end: index, inherit: segmentInherit))
                }
                segmentStart = index + 1
                segmentInherit = false
            } else if isCJKSentenceEnd(value) {
                segments.append(Segment(start: segmentStart, end: index + 1, inherit: segmentInherit))
                segmentStart = index + 1
                segmentInherit = true
            } else if value == 0x2E || value == 0x3F || value == 0x21 {
                let next = index + 1 < scalars.count ? scalars[index + 1].value : nil
                let endsSentence = next == nil || next == 0x20 || next == 0x09
                    || next == 0x0A || next == 0x0D
                if endsSentence {
                    segments.append(Segment(start: segmentStart, end: index + 1, inherit: segmentInherit))
                    segmentStart = index + 1
                    segmentInherit = true
                }
            }
            index += 1
        }
        if segmentStart < scalars.count {
            segments.append(Segment(start: segmentStart, end: scalars.count, inherit: segmentInherit))
        }

        var segmentHasCJK = [Bool](repeating: false, count: scalars.count)
        var previousChinese = false
        for segment in segments {
            guard segment.end > segment.start else { continue }
            var hasCJK = false
            var hasASCIIAlpha = false
            for i in segment.start..<segment.end {
                let value = scalars[i].value
                if isCJK(value) {
                    hasCJK = true
                } else if isASCIIAlpha(value) {
                    hasASCIIAlpha = true
                }
            }
            let chinese = hasCJK || (segment.inherit && !hasASCIIAlpha && previousChinese)
            if chinese {
                for i in segment.start..<segment.end {
                    segmentHasCJK[i] = true
                }
            }
            previousChinese = chinese
        }

        var result: [UnicodeScalar] = []
        result.reserveCapacity(scalars.count)
        for i in 0..<scalars.count {
            let scalar = scalars[i]
            let value = scalar.value
            if segmentHasCJK[i], let fullWidth = convertedScalar(value) {
                let prev = i > 0 ? scalars[i - 1].value : nil
                let next = i + 1 < scalars.count ? scalars[i + 1].value : nil
                let prevPrev = i > 1 ? scalars[i - 2].value : nil
                if !shouldProtect(value: value, prev: prev, next: next, prevPrev: prevPrev) {
                    result.append(fullWidth)
                    continue
                }
            }
            result.append(scalar)
        }
        return String(String.UnicodeScalarView(result))
    }

    private static func convertedScalar(_ value: UInt32) -> UnicodeScalar? {
        switch value {
        case 0x2C:
            return UnicodeScalar(0xFF0C)
        case 0x2E:
            return UnicodeScalar(0x3002)
        case 0x3F:
            return UnicodeScalar(0xFF1F)
        case 0x21:
            return UnicodeScalar(0xFF01)
        case 0x3A:
            return UnicodeScalar(0xFF1A)
        case 0x3B:
            return UnicodeScalar(0xFF1B)
        default:
            return nil
        }
    }

    private static func shouldProtect(
        value: UInt32,
        prev: UInt32?,
        next: UInt32?,
        prevPrev: UInt32?
    ) -> Bool {
        if let prev, let next, isASCIITokenChar(prev), isASCIITokenChar(next) {
            return true
        }
        if value == 0x2E {
            if prev == 0x2E || next == 0x2E {
                return true
            }
            if let prev, let prevPrev, isASCIIAlpha(prev), prevPrev == 0x2E {
                return true
            }
        }
        if value == 0x3A {
            if prev == 0x2F || next == 0x2F {
                return true
            }
        }
        return false
    }
}
