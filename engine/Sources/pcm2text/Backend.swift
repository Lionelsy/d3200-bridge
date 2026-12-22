import Foundation

struct BackendInfo: Sendable, Equatable {
    var family: String
    var quant: String
    var source: String
    var contextSupported: Bool
    var maxAudioMs: Int64

    init(
        family: String = "unknown",
        quant: String = "unknown",
        source: String = "mlx",
        contextSupported: Bool = false,
        maxAudioMs: Int64 = 0
    ) {
        self.family = family
        self.quant = quant
        self.source = source
        self.contextSupported = contextSupported
        self.maxAudioMs = maxAudioMs
    }
}

struct BackendTranscription: Sendable, Equatable {
    var text: String
    var notice: String?

    init(text: String, notice: String? = nil) {
        self.text = text
        self.notice = notice
    }
}

enum BackendError: Error, LocalizedError, Equatable {
    case unsupportedModelType
    case loadFailed(String)
    case warmupFailed
    case transcriptionFailed(String)

    var reason: String {
        switch self {
        case .unsupportedModelType:
            return "unsupported-model-type"
        case .loadFailed(let message):
            return message.isEmpty ? "model load failed" : message
        case .warmupFailed:
            return "warmup-failed"
        case .transcriptionFailed(let message):
            return message.isEmpty ? "transcription failed" : message
        }
    }

    var errorDescription: String? {
        return reason
    }
}

protocol TranscriptionBackend: AnyObject {
    var info: BackendInfo { get }
    func load(modelPath: String) throws
    func warmup() throws
    func transcribe(samples: [Float], language: String?, context: String) throws -> BackendTranscription
}

extension TranscriptionBackend {
    func warmup() throws {}
}

/// Map a backend generation count to the partial-response notice used by the
/// server. Backends cap decoding at `maxTokens`; hitting that cap means the
/// output may have been cut off.
func truncationNotice(generationTokens: Int, maxTokens: Int) -> String? {
    guard maxTokens > 0, generationTokens >= maxTokens else {
        return nil
    }
    return "output-truncated"
}

func backendLoadReason(_ error: Error) -> String {
    if let backendError = error as? BackendError {
        return backendError.reason
    }
    let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    if description.isEmpty {
        return "model load failed"
    }
    return "model load failed: \(description)"
}

func backendTranscriptionReason(_ error: Error) -> String {
    if let backendError = error as? BackendError {
        return backendError.reason
    }
    let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    if description.isEmpty {
        return "transcription failed"
    }
    return description
}
