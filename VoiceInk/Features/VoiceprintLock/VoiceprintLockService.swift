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
    let voicedSeconds: Double
}

// MARK: - Filter Result

enum VoiceprintFilterResult: Sendable {
    /// Audio passed without modification (or plugin is inactive).
    case passOriginal(bestScore: Float?)
    /// Mixed audio: non-owner regions were attenuated via 50 ms energy-valley gating or MossFormer2 separation.
    case filtered(url: URL, bestScore: Float, keptSeconds: Double, droppedSeconds: Double)
    /// Audio did not match enrolled speaker; caller should skip transcription & delivery.
    case rejected(bestScore: Float)
}

// MARK: - Streaming Audio Gate (Used ONLY when plugin is ON during streaming sessions)

final class VoiceprintStreamingGate: @unchecked Sendable {
    private static let blockSamples = 8_000         // 0.5 s at 16 kHz (fine-grained streaming step)
    private static let blockBytes = blockSamples * 2
    private static let contextSamples = 16_000      // 1.0 s previous context -> 1.5 s total window
    private static let minClassifySamples = 3_200   // 0.2 s
    private static let silenceDBFS: Float = -52.0
    private static let hysteresisMargin: Float = 0.06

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
        let validRefs = references.filter { $0.count == VoiceprintSpeakerModel.embeddingDimension }
        guard VoiceprintSpeakerModel.isDownloaded, !validRefs.isEmpty else { return nil }
        do {
            try VoiceprintSpeakerModel.load()
        } catch {
            logger.error("Failed to load CAM++ v2 speaker model for streaming gate: \(error.localizedDescription, privacy: .public)")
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

/// Optional, user-toggleable Voiceprint Lock plugin powered by 3D-Speaker CAM++ v2 CoreML
/// with fine-grained 0.5 s centered sliding-window DSP gating and office-safe multi-prototype learning.
///
/// Design guarantees:
/// - **Default OFF**: never alters recording or transcription unless explicitly enabled by the user.
/// - **Lossless Passthrough for Pure Owner Speech**: untouched original WAV when no real non-owner speech exists.
/// - **Smooth DSP Cuts**: 0.5 s centered window + 50 ms energy-valley adaptive padding + 20 ms cosine fade.
/// - **Auto-Learn Default OFF**: protected by 6 anti-pollution guardrails and immutable anchor lock.
/// - **Zero idle memory**: CoreML models are unloaded immediately when disabled.
@MainActor
final class VoiceprintLockService: ObservableObject {
    static let shared = VoiceprintLockService()

    enum EnrollmentKind {
        case initial       // up to 60 s — replaces immutable anchor & clears sub-prototypes
        case appendSample  // up to 45 s — appends a clean sub-prototype (e.g. new mic / whisper)
    }

    /// 3-way user-selectable mode for the on-device Metal GPU (MLX FP16) MossFormer2_SS_16K speech separator.
    enum SeparationMode: String, CaseIterable, Identifiable {
        case autoRescue = "autoRescue"
        case alwaysOn = "alwaysOn"
        case off = "off"

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .autoRescue:
                return "智能混音挽救（默认推荐：安静 0 延迟，混音时自动抠图）"
            case .alwaysOn:
                return "始终开启（M1 Pro / M4 / M5 等高配推荐，强抗外放）"
            case .off:
                return "关闭（仅 CAM++ 声纹切分，Intel / 极致省电）"
            }
        }

        var shortDescription: String {
            switch self {
            case .autoRescue:
                return "【默认推荐】全机型通吃：平时安静说话直接跳过（0 毫秒延迟）；一旦检测到外放/旁人混音（≥1 秒）或声纹模糊，自动唤醒阿里 MossFormer2（Metal GPU FP16）把你的干净人声单独抠出再转文字。"
            case .alwaysOn:
                return "每次录音都先用阿里 MossFormer2（Metal GPU FP16）分离出你的独立干净音轨再识别，抗视频/手机/同事同秒重叠最稳（M4/M5 Pro 短句约 1.2 秒，M1 基础版约 3~4 秒，性能较弱建议选智能模式）。"
            case .off:
                return "不使用 MossFormer2；仅用 CAM++ v2 声纹锁按时间切分，零额外 GPU 占用。"
            }
        }
    }

    private enum Keys {
        static let isEnabled = "VoiceprintLock.isEnabled"
        static let isAutoLearnEnabled = "VoiceprintLock.isAutoLearnEnabled"
        static let threshold = "VoiceprintLock.threshold.camppV2"
        static let notifyWhenBlocked = "VoiceprintLock.notifyWhenBlocked"
        static let separationMode = "VoiceprintLock.separationMode"
    }

    /// Optimal threshold for CAM++ v2 CoreML (19-clip benchmark: own >= 0.43/0.59, other <= 0.35/0.26).
    static let defaultThreshold: Float = 0.38
    static let initialEnrollmentDuration: TimeInterval = 60.0
    static let initialMinEarlyStopDuration: TimeInterval = 6.0
    static let appendEnrollmentDuration: TimeInterval = 45.0
    static let appendMinEarlyStopDuration: TimeInterval = 4.0

    // Multi-prototype & 6 office anti-pollution guardrail constants (tuned for CAM++ v2)
    static let maxSubPrototypes = 6
    static let autoLearnMinVoicedSeconds: Double = 3.0  // Guardrail 2: >= 3.0 s voiced speech
    static let autoLearnMinRMSDBFS: Float = -32.0       // Guardrail 3: clear close-mic loudness
    static let autoLearnMinBlockScore: Float = 0.52     // Guardrail 4: EVERY 0.5 s active block >= 0.52
    static let autoLearnMinAnchorSim: Float = 0.58      // Guardrail 5a: hard anchor floor (prevents drift)
    static let autoLearnMaxAnchorSim: Float = 0.86      // Guardrail 5b: skip redundant near-identical clones
    static let autoLearnMaxExistingSim: Float = 0.88    // Guardrail 5c: skip if already covered by a sub-prototype
    static let autoLearnCooldownSeconds: TimeInterval = 30.0
    static let manualAppendMinAnchorSim: Float = 0.45   // Allows switching mics/headsets while blocking wrong speaker

    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "VoiceprintLockService")

    /// Master plugin switch. Defaults to `false` (disabled).
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Keys.isEnabled)
            if !isEnabled {
                VoiceprintSpeakerModel.unload()
                VoiceprintMossFormer2Model.unload()
            } else if isActive {
                warmUpModelInBackground()
            }
        }
    }

    /// 3-way MossFormer2 Metal GPU speech separation mode. Defaults to `.off`.
    @Published var separationMode: SeparationMode {
        didSet {
            UserDefaults.standard.set(separationMode.rawValue, forKey: Keys.separationMode)
            if separationMode == .off {
                VoiceprintMossFormer2Model.unload()
            } else if separationMode == .alwaysOn && isActive && isSeparationModelDownloaded {
                warmUpSeparationModelInBackground()
            }
        }
    }

    /// Office-safe continuous learning switch. Defaults to `false` (disabled).
    @Published var isAutoLearnEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isAutoLearnEnabled, forKey: Keys.isAutoLearnEnabled)
        }
    }

    /// Cosine similarity threshold (0.20 ... 0.65). Default 0.38 tuned for CAM++ v2 CoreML.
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
    @Published private(set) var isSeparationModelDownloaded: Bool = false
    @Published private(set) var separationModelSizeBytes: Int64 = 0
    @Published private(set) var isDownloadingSeparationModel: Bool = false
    @Published private(set) var separationDownloadProgress: Double = 0
    @Published private(set) var separationDownloadStatus: String = ""
    @Published private(set) var profile: VoiceprintProfile?
    @Published private(set) var needsReEnrollmentForModelUpgrade: Bool = false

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

    /// True ONLY when the user explicitly turned the plugin ON, enrolled a compatible voiceprint, and model is ready.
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
        let savedSepMode: SeparationMode
        if let rawSep = defaults.string(forKey: Keys.separationMode),
            let parsedSep = SeparationMode(rawValue: rawSep)
        {
            savedSepMode = parsedSep
        } else {
            // Default to `.autoRescue` (0 ms on clean speech, auto-triggers MossFormer2 on mixed audio).
            savedSepMode = VoiceprintMossFormer2Model.isDownloaded ? .autoRescue : .off
        }

        self.isEnabled = savedEnabled
        self.isAutoLearnEnabled = savedAutoLearn
        self.threshold = min(max(savedThreshold, 0.20), 0.65)
        self.notifyWhenBlocked = savedNotify
        self.separationMode = savedSepMode

        refreshState()

        // Safety: never keep switch ON if compatible voiceprint or model is missing.
        if isEnabled && (!hasVoiceprint || !isModelDownloaded) {
            isEnabled = false
        } else if isActive {
            warmUpModelInBackground()
            // Do NOT eagerly preload MossFormer2 in `.autoRescue` mode; load lazily on first separation.
            if separationMode == .alwaysOn && isSeparationModelDownloaded {
                warmUpSeparationModelInBackground()
            }
        }
    }

    func refreshState() {
        isModelDownloaded = VoiceprintSpeakerModel.isDownloaded
        modelSizeBytes = VoiceprintSpeakerModel.diskSizeBytes
        isSeparationModelDownloaded = VoiceprintMossFormer2Model.isDownloaded
        separationModelSizeBytes = VoiceprintMossFormer2Model.diskSizeBytes
        let loaded = Self.loadStoredProfileStatus()
        profile = loaded.profile
        needsReEnrollmentForModelUpgrade = loaded.isLegacyIncompatible
    }

    func warmUpModelInBackground() {
        guard isActive else { return }
        Task.detached(priority: .utility) {
            try? VoiceprintSpeakerModel.load()
        }
    }

    func warmUpSeparationModelInBackground() {
        guard isActive, separationMode == .alwaysOn, isSeparationModelDownloaded else { return }
        Task.detached(priority: .utility) {
            try? VoiceprintMossFormer2Model.load()
        }
    }

    func downloadSeparationModel() {
        guard !isDownloadingSeparationModel else { return }
        isDownloadingSeparationModel = true
        separationDownloadProgress = 0
        separationDownloadStatus = "准备下载 MossFormer2…"
        errorMessage = nil

        Task {
            defer {
                isDownloadingSeparationModel = false
                refreshState()
            }
            do {
                try await VoiceprintMossFormer2Model.downloadAndConvert { [weak self] prog, msg in
                    Task { @MainActor in
                        self?.separationDownloadProgress = prog
                        self?.separationDownloadStatus = msg
                    }
                }
                refreshState()
                if separationMode == .off {
                    separationMode = .autoRescue
                }
                warmUpSeparationModelInBackground()
                statusMessage = "MossFormer2（Metal GPU FP16 · 112 MB）已就绪，已自动设为「智能混音挽救」！"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func deleteSeparationModel() {
        guard !isDownloadingSeparationModel else { return }
        VoiceprintMossFormer2Model.deleteLocalModel()
        separationMode = .off
        refreshState()
        statusMessage = "已清理本地 MossFormer2 模型缓存。"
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
                    needsReEnrollmentForModelUpgrade = false
                    lastLearnSummary = nil
                    refreshState()
                    statusMessage = String(
                        format: "CAM++ v2 主声纹注册成功（%.1f 秒，%d 个语音窗口）。你可以随时开关上方插件。",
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
        needsReEnrollmentForModelUpgrade = false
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
                if VoiceprintSpeakerModel.rmsDBFS(window) >= -42.0 {
                    embeddings.append(try VoiceprintSpeakerModel.embed(window))
                }
                start += hopSize
            }

            if embeddings.isEmpty, samples.count >= 16_000, VoiceprintSpeakerModel.rmsDBFS(samples) >= -45.0 {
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
            version: 3,
            model: VoiceprintSpeakerModel.modelID,
            createdAt: Date(),
            durationSeconds: extracted.durationSeconds,
            windowCount: extracted.windowCount,
            embedding: extracted.embedding,
            subPrototypes: []
        )
        try saveProfile(profile)
        return profile
    }

    private static func loadStoredProfileStatus() -> (profile: VoiceprintProfile?, isLegacyIncompatible: Bool) {
        guard let data = try? Data(contentsOf: voiceprintURL) else { return (nil, false) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let rec = try? decoder.decode(VoiceprintProfile.self, from: data),
            !rec.embedding.isEmpty
        else {
            return (nil, false)
        }
        // Require exact CAM++ v2 192-dim model compatibility; prompt clean re-enrollment if upgrading from WeSpeaker.
        guard rec.model == VoiceprintSpeakerModel.modelID,
            rec.embedding.count == VoiceprintSpeakerModel.embeddingDimension
        else {
            return (nil, true)
        }
        return (rec, false)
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
                format: "上次流式检测：已通过（最高分 %.2f，保留 %.1f 秒 / 过滤 %.1f 秒）",
                best, Double(keptVoiced) * 0.5, Double(droppedVoiced) * 0.5
            )
        }
    }

    // MARK: - Fine-Grained Offline WAV Pre-Filter (0.5 s Centered Window + 50 ms Boundary Tightening + Optional MossFormer2)

    /// Filters a recorded 16kHz mono WAV file before sending it to offline ASR.
    /// Immediately returns `.passOriginal` with zero work when the plugin is OFF.
    func filterAudioFile(_ audioURL: URL) async -> VoiceprintFilterResult {
        guard isActive, let currentProfile = profile else {
            return .passOriginal(bestScore: nil)
        }
        let currentThreshold = threshold
        let shouldEvaluateAutoLearn = isAutoLearnEnabled && canAutoLearnNow()
        let activeSeparationMode: SeparationMode =
            (separationMode != .off && isSeparationModelDownloaded) ? separationMode : .off
        let anchor = currentProfile.embedding
        let subEmbeddings = currentProfile.prototypes.map(\.embedding)
        let subIDs = currentProfile.prototypes.map(\.id)

        let outcome: (
            result: VoiceprintFilterResult,
            matchedSubID: UUID?,
            candidate: VoiceprintAutoLearnCandidate?,
            separationNote: String?
        ) = await Task.detached(priority: .userInitiated) {
            do {
                return try Self.runOfflineFilter(
                    audioURL: audioURL,
                    anchor: anchor,
                    subEmbeddings: subEmbeddings,
                    subIDs: subIDs,
                    threshold: currentThreshold,
                    evaluateAutoLearn: shouldEvaluateAutoLearn,
                    separationMode: activeSeparationMode
                )
            } catch {
                return (.passOriginal(bestScore: nil), nil, nil, nil)
            }
        }.value

        if let matchedID = outcome.matchedSubID {
            touchPrototypeLastUsed(id: matchedID)
        }

        if let candidate = outcome.candidate {
            applyAutoLearnCandidate(candidate)
        }

        if let note = outcome.separationNote {
            lastFilterSummary = note
        } else {
            switch outcome.result {
            case .passOriginal(let best):
                if let best {
                    lastFilterSummary = String(format: "上次检测：原样透传（CAM++ 相似度 %.2f ≥ %.2f）", best, currentThreshold)
                }
            case .filtered(_, let best, let keptSec, let droppedSec):
                lastFilterSummary = String(
                    format: "上次检测：精细混音过滤（最高 %.2f，保留 %.1f 秒 / 柔化静音旁人 %.1f 秒）",
                    best, keptSec, droppedSec
                )
            case .rejected(let best):
                lastFilterSummary = String(format: "上次检测：已拦截非本人声音（最高 %.2f < %.2f）", best, currentThreshold)
            }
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
                format: "自动学习：已新增子模板（锚点相似度 %.2f · %.1f 秒清晰语音 · 当前 %d/%d）",
                candidate.anchorSimilarity,
                candidate.voicedSeconds,
                current.prototypes.count,
                Self.maxSubPrototypes
            )
            logger.notice(
                "Auto-learned CAM++ voiceprint prototype anchorSim=\(candidate.anchorSimilarity, format: .fixed(precision: 3), privacy: .public) count=\(current.prototypes.count, privacy: .public)"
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

    /// Writes a smoothly gated WAV using adaptive 50 ms energy-valley boundary tightening
    /// (30 ms – 150 ms soft padding) + 20 ms raised-cosine fade so adjacent non-owner syllables
    /// at sandwich seams are trimmed without clipping the owner's consonants.
    private nonisolated static func writeSmoothlyGatedWav(
        pcmData: Data,
        keptRanges: [Range<Int>]
    ) throws -> URL {
        var int16 = VoiceprintSpeakerModel.int16Samples(pcm16: pcmData)
        let total = int16.count
        guard total > 0 else {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("voiceprint_gated_\(UUID().uuidString).wav")
            try VoiceprintSpeakerModel.writeWavPCM16([], to: url)
            return url
        }

        let minPadSamples = 480     // 30 ms minimum consonant protection
        let subFrameSamples = 800   // 50 ms fine-grained boundary scan step (3 steps = 150 ms max)
        let maxSteps = 3
        let fadeSamples = 320       // 20 ms raised-cosine fade-in / fade-out (eliminates digital clicks)

        func subFrameRMSDBFS(_ start: Int, _ end: Int) -> Float {
            let s = max(0, start)
            let e = min(total, end)
            guard e > s else { return -120.0 }
            var sumSq: Double = 0
            for i in s..<e {
                let v = Double(int16[i]) / 32768.0
                sumSq += v * v
            }
            let rms = sqrt(sumSq / Double(e - s))
            return rms > 1e-6 ? Float(20.0 * log10(rms)) : -120.0
        }

        // 1. Merge directly touching/overlapping kept blocks into contiguous owner speech spans first.
        var rawSorted = keptRanges.map { (start: $0.lowerBound, end: $0.upperBound) }
        rawSorted.sort { $0.start < $1.start }
        var contiguous: [(start: Int, end: Int)] = []
        for seg in rawSorted {
            if let last = contiguous.last, seg.start <= last.end {
                contiguous[contiguous.count - 1].end = max(last.end, seg.end)
            } else {
                contiguous.append(seg)
            }
        }

        // 2. For each contiguous owner span, scan outward up to 150 ms in 50 ms steps and stop
        //    at an energy valley / rising non-owner edge (+4.5 dB jump) to avoid pulling in bleed.
        var expanded: [(start: Int, end: Int)] = []
        for seg in contiguous {
            // Left boundary scan (moving leftward away from seg.start)
            var leftPad = minPadSamples
            if seg.start > 0 {
                let edgeDB = subFrameRMSDBFS(seg.start, min(seg.end, seg.start + subFrameSamples))
                var prevDB = edgeDB
                var bestPad = minPadSamples
                var lowestDB: Float = Float.greatestFiniteMagnitude
                for step in 1...maxSteps {
                    let subEnd = seg.start - (step - 1) * subFrameSamples
                    let subStart = max(0, seg.start - step * subFrameSamples)
                    guard subEnd > subStart else { break }
                    let db = subFrameRMSDBFS(subStart, subEnd)
                    // If energy suddenly jumps upward (> +4.5 dB) moving away from owner speech,
                    // an adjacent non-owner voice is active right outside our boundary -> stop!
                    if step >= 2 && db > prevDB + 4.5 && db > -44.0 {
                        break
                    }
                    if db < lowestDB {
                        lowestDB = db
                        bestPad = seg.start - subStart
                    } else if db <= -48.0 {
                        bestPad = seg.start - subStart
                    }
                    prevDB = db
                }
                leftPad = max(minPadSamples, bestPad)
            }

            // Right boundary scan (moving rightward away from seg.end)
            var rightPad = minPadSamples
            if seg.end < total {
                let edgeDB = subFrameRMSDBFS(max(seg.start, seg.end - subFrameSamples), seg.end)
                var prevDB = edgeDB
                var bestPad = minPadSamples
                var lowestDB: Float = Float.greatestFiniteMagnitude
                for step in 1...maxSteps {
                    let subStart = seg.end + (step - 1) * subFrameSamples
                    let subEnd = min(total, seg.end + step * subFrameSamples)
                    guard subEnd > subStart else { break }
                    let db = subFrameRMSDBFS(subStart, subEnd)
                    if step >= 2 && db > prevDB + 4.5 && db > -44.0 {
                        break
                    }
                    if db < lowestDB {
                        lowestDB = db
                        bestPad = subEnd - seg.end
                    } else if db <= -48.0 {
                        bestPad = subEnd - seg.end
                    }
                    prevDB = db
                }
                rightPad = max(minPadSamples, bestPad)
            }

            expanded.append((max(0, seg.start - leftPad), min(total, seg.end + rightPad)))
        }

        // 3. Merge padded segments that now overlap.
        var merged: [(start: Int, end: Int)] = []
        for seg in expanded {
            if let last = merged.last, seg.start <= last.end {
                merged[merged.count - 1].end = max(last.end, seg.end)
            } else {
                merged.append(seg)
            }
        }

        // Build smooth gain envelope [0.0 ... 1.0].
        var mask = [Float](repeating: 0.0, count: total)
        for seg in merged {
            let segLen = seg.end - seg.start
            guard segLen > 0 else { continue }
            for i in seg.start..<seg.end { mask[i] = 1.0 }

            // Raised-cosine fade-in if segment doesn't touch start of file.
            if seg.start > 0 {
                let fIn = min(fadeSamples, segLen / 2)
                if fIn > 0 {
                    for k in 0..<fIn {
                        let phase = Float(k) / Float(fIn)
                        mask[seg.start + k] = 0.5 * (1.0 - cosf(.pi * phase))
                    }
                }
            }
            // Raised-cosine fade-out if segment doesn't touch end of file.
            if seg.end < total {
                let fOut = min(fadeSamples, segLen / 2)
                if fOut > 0 {
                    for k in 0..<fOut {
                        let phase = Float(k) / Float(fOut)
                        mask[seg.end - 1 - k] = 0.5 * (1.0 - cosf(.pi * phase))
                    }
                }
            }
        }

        for i in 0..<total {
            let g = mask[i]
            if g <= 0 {
                int16[i] = 0
            } else if g < 1 {
                int16[i] = Int16(clamping: Int((Float(int16[i]) * g).rounded()))
            }
        }

        let filteredURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceprint_gated_\(UUID().uuidString).wav")
        try VoiceprintSpeakerModel.writeWavPCM16(int16, to: filteredURL)
        return filteredURL
    }

    private nonisolated static func writePeakSafeWav(_ samples: [Float]) throws -> URL {
        var maxAbs: Float = 0
        for s in samples {
            if s.isFinite {
                let a = abs(s)
                if a > maxAbs { maxAbs = a }
            }
        }
        let scale: Float = maxAbs > 0.95 ? (0.95 / maxAbs) : 1.0
        var pcm16 = [Int16](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let v = samples[i].isFinite ? (samples[i] * scale) : 0
            let clamped = min(max(v, -0.999), 0.999)
            pcm16[i] = Int16(clamping: Int((clamped * 32767.0).rounded()))
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceprint_sep_\(UUID().uuidString).wav")
        try VoiceprintSpeakerModel.writeWavPCM16(pcm16, to: url)
        return url
    }

    private nonisolated static func runMossFormer2Separation(
        floats: [Float],
        anchor: [Float],
        subEmbeddings: [[Float]],
        subIDs: [UUID],
        threshold: Float,
        rawScoreForNote: Float?,
        modeLabel: String
    ) throws -> (
        result: VoiceprintFilterResult,
        matchedSubID: UUID?,
        candidate: VoiceprintAutoLearnCandidate?,
        separationNote: String?
    ) {
        let (stem0, stem1, elapsedMs) = try VoiceprintMossFormer2Model.separate(samples16k: floats)
        // Safety guard: reject non-finite numerical output so we fall back cleanly instead of blocking owner speech.
        guard !stem0.contains(where: { !$0.isFinite }), !stem1.contains(where: { !$0.isFinite }) else {
            throw NSError(
                domain: "VoiceprintMossFormer2",
                code: 30,
                userInfo: [NSLocalizedDescriptionKey: "Non-finite output from MossFormer2"]
            )
        }
        let emb0 = try VoiceprintSpeakerModel.embed(stem0)
        let emb1 = try VoiceprintSpeakerModel.embed(stem1)
        let match0 = bestSimilarity(for: emb0, anchor: anchor, subEmbeddings: subEmbeddings, subIDs: subIDs)
        let match1 = bestSimilarity(for: emb1, anchor: anchor, subEmbeddings: subEmbeddings, subIDs: subIDs)

        let pick0 = match0.bestScore >= match1.bestScore
        let pickedStem = pick0 ? stem0 : stem1
        let pickedMatch = pick0 ? match0 : match1
        let otherScore = pick0 ? match1.bestScore : match0.bestScore

        // Anti-regression guard: if raw audio already clearly passed (>= threshold + 0.15)
        // yet separation mysteriously dropped below threshold, fall back to standard CAM++ gating.
        if let raw = rawScoreForNote, raw >= threshold + 0.15, pickedMatch.bestScore < threshold {
            throw NSError(
                domain: "VoiceprintMossFormer2",
                code: 31,
                userInfo: [NSLocalizedDescriptionKey: "MossFormer2 score regressed below threshold; falling back"]
            )
        }

        guard pickedMatch.bestScore >= threshold else {
            let note = String(
                format: "上次检测：AI 分离后拦截非本人声音（MossFormer2 %.0f ms · 双轨最高 %.2f < %.2f）",
                elapsedMs, pickedMatch.bestScore, threshold
            )
            return (.rejected(bestScore: max(pickedMatch.bestScore, 0.0)), nil, nil, note)
        }

        let outURL = try writePeakSafeWav(pickedStem)
        let durSec = Double(floats.count) / Double(VoiceprintSpeakerModel.sampleRate)
        let note: String
        if let raw = rawScoreForNote {
            note = String(
                format: "上次检测：%@（MossFormer2 %.0f ms · 声纹 %.2f → %.2f，背景轨 %.2f）",
                modeLabel, elapsedMs, raw, pickedMatch.bestScore, otherScore
            )
        } else {
            note = String(
                format: "上次检测：%@（MossFormer2 %.0f ms · 本人轨 %.2f / 背景轨 %.2f）",
                modeLabel, elapsedMs, pickedMatch.bestScore, otherScore
            )
        }
        return (
            .filtered(url: outURL, bestScore: pickedMatch.bestScore, keptSeconds: durSec, droppedSeconds: 0),
            pickedMatch.matchedSubID,
            nil,
            note
        )
    }

    private nonisolated static func runOfflineFilter(
        audioURL: URL,
        anchor: [Float],
        subEmbeddings: [[Float]],
        subIDs: [UUID],
        threshold: Float,
        evaluateAutoLearn: Bool,
        separationMode: SeparationMode
    ) throws -> (
        result: VoiceprintFilterResult,
        matchedSubID: UUID?,
        candidate: VoiceprintAutoLearnCandidate?,
        separationNote: String?
    ) {
        let pcmData = try VoiceprintSpeakerModel.readWavPCM16Data(from: audioURL)
        let floats = VoiceprintSpeakerModel.floats(pcm16: pcmData)
        guard floats.count >= 3_200 else {
            return (.passOriginal(bestScore: nil), nil, nil, nil)
        }

        let stepSamples = 8_000          // 0.5 s fine-grained step
        let halfWindowSamples = 12_000   // 1.5 s centered window: [center - 0.75 s, center + 0.75 s]
        let minClassifySamples = 3_200   // 0.2 s
        let activeSpeechDBFS: Float = -42.0   // Clear foreground speech
        let classifyFloorDBFS: Float = -52.0  // Quiet phone / distant office voices must still be verified
        let hysteresisMargin: Float = 0.06
        let autoRescueMinSuspiciousScore: Float = 0.22
        let autoRescueCleanScoreFloor: Float = 0.62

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
            let end = min(offset + stepSamples, floats.count)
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
            // Pure dead silence (< -52 dBFS): reject immediately without wasting GPU compute.
            return (.rejected(bestScore: 0.0), nil, nil, nil)
        }

        // Mode: Always On — separate every non-silent recording with MossFormer2 MLX FP16 first!
        if separationMode == .alwaysOn {
            if let sep = try? runMossFormer2Separation(
                floats: floats,
                anchor: anchor,
                subEmbeddings: subEmbeddings,
                subIDs: subIDs,
                threshold: threshold,
                rawScoreForNote: nil,
                modeLabel: "AI 全程抠人声"
            ) {
                return sep
            }
        }

        let activeIndices = blocks.enumerated().compactMap { $0.element.isActiveSpeech ? $0.offset : nil }

        // Short foreground utterances (<= 6 half-second active blocks = <= 3.0 s, e.g. "好的", "等一下先别发"):
        // Evaluate whole active foreground span natively (no tiling!) so short commands never get clipped.
        if !activeIndices.isEmpty && activeIndices.count <= 6 {
            let firstIdx = activeIndices.first!
            let lastIdx = activeIndices.last!
            let activeSlice = Array(floats[blocks[firstIdx].start..<blocks[lastIdx].end])
            let emb = try VoiceprintSpeakerModel.embed(activeSlice)
            let match = bestSimilarity(for: emb, anchor: anchor, subEmbeddings: subEmbeddings, subIDs: subIDs)

            if match.bestScore >= threshold {
                var candidate: VoiceprintAutoLearnCandidate? = nil
                let activeSec = Double(activeIndices.count) * 0.5
                if evaluateAutoLearn, activeSec >= autoLearnMinVoicedSeconds {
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
                            voicedSeconds: activeSec
                        )
                    }
                }

                // Check for sustained faint non-owner audio (>= 2 consecutive blocks outside your speech)
                // so a single 0.5 s room-noise edge never triggers unnecessary WAV rewriting!
                let outsideFaint = classifiableIndices.filter { $0 < firstIdx || $0 > lastIdx }
                var droppedOutside: [Int] = []
                for idx in outsideFaint {
                    let center = (blocks[idx].start + blocks[idx].end) / 2
                    let wStart = max(0, center - halfWindowSamples)
                    let wEnd = min(floats.count, center + halfWindowSamples)
                    let fEmb = try VoiceprintSpeakerModel.embed(Array(floats[wStart..<wEnd]))
                    let fMatch = bestSimilarity(for: fEmb, anchor: anchor, subEmbeddings: subEmbeddings, subIDs: subIDs)
                    if fMatch.bestScore < threshold {
                        droppedOutside.append(idx)
                    }
                }

                let needsShortRescue =
                    separationMode == .autoRescue
                    && (droppedOutside.count >= 2 || match.bestScore < autoRescueCleanScoreFloor)
                if needsShortRescue,
                    let sep = try? runMossFormer2Separation(
                        floats: floats,
                        anchor: anchor,
                        subEmbeddings: subEmbeddings,
                        subIDs: subIDs,
                        threshold: threshold,
                        rawScoreForNote: match.bestScore,
                        modeLabel: "AI 混音挽救"
                    )
                {
                    return sep
                }

                if droppedOutside.count < 2 {
                    return (.passOriginal(bestScore: match.bestScore), match.matchedSubID, candidate, nil)
                }

                let keptRange = blocks[firstIdx].start..<blocks[lastIdx].end
                let filteredURL = try writeSmoothlyGatedWav(pcmData: pcmData, keptRanges: [keptRange])
                return (
                    .filtered(
                        url: filteredURL,
                        bestScore: match.bestScore,
                        keptSeconds: Double(lastIdx - firstIdx + 1) * 0.5,
                        droppedSeconds: Double(droppedOutside.count) * 0.5
                    ),
                    match.matchedSubID,
                    nil,
                    nil
                )
            } else {
                // Auto Rescue recall: if a loud video/colleague buried the owner's voice into [0.22, threshold),
                // give MossFormer2 one chance to extract the owner cleanly before rejecting!
                if separationMode == .autoRescue,
                    match.bestScore >= autoRescueMinSuspiciousScore,
                    let sep = try? runMossFormer2Separation(
                        floats: floats,
                        anchor: anchor,
                        subEmbeddings: subEmbeddings,
                        subIDs: subIDs,
                        threshold: threshold,
                        rawScoreForNote: match.bestScore,
                        modeLabel: "AI 强混音挽救"
                    )
                {
                    return sep
                }
                return (.rejected(bestScore: match.bestScore), nil, nil, nil)
            }
        }

        // Long recordings (> 3.0 s active speech) OR faint-only recordings (-52 ... -42 dBFS):
        // Score every 0.5 s block using its centered 1.5 s window [center - 0.75 s, center + 0.75 s].
        var blockScores = [Float?](repeating: nil, count: blocks.count)
        var keepBlock = [Bool](repeating: false, count: blocks.count)
        var lastKept = false
        var lastVoicedKept = false
        var bestScore: Float = -1.0
        var bestMatchedSubID: UUID? = nil

        for (idx, blk) in blocks.enumerated() {
            let keep: Bool
            if blk.isShortTail {
                keep = lastKept
            } else if !blk.isClassifiable {
                keep = false
                lastKept = false
                lastVoicedKept = false
            } else {
                let center = (blk.start + blk.end) / 2
                let wStart = max(0, center - halfWindowSamples)
                let wEnd = min(floats.count, center + halfWindowSamples)
                let emb = try VoiceprintSpeakerModel.embed(Array(floats[wStart..<wEnd]))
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
        }

        // Bidirectional lookahead: rescue a borderline 0.5 s block (>= threshold - margin)
        // immediately before a confirmed owner block.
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

        var keptClassifiable = 0
        var droppedClassifiable = 0
        var droppedActiveCount = 0
        var maxConsecutiveDroppedFaint = 0
        var curConsecutiveDroppedFaint = 0
        var minActiveScore: Float = 1.0
        var sumActiveRMS: Float = 0

        for (idx, blk) in blocks.enumerated() {
            if blk.isClassifiable {
                if keepBlock[idx] {
                    keptClassifiable += 1
                    curConsecutiveDroppedFaint = 0
                } else {
                    droppedClassifiable += 1
                    if blk.isActiveSpeech {
                        droppedActiveCount += 1
                        curConsecutiveDroppedFaint = 0
                    } else {
                        curConsecutiveDroppedFaint += 1
                        if curConsecutiveDroppedFaint > maxConsecutiveDroppedFaint {
                            maxConsecutiveDroppedFaint = curConsecutiveDroppedFaint
                        }
                    }
                }
                if blk.isActiveSpeech {
                    if let s = blockScores[idx], s < minActiveScore { minActiveScore = s }
                    sumActiveRMS += blk.rmsDBFS
                }
            } else {
                curConsecutiveDroppedFaint = 0
            }
        }

        if keptClassifiable == 0 {
            // Auto Rescue recall: if raw audio showed borderline owner presence (>= 0.22) buried under loud noise,
            // try MossFormer2 separation before rejecting; pure other speech (< 0.22) still rejects in 0 ms!
            if separationMode == .autoRescue,
                bestScore >= autoRescueMinSuspiciousScore,
                let sep = try? runMossFormer2Separation(
                    floats: floats,
                    anchor: anchor,
                    subEmbeddings: subEmbeddings,
                    subIDs: subIDs,
                    threshold: threshold,
                    rawScoreForNote: bestScore,
                    modeLabel: "AI 强混音挽救"
                )
            {
                return sep
            }
            return (.rejected(bestScore: max(bestScore, 0.0)), nil, nil, nil)
        }

        let hasRealNonOwnerAudio = droppedActiveCount > 0 || maxConsecutiveDroppedFaint >= 2

        // Auto Rescue trigger: require sustained non-owner presence (>= 2 dropped active blocks = >= 1.0 s,
        // or >= 2 consecutive dropped faint blocks) OR low overall/median confidence (ignoring a single
        // 0.5 s breath/filler dip on an otherwise clean monologue!).
        var activeBlockScores: [Float] = []
        activeBlockScores.reserveCapacity(activeIndices.count)
        for idx in activeIndices {
            if let s = blockScores[idx] { activeBlockScores.append(s) }
        }
        activeBlockScores.sort()
        let medianActiveScore: Float = activeBlockScores.isEmpty ? 1.0 : activeBlockScores[activeBlockScores.count / 2]
        let hasSustainedNonOwnerOverlap = droppedActiveCount >= 2 || maxConsecutiveDroppedFaint >= 2
        let isAmbiguousOverlap = !activeBlockScores.isEmpty && (medianActiveScore < 0.52 || bestScore < autoRescueCleanScoreFloor)

        if separationMode == .autoRescue && (hasSustainedNonOwnerOverlap || isAmbiguousOverlap) {
            if let sep = try? runMossFormer2Separation(
                floats: floats,
                anchor: anchor,
                subEmbeddings: subEmbeddings,
                subIDs: subIDs,
                threshold: threshold,
                rawScoreForNote: min(bestScore, medianActiveScore),
                modeLabel: "AI 混音挽救"
            ) {
                return sep
            }
        }

        // Pure-owner lossless passthrough:
        // If ZERO loud non-owner blocks (>= -42 dBFS) were dropped AND there is no sustained quiet
        // background speech (>= 2 consecutive dropped faint blocks), pass the 100% untouched original WAV!
        if !hasRealNonOwnerAudio {
            var candidate: VoiceprintAutoLearnCandidate? = nil
            let activeSec = Double(activeIndices.count) * 0.5
            if evaluateAutoLearn,
                droppedClassifiable == 0,
                !activeIndices.isEmpty,
                activeSec >= autoLearnMinVoicedSeconds
            {
                let meanRMS = sumActiveRMS / Float(activeIndices.count)
                if meanRMS >= autoLearnMinRMSDBFS,
                    minActiveScore >= autoLearnMinBlockScore
                {
                    let cleanSpan = Array(floats[blocks[activeIndices.first!].start..<blocks[activeIndices.last!].end])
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
                            voicedSeconds: activeSec
                        )
                    }
                }
            }
            return (.passOriginal(bestScore: bestScore), bestMatchedSubID, candidate, nil)
        }

        // Mixed recording (when MossFormer2 is off or unavailable): build smooth 50 ms boundary-tightened WAV!
        let keptRanges = blocks.enumerated().compactMap { idx, blk in
            keepBlock[idx] ? (blk.start..<blk.end) : nil
        }
        let filteredURL = try writeSmoothlyGatedWav(pcmData: pcmData, keptRanges: keptRanges)
        return (
            .filtered(
                url: filteredURL,
                bestScore: bestScore,
                keptSeconds: Double(keptClassifiable) * 0.5,
                droppedSeconds: Double(droppedClassifiable) * 0.5
            ),
            bestMatchedSubID,
            nil,
            nil
        )
    }
}
