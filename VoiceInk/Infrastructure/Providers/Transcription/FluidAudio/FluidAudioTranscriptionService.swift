import FluidAudio
import Foundation
import os.log

private actor FluidAudioRuntime {
    private var asrManager: AsrManager?
    private var nemotronAsrManager: StreamingNemotronMultilingualAsrManager?
    private var vadManager: VadManager?
    private var activeVersion: AsrModelVersion?
    private var activeNemotronModelName: String?
    private var cachedModels: AsrModels?
    private var loadingTask: (id: UUID, version: AsrModelVersion, task: Task<AsrModels, Error>)?
    private var activeUseCount = 0
    private var pendingUnloadAll = false

    func beginUse() {
        activeUseCount += 1
    }

    /// Decrements active use count and honors a deferred full unload if one was requested mid-use.
    /// Returns `true` when callers should also unload the `@MainActor` UnifiedModelCaches.
    func endUse() async -> Bool {
        activeUseCount = max(0, activeUseCount - 1)
        guard activeUseCount == 0, pendingUnloadAll else { return false }
        pendingUnloadAll = false
        await performFullUnload()
        return true
    }

    func cleanupPerRecording() async {
        guard activeUseCount == 0 else { return }
        await cleanupLoadedManagers()
    }

    /// Immediately unloads all runtime caches when idle, or defers until active operations finish.
    /// Returns `true` if unload ran immediately (callers should also unload UnifiedModelCaches).
    func requestUnloadAll() async -> Bool {
        if activeUseCount > 0 {
            pendingUnloadAll = true
            return false
        }
        pendingUnloadAll = false
        await performFullUnload()
        return true
    }

    private func performFullUnload() async {
        loadingTask?.task.cancel()
        loadingTask = nil
        cachedModels = nil
        await cleanupLoadedManagers()
    }

    private func cleanupLoadedManagers() async {
        let nemotron = nemotronAsrManager
        let asr = asrManager
        nemotronAsrManager = nil
        asrManager = nil
        vadManager = nil
        activeVersion = nil
        activeNemotronModelName = nil
        await nemotron?.cleanup()
        await asr?.cleanup()
    }

    func getOrLoadModels(for version: AsrModelVersion) async throws -> AsrModels {
        if let cached = cachedModels, cached.version == version {
            return cached
        }

        if let existing = loadingTask, existing.version == version {
            return try await existing.task.value
        }

        let loadID = UUID()
        let task = Task {
            let cacheDirectory = AsrModels.defaultCacheDirectory(for: version)
            guard AsrModels.modelsExist(at: cacheDirectory, version: version) else {
                throw AsrModelsError.loadingFailed(
                    "Parakeet model files are incomplete. Download the model from AI Models."
                )
            }
            return try await AsrModels.load(
                from: cacheDirectory,
                configuration: nil,
                version: version,
                encoderPrecision: .int8
            )
        }
        loadingTask = (loadID, version, task)

        do {
            let models = try await task.value
            if loadingTask?.id == loadID {
                cachedModels = models
                loadingTask = nil
            }
            return models
        } catch {
            if loadingTask?.id == loadID {
                loadingTask = nil
            }
            throw error
        }
    }

    func ensureAsrManager(for version: AsrModelVersion) async throws -> AsrManager {
        if let asrManager, activeVersion == version {
            return asrManager
        }

        await cleanupLoadedManagers()

        let models = try await getOrLoadModels(for: version)
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        self.asrManager = manager
        self.activeVersion = version
        return manager
    }

    func ensureNemotronManager(named modelName: String) async throws -> StreamingNemotronMultilingualAsrManager {
        if let nemotronAsrManager, activeNemotronModelName == modelName {
            return nemotronAsrManager
        }

        await cleanupLoadedManagers()

        let manager = StreamingNemotronMultilingualAsrManager()
        try await manager.loadModels(from: FluidAudioModelManager.nemotronCacheDirectory(for: modelName))
        self.nemotronAsrManager = manager
        self.activeNemotronModelName = modelName
        return manager
    }

    func getOrLoadVadManager() async throws -> VadManager {
        if let vadManager { return vadManager }
        let manager = try await VadManager(config: VadConfig(defaultThreshold: 0.7))
        vadManager = manager
        return manager
    }
}

final class FluidAudioTranscriptionService: TranscriptionService, @unchecked Sendable {
    @MainActor private var _unifiedStreamingModels: UnifiedModelCache<StreamingUnifiedAsrManager>?
    @MainActor private var _unifiedBatchModels: UnifiedModelCache<UnifiedAsrManager>?

    @MainActor var unifiedStreamingModels: UnifiedModelCache<StreamingUnifiedAsrManager> {
        if let existing = _unifiedStreamingModels { return existing }
        let cache = UnifiedModelCache {
            StreamingUnifiedAsrManager(
                config: FluidAudioModelManager.parakeetUnifiedStreamingConfig,
                encoderPrecision: FluidAudioModelManager.parakeetUnifiedPrecision
            )
        }
        _unifiedStreamingModels = cache
        return cache
    }

    @MainActor private var unifiedBatchModels: UnifiedModelCache<UnifiedAsrManager> {
        if let existing = _unifiedBatchModels { return existing }
        let cache = UnifiedModelCache {
            UnifiedAsrManager(encoderPrecision: FluidAudioModelManager.parakeetUnifiedPrecision)
        }
        _unifiedBatchModels = cache
        return cache
    }

    private let runtime = FluidAudioRuntime()
    private var notificationObservers: [NSObjectProtocol] = []
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private let audioConverter = AudioConverter()
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "FluidAudioTranscriptionService")

    init() {
        let center = NotificationCenter.default
        notificationObservers.append(
            center.addObserver(forName: .didChangeModel, object: nil, queue: nil) { [weak self] notification in
                guard let modelName = notification.userInfo?["modelName"] as? String else { return }
                let selectedProvider = TranscriptionModelRegistry.models.first(where: { $0.name == modelName })?.provider
                if selectedProvider != .fluidAudio {
                    Task { await self?.unloadAll() }
                } else if !FluidAudioModelManager.isParakeetUnifiedModel(named: modelName) {
                    Task { await self?.unloadUnifiedCaches() }
                }
            }
        )
        notificationObservers.append(
            center.addObserver(forName: .fluidAudioModelDeleted, object: nil, queue: nil) { [weak self] _ in
                Task { await self?.unloadAll() }
            }
        )

        let pressureSource = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        pressureSource.setEventHandler { [weak self] in
            Task { await self?.unloadAll() }
        }
        pressureSource.resume()
        memoryPressureSource = pressureSource
    }

    deinit {
        memoryPressureSource?.cancel()
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    @MainActor
    func prewarmUnifiedModel(isRealtime: Bool) async throws {
        if isRealtime {
            try await unifiedStreamingModels.prewarm()
        } else {
            try await unifiedBatchModels.prewarm()
        }
    }

    private func version(for model: any TranscriptionModel) -> AsrModelVersion {
        FluidAudioModelManager.asrVersion(for: model.name)
    }

    static func languageHint(from selectedLanguage: String?, model: any TranscriptionModel) -> Language? {
        guard model.provider == .fluidAudio else {
            return nil
        }
        return FluidAudioModelManager.languageHint(from: selectedLanguage, for: model.name)
    }

    private func withRuntimeUse<T>(_ operation: () async throws -> T) async throws -> T {
        await runtime.beginUse()
        do {
            let value = try await operation()
            if await runtime.endUse() {
                await unloadUnifiedCaches()
            }
            return value
        } catch {
            if await runtime.endUse() {
                await unloadUnifiedCaches()
            }
            throw error
        }
    }

    private func unloadUnifiedCaches() async {
        let (streaming, batch) = await MainActor.run {
            (_unifiedStreamingModels, _unifiedBatchModels)
        }
        await streaming?.unload()
        await batch?.unload()
    }

    // Returns cached models or loads from disk; deduplicates concurrent loads
    func getOrLoadModels(for version: AsrModelVersion) async throws -> AsrModels {
        try await runtime.getOrLoadModels(for: version)
    }

    func loadModel(for model: FluidAudioModel) async throws {
        if FluidAudioModelManager.isNemotronModel(named: model.name) {
            // Realtime Nemotron uses a dedicated streaming manager; batch loads lazily in transcribe().
            return
        }

        if FluidAudioModelManager.isParakeetUnifiedModel(named: model.name) {
            try await prewarmUnifiedModel(isRealtime: false)
            return
        }

        _ = try await withRuntimeUse {
            try await runtime.ensureAsrManager(for: version(for: model))
        }
    }

    func transcribe(audioURL: URL, model: any TranscriptionModel, context: TranscriptionRequestContext) async throws
        -> String
    {
        if FluidAudioModelManager.isParakeetUnifiedModel(named: model.name) {
            let batchCache = await MainActor.run { unifiedBatchModels }
            return try await batchCache.withModel { manager in
                let samples = try await self.preparedSpeechAudio(from: audioURL)
                try Task.checkCancellation()
                return samples.isEmpty ? "" : try await manager.transcribe(samples)
            }
        }

        return try await withRuntimeUse {
            if FluidAudioModelManager.isNemotronModel(named: model.name) {
                let nemotronAsrManager = try await runtime.ensureNemotronManager(named: model.name)

                let compatibleLanguage = TranscriptionLanguageSupport.validLanguageOrFallback(
                    context.language,
                    for: model
                )
                let languageHint = FluidAudioModelManager.nemotronLanguageHint(from: compatibleLanguage)
                await nemotronAsrManager.setLanguage(languageHint)
                await nemotronAsrManager.reset()

                var speechAudio = try await preparedSpeechAudio(from: audioURL)
                guard !speechAudio.isEmpty else { return "" }
                let trailingSilenceSamples = 16_000
                let maxSingleChunkSamples = 240_000
                if speechAudio.count + trailingSilenceSamples <= maxSingleChunkSamples {
                    speechAudio += [Float](repeating: 0, count: trailingSilenceSamples)
                }

                _ = try await nemotronAsrManager.process(samples: speechAudio)
                return try await nemotronAsrManager.finish()
            }

            let targetVersion = version(for: model)
            let asrManager = try await runtime.ensureAsrManager(for: targetVersion)

            let languageHint = Self.languageHint(
                from: context.language,
                model: model
            )
            var decoderState = TdtDecoderState.make(decoderLayers: await asrManager.decoderLayerCount)
            let result: ASRResult
            if UserDefaults.standard.bool(forKey: "IsVADEnabled") {
                let speechAudio = try await preparedSpeechAudio(from: audioURL)
                guard !speechAudio.isEmpty else { return "" }
                result = try await asrManager.transcribe(
                    speechAudio,
                    decoderState: &decoderState,
                    language: languageHint
                )
            } else {
                result = try await asrManager.transcribe(
                    audioURL,
                    decoderState: &decoderState,
                    language: languageHint
                )
            }

            return result.text
        }
    }

    private func loadAudioSamples(from audioURL: URL) throws -> [Float] {
        try audioConverter.resampleAudioFile(audioURL)
    }

    private func preparedSpeechAudio(from audioURL: URL) async throws -> [Float] {
        let samples = try loadAudioSamples(from: audioURL)
        return try await preparedSpeechAudio(in: samples)
    }

    func preparedSpeechAudio(in samples: [Float]) async throws -> [Float] {
        guard let segments = try await detectedSpeechAudio(in: samples) else {
            return samples
        }

        var speechAudio = segments.flatMap { $0 }
        guard !speechAudio.isEmpty else { return [] }
        let minimumSamples = ASRConstants.minimumRequiredSamples(forSampleRate: ASRConstants.sampleRate)
        if speechAudio.count < minimumSamples {
            speechAudio += [Float](repeating: 0, count: minimumSamples - speechAudio.count)
        }
        return speechAudio
    }

    // Streaming callers retain each segment's original position for word timestamps.
    func detectedSpeechSegments(in samples: [Float]) async throws -> [VadSegment]? {
        guard UserDefaults.standard.bool(forKey: "IsVADEnabled") else {
            return nil
        }

        do {
            return try await withRuntimeUse {
                try Task.checkCancellation()
                let manager = try await runtime.getOrLoadVadManager()
                let segments = try await manager.segmentSpeech(samples)
                try Task.checkCancellation()
                return segments
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.notice("VAD failed; using full audio: \(error, privacy: .public)")
            return nil
        }
    }

    // Nil means VAD is disabled or unavailable; callers preserve the original audio.
    private func detectedSpeechAudio(in samples: [Float]) async throws -> [[Float]]? {
        guard UserDefaults.standard.bool(forKey: "IsVADEnabled") else {
            return nil
        }

        do {
            return try await withRuntimeUse {
                try Task.checkCancellation()
                let manager = try await runtime.getOrLoadVadManager()
                let segments = try await manager.segmentSpeechAudio(samples)
                try Task.checkCancellation()
                return segments
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.notice("VAD failed; using full audio: \(error, privacy: .public)")
            return nil
        }
    }

    // Releases per-recording ASR/VAD managers while preserving prewarmed/cached models.
    func cleanup() async {
        await runtime.cleanupPerRecording()
    }

    // Releases all FluidAudio caches (used on model switch, deletion, memory pressure, and shutdown).
    func unloadAll() async {
        if await runtime.requestUnloadAll() {
            await unloadUnifiedCaches()
        }
    }
}
