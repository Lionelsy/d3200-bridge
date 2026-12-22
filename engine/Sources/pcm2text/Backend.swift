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

/// Decoding cap for a single native chunk of each model family. Cohere runs
/// one request over the whole audio, while GLM, Whisper, and Qwen split long
/// audio into native chunks and sum `generationTokens` across them.
func familySingleChunkSeconds(_ family: ModelFamily) -> Double {
    switch family {
    case .cohereTranscribe2:
        return .infinity
    case .glmASR:
        return 28
    case .whisper:
        return 30
    case .qwen3ASR:
        return 1200
    }
}

/// Whether the audio fits in one native model chunk. A summed generation-token
/// count is only comparable to the single-chunk cap for one-chunk audio.
func isSingleChunkTranscription(
    family: ModelFamily,
    audioDurationSeconds: Double
) -> Bool {
    return audioDurationSeconds <= familySingleChunkSeconds(family)
}

/// Map a backend generation count to the partial-response notice used by the
/// server. Backends cap decoding at `maxTokens`; hitting that cap means the
/// output may have been cut off. Multi-chunk audio sums tokens across chunks,
/// so only report truncation when the request stayed within one native chunk.
func truncationNotice(
    generationTokens: Int,
    maxTokens: Int,
    singleChunk: Bool
) -> String? {
    guard singleChunk, maxTokens > 0, generationTokens >= maxTokens else {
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
