import Foundation

enum LanguageMappingError: Error, Equatable {
    case invalidLanguage

    var message: String {
        return "invalid language"
    }
}

enum LanguageMapper {
    private static let chineseAlias = "\u{4E2D}\u{6587}"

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

    private static let whisperCodes: [String: String] = [
        "Chinese": "zh",
        "Cantonese": "yue",
        "English": "en",
        "Japanese": "ja",
        "Korean": "ko",
        "French": "fr",
        "German": "de",
        "Spanish": "es",
        "Italian": "it",
        "Portuguese": "pt",
        "Russian": "ru",
        "Arabic": "ar",
        "Greek": "el",
        "Dutch": "nl",
        "Polish": "pl",
        "Turkish": "tr",
        "Thai": "th",
        "Vietnamese": "vi",
        "Indonesian": "id",
        "Malay": "ms",
        "Hindi": "hi",
        "Ukrainian": "uk",
        "Czech": "cs",
        "Danish": "da",
        "Finnish": "fi",
        "Hungarian": "hu",
        "Norwegian": "no",
        "Swedish": "sv",
        "Hebrew": "he",
        "Persian": "fa",
        "Bengali": "bn",
        "Tamil": "ta",
        "Telugu": "te",
        "Urdu": "ur",
        "Swahili": "sw",
        "Filipino": "tl"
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
        if family == "qwen3_asr" {
            if let name = fullNames[lower] {
                return .success(name)
            }
        } else if family == "whisper" {
            // WhisperTokenizer looks up ISO language tokens directly; its
            // fallback full-name table omits languages such as Persian (fa)
            // and Swahili (sw), so always emit canonical Whisper ISO codes.
            if let name = fullNames[lower], let code = whisperCodes[name] {
                return .success(code)
            }
        }
        return .success(trimmed)
    }
}
