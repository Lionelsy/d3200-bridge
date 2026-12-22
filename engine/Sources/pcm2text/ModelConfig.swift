import Foundation

enum ModelFamily: String, Sendable, Equatable, CaseIterable {
    case qwen3ASR = "qwen3_asr"
    case glmASR = "glmasr"
    case cohereTranscribe2 = "cohere_asr_v2"
    case whisper = "whisper"

    var supportsContext: Bool {
        return self == .qwen3ASR
    }

    var defaultsChinesePunctuation: Bool {
        return self == .cohereTranscribe2 || self == .whisper
    }
}

struct ModelDescriptor: Sendable, Equatable {
    var directoryPath: String
    var family: ModelFamily
    var quant: String
    var modelType: String
}

enum ModelConfigError: Error, Equatable {
    case notFound
    case notDirectory
    case missingConfig
    case invalidConfig
    case unsupportedModelType(String)
    case missingRequiredFile(String)

    var backendError: BackendError {
        switch self {
        case .notFound:
            return .loadFailed("model load failed: model directory not found")
        case .notDirectory:
            return .loadFailed("model load failed: model path is not a directory")
        case .missingConfig:
            return .loadFailed("model load failed: config.json not found")
        case .invalidConfig:
            return .loadFailed("model load failed: invalid config.json")
        case .unsupportedModelType:
            return .unsupportedModelType
        case .missingRequiredFile(let name):
            return .loadFailed("model load failed: missing \(name)")
        }
    }
}

private func quantizationBits(in config: [String: Any]) -> Int? {
    for key in ["quantization_config", "quantization"] {
        guard let dictionary = config[key] as? [String: Any] else { continue }
        if let bits = dictionary["bits"] as? Int {
            return bits > 0 ? bits : nil
        }
        if let number = dictionary["bits"] as? NSNumber {
            let value = number.intValue
            return value > 0 ? value : nil
        }
    }
    return nil
}

private func quantFromDirectoryName(_ path: String) -> String? {
    let name = URL(fileURLWithPath: path).lastPathComponent
    guard name.hasSuffix("bit") else { return nil }
    let prefix = name.dropLast(3)
    var digits = ""
    for character in prefix.reversed() {
        if character.isNumber {
            digits.insert(character, at: digits.startIndex)
        } else {
            break
        }
    }
    guard !digits.isEmpty, let bits = Int(digits), bits > 0 else { return nil }
    return "\(bits)bit"
}


/// Files required for an offline Whisper load. The upstream loader falls back
/// to a Hub tokenizer download when `tokenizer.json` is absent, so every local
/// tokenizer asset must exist before entering the model layer.
let whisperOfflineRequiredFiles: [String] = [
    "tokenizer.json",
    "tokenizer_config.json",
    "special_tokens_map.json",
    "added_tokens.json",
    "vocab.json",
    "merges.txt",
    "normalizer.json",
    "generation_config.json",
]

/// Validate that a descriptor can load completely offline without falling
/// back to any hub download.
func validateOfflineModelFiles(_ descriptor: ModelDescriptor) -> Result<Void, ModelConfigError> {
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    guard manager.fileExists(atPath: descriptor.directoryPath, isDirectory: &isDirectory) else {
        return .failure(.notFound)
    }
    guard isDirectory.boolValue else {
        return .failure(.notDirectory)
    }
    guard descriptor.family == .whisper else {
        return .success(())
    }
    for name in whisperOfflineRequiredFiles {
        let path = URL(fileURLWithPath: descriptor.directoryPath)
            .appendingPathComponent(name).path
        var fileIsDirectory: ObjCBool = false
        guard manager.fileExists(atPath: path, isDirectory: &fileIsDirectory),
              !fileIsDirectory.boolValue
        else {
            return .failure(.missingRequiredFile(name))
        }
    }
    return .success(())
}

func inspectModelDirectory(_ path: String) -> Result<ModelDescriptor, ModelConfigError> {
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    if !manager.fileExists(atPath: path, isDirectory: &isDirectory) {
        return .failure(.notFound)
    }
    if !isDirectory.boolValue {
        return .failure(.notDirectory)
    }
    let configURL = URL(fileURLWithPath: path).appendingPathComponent("config.json")
    guard manager.fileExists(atPath: configURL.path) else {
        return .failure(.missingConfig)
    }
    let data: Data
    do {
        data = try Data(contentsOf: configURL)
    } catch {
        return .failure(.missingConfig)
    }
    let object: Any
    do {
        object = try JSONSerialization.jsonObject(with: data, options: [])
    } catch {
        return .failure(.invalidConfig)
    }
    guard let config = object as? [String: Any] else {
        return .failure(.invalidConfig)
    }
    let configuredType: String
    if let value = config["model_type"] as? String {
        configuredType = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    } else {
        return .failure(.unsupportedModelType(""))
    }
    let family: ModelFamily
    switch configuredType {
    case "qwen3_asr":
        family = .qwen3ASR
    case "glmasr":
        family = .glmASR
    case "cohere_asr_v2":
        family = .cohereTranscribe2
    case "whisper":
        family = .whisper
    default:
        return .failure(.unsupportedModelType(configuredType))
    }

    let quant: String
    if let bits = quantizationBits(in: config) {
        quant = "\(bits)bit"
    } else if let fromName = quantFromDirectoryName(path) {
        quant = fromName
    } else {
        quant = "none"
    }
    return .success(ModelDescriptor(
        directoryPath: path,
        family: family,
        quant: quant,
        modelType: configuredType
    ))
}
