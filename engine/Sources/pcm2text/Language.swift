import Foundation

enum LanguageMappingError: Error, Equatable {
    case invalidLanguage

    var message: String {
        return "invalid language"
    }
}

enum LanguageMapper {
    static let cohereLanguages: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja",
        "ko", "nl", "pl", "pt", "vi", "zh"
    ]

    private static let chineseAlias = "\u{4E2D}\u{6587}"

    private static let cohereAliases: [String: String] = [
        "arabic": "ar",
        "german": "de",
        "deutsch": "de",
        "greek": "el",
        "english": "en",
        "spanish": "es",
        "espanol": "es",
        "french": "fr",
        "francais": "fr",
        "italian": "it",
        "japanese": "ja",
        "korean": "ko",
        "dutch": "nl",
        "polish": "pl",
        "portuguese": "pt",
        "vietnamese": "vi",
        "chinese": "zh",
        "mandarin": "zh",
        chineseAlias: "zh"
    ]

    private static let fullNames: [String: String] = [
        "zh": "Chinese",
        "chinese": "Chinese",
        "mandarin": "Chinese",
        "cmn": "Chinese",
        "zh-cn": "Chinese",
        "zh-tw": "Chinese",
        "zh-hans": "Chinese",
        "zh-hant": "Chinese",
        chineseAlias: "Chinese",
        "yue": "Cantonese",
        "cantonese": "Cantonese",
        "en": "English",
        "english": "English",
        "en-us": "English",
        "en-gb": "English",
        "ja": "Japanese",
        "japanese": "Japanese",
        "ja-jp": "Japanese",
        "ko": "Korean",
        "korean": "Korean",
        "ko-kr": "Korean",
        "fr": "French",
        "french": "French",
        "francais": "French",
        "de": "German",
        "german": "German",
        "deutsch": "German",
        "es": "Spanish",
        "spanish": "Spanish",
        "espanol": "Spanish",
        "it": "Italian",
        "italian": "Italian",
        "pt": "Portuguese",
        "portuguese": "Portuguese",
        "ru": "Russian",
        "russian": "Russian",
        "ar": "Arabic",
        "arabic": "Arabic",
        "el": "Greek",
        "greek": "Greek",
        "nl": "Dutch",
        "dutch": "Dutch",
        "pl": "Polish",
        "polish": "Polish",
        "tr": "Turkish",
        "turkish": "Turkish",
        "th": "Thai",
        "thai": "Thai",
        "vi": "Vietnamese",
        "vietnamese": "Vietnamese",
        "id": "Indonesian",
        "indonesian": "Indonesian",
        "ms": "Malay",
        "malay": "Malay",
        "hi": "Hindi",
        "hindi": "Hindi",
        "uk": "Ukrainian",
        "ukrainian": "Ukrainian",
        "cs": "Czech",
        "czech": "Czech",
        "da": "Danish",
        "danish": "Danish",
        "fi": "Finnish",
        "finnish": "Finnish",
        "hu": "Hungarian",
        "hungarian": "Hungarian",
        "no": "Norwegian",
        "norwegian": "Norwegian",
        "sv": "Swedish",
        "swedish": "Swedish",
        "he": "Hebrew",
        "hebrew": "Hebrew",
        "fa": "Persian",
        "persian": "Persian",
        "bn": "Bengali",
        "bengali": "Bengali",
        "ta": "Tamil",
        "tamil": "Tamil",
        "te": "Telugu",
        "telugu": "Telugu",
        "ur": "Urdu",
        "urdu": "Urdu",
        "sw": "Swahili",
        "swahili": "Swahili",
        "tl": "Filipino",
        "fil": "Filipino",
        "tagalog": "Filipino"
    ]

    static func isAuto(_ raw: String) -> Bool {
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "auto"
    }

    static func resolve(_ raw: String, family: String) -> Result<String?, LanguageMappingError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .failure(.invalidLanguage)
        }
        let lower = trimmed.lowercased()
        if lower == "auto" {
            return .success(nil)
        }
        if family == "cohere_asr_v2" {
            if cohereLanguages.contains(lower) {
                return .success(lower)
            }
            if let iso = cohereAliases[lower] {
                return .success(iso)
            }
            return .failure(.invalidLanguage)
        }
        if family == "qwen3_asr" || family == "glmasr" || family == "whisper" {
            if let name = fullNames[lower] {
                return .success(name)
            }
        }
        return .success(trimmed)
    }

    static func cohereISO(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "auto" {
            return "auto"
        }
        if cohereLanguages.contains(trimmed) {
            return trimmed
        }
        return cohereAliases[trimmed]
    }

    /// Resolve the language passed directly to Cohere generation.
    ///
    /// `nil`/empty means automatic detection (`"auto"`). Anything else must be
    /// one of the exact ISO codes the model accepts; variants such as `zh-CN`
    /// or unsupported languages fail closed instead of reaching a model-level
    /// precondition failure.
    static func cohereModelLanguage(_ raw: String?) -> Result<String, LanguageMappingError> {
        guard let raw, !raw.isEmpty else {
            return .success("auto")
        }
        let lowered = raw.lowercased()
        guard cohereLanguages.contains(lowered) else {
            return .failure(.invalidLanguage)
        }
        return .success(lowered)
    }
}
