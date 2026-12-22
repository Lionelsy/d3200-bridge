import Foundation
import MLX
import MLXAudioSTT

private enum LoadedMLXModel {
    case qwen(Qwen3ASRModel)
    case glm(GLMASRModel)
    case cohere(CohereTranscribe2Model)
    case whisper(WhisperModel)
}

private final class SendableBox<T>: @unchecked Sendable {
    let value: T

    init(value: T) {
        self.value = value
    }
}

private final class AsyncOutcome<T>: @unchecked Sendable {
    let semaphore = DispatchSemaphore(value: 0)
    var result: Result<T, Error>?
}

private func runAsyncBlocking<T>(
    _ operation: @escaping @Sendable () async throws -> T
) throws -> T {
    let outcome = AsyncOutcome<T>()
    Task.detached(priority: .userInitiated) {
        do {
            outcome.result = .success(try await operation())
        } catch {
            outcome.result = .failure(error)
        }
        outcome.semaphore.signal()
    }
    outcome.semaphore.wait()
    guard let result = outcome.result else {
        throw BackendError.loadFailed("model load failed")
    }
    return try result.get()
}

final class MLXBackend: TranscriptionBackend {
    private var model: LoadedMLXModel?
    private var backendInfo = BackendInfo()

    var info: BackendInfo {
        return backendInfo
    }

    func load(modelPath: String) throws {
        let descriptor: ModelDescriptor
        switch inspectModelDirectory(modelPath) {
        case .success(let value):
            descriptor = value
        case .failure(let error):
            throw error.backendError
        }

        // The Whisper loader falls back to a hub tokenizer download when
        // tokenizer.json is absent. Fail closed before entering the model layer
        // so this helper never performs outbound network requests.
        if descriptor.family == .whisper {
            let tokenizerPath = URL(fileURLWithPath: descriptor.directoryPath)
                .appendingPathComponent("tokenizer.json").path
            if !FileManager.default.fileExists(atPath: tokenizerPath) {
                throw ModelConfigError.missingRequiredFile("tokenizer.json").backendError
            }
        }

        let modelURL = URL(fileURLWithPath: descriptor.directoryPath)
        let loaded: SendableBox<LoadedMLXModel>
        do {
            loaded = try runAsyncBlocking {
                let value: LoadedMLXModel
                switch descriptor.family {
                case .qwen3ASR:
                    let loadedModel = try await Qwen3ASRModel.fromModelDirectory(modelURL)
                    value = .qwen(loadedModel)
                case .glmASR:
                    let loadedModel = try await GLMASRModel.fromModelDirectory(modelURL)
                    value = .glm(loadedModel)
                case .cohereTranscribe2:
                    let loadedModel = try await CohereTranscribe2Model.fromModelDirectory(modelURL)
                    value = .cohere(loadedModel)
                case .whisper:
                    let loadedModel = try await WhisperModel.fromDirectory(modelURL)
                    value = .whisper(loadedModel)
                }
                return SendableBox(value: value)
            }
        } catch let error as BackendError {
            throw error
        } catch {
            let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if description.isEmpty {
                throw BackendError.loadFailed("model load failed")
            }
            throw BackendError.loadFailed("model load failed: \(description)")
        }

        self.model = loaded.value
        self.backendInfo = BackendInfo(
            family: descriptor.family.rawValue,
            quant: descriptor.quant,
            source: "mlx",
            contextSupported: descriptor.family.supportsContext,
            maxAudioMs: 0
        )
    }

    func warmup() throws {
        guard let model else {
            throw BackendError.warmupFailed
        }
        let silence = MLXArray([Float](repeating: 0, count: 16000))
        do {
            _ = try generate(model: model, audio: silence, language: nil, context: "")
        } catch {
            throw BackendError.warmupFailed
        }
    }

    func transcribe(
        samples: [Float],
        language: String?,
        context: String
    ) throws -> BackendTranscription {
        guard let model else {
            throw BackendError.transcriptionFailed("model not loaded")
        }
        let audio = MLXArray(samples)
        do {
            let output = try generate(
                model: model,
                audio: audio,
                language: language,
                context: context
            )
            return BackendTranscription(text: output.text, notice: nil)
        } catch let error as BackendError {
            throw error
        } catch {
            let description = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            if description.isEmpty {
                throw BackendError.transcriptionFailed("transcription failed")
            }
            throw BackendError.transcriptionFailed(description)
        }
    }

    private func generate(
        model: LoadedMLXModel,
        audio: MLXArray,
        language: String?,
        context: String
    ) throws -> STTOutput {
        switch model {
        case .qwen(let qwen):
            let parameters = qwen.defaultGenerationParameters
            return qwen.generate(
                audio: audio,
                maxTokens: parameters.maxTokens,
                temperature: parameters.temperature,
                context: context,
                language: language,
                chunkDuration: parameters.chunkDuration,
                minChunkDuration: parameters.minChunkDuration,
                repetitionPenalty: parameters.repetitionPenalty,
                repetitionContextSize: parameters.repetitionContextSize
            )
        case .glm(let glm):
            let parameters = glm.defaultGenerationParameters
            return glm.generate(
                audio: audio,
                generationParameters: parameters
            )
        case .cohere(let cohere):
            let parameters = cohere.defaultGenerationParameters
            let cohereLanguage: String
            if let language, !language.isEmpty {
                let lowered = language.lowercased()
                guard LanguageMapper.cohereLanguages.contains(lowered) else {
                    throw BackendError.transcriptionFailed("invalid language")
                }
                cohereLanguage = lowered
            } else {
                cohereLanguage = "auto"
            }
            let requestParameters = STTGenerateParameters(
                maxTokens: parameters.maxTokens,
                temperature: parameters.temperature,
                topP: parameters.topP,
                topK: parameters.topK,
                verbose: false,
                language: cohereLanguage,
                chunkDuration: parameters.chunkDuration,
                minChunkDuration: parameters.minChunkDuration,
                repetitionPenalty: parameters.repetitionPenalty,
                repetitionContextSize: parameters.repetitionContextSize,
                kvBits: parameters.kvBits,
                kvGroupSize: parameters.kvGroupSize,
                quantizedKVStart: parameters.quantizedKVStart,
                task: parameters.task
            )
            return try cohere.generate(
                audio: audio,
                generationParameters: requestParameters,
                options: CohereTranscribe2Options()
            )
        case .whisper(let whisper):
            let parameters = whisper.defaultGenerationParameters
            let requestParameters = STTGenerateParameters(
                maxTokens: parameters.maxTokens,
                temperature: parameters.temperature,
                topP: parameters.topP,
                topK: parameters.topK,
                verbose: false,
                language: language,
                chunkDuration: parameters.chunkDuration,
                minChunkDuration: parameters.minChunkDuration,
                repetitionPenalty: parameters.repetitionPenalty,
                repetitionContextSize: parameters.repetitionContextSize,
                kvBits: parameters.kvBits,
                kvGroupSize: parameters.kvGroupSize,
                quantizedKVStart: parameters.quantizedKVStart,
                task: parameters.task
            )
            return whisper.generate(audio: audio, generationParameters: requestParameters)
        }
    }
}
