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

        // Fail closed before entering the model layer when a local directory
        // lacks the files needed for offline loading (Whisper would otherwise
        // fall back to downloading tokenizer assets from a hub).
        switch validateOfflineModelFiles(descriptor) {
        case .success:
            break
        case .failure(let error):
            throw error.backendError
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
        let family: ModelFamily
        switch model {
        case .qwen:
            family = .qwen3ASR
        case .glm:
            family = .glmASR
        case .cohere:
            family = .cohereTranscribe2
        case .whisper:
            family = .whisper
        }
        let singleChunk = isSingleChunkTranscription(
            family: family,
            audioDurationSeconds: Double(samples.count) / 16000.0
        )
        do {
            let (output, effectiveMaxTokens) = try generate(
                model: model,
                audio: audio,
                language: language,
                context: context
            )
            let notice = truncationNotice(
                generationTokens: output.generationTokens,
                maxTokens: effectiveMaxTokens,
                singleChunk: singleChunk
            )
            return BackendTranscription(text: output.text, notice: notice)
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
    ) throws -> (output: STTOutput, maxTokens: Int) {
        switch model {
        case .qwen(let qwen):
            let parameters = qwen.defaultGenerationParameters
            let output = qwen.generate(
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
            return (output, parameters.maxTokens)
        case .glm(let glm):
            let parameters = glm.defaultGenerationParameters
            let effectiveMaxTokens = max(parameters.maxTokens, 512)
            let requestParameters = STTGenerateParameters(
                maxTokens: effectiveMaxTokens,
                temperature: parameters.temperature,
                topP: parameters.topP,
                topK: parameters.topK,
                verbose: parameters.verbose,
                language: parameters.language,
                chunkDuration: parameters.chunkDuration,
                minChunkDuration: parameters.minChunkDuration,
                repetitionPenalty: parameters.repetitionPenalty,
                repetitionContextSize: parameters.repetitionContextSize,
                kvBits: parameters.kvBits,
                kvGroupSize: parameters.kvGroupSize,
                quantizedKVStart: parameters.quantizedKVStart,
                task: parameters.task
            )
            let output = glm.generate(
                audio: audio,
                generationParameters: requestParameters
            )
            return (output, effectiveMaxTokens)
        case .cohere(let cohere):
            let parameters = cohere.defaultGenerationParameters
            let cohereLanguage: String
            switch LanguageMapper.cohereModelLanguage(language) {
            case .success(let value):
                cohereLanguage = value
            case .failure(let error):
                throw BackendError.transcriptionFailed(error.message)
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
            let output = try cohere.generate(
                audio: audio,
                generationParameters: requestParameters,
                options: CohereTranscribe2Options()
            )
            return (output, requestParameters.maxTokens)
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
            let output = whisper.generate(audio: audio, generationParameters: requestParameters)
            return (output, requestParameters.maxTokens)
        }
    }
}
