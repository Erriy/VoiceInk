import Accelerate
import CoreAudio
import Foundation
import os

// MARK: - Stored Voiceprint Profile (Immutable Anchor + Bounded Multi-Prototype Library)

struct VoiceprintPrototype: Codable, Sendable, Identifiable {
    let id: UUID
    let createdAt: Date
    var lastUsedAt: Date
    let source: String          // "auto" or "manual"
    let anchorSimilarity: Float
    let embedding: [Float]
}

struct VoiceprintProfile: Codable, Sendable {
    let version: Int
    let model: String
    let createdAt: Date
    let durationSeconds: Double
    let windowCount: Int
    /// Immutable initial enrollment anchor (never overwritten by continuous learning).
    let embedding: [Float]
    /// Optional bounded sub-prototypes (max 6) for vocal states / different microphones.
    var subPrototypes: [VoiceprintPrototype]?

    var prototypes: [VoiceprintPrototype] {
        subPrototypes ?? []
    }

    var allEmbeddings: [[Float]] {
        [embedding] + prototypes.map(\.embedding)
    }
}

// MARK: - Auto-Learn Candidate (Extracted Only From Clean Offline Recordings)

struct VoiceprintAutoLearnCandidate: Sendable {
    let embedding: [Float]
    let anchorSimilarity: Float
    let maxExistingSimilarity: Float
    let minBlockScore: Float
    let meanVoicedDBFS: Float
    let voicedBlockCount: Int
}

// MARK: - Filter Result

enum VoiceprintFilterResult: Sendable {
    /// Audio passed without modification (or plugin is inactive / silent audio).
    case passOriginal(bestScore: Float?)
    /// Mixed audio: non-owner blocks were silenced into a temporary WAV file.
    case filtered(url: URL, bestScore: Float, keptBlocks: Int, droppedBlocks: Int)
    /// Audio did not match enrolled speaker; caller should skip transcription & delivery.
    case rejected(bestScore: Float)
}

// MARK: - Streaming Audio Gate (Used ONLY when plugin is ON during streaming sessions)

final class VoiceprintStreamingGate: @unchecked Sendable {
    private static let blockSamples = 16_000        // 1.0 s at 16 kHz
    private static let blockBytes = blockSamples * 2
    private static let contextSamples = 8_000       // 0.5 s previous context
    private static let minClassifySamples = 4_800   // 0.3 s
    private static let silenceDBFS: Float = -52.0
    private static let hysteresisMargin: Float = 0.08

    private let references: [[Float]]
    private let threshold: Float
    private let emit: (Data) -> Void
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "VoiceprintStreamingGate")

    private let lock = NSLock()
    private var incoming = Data()
    private var finished = false

    private let queue = DispatchQueue(label: "com.prakashjoshipax.voiceink.voiceprintGate", qos: .userInitiated)
    private var buffer = Data()
    private var prevTail: [Float] = []
    private var lastKept = true
    private var lastVoicedKept = false
    private var keptVoicedCount = 0
    private var droppedVoicedCount = 0
    private var bestScore: Float = -1.0

    init?(references: [[Float]], threshold: Float, emit: @escaping (Data) -> Void) {
        let validRefs = references.filter { !$0.isEmpty }
        guard VoiceprintSpeakerModel.isDownloaded, !validRefs.isEmpty else { return nil }
        do {
            try VoiceprintSpeakerModel.load()
        } catch {
            logger.error("Failed to load speaker model for streaming gate: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        self.references = validRefs
        self.threshold = threshold
        self.emit = emit
    }

    func push(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        let active = !finished
        if active { incoming.append(chunk) }
        lock.unlock()
        guard active else { return }

        queue.async { [weak self] in
            self?.drain(final: false)
        }
    }

    /// Cancels the gate immediately without draining pending audio chunks.
    func cancel() {
        lock.lock()
        finished = true
        incoming.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    /// Flushes remaining audio and returns summary stats.
    func finish() -> (allDropped: Bool, bestScore: Float?, keptVoiced: Int, droppedVoiced: Int) {
        lock.lock()
        finished = true
        lock.unlock()

        return queue.sync {
            drain(final: true)
            // Reject whenever ZERO voiced blocks matched the enrolled speaker (including pure silence).
            let allDropped = keptVoicedCount == 0
            let best: Float? = (keptVoicedCount + droppedVoicedCount) > 0 ? bestScore : 0.0
            logger.notice(
                "Streaming gate finished kept=\(self.keptVoicedCount, privacy: .public) dropped=\(self.droppedVoicedCount, privacy: .public) best=\(best ?? -1, format: .fixed(precision: 3), privacy: .public)"
            )
            return (allDropped, best, keptVoicedCount, droppedVoicedCount)
        }
    }

    private func drain(final: Bool) {
        lock.lock()
        if !incoming.isEmpty {
            buffer.append(incoming)
            incoming.removeAll(keepingCapacity: true)
        }
        lock.unlock()

        while buffer.count >= Self.blockBytes {
            let block = Data(buffer.prefix(Self.blockBytes))
            buffer.removeFirst(Self.blockBytes)
            processBlock(block, isShortTail: false)
        }

        if final && !buffer.isEmpty {
            let rem = Data(buffer)
            buffer.removeAll(keepingCapacity: false)
            let isShortTail = (rem.count / 2) < Self.minClassifySamples
            processBlock(rem, isShortTail: isShortTail)
        }
    }

    private func processBlock(_ blockData: Data, isShortTail: Bool) {
        let samples = VoiceprintSpeakerModel.floats(pcm16: blockData)
        let rms = VoiceprintSpeakerModel.rmsDBFS(samples)
        let keep: Bool

        if isShortTail {
            keep = lastKept
        } else if rms < Self.silenceDBFS {
            // Mute ultra-quiet floor (< -52 dBFS) so faint distant chatter never leaks to ASR.
            keep = false
            lastKept = false
            lastVoicedKept = false
        } else {
            let ctx = prevTail + samples
            do {
                let emb = try VoiceprintSpeakerModel.embed(ctx)
                var score: Float = -1.0
                for ref in references {
                    let s = VoiceprintSpeakerModel.cosine(emb, ref)
                    if s > score { score = s }
                }
                if score > bestScore { bestScore = score }
                let cutoff = lastVoicedKept ? (threshold - Self.hysteresisMargin) : threshold
                keep = score >= cutoff
                lastVoicedKept = keep
                if keep { keptVoicedCount += 1 } else { droppedVoicedCount += 1 }
            } catch {
                logger.error("Streaming voiceprint embed failed: \(error.localizedDescription, privacy: .public)")
                keep = true
                lastVoicedKept = false
            }
            lastKept = keep
        }

        if samples.count >= Self.contextSamples {
            prevTail = Array(samples.suffix(Self.contextSamples))
        } else {
            prevTail = Array((prevTail + samples).suffix(Self.contextSamples))
        }

        let outChunk = keep ? blockData : Data(count: blockData.count)
        emit(outChunk)
    }
}

// MARK: - Main Toggleable Plugin Service

/// Optional, user-toggleable Voiceprint Lock plugin with office-safe multi-prototype learning.
///
/// Design guarantees:
/// - **Default OFF**: never alters recording or transcription unless explicitly enabled by the user.
/// - **Auto-Learn Default OFF**: continuous learning is strictly opt-in and protected by 6 anti-pollution guardrails.
/// - **Immutable Anchor**: your initial voiceprint is never modified; learned samples live in bounded sub-prototypes (max 6) and can be reset in 1 click.
/// - **Zero idle memory**: CoreML models are unloaded immediately when disabled.
@MainActor
final class VoiceprintLockService: ObservableObject {
    static let shared = VoiceprintLockService()

    enum EnrollmentKind {
        case initial       // 15 s — replaces immutable anchor & clears sub-prototypes
        case appendSample  // 8 s  — appends a clean sub-prototype (e.g. new mic / whisper)
    }

    private enum Keys {
        static let isEnabled = "VoiceprintLock.isEnabled"
        static let isAutoLearnEnabled = "VoiceprintLock.isAutoLearnEnabled"
        static let threshold = "VoiceprintLock.threshold"
        static let notifyWhenBlocked = "VoiceprintLock.notifyWhenBlocked"
    }

    static let defaultThreshold: Float = 0.35
    static let initialEnrollmentDuration: TimeInterval = 60.0
    static let initialMinEarlyStopDuration: TimeInterval = 6.0
    static let appendEnrollmentDuration: TimeInterval = 45.0
    static let appendMinEarlyStopDuration: TimeInterval = 4.0

    // Multi-prototype & 6 office anti-pollution guardrail constants
    static let maxSubPrototypes = 6
    static let autoLearnMinVoicedBlocks = 3             // Guardrail 2: >= 3.0 s voiced speech
    static let autoLearnMinRMSDBFS: Float = -32.0       // Guardrail 3: clear close-mic loudness
    static let autoLearnMinBlockScore: Float = 0.55     // Guardrail 4: EVERY 1s block >= 0.55 (no colleague interruption)
    static let autoLearnMinAnchorSim: Float = 0.58      // Guardrail 5a: hard anchor floor (prevents drift)
    static let autoLearnMaxAnchorSim: Float = 0.82      // Guardrail 5b: skip redundant near-identical clones
    static let autoLearnMaxExistingSim: Float = 0.85    // Guardrail 5c: skip if already covered by a sub-prototype
    static let autoLearnCooldownSeconds: TimeInterval = 30.0
    static let manualAppendMinAnchorSim: Float = 0.42   // Allows switching mics/headsets while blocking wrong speaker

    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "VoiceprintLockService")

    /// Master plugin switch. Defaults to `false` (disabled).
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Keys.isEnabled)
            if !isEnabled {
                VoiceprintSpeakerModel.unload()
            } else if isActive {
                warmUpModelInBackground()
            }
        }
    }

    /// Office-safe continuous learning switch. Defaults to `false` (disabled).
    @Published var isAutoLearnEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isAutoLearnEnabled, forKey: Keys.isAutoLearnEnabled)
        }
    }

    /// Cosine similarity threshold (0.20 ... 0.65). Default 0.35 tuned for Chinese/mixed short + long speech.
    @Published var threshold: Float {
        didSet {
            let clamped = min(max(threshold, 0.20), 0.65)
            if clamped != threshold {
                threshold = clamped
                return
            }
            UserDefaults.standard.set(threshold, forKey: Keys.threshold)
        }
    }

    @Published var notifyWhenBlocked: Bool {
        didSet {
            UserDefaults.standard.set(notifyWhenBlocked, forKey: Keys.notifyWhenBlocked)
        }
    }

    @Published private(set) var isModelDownloaded: Bool = false
    @Published private(set) var modelSizeBytes: Int64 = 0
    @Published private(set) var profile: VoiceprintProfile?

    // Enrollment UI state
    @Published private(set) var isDownloadingModel = false
    @Published private(set) var downloadProgress: Double = 0
    @Published private(set) var isEnrolling = false
    @Published private(set) var activeEnrollmentKind: EnrollmentKind = .initial
    @Published private(set) var isProcessingEnrollment = false
    @Published private(set) var enrollmentElapsed: TimeInterval = 0
    @Published private(set) var enrollmentAudioLevel: Float = 0
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    /// Runtime filter & continuous learning diagnostic summaries shown in settings.
    @Published private(set) var lastFilterSummary: String?
    @Published private(set) var lastLearnSummary: String?

    private var enrollmentRecorder: CoreAudioRecorder?
    private var enrollmentTempURL: URL?
    private var enrollmentTimer: Timer?
    private var enrollmentStartedAt: Date?
    private var lastAutoLearnAt: Date?

    var hasVoiceprint: Bool { profile != nil }
    var subPrototypeCount: Int { profile?.prototypes.count ?? 0 }

    /// True ONLY when the user explicitly turned the plugin ON, enrolled a voiceprint, and model is ready.
    var isActive: Bool {
        isEnabled && hasVoiceprint && isModelDownloaded
    }

    var isBusy: Bool {
        isDownloadingModel || isEnrolling || isProcessingEnrollment
    }

    var activeEnrollmentDuration: TimeInterval {
        activeEnrollmentKind == .initial ? Self.initialEnrollmentDuration : Self.appendEnrollmentDuration
    }

    var activeMinEarlyStopDuration: TimeInterval {
        activeEnrollmentKind == .initial ? Self.initialMinEarlyStopDuration : Self.appendMinEarlyStopDuration
    }

    private nonisolated static var voiceprintURL: URL {
        AppDirectories.data
            .appendingPathComponent("VoiceprintLock", isDirectory: true)
            .appendingPathComponent("voiceprint.json")
    }

    private init() {
        let defaults = UserDefaults.standard
        let savedEnabled = defaults.bool(forKey: Keys.isEnabled)
        let savedAutoLearn = defaults.bool(forKey: Keys.isAutoLearnEnabled)
        let savedThreshold = (defaults.object(forKey: Keys.threshold) as? NSNumber)?.floatValue ?? Self.defaultThreshold
        let savedNotify = defaults.object(forKey: Keys.notifyWhenBlocked) as? Bool ?? true

        self.isEnabled = savedEnabled
        self.isAutoLearnEnabled = savedAutoLearn
        self.threshold = min(max(savedThreshold, 0.20), 0.65)
        self.notifyWhenBlocked = savedNotify

        refreshState()

        // Safety: never keep switch ON if voiceprint or model is missing.
        if isEnabled && (!hasVoiceprint || !isModelDownloaded) {
            isEnabled = false
        } else if isActive {
            warmUpModelInBackground()
        }
    }

    func refreshState() {
        isModelDownloaded = VoiceprintSpeakerModel.isDownloaded
        modelSizeBytes = VoiceprintSpeakerModel.diskSizeBytes
        profile = Self.loadStoredProfile()
    }

    func warmUpModelInBackground() {
        guard isActive else { return }
        Task.detached(priority: .utility) {
            try? VoiceprintSpeakerModel.load()
        }
    }

    // MARK: - Model Management

    func downloadModelIfNeeded() async throws {
        refreshState()
        if isModelDownloaded { return }

        isDownloadingModel = true
        downloadProgress = 0
        errorMessage = nil
        statusMessage = nil

        defer { isDownloadingModel = false }

        try await VoiceprintSpeakerModel.download { [weak self] progress in
            Task { @MainActor in
                self?.downloadProgress = progress
            }
        }
        refreshState()
    }

    // MARK: - Enrollment (Initial Anchor or Manual Append Sub-Prototype)

    func startEnrollment(kind: EnrollmentKind = .initial) {
        guard !isBusy else { return }
        if kind == .appendSample && !hasVoiceprint {
            errorMessage = "请先录制主声纹，再追加状态样本。"
            return
        }

        activeEnrollmentKind = kind
        errorMessage = nil
        statusMessage = nil

        Task {
            do {
                if !VoiceprintSpeakerModel.isDownloaded {
                    try await downloadModelIfNeeded()
                }
                try beginMicrophoneCapture()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func beginMicrophoneCapture() throws {
        let resolution = AudioDeviceManager.shared.resolveCurrentRecordingDevice()
        guard let deviceID = resolution.deviceID else {
            throw NSError(
                domain: "VoiceprintLockService",
                code: 30,
                userInfo: [NSLocalizedDescriptionKey: "未检测到可用麦克风，请先在上方 Audio Input 选择麦克风。"]
            )
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceprint_enroll_\(UUID().uuidString).wav")
        let recorder = CoreAudioRecorder()
        try recorder.startRecording(toOutputFile: tempURL, deviceID: deviceID)

        enrollmentRecorder = recorder
        enrollmentTempURL = tempURL
        enrollmentStartedAt = Date()
        enrollmentElapsed = 0
        enrollmentAudioLevel = 0
        isEnrolling = true

        enrollmentTimer?.invalidate()
        enrollmentTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickEnrollment()
            }
        }
    }

    private func tickEnrollment() {
        guard isEnrolling, let startedAt = enrollmentStartedAt, let recorder = enrollmentRecorder else { return }
        let elapsed = Date().timeIntervalSince(startedAt)
        enrollmentElapsed = elapsed

        // Normalize dBFS (-60 ... -10) to 0 ... 1 meter
        let db = recorder.averagePower
        let normalized = min(max((db + 60.0) / 50.0, 0.0), 1.0)
        enrollmentAudioLevel = normalized

        if elapsed >= activeEnrollmentDuration {
            finishEnrollment()
        }
    }

    func finishEnrollment() {
        guard isEnrolling else { return }
        enrollmentTimer?.invalidate()
        enrollmentTimer = nil
        isEnrolling = false

        let kind = activeEnrollmentKind
        let recorder = enrollmentRecorder
        let tempURL = enrollmentTempURL
        enrollmentRecorder = nil
        enrollmentTempURL = nil
        enrollmentStartedAt = nil
        enrollmentAudioLevel = 0

        recorder?.stopRecording()

        guard let tempURL else { return }
        isProcessingEnrollment = true
        errorMessage = nil

        Task {
            defer {
                try? FileManager.default.removeItem(at: tempURL)
                isProcessingEnrollment = false
            }
            do {
                switch kind {
                case .initial:
                    let newProfile = try await Self.enrollFromWavFile(tempURL)
                    profile = newProfile
                    lastLearnSummary = nil
                    refreshState()
                    statusMessage = String(
                        format: "主声纹注册成功（%.1f 秒，%d 个语音窗口）。你可以随时开关上方插件。",
                        newProfile.durationSeconds,
                        newProfile.windowCount
                    )
                case .appendSample:
                    guard var existing = profile else {
                        throw NSError(
                            domain: "VoiceprintLockService",
                            code: 33,
                            userInfo: [NSLocalizedDescriptionKey: "未找到主声纹，请先录制主声纹。"]
                        )
                    }
                    let extracted = try await Self.extractMeanEmbeddingFromWavFile(tempURL, minWindows: 1)
                    let anchorSim = VoiceprintSpeakerModel.cosine(extracted.embedding, existing.embedding)
                    guard anchorSim >= Self.manualAppendMinAnchorSim else {
                        throw NSError(
                            domain: "VoiceprintLockService",
                            code: 34,
                            userInfo: [
                                NSLocalizedDescriptionKey: String(
                                    format: "该样本与主声纹差异过大（相似度 %.2f < %.2f），为防污染已拒绝追加。请在安静环境下由本人录制。",
                                    anchorSim,
                                    Self.manualAppendMinAnchorSim
                                )
                            ]
                        )
                    }
                    let now = Date()
                    let proto = VoiceprintPrototype(
                        id: UUID(),
                        createdAt: now,
                        lastUsedAt: now,
                        source: "manual",
                        anchorSimilarity: anchorSim,
                        embedding: extracted.embedding
                    )
                    Self.appendPrototype(proto, into: &existing)
                    try Self.saveProfile(existing)
                    profile = existing
                    refreshState()
                    statusMessage = String(
                        format: "已手动追加 1 个声纹子模板（与主声纹相似度 %.2f，当前 %d/%d 个）。",
                        anchorSim,
                        existing.prototypes.count,
                        Self.maxSubPrototypes
                    )
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func cancelEnrollment() {
        enrollmentTimer?.invalidate()
        enrollmentTimer = nil
        enrollmentRecorder?.stopRecording()
        enrollmentRecorder = nil
        if let tempURL = enrollmentTempURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
        enrollmentTempURL = nil
        enrollmentStartedAt = nil
        isEnrolling = false
        enrollmentElapsed = 0
        enrollmentAudioLevel = 0
        statusMessage = nil
    }

    /// Clears all learned & manually appended sub-prototypes while preserving the immutable initial anchor.
    func resetLearnedPrototypes() {
        guard var existing = profile else { return }
        existing.subPrototypes = []
        do {
            try Self.saveProfile(existing)
            profile = existing
            lastAutoLearnAt = nil
            lastLearnSummary = "已清空学习记录，恢复为纯初始主声纹。"
            statusMessage = "已清空所有子模板，保留原始主声纹。"
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeVoiceprint() {
        try? FileManager.default.removeItem(at: Self.voiceprintURL)
        profile = nil
        isEnabled = false
        lastFilterSummary = nil
        lastLearnSummary = nil
        statusMessage = "已删除声纹并关闭插件。"
        errorMessage = nil
    }

    // MARK: - Profile Persistence & Prototype Management

    private static func appendPrototype(_ proto: VoiceprintPrototype, into profile: inout VoiceprintProfile) {
        var list = profile.prototypes
        if list.count >= maxSubPrototypes {
            // LRU eviction: drop the least-recently-used sub-prototype.
            if let oldestIdx = list.indices.min(by: { list[$0].lastUsedAt < list[$1].lastUsedAt }) {
                list.remove(at: oldestIdx)
            }
        }
        list.append(proto)
        profile.subPrototypes = list
    }

    private nonisolated static func saveProfile(_ profile: VoiceprintProfile) throws {
        let dir = voiceprintURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(profile)
        try data.write(to: voiceprintURL, options: .atomic)
    }

    /// Extracts an L2-normalized mean speaker embedding across 3s sliding windows (1.5s hop).
    private nonisolated static func extractMeanEmbeddingFromWavFile(
        _ wavURL: URL,
        minWindows: Int
    ) async throws -> (embedding: [Float], durationSeconds: Double, windowCount: Int) {
        try await Task.detached(priority: .userInitiated) {
            let pcm = try VoiceprintSpeakerModel.readWavPCM16Data(from: wavURL)
            let samples = VoiceprintSpeakerModel.floats(pcm16: pcm)

            let winSize = 48_000  // 3.0 s
            let hopSize = 24_000  // 1.5 s
            var embeddings: [[Float]] = []
            var start = 0
            while start + winSize <= samples.count {
                let window = Array(samples[start..<(start + winSize)])
                if VoiceprintSpeakerModel.rmsDBFS(window) >= -45.0 {
                    embeddings.append(try VoiceprintSpeakerModel.embed(window))
                }
                start += hopSize
            }

            if embeddings.isEmpty, samples.count >= 24_000, VoiceprintSpeakerModel.rmsDBFS(samples) >= -45.0 {
                embeddings.append(try VoiceprintSpeakerModel.embed(samples))
            }

            guard embeddings.count >= minWindows else {
                throw NSError(
                    domain: "VoiceprintLockService",
                    code: 31,
                    userInfo: [NSLocalizedDescriptionKey: "有效人声太短，请清晰朗读后再试。"]
                )
            }

            let dim = embeddings[0].count
            var avg = [Float](repeating: 0, count: dim)
            for emb in embeddings where emb.count == dim {
                vDSP_vadd(avg, 1, emb, 1, &avg, 1, vDSP_Length(dim))
            }
            var normSq: Float = 0
            vDSP_svesq(avg, 1, &normSq, vDSP_Length(dim))
            let norm = sqrtf(normSq)
            guard norm > 0 else {
                throw NSError(
                    domain: "VoiceprintLockService",
                    code: 32,
                    userInfo: [NSLocalizedDescriptionKey: "未能提取有效声纹，请检查麦克风音量。"]
                )
            }
            var inv = 1.0 / norm
            vDSP_vsmul(avg, 1, &inv, &avg, 1, vDSP_Length(dim))

            return (avg, Double(samples.count) / Double(VoiceprintSpeakerModel.sampleRate), embeddings.count)
        }.value
    }

    static func enrollFromWavFile(_ wavURL: URL) async throws -> VoiceprintProfile {
        let extracted = try await extractMeanEmbeddingFromWavFile(wavURL, minWindows: 2)
        let profile = VoiceprintProfile(
            version: 2,
            model: "speaker-7eab74f",
            createdAt: Date(),
            durationSeconds: extracted.durationSeconds,
            windowCount: extracted.windowCount,
            embedding: extracted.embedding,
            subPrototypes: []
        )
        try saveProfile(profile)
        return profile
    }

    private static func loadStoredProfile() -> VoiceprintProfile? {
        guard let data = try? Data(contentsOf: voiceprintURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let rec = try? decoder.decode(VoiceprintProfile.self, from: data),
            (rec.version == 1 || rec.version == 2),
            !rec.embedding.isEmpty
        else {
            return nil
        }
        return rec
    }

    // MARK: - Streaming Gate Factory (Returns nil when plugin is OFF)

    func makeStreamingGate(emittingTo callback: @escaping (Data) -> Void) -> VoiceprintStreamingGate? {
        guard isActive, let refs = profile?.allEmbeddings, !refs.isEmpty else { return nil }
        return VoiceprintStreamingGate(references: refs, threshold: threshold, emit: callback)
    }

    func recordStreamingResult(allDropped: Bool, bestScore: Float?, keptVoiced: Int, droppedVoiced: Int) {
        if allDropped {
            let s = bestScore.map { String(format: "%.2f", $0) } ?? "-"
            lastFilterSummary = "上次流式检测：已拦截非本人声音（最高分 \(s) < 阈值 \(String(format: "%.2f", threshold))）"
        } else if let best = bestScore {
            lastFilterSummary = String(
                format: "上次流式检测：已通过（最高分 %.2f，保留 %d 块 / 过滤 %d 块）",
                best, keptVoiced, droppedVoiced
            )
        }
    }

    // MARK: - Offline WAV Pre-Filter (Multi-Prototype + Office-Safe Auto-Learn)

    /// Filters a recorded 16kHz mono WAV file before sending it to offline ASR.
    /// Immediately returns `.passOriginal` with zero work when the plugin is OFF.
    func filterAudioFile(_ audioURL: URL) async -> VoiceprintFilterResult {
        guard isActive, let currentProfile = profile else {
            return .passOriginal(bestScore: nil)
        }
        let currentThreshold = threshold
        let shouldEvaluateAutoLearn = isAutoLearnEnabled && canAutoLearnNow()
        let anchor = currentProfile.embedding
        let subEmbeddings = currentProfile.prototypes.map(\.embedding)
        let subIDs = currentProfile.prototypes.map(\.id)

        let outcome: (result: VoiceprintFilterResult, matchedSubID: UUID?, candidate: VoiceprintAutoLearnCandidate?) =
            await Task.detached(priority: .userInitiated) {
                do {
                    return try Self.runOfflineFilter(
                        audioURL: audioURL,
                        anchor: anchor,
                        subEmbeddings: subEmbeddings,
                        subIDs: subIDs,
                        threshold: currentThreshold,
                        evaluateAutoLearn: shouldEvaluateAutoLearn
                    )
                } catch {
                    // Fail-open on unexpected I/O or model error so dictation never permanently breaks.
                    return (.passOriginal(bestScore: nil), nil, nil)
                }
            }.value

        if let matchedID = outcome.matchedSubID {
            touchPrototypeLastUsed(id: matchedID)
        }

        if let candidate = outcome.candidate {
            applyAutoLearnCandidate(candidate)
        }

        switch outcome.result {
        case .passOriginal(let best):
            if let best {
                lastFilterSummary = String(format: "上次检测：通过（相似度 %.2f ≥ %.2f）", best, currentThreshold)
            }
        case .filtered(_, let best, let kept, let dropped):
            lastFilterSummary = String(
                format: "上次检测：已混合过滤（最高 %.2f，保留 %d 秒 / 静音旁人 %d 秒）",
                best, kept, dropped
            )
        case .rejected(let best):
            lastFilterSummary = String(format: "上次检测：已拦截非本人声音（最高 %.2f < %.2f）", best, currentThreshold)
        }

        return outcome.result
    }

    private func canAutoLearnNow() -> Bool {
        guard let last = lastAutoLearnAt else { return true }
        return Date().timeIntervalSince(last) >= Self.autoLearnCooldownSeconds
    }

    private func touchPrototypeLastUsed(id: UUID) {
        guard var current = profile, var list = current.subPrototypes,
            let idx = list.firstIndex(where: { $0.id == id })
        else { return }
        list[idx].lastUsedAt = Date()
        current.subPrototypes = list
        profile = current
    }

    private func applyAutoLearnCandidate(_ candidate: VoiceprintAutoLearnCandidate) {
        guard isAutoLearnEnabled, canAutoLearnNow(), var current = profile else { return }

        // Final verification of anchor & novelty bounds (Guardrail 5)
        guard candidate.anchorSimilarity >= Self.autoLearnMinAnchorSim,
            candidate.anchorSimilarity <= Self.autoLearnMaxAnchorSim,
            candidate.maxExistingSimilarity <= Self.autoLearnMaxExistingSim
        else {
            return
        }

        let now = Date()
        let newProto = VoiceprintPrototype(
            id: UUID(),
            createdAt: now,
            lastUsedAt: now,
            source: "auto",
            anchorSimilarity: candidate.anchorSimilarity,
            embedding: candidate.embedding
        )
        Self.appendPrototype(newProto, into: &current)
        do {
            try Self.saveProfile(current)
            profile = current
            lastAutoLearnAt = now
            lastLearnSummary = String(
                format: "自动学习：已新增子模板（锚点相似度 %.2f · %d 秒清晰语音 · 当前 %d/%d）",
                candidate.anchorSimilarity,
                candidate.voicedBlockCount,
                current.prototypes.count,
                Self.maxSubPrototypes
            )
            logger.notice(
                "Auto-learned voiceprint prototype anchorSim=\(candidate.anchorSimilarity, format: .fixed(precision: 3), privacy: .public) count=\(current.prototypes.count, privacy: .public)"
            )
        } catch {
            logger.error("Failed to save auto-learned voiceprint prototype: \(error.localizedDescription, privacy: .public)")
        }
    }

    private nonisolated static func bestSimilarity(
        for emb: [Float],
        anchor: [Float],
        subEmbeddings: [[Float]],
        subIDs: [UUID]
    ) -> (bestScore: Float, anchorScore: Float, matchedSubID: UUID?) {
        let anchorScore = VoiceprintSpeakerModel.cosine(emb, anchor)
        var best = anchorScore
        var matchedSubID: UUID? = nil
        for (idx, sub) in subEmbeddings.enumerated() {
            let s = VoiceprintSpeakerModel.cosine(emb, sub)
            if s > best {
                best = s
                if idx < subIDs.count {
                    matchedSubID = subIDs[idx]
                }
            }
        }
        return (best, anchorScore, matchedSubID)
    }

    private nonisolated static func runOfflineFilter(
        audioURL: URL,
        anchor: [Float],
        subEmbeddings: [[Float]],
        subIDs: [UUID],
        threshold: Float,
        evaluateAutoLearn: Bool
    ) throws -> (result: VoiceprintFilterResult, matchedSubID: UUID?, candidate: VoiceprintAutoLearnCandidate?) {
        let pcmData = try VoiceprintSpeakerModel.readWavPCM16Data(from: audioURL)
        let floats = VoiceprintSpeakerModel.floats(pcm16: pcmData)
        guard floats.count >= 4_800 else {
            return (.passOriginal(bestScore: nil), nil, nil)
        }

        let blockSamples = 16_000      // 1.0 s
        let contextSamples = 8_000     // 0.5 s
        let minClassifySamples = 4_800 // 0.3 s
        let activeSpeechDBFS: Float = -42.0   // Clear foreground speech
        let classifyFloorDBFS: Float = -52.0  // Quiet phone / distant office chatter must STILL be verified!
        let hysteresisMargin: Float = 0.08

        struct BlockRange {
            let start: Int
            let end: Int
            let rmsDBFS: Float
            let isActiveSpeech: Bool
            let isClassifiable: Bool
            let isShortTail: Bool
        }

        var blocks: [BlockRange] = []
        var offset = 0
        while offset < floats.count {
            let end = min(offset + blockSamples, floats.count)
            let slice = Array(floats[offset..<end])
            let rms = VoiceprintSpeakerModel.rmsDBFS(slice)
            let isShortTail = slice.count < minClassifySamples
            let isActiveSpeech = !isShortTail && rms >= activeSpeechDBFS
            let isClassifiable = !isShortTail && rms >= classifyFloorDBFS
            blocks.append(
                BlockRange(
                    start: offset,
                    end: end,
                    rmsDBFS: rms,
                    isActiveSpeech: isActiveSpeech,
                    isClassifiable: isClassifiable,
                    isShortTail: isShortTail
                )
            )
            offset = end
        }

        let classifiableIndices = blocks.enumerated().compactMap { $0.element.isClassifiable ? $0.offset : nil }
        guard !classifiableIndices.isEmpty else {
            // Pure dead silence (< -52 dBFS): reject so nothing is sent to ASR or AI enhancement.
            return (.rejected(bestScore: 0.0), nil, nil)
        }

        let activeIndices = blocks.enumerated().compactMap { $0.element.isActiveSpeech ? $0.offset : nil }

        // Short foreground utterances (1...3 loud blocks >= -42 dBFS, e.g. "好的，确认发送"):
        // Evaluate only the active foreground span so quiet room noise tails never dilute short commands.
        if !activeIndices.isEmpty && activeIndices.count <= 3 {
            let firstStart = blocks[activeIndices.first!].start
            let lastEnd = blocks[activeIndices.last!].end
            let activeSlice = Array(floats[firstStart..<lastEnd])
            let emb = try VoiceprintSpeakerModel.embed(activeSlice)
            let match = bestSimilarity(for: emb, anchor: anchor, subEmbeddings: subEmbeddings, subIDs: subIDs)
            if match.bestScore >= threshold {
                var candidate: VoiceprintAutoLearnCandidate? = nil
                if evaluateAutoLearn, activeIndices.count >= autoLearnMinVoicedBlocks {
                    let meanRMS = activeIndices.reduce(Float(0)) { $0 + blocks[$1].rmsDBFS } / Float(activeIndices.count)
                    if meanRMS >= autoLearnMinRMSDBFS,
                        match.anchorScore >= autoLearnMinAnchorSim,
                        match.anchorScore <= autoLearnMaxAnchorSim,
                        match.bestScore <= autoLearnMaxExistingSim
                    {
                        candidate = VoiceprintAutoLearnCandidate(
                            embedding: emb,
                            anchorSimilarity: match.anchorScore,
                            maxExistingSimilarity: match.bestScore,
                            minBlockScore: match.bestScore,
                            meanVoicedDBFS: meanRMS,
                            voicedBlockCount: activeIndices.count
                        )
                    }
                }
                // Check if any non-active faint blocks (-52...-42 dBFS) exist outside the active span;
                // silence them if they don't match the owner so distant background chatter cannot leak.
                let outsideFaintIndices = classifiableIndices.filter { $0 < activeIndices.first! || $0 > activeIndices.last! }
                var droppedOutside: [Int] = []
                for idx in outsideFaintIndices {
                    let slice = Array(floats[blocks[idx].start..<blocks[idx].end])
                    let fEmb = try VoiceprintSpeakerModel.embed(slice)
                    let fMatch = bestSimilarity(for: fEmb, anchor: anchor, subEmbeddings: subEmbeddings, subIDs: subIDs)
                    if fMatch.bestScore < threshold {
                        droppedOutside.append(idx)
                    }
                }
                if droppedOutside.isEmpty {
                    return (.passOriginal(bestScore: match.bestScore), match.matchedSubID, candidate)
                }
                var int16 = VoiceprintSpeakerModel.int16Samples(pcm16: pcmData)
                for idx in droppedOutside {
                    let safeEnd = min(blocks[idx].end, int16.count)
                    for i in blocks[idx].start..<safeEnd { int16[i] = 0 }
                }
                let filteredURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("voiceprint_gated_\(UUID().uuidString).wav")
                try VoiceprintSpeakerModel.writeWavPCM16(int16, to: filteredURL)
                return (
                    .filtered(url: filteredURL, bestScore: match.bestScore, keptBlocks: activeIndices.count, droppedBlocks: droppedOutside.count),
                    match.matchedSubID,
                    nil
                )
            } else {
                return (.rejected(bestScore: match.bestScore), nil, nil)
            }
        }

        // Long recordings (> 3 active blocks) OR faint-only recordings (only -52...-42 dBFS blocks,
        // such as quiet phone playback or distant office voices): verify EVERY classifiable block!
        var blockScores = [Float?](repeating: nil, count: blocks.count)
        var keepBlock = [Bool](repeating: false, count: blocks.count)
        var prevTail: [Float] = []
        var lastKept = false
        var lastVoicedKept = false
        var bestScore: Float = -1.0
        var bestMatchedSubID: UUID? = nil

        for (idx, blk) in blocks.enumerated() {
            let slice = Array(floats[blk.start..<blk.end])
            let keep: Bool
            if blk.isShortTail {
                keep = lastKept
            } else if !blk.isClassifiable {
                // Silence dead floor (< -52 dBFS)
                keep = false
                lastKept = false
                lastVoicedKept = false
            } else {
                let ctx = prevTail + slice
                let emb = try VoiceprintSpeakerModel.embed(ctx)
                let match = bestSimilarity(for: emb, anchor: anchor, subEmbeddings: subEmbeddings, subIDs: subIDs)
                blockScores[idx] = match.bestScore
                if match.bestScore > bestScore {
                    bestScore = match.bestScore
                    bestMatchedSubID = match.matchedSubID
                }
                let cutoff = lastVoicedKept ? (threshold - hysteresisMargin) : threshold
                keep = match.bestScore >= cutoff
                lastVoicedKept = keep
                lastKept = keep
            }
            keepBlock[idx] = keep

            if slice.count >= contextSamples {
                prevTail = Array(slice.suffix(contextSamples))
            } else {
                prevTail = Array((prevTail + slice).suffix(contextSamples))
            }
        }

        // Backward lookahead: rescue a borderline sentence-start block (>= threshold - margin)
        // when the immediately following classifiable block strongly matches the enrolled speaker.
        if blocks.count >= 2 {
            for idx in stride(from: blocks.count - 2, through: 0, by: -1) {
                if !keepBlock[idx],
                    blocks[idx].isClassifiable,
                    let score = blockScores[idx],
                    score >= threshold - hysteresisMargin,
                    blocks[idx + 1].isClassifiable,
                    keepBlock[idx + 1]
                {
                    keepBlock[idx] = true
                }
            }
        }

        var keptVoiced = 0
        var droppedVoiced = 0
        var minActiveScore: Float = 1.0
        var sumActiveRMS: Float = 0
        for (idx, blk) in blocks.enumerated() where blk.isClassifiable {
            if keepBlock[idx] { keptVoiced += 1 } else { droppedVoiced += 1 }
            if blk.isActiveSpeech {
                if let s = blockScores[idx], s < minActiveScore { minActiveScore = s }
                sumActiveRMS += blk.rmsDBFS
            }
        }

        if keptVoiced == 0 {
            return (.rejected(bestScore: max(bestScore, 0.0)), nil, nil)
        }

        if droppedVoiced == 0 {
            // Evaluate 6 office anti-pollution guardrails for continuous learning ONLY on 100% clean clips!
            var candidate: VoiceprintAutoLearnCandidate? = nil
            if evaluateAutoLearn,
                !activeIndices.isEmpty,
                activeIndices.count >= autoLearnMinVoicedBlocks
            {
                let meanRMS = sumActiveRMS / Float(activeIndices.count)
                if meanRMS >= autoLearnMinRMSDBFS,
                    minActiveScore >= autoLearnMinBlockScore
                {
                    let firstStart = blocks[activeIndices.first!].start
                    let lastEnd = blocks[activeIndices.last!].end
                    let cleanSpan = Array(floats[firstStart..<lastEnd])
                    let spanEmb = try VoiceprintSpeakerModel.embed(cleanSpan)
                    let spanMatch = bestSimilarity(for: spanEmb, anchor: anchor, subEmbeddings: subEmbeddings, subIDs: subIDs)
                    if spanMatch.anchorScore >= autoLearnMinAnchorSim,
                        spanMatch.anchorScore <= autoLearnMaxAnchorSim,
                        spanMatch.bestScore <= autoLearnMaxExistingSim
                    {
                        candidate = VoiceprintAutoLearnCandidate(
                            embedding: spanEmb,
                            anchorSimilarity: spanMatch.anchorScore,
                            maxExistingSimilarity: spanMatch.bestScore,
                            minBlockScore: minActiveScore,
                            meanVoicedDBFS: meanRMS,
                            voicedBlockCount: activeIndices.count
                        )
                    }
                }
            }
            return (.passOriginal(bestScore: bestScore), bestMatchedSubID, candidate)
        }

        // Mixed recording (or quiet non-owner tail): silence only non-kept blocks.
        var int16 = VoiceprintSpeakerModel.int16Samples(pcm16: pcmData)
        for (idx, blk) in blocks.enumerated() where !keepBlock[idx] {
            let safeEnd = min(blk.end, int16.count)
            for i in blk.start..<safeEnd {
                int16[i] = 0
            }
        }

        let filteredURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceprint_gated_\(UUID().uuidString).wav")
        try VoiceprintSpeakerModel.writeWavPCM16(int16, to: filteredURL)
        return (
            .filtered(url: filteredURL, bestScore: bestScore, keptBlocks: keptVoiced, droppedBlocks: droppedVoiced),
            bestMatchedSubID,
            nil
        )
    }
}
