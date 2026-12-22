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
                if !shouldProtect(scalars: scalars, index: i) {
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

    private static func isWhitespace(_ value: UInt32?) -> Bool {
        guard let value else { return true }
        return value == 0x20 || value == 0x09 || value == 0x0A || value == 0x0D
            || value == 0xA0 || value == 0x3000
    }

    private static func isCJKOrFullWidth(_ value: UInt32?) -> Bool {
        guard let value else { return false }
        if isCJK(value) { return true }
        return (value >= 0x3000 && value <= 0x303F)
            || (value >= 0xFF00 && value <= 0xFFEF)
    }

    private static func isURLChar(_ value: UInt32) -> Bool {
        if isASCIITokenChar(value) { return true }
        switch value {
        case 0x2D, 0x2E, 0x5F, 0x7E, 0x3A, 0x2F, 0x3F, 0x23, 0x5B, 0x5D,
             0x40, 0x21, 0x24, 0x26, 0x27, 0x28, 0x29, 0x2A, 0x2B, 0x2C,
             0x3B, 0x3D, 0x25:
            return true
        default:
            return false
        }
    }

    private static func isInsideURL(scalars: [UnicodeScalar], index: Int) -> Bool {
        var start = index
        while start > 0, !isWhitespace(scalars[start - 1].value),
              !isCJKOrFullWidth(scalars[start - 1].value) {
            start -= 1
        }
        var end = index + 1
        while end < scalars.count, !isWhitespace(scalars[end].value),
              !isCJKOrFullWidth(scalars[end].value) {
            end += 1
        }
        guard end - start >= 3 else { return false }
        var token = ""
        token.reserveCapacity(end - start)
        for i in start..<end {
            token.unicodeScalars.append(scalars[i])
        }
        return token.contains("://")
    }

    private static func shouldProtect(scalars: [UnicodeScalar], index: Int) -> Bool {
        let value = scalars[index].value
        let prev: UInt32? = index > 0 ? scalars[index - 1].value : nil
        let next: UInt32? = index + 1 < scalars.count ? scalars[index + 1].value : nil
        let prevPrev: UInt32? = index > 1 ? scalars[index - 2].value : nil

        // Punctuation strictly inside an ASCII token (`1,000`, `e.g.`, `std::`,
        // `10:30`, emails, hosts) is never rewritten.
        if let prev, let next, isASCIITokenChar(prev), isASCIITokenChar(next) {
            return true
        }
        if value == 0x3A, prev == 0x3A || next == 0x3A {
            return true
        }

        // URL path/query punctuation in a scheme-qualified token stays ASCII.
        if isInsideURL(scalars: scalars, index: index),
           (prev.map(isURLChar) == true || next.map(isURLChar) == true) {
            if value == 0x3F {
                return true
            }
            if prev.map(isURLChar) == true, next.map(isURLChar) == true {
                return true
            }
        }

        // Find nearest non-whitespace neighbours for operator/abbreviation checks.
        var prevNWIndex = index - 1
        while prevNWIndex >= 0, isWhitespace(scalars[prevNWIndex].value) {
            prevNWIndex -= 1
        }
        var nextNWIndex = index + 1
        while nextNWIndex < scalars.count, isWhitespace(scalars[nextNWIndex].value) {
            nextNWIndex += 1
        }
        let prevNW: UInt32? = prevNWIndex >= 0 ? scalars[prevNWIndex].value : nil
        let nextNW: UInt32? = nextNWIndex < scalars.count ? scalars[nextNWIndex].value : nil

        switch value {
        case 0x2E:
            if prev == 0x2E || next == 0x2E {
                return true
            }
            if let prev, let prevPrev, isASCIIAlpha(prev), prevPrev == 0x2E {
                return true
            }
            // Leading decimal `.5` keeps its dot.
            if let next, isASCIIDigit(next),
               !(prev.map { isASCIIDigit($0) } ?? false) {
                return true
            }
            // Abbreviation or initialism followed by a word or number
            // (`Dr. Smith`, `Fig. 3`, `Mr. Jones`) keeps its period.
            if let prev, isASCIIAlpha(prev), isWhitespace(next),
               let nextNW, isASCIITokenChar(nextNW) {
                return true
            }
        case 0x3A:
            if prev == 0x2F || next == 0x2F {
                return true
            }
        default:
            break
        }
        if [0x3F, 0x21, 0x3A, 0x3B, 0x2C].contains(value),
           let prevNW, let nextNW,
           isASCIIAlpha(prevNW), isASCIIAlpha(nextNW),
           !isCJKOrFullWidth(prev), !isCJKOrFullWidth(next) {
            // Space-separated ASCII operators and words (`a ? b : c`,
            // `hello, world`) are left alone even inside a Chinese line.
            return true
        }
        return false
    }
}
