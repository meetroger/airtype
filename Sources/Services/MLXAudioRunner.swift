import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT

@globalActor
actor MLXAudioGlobalActor {
    static let shared = MLXAudioGlobalActor()
}

@MLXAudioGlobalActor
enum MLXAudioRunner {
    private static let idleUnloadDelayNanoseconds: UInt64 = 60_000_000_000
    private static var loadedQwenModel: Qwen3ASRModel?
    private static var loadedModelID: String?
    private static var loadingQwenModelTask: Task<Void, Never>?
    private static var loadingModelID: String?
    private static var modelLoadError: Error?
    private static var modelLoadGeneration = 0
    private static var idleUnloadTask: Task<Void, Never>?
    private static var recordingPrewarmModelID: String?
    private static var recordingPrewarmID: UUID?
    private static var prewarmTask: Task<Void, Never>?
    private static var prewarmGeneration = 0
    private static var activeTranscriptionCount = 0

    static func prewarmPreview(modelID: String) async throws {
        _ = try await qwenModel(for: modelID)
    }

    static func beginRecordingPrewarm(modelID: String, recordingID: UUID) {
        guard modelID.contains("Qwen3-ASR") else { return }

        cancelIdleUnload()
        recordingPrewarmModelID = modelID
        recordingPrewarmID = recordingID
        prewarmGeneration &+= 1
        let generation = prewarmGeneration
        prewarmTask?.cancel()

        debugLog("Prewarming MLX model while recording: \(modelID)")
        let startedAt = Date()
        prewarmTask = Task { @MLXAudioGlobalActor in
            do {
                _ = try await qwenModel(for: modelID)
                guard generation == prewarmGeneration else { return }
                debugLog(
                    "MLX model prewarm completed in "
                        + "\(Int(Date().timeIntervalSince(startedAt) * 1000))ms: \(modelID)"
                )
            } catch is CancellationError {
                return
            } catch {
                guard generation == prewarmGeneration else { return }
                debugLog("MLX model prewarm failed; transcription will retry if needed: \(error)")
                clearUnusedMemory(context: "after failed model prewarm")
            }

            guard generation == prewarmGeneration else { return }
            prewarmTask = nil
            scheduleIdleUnloadIfUnused()
        }
    }

    static func finishRecordingPrewarm(recordingID: UUID) {
        guard recordingPrewarmID == recordingID else { return }
        recordingPrewarmModelID = nil
        recordingPrewarmID = nil
        scheduleIdleUnloadIfUnused()
    }

    static func installModel(modelID: String) async throws {
        if modelID.contains("Qwen3-ASR") {
            cancelIdleUnload()
            cancelPendingModelLoad()
            releaseLoadedModel(reason: "installing model")
            do {
                try await loadModelForInstallation(modelID: modelID)
                clearUnusedMemory(context: "after model installation")
            } catch {
                clearUnusedMemory(context: "after failed model installation")
                throw error
            }
            return
        }
        throw LocalMLXTranscriptionError.runtimeExecutionFailed("Unsupported model: \(modelID)")
    }

    static func removeModel(modelID: String) {
        if loadedModelID == modelID || loadingModelID == modelID {
            cancelIdleUnload()
            cancelPendingModelLoad()
            releaseLoadedModel(reason: "removing model")
        }

        let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("huggingface/hub/mlx-audio", isDirectory: true)
        let modelDir = cacheRoot?.appendingPathComponent(modelID.replacingOccurrences(of: "/", with: "_"), isDirectory: true)
        if let modelDir {
            try? FileManager.default.removeItem(at: modelDir)
        }
    }

    static func transcribe(
        modelID: String,
        audioPath: String,
        languageCode: String?
    ) async throws -> String {
        cancelIdleUnload()
        recordingPrewarmModelID = nil
        recordingPrewarmID = nil
        activeTranscriptionCount += 1
        defer {
            activeTranscriptionCount -= 1
            scheduleIdleUnloadIfUnused()
        }

        do {
            let text = try await performTranscription(
                modelID: modelID,
                audioPath: audioPath,
                languageCode: languageCode
            )
            clearUnusedMemory(context: "after transcription")
            return text
        } catch let error as LocalMLXTranscriptionError {
            clearUnusedMemory(context: "after failed transcription")
            throw error
        } catch {
            clearUnusedMemory(context: "after failed transcription")
            throw LocalMLXTranscriptionError.runtimeExecutionFailed(error.localizedDescription)
        }
    }

    private static func performTranscription(
        modelID: String,
        audioPath: String,
        languageCode: String?
    ) async throws -> String {
        guard modelID.contains("Qwen3-ASR") else {
            throw LocalMLXTranscriptionError.runtimeUnavailable(
                model: modelID,
                language: languageCode ?? "auto",
                computeMode: "balanced"
            )
        }

        let audioURL = URL(fileURLWithPath: audioPath)
        let (_, audio) = try loadAudioArray(from: audioURL, sampleRate: 16_000)
        let model = try await qwenModel(for: modelID)
        try Task.checkCancellation()
        let output = model.generate(audio: audio, language: normalizeLanguage(languageCode))
        try Task.checkCancellation()
        let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            throw LocalMLXTranscriptionError.emptyRecording
        }
        return text
    }

    private static func qwenModel(for modelID: String) async throws -> Qwen3ASRModel {
        if loadedModelID == modelID, let loadedQwenModel {
            debugLog("Reusing loaded MLX model: \(modelID)")
            return loadedQwenModel
        }

        if loadingModelID == modelID, let loadingQwenModelTask {
            debugLog("Waiting for MLX model prewarm: \(modelID)")
            await loadingQwenModelTask.value
            return try loadedModelAfterLoad(modelID: modelID)
        }

        if loadedQwenModel != nil {
            releaseLoadedModel(reason: "switching model")
        }
        if loadingQwenModelTask != nil {
            cancelPendingModelLoad()
        }

        debugLog("Loading MLX model: \(modelID)")
        modelLoadGeneration &+= 1
        let generation = modelLoadGeneration
        loadingModelID = modelID
        modelLoadError = nil
        let loadTask = Task { @MLXAudioGlobalActor in
            do {
                let model = try await Qwen3ASRModel.fromPretrained(modelID)
                guard generation == modelLoadGeneration, loadingModelID == modelID else { return }
                loadedQwenModel = model
                loadedModelID = modelID
                loadingQwenModelTask = nil
                loadingModelID = nil
                clearUnusedMemory(context: "after loading model")
            } catch {
                guard generation == modelLoadGeneration else { return }
                modelLoadError = error
                loadingQwenModelTask = nil
                loadingModelID = nil
            }
        }
        loadingQwenModelTask = loadTask
        await loadTask.value
        return try loadedModelAfterLoad(modelID: modelID)
    }

    private static func loadedModelAfterLoad(modelID: String) throws -> Qwen3ASRModel {
        if loadedModelID == modelID, let loadedQwenModel {
            return loadedQwenModel
        }
        if let modelLoadError {
            throw modelLoadError
        }
        throw CancellationError()
    }

    private static func loadModelForInstallation(modelID: String) async throws {
        _ = try await Qwen3ASRModel.fromPretrained(modelID)
    }

    private static func scheduleIdleUnload() {
        cancelIdleUnload()
        idleUnloadTask = Task { @MLXAudioGlobalActor in
            do {
                try await Task.sleep(nanoseconds: idleUnloadDelayNanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            idleUnloadTask = nil
            releaseLoadedModel(reason: "60 seconds idle")
        }
    }

    private static func scheduleIdleUnloadIfUnused() {
        guard recordingPrewarmModelID == nil,
              activeTranscriptionCount == 0,
              loadedQwenModel != nil else { return }
        scheduleIdleUnload()
    }

    private static func cancelIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
    }

    private static func cancelPendingModelLoad() {
        modelLoadGeneration &+= 1
        loadingQwenModelTask?.cancel()
        loadingQwenModelTask = nil
        loadingModelID = nil
        modelLoadError = nil
    }

    private static func releaseLoadedModel(reason: String) {
        let releasedModelID = loadedModelID
        loadedQwenModel = nil
        loadedModelID = nil
        clearUnusedMemory(context: "after unloading model")
        if let releasedModelID {
            debugLog("Unloaded MLX model after \(reason): \(releasedModelID)")
        }
    }

    private static func clearUnusedMemory(context: String) {
        Memory.clearCache()
        let memory = Memory.snapshot()
        debugLog(
            "MLX memory \(context): active=\(formatMemory(memory.activeMemory)), "
                + "cache=\(formatMemory(memory.cacheMemory)), peak=\(formatMemory(memory.peakMemory))"
        )
    }

    private static func formatMemory(_ bytes: Int) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
    }

    private static func normalizeLanguage(_ languageCode: String?) -> String? {
        guard let code = languageCode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !code.isEmpty else {
            return nil
        }

        switch code {
        case "en", "english":
            return "English"
        case "zh", "zh-cn", "chinese":
            return "Chinese"
        default:
            return languageCode
        }
    }
}
