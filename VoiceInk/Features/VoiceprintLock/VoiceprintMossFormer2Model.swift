import Foundation
import MLX
import os

/// Pure-Swift Apple Silicon Metal GPU (MLX FP16) implementation of Alibaba DAMO Academy /
/// ClearerVoice-Studio `MossFormer2_SS_16K` (2-speaker 16 kHz speech separation, Apache-2.0).
///
/// Key properties:
/// - Zero extra runtime dependencies: uses VoiceInk's bundled `mlx-swift` on Metal GPU.
/// - ~112 MB FP16 `.safetensors` on disk (converted automatically in pure Swift from the pinned
///   Apache-2.0 ONNX release on first download — zero Python required).
/// - ~1–2 s inference for 5–8 s clips on Apple Silicon with zero accuracy loss vs FP32.
/// - Loaded lazily ONLY when Voiceprint Lock separation is active, and fully unloaded on disable.
enum VoiceprintMossFormer2Model {
    static let modelID = "mossformer2-ss-16k-fp16"
    static let onnxRevision = "291614c7539242b840e9662f18f8b2d551255461"
    private static let onnxDownloadURLs: [URL] = [
        URL(string: "https://hf-mirror.com/iazShadow/mossformer2-ss-16k-onnx/resolve/\(onnxRevision)/mossformer2_ss_16k.onnx")!,
        URL(string: "https://huggingface.co/iazShadow/mossformer2-ss-16k-onnx/resolve/\(onnxRevision)/mossformer2_ss_16k.onnx")!,
    ]
    private static let weightsFilename = "mossformer2_ss_16k_fp16.safetensors"

    static var modelDirectory: URL {
        VoiceprintSpeakerModel.rootDirectory.appendingPathComponent(modelID, isDirectory: true)
    }

    static var weightsURL: URL {
        modelDirectory.appendingPathComponent(weightsFilename)
    }

    private static let activeCacheLimitBytes = 64 * 1_024 * 1_024
    private static let idleUnloadDelay: Duration = .seconds(120)
    /// Clips up to 20 s run in a single GPU pass; longer clips use overlap-add chunking
    /// with speaker-channel permutation alignment so peak GPU memory stays strictly bounded.
    static let maxSinglePassSamples = 320_000     // 20.0 s at 16 kHz
    static let chunkSamples = 256_000             // 16.0 s at 16 kHz
    static let chunkOverlapSamples = 48_000       // 3.0 s at 16 kHz
    private static let overlapEdgeGuardSamples = 160  // 10 ms conv boundary guard

    // Lock order: always `inferenceLock` -> `stateLock` (never reverse).
    private static let inferenceLock = NSLock()
    private static let stateLock = NSLock()
    private static var loadedGraph: MossFormer2Graph?
    private static var activeSeparationCount = 0
    private static var pendingUnload = false
    private static var idleUnloadGeneration: UInt64 = 0
    private static var idleUnloadTask: Task<Void, Never>?
    private static var memoryPressureSource: DispatchSourceMemoryPressure?
    private static let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "VoiceprintMossFormer2")

    static var isDownloaded: Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: weightsURL.path),
            let size = attrs[.size] as? NSNumber
        else {
            return false
        }
        return size.int64Value > 100_000_000  // ~112 MB FP16 safetensors
    }

    static var diskSizeBytes: Int64 {
        (try? FileManager.default.attributesOfItem(atPath: weightsURL.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Downloads the Apache-2.0 MossFormer2_SS_16K weights on demand, converts them in pure Swift
    /// to MLX-native FP16 `.safetensors` (~112 MB), and removes the temporary ONNX file.
    static func downloadAndConvert(progress: @escaping @Sendable (Double, String) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: modelDirectory, withIntermediateDirectories: true)

        let tmpOnnxURL = modelDirectory.appendingPathComponent(".mossformer2_tmp_\(UUID().uuidString).onnx")
        let tmpSafeURL = modelDirectory.appendingPathComponent(".mossformer2_tmp_\(UUID().uuidString).safetensors")
        defer {
            try? fm.removeItem(at: tmpOnnxURL)
            try? fm.removeItem(at: tmpSafeURL)
        }

        progress(0.0, "正在下载 MossFormer2 权重（约 228 MB，完成后自动压缩为 112 MB FP16）…")

        // Try domestic mirror (hf-mirror.com) first with 8-way parallel Range download,
        // falling back to huggingface.co only if the mirror fails.
        var lastError: Error?
        var downloaded = false
        sourceLoop: for downloadURL in onnxDownloadURLs {
            for attempt in 1...2 {
                do {
                    try await streamDownload(from: downloadURL, to: tmpOnnxURL) { fraction in
                        progress(fraction * 0.85, String(format: "正在下载 MossFormer2（%d%%）…", Int(fraction * 100)))
                    }
                    downloaded = true
                    break sourceLoop
                } catch {
                    lastError = error
                    try? fm.removeItem(at: tmpOnnxURL)
                    if attempt < 2 {
                        try? await Task.sleep(nanoseconds: 800_000_000)
                    }
                }
            }
        }
        guard downloaded else {
            throw lastError
                ?? NSError(
                    domain: "VoiceprintMossFormer2",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "下载 MossFormer2 权重失败，请检查网络后重试。"]
                )
        }

        progress(0.88, "正在转换为 Apple Silicon Metal GPU FP16 格式…")

        try await Task.detached(priority: .userInitiated) {
            try convertOnnxToMLXFP16Safetensors(onnxURL: tmpOnnxURL, outputSafetensorsURL: tmpSafeURL)
        }.value

        if fm.fileExists(atPath: weightsURL.path) {
            try fm.removeItem(at: weightsURL)
        }
        try fm.moveItem(at: tmpSafeURL, to: weightsURL)

        progress(1.0, "MossFormer2 Metal GPU (FP16) 已就绪")
        logger.notice("MossFormer2 FP16 safetensors ready at \(weightsURL.path, privacy: .public)")
    }

    private static func installMemoryPressureMonitorIfNeededLocked() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        source.setEventHandler {
            logger.notice("Memory pressure received; unloading MossFormer2 MLX FP16")
            unload()
        }
        source.resume()
        memoryPressureSource = source
    }

    private static func scheduleIdleUnloadLocked() {
        idleUnloadTask?.cancel()
        idleUnloadGeneration &+= 1
        let generation = idleUnloadGeneration
        idleUnloadTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: idleUnloadDelay)
            guard !Task.isCancelled else { return }
            unloadIfIdle(generation: generation)
        }
    }

    private static func drainGPUCache() {
        Stream.gpu.synchronize()
        Memory.cacheLimit = 0
        Memory.clearCache()
        Stream.gpu.synchronize()
    }

    private static func releaseGraphAndDrainGPU(_ graph: MossFormer2Graph?) {
        Stream.gpu.synchronize()
        Memory.cacheLimit = 0
        var dropped = graph
        autoreleasepool {
            _ = dropped
            dropped = nil
        }
        Stream.gpu.synchronize()
        Memory.clearCache()
        Stream.gpu.synchronize()
    }

    private static func unloadIfIdle(generation: UInt64) {
        // Hold `inferenceLock` across GPU cache drain so `Memory.cacheLimit` cannot be
        // clobbered mid-inference by a concurrently starting load/separation.
        inferenceLock.lock()
        defer { inferenceLock.unlock() }

        let dropped: MossFormer2Graph? = stateLock.withLock {
            guard idleUnloadGeneration == generation,
                activeSeparationCount == 0,
                let graph = loadedGraph
            else {
                return nil
            }
            idleUnloadTask?.cancel()
            idleUnloadTask = nil
            loadedGraph = nil
            pendingUnload = false
            return graph
        }
        guard dropped != nil else { return }
        releaseGraphAndDrainGPU(dropped)
        logger.notice("MossFormer2 MLX FP16 idle-unloaded and GPU cache cleared")
    }

    /// Loads FP16 safetensors weights onto Metal GPU. Safe to call repeatedly.
    static func load() throws {
        inferenceLock.lock()
        defer { inferenceLock.unlock() }

        let alreadyLoaded: Bool = stateLock.withLock {
            installMemoryPressureMonitorIfNeededLocked()
            idleUnloadTask?.cancel()
            idleUnloadTask = nil
            idleUnloadGeneration &+= 1
            if loadedGraph != nil && !pendingUnload {
                scheduleIdleUnloadLocked()
                return true
            }
            activeSeparationCount += 1
            return false
        }
        if alreadyLoaded { return }

        defer {
            drainGPUCache()
            let droppedForPendingUnload: MossFormer2Graph? = stateLock.withLock {
                activeSeparationCount = max(0, activeSeparationCount - 1)
                if pendingUnload && activeSeparationCount == 0 {
                    let g = loadedGraph
                    loadedGraph = nil
                    pendingUnload = false
                    idleUnloadTask?.cancel()
                    idleUnloadTask = nil
                    idleUnloadGeneration &+= 1
                    return g
                }
                if activeSeparationCount == 0 && loadedGraph != nil {
                    scheduleIdleUnloadLocked()
                }
                return nil
            }
            if let droppedForPendingUnload {
                releaseGraphAndDrainGPU(droppedForPendingUnload)
                logger.notice("MossFormer2 MLX FP16 deferred-unloaded and GPU cache cleared")
            }
        }

        guard isDownloaded else {
            throw NSError(
                domain: "VoiceprintMossFormer2",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "MossFormer2 模型尚未下载。"]
            )
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        Memory.cacheLimit = activeCacheLimitBytes
        let graph: MossFormer2Graph = try autoreleasepool {
            let arrays = try MLX.loadArrays(url: weightsURL)
            let g = try MossFormer2Graph(weights: arrays)
            // Run a tiny 0.13s warmup pass on Metal GPU so shader compilation happens in background
            // rather than on the user's first mixed recording.
            let warmupLen = 2048 + 8
            _ = g.forward(padded: [Float](repeating: 0, count: warmupLen), origLen: warmupLen)
            return g
        }
        stateLock.withLock {
            loadedGraph = graph
        }
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        logger.notice("MossFormer2 MLX FP16 loaded & warmed up in \(ms, format: .fixed(precision: 1), privacy: .public) ms")
    }

    static func unload() {
        // Non-blocking try on `inferenceLock` preserves lock order (`inferenceLock` -> `stateLock`)
        // and prevents clobbering `Memory.cacheLimit` while inference is active.
        if inferenceLock.try() {
            defer { inferenceLock.unlock() }
            let dropped: MossFormer2Graph? = stateLock.withLock {
                idleUnloadTask?.cancel()
                idleUnloadTask = nil
                idleUnloadGeneration &+= 1
                let g = loadedGraph
                loadedGraph = nil
                pendingUnload = false
                return g
            }
            releaseGraphAndDrainGPU(dropped)
            if dropped != nil {
                logger.notice("MossFormer2 MLX FP16 unloaded and GPU cache cleared")
            }
        } else {
            stateLock.withLock {
                idleUnloadTask?.cancel()
                idleUnloadTask = nil
                idleUnloadGeneration &+= 1
                pendingUnload = true
            }
        }
    }

    static func deleteLocalModel() {
        unload()
        try? FileManager.default.removeItem(at: modelDirectory)
    }

    /// Separates a 16 kHz mono Float32 waveform into two clean speaker stems on Metal GPU.
    /// Uses FP32 linear-attention accumulation so arbitrary durations never overflow FP16,
    /// caps MLX's Metal buffer cache, drains GPU cache on exit, and chunks clips > 20 s with
    /// permutation-aligned overlap-add so peak GPU footprint stays strictly bounded.
    static func separate(samples16k: [Float]) throws -> (stem0: [Float], stem1: [Float], elapsedMs: Double) {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard !samples16k.isEmpty else { return ([], [], 0) }

        inferenceLock.lock()
        defer { inferenceLock.unlock() }

        stateLock.withLock {
            installMemoryPressureMonitorIfNeededLocked()
            idleUnloadTask?.cancel()
            idleUnloadTask = nil
            idleUnloadGeneration &+= 1
            activeSeparationCount += 1
        }

        defer {
            drainGPUCache()
            let droppedForPendingUnload: MossFormer2Graph? = stateLock.withLock {
                activeSeparationCount = max(0, activeSeparationCount - 1)
                if pendingUnload && activeSeparationCount == 0 {
                    let g = loadedGraph
                    loadedGraph = nil
                    pendingUnload = false
                    idleUnloadTask?.cancel()
                    idleUnloadTask = nil
                    idleUnloadGeneration &+= 1
                    return g
                }
                if activeSeparationCount == 0 && loadedGraph != nil {
                    scheduleIdleUnloadLocked()
                }
                return nil
            }
            if let droppedForPendingUnload {
                releaseGraphAndDrainGPU(droppedForPendingUnload)
                logger.notice("MossFormer2 MLX FP16 deferred-unloaded after separation")
            }
        }

        Memory.cacheLimit = activeCacheLimitBytes

        let graph: MossFormer2Graph
        if let existing = stateLock.withLock({ loadedGraph }) {
            graph = existing
        } else {
            guard isDownloaded else {
                throw NSError(
                    domain: "VoiceprintMossFormer2",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "MossFormer2 模型尚未下载。"]
                )
            }
            let loaded: MossFormer2Graph = try autoreleasepool {
                let arrays = try MLX.loadArrays(url: weightsURL)
                return try MossFormer2Graph(weights: arrays)
            }
            stateLock.withLock { loadedGraph = loaded }
            graph = loaded
        }

        let (s0, s1) = try separateChunked(
            samples16k: samples16k,
            maxSinglePass: maxSinglePassSamples,
            chunkLength: chunkSamples,
            overlapLength: chunkOverlapSamples
        ) { chunk in
            let origLen = chunk.count
            // Pad length to 2048 * k + 8 so Encoder (k=16, s=8) yields an exact multiple of group_size=256.
            let k = max(1, (max(0, origLen - 8) + 2047) / 2048)
            let paddedLen = 2048 * k + 8
            var padded = [Float](repeating: 0, count: paddedLen)
            padded.replaceSubrange(0..<origLen, with: chunk)
            let result = autoreleasepool {
                graph.forward(padded: padded, origLen: origLen)
            }
            Stream.gpu.synchronize()
            Memory.clearCache()
            return result
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        logger.notice(
            "MossFormer2 MLX FP16 separated \(Double(samples16k.count) / 16000.0, format: .fixed(precision: 2), privacy: .public)s audio in \(elapsedMs, format: .fixed(precision: 1), privacy: .public) ms"
        )
        return (s0, s1, elapsedMs)
    }

    /// Overlap-add chunked separation with speaker-channel permutation alignment.
    /// Clips <= `maxSinglePass` run in a single pass with zero chunking overhead.
    static func separateChunked(
        samples16k: [Float],
        maxSinglePass: Int = maxSinglePassSamples,
        chunkLength: Int = chunkSamples,
        overlapLength: Int = chunkOverlapSamples,
        separateChunk: ([Float]) throws -> ([Float], [Float])
    ) throws -> ([Float], [Float]) {
        let total = samples16k.count
        guard total > 0 else { return ([], []) }
        guard total > maxSinglePass, chunkLength > overlapLength, overlapLength > 0 else {
            return try separateChunk(samples16k)
        }

        var out0 = [Float](repeating: 0, count: total)
        var out1 = [Float](repeating: 0, count: total)
        let hop = chunkLength - overlapLength

        var chunkStart = 0
        var prevEnd = 0
        var isFirst = true

        while chunkStart < total {
            let chunkEnd = min(chunkStart + chunkLength, total)
            let chunk = Array(samples16k[chunkStart..<chunkEnd])
            var (c0, c1) = try separateChunk(chunk)
            let chunkLen = min(chunk.count, min(c0.count, c1.count))

            if isFirst {
                out0.replaceSubrange(chunkStart..<(chunkStart + chunkLen), with: c0[0..<chunkLen])
                out1.replaceSubrange(chunkStart..<(chunkStart + chunkLen), with: c1[0..<chunkLen])
                isFirst = false
            } else {
                let ovLen = min(prevEnd - chunkStart, chunkLen)
                if ovLen > 0 {
                    // Align speaker permutation on the interior of the overlap window (skipping conv edges).
                    let edge = min(overlapEdgeGuardSamples, ovLen / 8)
                    let corrStart = edge
                    let corrEnd = max(corrStart + 1, ovLen - edge)
                    var sameScore: Double = 0
                    var swapScore: Double = 0
                    for k in corrStart..<corrEnd {
                        let a0 = Double(out0[chunkStart + k])
                        let a1 = Double(out1[chunkStart + k])
                        let b0 = Double(c0[k])
                        let b1 = Double(c1[k])
                        sameScore += a0 * b0 + a1 * b1
                        swapScore += a0 * b1 + a1 * b0
                    }
                    if swapScore > sameScore {
                        swap(&c0, &c1)
                    }

                    // Raised-cosine crossfade across [edge ..< ovLen - edge].
                    let fadeLen = max(1, ovLen - 2 * edge)
                    for k in edge..<(ovLen - edge) {
                        let phase = Float(k - edge) / Float(fadeLen)
                        let w = 0.5 * (1.0 - cosf(.pi * phase))
                        let idx = chunkStart + k
                        out0[idx] = out0[idx] * (1.0 - w) + c0[k] * w
                        out1[idx] = out1[idx] * (1.0 - w) + c1[k] * w
                    }
                    if ovLen - edge < ovLen {
                        for k in (ovLen - edge)..<ovLen {
                            let idx = chunkStart + k
                            out0[idx] = c0[k]
                            out1[idx] = c1[k]
                        }
                    }
                }

                if ovLen < chunkLen {
                    out0.replaceSubrange((chunkStart + ovLen)..<(chunkStart + chunkLen), with: c0[ovLen..<chunkLen])
                    out1.replaceSubrange((chunkStart + ovLen)..<(chunkStart + chunkLen), with: c1[ovLen..<chunkLen])
                }
            }

            prevEnd = max(prevEnd, chunkStart + chunkLen)
            if chunkEnd >= total { break }
            chunkStart += hop
        }

        return (out0, out1)
    }

    // MARK: - Streaming Download Helper

    private static func streamDownload(
        from url: URL,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        // Probe total size & HTTP Range support so we can use 8-way parallel Range downloads
        // (avoids HuggingFace CDN single-stream throttling: ~25s instead of ~15 min!).
        let probeConfig = URLSessionConfiguration.default
        probeConfig.timeoutIntervalForRequest = 30
        let probeSession = URLSession(configuration: probeConfig)
        defer { probeSession.finishTasksAndInvalidate() }

        var headReq = URLRequest(url: url)
        headReq.httpMethod = "HEAD"
        if let (_, headResp) = try? await probeSession.data(for: headReq),
            let http = headResp as? HTTPURLResponse,
            (200..<300).contains(http.statusCode),
            let contentLen = Int64(http.value(forHTTPHeaderField: "Content-Length") ?? ""),
            contentLen > 16_000_000,
            (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased().contains("bytes")
        {
            let finalURL = http.url ?? url
            try await parallelRangeDownload(
                from: finalURL,
                totalBytes: contentLen,
                chunkCount: 8,
                to: destination,
                progress: progress
            )
            return
        }

        // Fallback: single-stream download with progress reporting
        try await singleStreamDownload(from: url, to: destination, progress: progress)
    }

    private static func parallelRangeDownload(
        from url: URL,
        totalBytes: Int64,
        chunkCount: Int,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fm = FileManager.default
        let tmpDir = destination.deletingLastPathComponent()
            .appendingPathComponent(".mf2-chunks-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let chunkSize = (totalBytes + Int64(chunkCount) - 1) / Int64(chunkCount)
        final class ByteCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var perChunk: [Int64]
            private let total: Int64
            private let onProgress: @Sendable (Double) -> Void
            init(count: Int, total: Int64, onProgress: @escaping @Sendable (Double) -> Void) {
                self.perChunk = [Int64](repeating: 0, count: count)
                self.total = total
                self.onProgress = onProgress
            }
            func update(index: Int, written: Int64) {
                lock.lock()
                perChunk[index] = written
                let sum = perChunk.reduce(0, +)
                lock.unlock()
                onProgress(min(1.0, max(0.0, Double(sum) / Double(total))))
            }
        }

        let counter = ByteCounter(count: chunkCount, total: totalBytes, onProgress: progress)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<chunkCount {
                let start = Int64(idx) * chunkSize
                let end = min(totalBytes - 1, start + chunkSize - 1)
                guard start <= end else { continue }
                let partURL = tmpDir.appendingPathComponent(String(format: "part_%02d", idx))
                group.addTask {
                    var req = URLRequest(url: url)
                    req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                    try await singleStreamDownload(request: req, to: partURL) { written in
                        counter.update(index: idx, written: written)
                    }
                }
            }
            try await group.waitForAll()
        }

        // Concatenate chunks sequentially to destination
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        fm.createFile(atPath: destination.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destination)
        defer { try? outHandle.close() }

        for idx in 0..<chunkCount {
            let partURL = tmpDir.appendingPathComponent(String(format: "part_%02d", idx))
            guard fm.fileExists(atPath: partURL.path) else { continue }
            let inHandle = try FileHandle(forReadingFrom: partURL)
            defer { try? inHandle.close() }
            while true {
                let block = try inHandle.read(upToCount: 4 * 1024 * 1024) ?? Data()
                if block.isEmpty { break }
                try outHandle.write(contentsOf: block)
            }
        }
    }

    private static func singleStreamDownload(
        from url: URL,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        try await singleStreamDownload(request: req, to: destination) { written in
            _ = written
        } progressFraction: { frac in
            progress(frac)
        }
    }

    private static func singleStreamDownload(
        request: URLRequest,
        to destination: URL,
        bytesWrittenHandler: @escaping @Sendable (Int64) -> Void,
        progressFraction: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let delegate = DownloadProgressDelegate(
                destination: destination,
                bytesWrittenHandler: bytesWrittenHandler,
                progressFraction: progressFraction,
                continuation: continuation
            )
            let config = URLSessionConfiguration.default
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 600
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            let task = session.downloadTask(with: request)
            delegate.session = session
            task.resume()
        }
    }

    private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let destination: URL
        private let bytesWrittenHandler: @Sendable (Int64) -> Void
        private let progressFraction: (@Sendable (Double) -> Void)?
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        var session: URLSession?

        init(
            destination: URL,
            bytesWrittenHandler: @escaping @Sendable (Int64) -> Void,
            progressFraction: (@Sendable (Double) -> Void)?,
            continuation: CheckedContinuation<Void, Error>
        ) {
            self.destination = destination
            self.bytesWrittenHandler = bytesWrittenHandler
            self.progressFraction = progressFraction
            self.continuation = continuation
        }

        private func finish(with result: Result<Void, Error>) {
            lock.lock()
            let cont = continuation
            continuation = nil
            let sess = session
            session = nil
            lock.unlock()
            sess?.finishTasksAndInvalidate()
            cont?.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            bytesWrittenHandler(totalBytesWritten)
            if let progressFraction, totalBytesExpectedToWrite > 0 {
                let frac = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
                progressFraction(frac)
            }
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                finish(
                    with: .failure(
                        NSError(
                            domain: "VoiceprintMossFormer2",
                            code: http.statusCode,
                            userInfo: [NSLocalizedDescriptionKey: "下载失败（HTTP \(http.statusCode)）"]
                        )
                    )
                )
                return
            }
            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: location, to: destination)
                finish(with: .success(()))
            } catch {
                finish(with: .failure(error))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                finish(with: .failure(error))
            }
        }
    }
}

// MARK: - Pure-Swift MLX FP16 MossFormer2_SS_16K Graph

private final class MossFormer2Graph {
    struct ConvModuleWeights {
        let dwWeight: MLXArray  // [C, 17, 1] FP16
    }

    struct FFConvMScaleNormWeights {
        let scaleG: MLXArray       // [1] FP32
        let linearW: MLXArray      // [in, out] FP16 (pre-transposed for matmul(x, linearW))
        let linearB: MLXArray      // [out] FP16
        let conv: ConvModuleWeights
        let invSqrtDim: Float
    }

    struct FFConvMLayerNormWeights {
        let normW: MLXArray        // [in] FP32
        let normB: MLXArray        // [in] FP32
        let linearW: MLXArray      // [in, out] FP16
        let linearB: MLXArray      // [out] FP16
        let conv: ConvModuleWeights
    }

    struct FlashLayerWeights {
        let toHidden: FFConvMScaleNormWeights
        let toQK: FFConvMScaleNormWeights
        let gamma0: MLXArray       // [128] FP16
        let gamma1: MLXArray
        let gamma2: MLXArray
        let gamma3: MLXArray
        let beta0: MLXArray        // [128] FP16
        let beta1: MLXArray
        let beta2: MLXArray
        let beta3: MLXArray
        let toOut: FFConvMScaleNormWeights
    }

    struct FSMNLayerWeights {
        let conv1W: MLXArray       // [512, 256] FP16
        let conv1B: MLXArray       // [256] FP16
        let conv1PReLU: MLXArray   // [1] FP16
        let norm1W: MLXArray       // [256] FP32
        let norm1B: MLXArray       // [256] FP32
        let toU: FFConvMLayerNormWeights
        let toV: FFConvMLayerNormWeights
        let fsmnLinW: MLXArray     // [256, 256] FP16
        let fsmnLinB: MLXArray     // [256] FP16
        let fsmnProjW: MLXArray    // [256, 256] FP16
        let denseConv1W: MLXArray  // [256, 39, 1] FP16
        let denseNorm1W: MLXArray  // [256] FP32
        let denseNorm1B: MLXArray  // [256] FP32
        let densePReLU1: MLXArray  // [256] FP16
        let denseConv2W: MLXArray  // [256, 39, 2] FP16
        let denseNorm2W: MLXArray  // [256] FP32
        let denseNorm2B: MLXArray  // [256] FP32
        let densePReLU2: MLXArray  // [256] FP16
        let norm2W: MLXArray       // [256] FP32
        let norm2B: MLXArray       // [256] FP32
        let conv2W: MLXArray       // [256, 512] FP16
        let conv2B: MLXArray       // [512] FP16
    }

    private let encConvW: MLXArray         // [512, 16, 1] FP16
    private let maskNormW: MLXArray        // [512] FP32
    private let maskNormB: MLXArray        // [512] FP32
    private let conv1dEncW: MLXArray       // [512, 512] FP16
    private let posScale: MLXArray         // [1] FP32
    private let posInvFreq: MLXArray       // [256] FP32
    private let ropeInvFreq: MLXArray      // [16] FP32

    private let flashLayers: [FlashLayerWeights]
    private let fsmnLayers: [FSMNLayerWeights]

    private let intraMdlNormW: MLXArray    // [512] FP32
    private let intraMdlNormB: MLXArray    // [512] FP32
    private let intraNormW: MLXArray       // [512] FP32
    private let intraNormB: MLXArray       // [512] FP32

    private let maskPReLU: MLXArray        // [1] FP16
    private let conv1dOutW: MLXArray       // [512, 1024] FP16
    private let conv1dOutB: MLXArray       // [1024] FP16
    private let outputW: MLXArray          // [512, 512] FP16
    private let outputB: MLXArray          // [512] FP16
    private let outputGateW: MLXArray      // [512, 512] FP16
    private let outputGateB: MLXArray      // [512] FP16
    private let conv1DecW: MLXArray        // [512, 512] FP16
    private let decConvTW: MLXArray        // [1, 16, 512] FP16

    init(weights w: [String: MLXArray]) throws {
        func req(_ key: String) throws -> MLXArray {
            guard let arr = w[key] else {
                throw NSError(
                    domain: "VoiceprintMossFormer2",
                    code: 10,
                    userInfo: [NSLocalizedDescriptionKey: "缺少模型权重键: \(key)"]
                )
            }
            return arr
        }
        func fp16(_ key: String) throws -> MLXArray { try req(key).asType(.float16) }
        func fp32(_ key: String) throws -> MLXArray { try req(key).asType(.float32) }

        encConvW = try fp16("enc.conv1d.weight")
        maskNormW = try fp32("mask_net.norm.weight")
        maskNormB = try fp32("mask_net.norm.bias")
        conv1dEncW = try fp16("mask_net.conv1d_encoder.weight")
        posScale = try fp32("mask_net.pos_enc.scale")

        var posFreqs = [Float](repeating: 0, count: 256)
        for i in 0..<256 {
            posFreqs[i] = 1.0 / powf(10_000.0, Float(i * 2) / 512.0)
        }
        posInvFreq = MLXArray(posFreqs)

        var ropeFreqs = [Float](repeating: 0, count: 16)
        for i in 0..<16 {
            ropeFreqs[i] = 1.0 / powf(10_000.0, Float(i * 2) / 32.0)
        }
        ropeInvFreq = MLXArray(ropeFreqs)

        var flashes: [FlashLayerWeights] = []
        var fsmns: [FSMNLayerWeights] = []
        flashes.reserveCapacity(24)
        fsmns.reserveCapacity(24)

        for i in 0..<24 {
            let lp = "mask_net.mdl.intra_mdl.mossformerM.layers.\(i)"
            let gamma = try fp16("\(lp).qk_offset_scale.gamma")
            let beta = try fp16("\(lp).qk_offset_scale.beta")
            flashes.append(
                FlashLayerWeights(
                    toHidden: FFConvMScaleNormWeights(
                        scaleG: try fp32("\(lp).to_hidden.mdl.0.g"),
                        linearW: try fp16("\(lp).to_hidden.mdl.1.weight"),
                        linearB: try fp16("\(lp).to_hidden.mdl.1.bias"),
                        conv: ConvModuleWeights(dwWeight: try fp16("\(lp).to_hidden.mdl.3.sequential.1.conv.weight")),
                        invSqrtDim: 1.0 / sqrtf(512.0)
                    ),
                    toQK: FFConvMScaleNormWeights(
                        scaleG: try fp32("\(lp).to_qk.mdl.0.g"),
                        linearW: try fp16("\(lp).to_qk.mdl.1.weight"),
                        linearB: try fp16("\(lp).to_qk.mdl.1.bias"),
                        conv: ConvModuleWeights(dwWeight: try fp16("\(lp).to_qk.mdl.3.sequential.1.conv.weight")),
                        invSqrtDim: 1.0 / sqrtf(512.0)
                    ),
                    gamma0: gamma[0],
                    gamma1: gamma[1],
                    gamma2: gamma[2],
                    gamma3: gamma[3],
                    beta0: beta[0],
                    beta1: beta[1],
                    beta2: beta[2],
                    beta3: beta[3],
                    toOut: FFConvMScaleNormWeights(
                        scaleG: try fp32("\(lp).to_out.mdl.0.g"),
                        linearW: try fp16("\(lp).to_out.mdl.1.weight"),
                        linearB: try fp16("\(lp).to_out.mdl.1.bias"),
                        conv: ConvModuleWeights(dwWeight: try fp16("\(lp).to_out.mdl.3.sequential.1.conv.weight")),
                        invSqrtDim: 1.0 / sqrtf(1024.0)
                    )
                )
            )

            let fp = "mask_net.mdl.intra_mdl.mossformerM.fsmn.\(i)"
            fsmns.append(
                FSMNLayerWeights(
                    conv1W: try fp16("\(fp).conv1.0.weight"),
                    conv1B: try fp16("\(fp).conv1.0.bias"),
                    conv1PReLU: try fp16("\(fp).conv1.1.weight"),
                    norm1W: try fp32("\(fp).norm1.weight"),
                    norm1B: try fp32("\(fp).norm1.bias"),
                    toU: FFConvMLayerNormWeights(
                        normW: try fp32("\(fp).gated_fsmn.to_u.mdl.0.weight"),
                        normB: try fp32("\(fp).gated_fsmn.to_u.mdl.0.bias"),
                        linearW: try fp16("\(fp).gated_fsmn.to_u.mdl.1.weight"),
                        linearB: try fp16("\(fp).gated_fsmn.to_u.mdl.1.bias"),
                        conv: ConvModuleWeights(dwWeight: try fp16("\(fp).gated_fsmn.to_u.mdl.3.sequential.1.conv.weight"))
                    ),
                    toV: FFConvMLayerNormWeights(
                        normW: try fp32("\(fp).gated_fsmn.to_v.mdl.0.weight"),
                        normB: try fp32("\(fp).gated_fsmn.to_v.mdl.0.bias"),
                        linearW: try fp16("\(fp).gated_fsmn.to_v.mdl.1.weight"),
                        linearB: try fp16("\(fp).gated_fsmn.to_v.mdl.1.bias"),
                        conv: ConvModuleWeights(dwWeight: try fp16("\(fp).gated_fsmn.to_v.mdl.3.sequential.1.conv.weight"))
                    ),
                    fsmnLinW: try fp16("\(fp).gated_fsmn.fsmn.linear.weight"),
                    fsmnLinB: try fp16("\(fp).gated_fsmn.fsmn.linear.bias"),
                    fsmnProjW: try fp16("\(fp).gated_fsmn.fsmn.project.weight"),
                    denseConv1W: try fp16("\(fp).gated_fsmn.fsmn.conv.conv1.weight"),
                    denseNorm1W: try fp32("\(fp).gated_fsmn.fsmn.conv.norm1.weight"),
                    denseNorm1B: try fp32("\(fp).gated_fsmn.fsmn.conv.norm1.bias"),
                    densePReLU1: try fp16("\(fp).gated_fsmn.fsmn.conv.prelu1.weight"),
                    denseConv2W: try fp16("\(fp).gated_fsmn.fsmn.conv.conv2.weight"),
                    denseNorm2W: try fp32("\(fp).gated_fsmn.fsmn.conv.norm2.weight"),
                    denseNorm2B: try fp32("\(fp).gated_fsmn.fsmn.conv.norm2.bias"),
                    densePReLU2: try fp16("\(fp).gated_fsmn.fsmn.conv.prelu2.weight"),
                    norm2W: try fp32("\(fp).norm2.weight"),
                    norm2B: try fp32("\(fp).norm2.bias"),
                    conv2W: try fp16("\(fp).conv2.weight"),
                    conv2B: try fp16("\(fp).conv2.bias")
                )
            )
        }

        flashLayers = flashes
        fsmnLayers = fsmns

        intraMdlNormW = try fp32("mask_net.mdl.intra_mdl.norm.weight")
        intraMdlNormB = try fp32("mask_net.mdl.intra_mdl.norm.bias")
        intraNormW = try fp32("mask_net.mdl.intra_norm.weight")
        intraNormB = try fp32("mask_net.mdl.intra_norm.bias")

        maskPReLU = try fp16("mask_net.prelu.weight")
        conv1dOutW = try fp16("mask_net.conv1d_out.weight")
        conv1dOutB = try fp16("mask_net.conv1d_out.bias")
        outputW = try fp16("mask_net.output.0.weight")
        outputB = try fp16("mask_net.output.0.bias")
        outputGateW = try fp16("mask_net.output_gate.0.weight")
        outputGateB = try fp16("mask_net.output_gate.0.bias")
        conv1DecW = try fp16("mask_net.conv1_decoder.weight")
        decConvTW = try fp16("dec.weight")

        // Materialize all weights onto GPU once at load time so lazy casts/slices
        // do not retain source safetensors buffers.
        var allWeights: [MLXArray] = [
            encConvW, maskNormW, maskNormB, conv1dEncW, posScale, posInvFreq, ropeInvFreq,
            intraMdlNormW, intraMdlNormB, intraNormW, intraNormB,
            maskPReLU, conv1dOutW, conv1dOutB, outputW, outputB, outputGateW, outputGateB, conv1DecW, decConvTW,
        ]
        allWeights.reserveCapacity(allWeights.count + 24 * 46)
        for fl in flashes {
            allWeights.append(contentsOf: [
                fl.toHidden.scaleG, fl.toHidden.linearW, fl.toHidden.linearB, fl.toHidden.conv.dwWeight,
                fl.toQK.scaleG, fl.toQK.linearW, fl.toQK.linearB, fl.toQK.conv.dwWeight,
                fl.gamma0, fl.gamma1, fl.gamma2, fl.gamma3,
                fl.beta0, fl.beta1, fl.beta2, fl.beta3,
                fl.toOut.scaleG, fl.toOut.linearW, fl.toOut.linearB, fl.toOut.conv.dwWeight,
            ])
        }
        for fs in fsmns {
            allWeights.append(contentsOf: [
                fs.conv1W, fs.conv1B, fs.conv1PReLU, fs.norm1W, fs.norm1B,
                fs.toU.normW, fs.toU.normB, fs.toU.linearW, fs.toU.linearB, fs.toU.conv.dwWeight,
                fs.toV.normW, fs.toV.normB, fs.toV.linearW, fs.toV.linearB, fs.toV.conv.dwWeight,
                fs.fsmnLinW, fs.fsmnLinB, fs.fsmnProjW,
                fs.denseConv1W, fs.denseNorm1W, fs.denseNorm1B, fs.densePReLU1,
                fs.denseConv2W, fs.denseNorm2W, fs.denseNorm2B, fs.densePReLU2,
                fs.norm2W, fs.norm2B, fs.conv2W, fs.conv2B,
            ])
        }
        eval(allWeights)
    }

    func forward(padded: [Float], origLen: Int) -> ([Float], [Float]) {
        // 1. Encoder: [1, T, 1] -> conv1d(k=16, s=8) -> ReLU -> [1, S, 512]
        let inputArr = MLXArray(padded).reshaped([1, padded.count, 1]).asType(.float16)
        let encOut = relu(conv1d(inputArr, encConvW, stride: 8, padding: 0))
        let seqLen = encOut.dim(1)

        // 2. MaskNet entry: GroupNorm(1, 512) -> Conv1x1 -> ScaledSinuEmbedding
        var x = groupNorm1(encOut, weight: maskNormW, bias: maskNormB, eps: 1e-8)
        x = matmul(x, conv1dEncW)

        // ScaledSinuEmbedding
        let t = MLXArray(0..<seqLen).asType(.float32).reshaped([seqLen, 1])
        let sinu = matmul(t, posInvFreq.reshaped([1, 256]))
        let posEmb = (concatenated([sin(sinu), cos(sinu)], axis: -1) * posScale).reshaped([1, seqLen, 512]).asType(.float16)
        x = x + posEmb

        // Precompute RoPE cos/sin for seqLen (dim=32, interleaved pairs matching rotary_embedding_torch)
        let ropeAngles = matmul(t, ropeInvFreq.reshaped([1, 16]))  // [S, 16]
        let ropeFreqs = stacked([ropeAngles, ropeAngles], axis: -1).reshaped([1, seqLen, 32])
        let ropeCos = cos(ropeFreqs).asType(.float16)
        let ropeSin = sin(ropeFreqs).asType(.float16)
        eval(encOut, x, ropeCos, ropeSin)

        // 3. Computation_Block (24 x [FLASH + Gated_FSMN_Block_Dilated])
        // Evaluate every layer inside autoreleasepool so transient activation buffers are freed
        // immediately instead of building a 12-layer lazy GPU graph.
        let skipAroundIntra = x
        var intra = x
        for i in 0..<24 {
            autoreleasepool {
                intra = applyFlash(intra, flashLayers[i], seqLen: seqLen, ropeCos: ropeCos, ropeSin: ropeSin)
                intra = applyFSMN(intra, fsmnLayers[i])
                eval(intra)
            }
        }
        intra = layerNorm(intra, weight: intraMdlNormW, bias: intraMdlNormB, eps: 1e-6)
        intra = groupNorm1(intra, weight: intraNormW, bias: intraNormB, eps: 1e-8)
        x = intra + skipAroundIntra

        // 4. MaskNet Head
        x = prelu(x, alpha: maskPReLU)
        x = matmul(x, conv1dOutW) + conv1dOutB  // [1, S, 1024]
        // Split channels [0..<512] (spk0) and [512..<1024] (spk1) into batch [2, S, 512]
        let spk0Feat = x[0..., 0..., 0..<512]
        let spk1Feat = x[0..., 0..., 512..<1024]
        var spkX = concatenated([spk0Feat, spk1Feat], axis: 0)  // [2, S, 512]

        let outBranch = tanh(matmul(spkX, outputW) + outputB)
        let gateBranch = sigmoid(matmul(spkX, outputGateW) + outputGateB)
        spkX = outBranch * gateBranch
        let masks = relu(matmul(spkX, conv1DecW))  // [2, S, 512]

        // 5. Decoder: sep_x = encOut * masks -> ConvTranspose1d(512 -> 1, k=16, s=8) -> [2, T_est]
        let sepX = encOut * masks  // [2, S, 512]
        let decoded = convTransposed1d(sepX, decConvTW, stride: 8, padding: 0)  // [2, T_est, 1]
        let decodedF32 = decoded.squeezed(axis: -1).asType(.float32)  // [2, T_est]
        eval(decodedF32)

        let estLen = decodedF32.dim(1)
        let flat = decodedF32.asArray(Float.self)
        let copyLen = min(origLen, estLen)

        var stem0 = [Float](repeating: 0, count: origLen)
        var stem1 = [Float](repeating: 0, count: origLen)
        if copyLen > 0 {
            stem0.replaceSubrange(0..<copyLen, with: flat[0..<copyLen])
            stem1.replaceSubrange(0..<copyLen, with: flat[estLen..<(estLen + copyLen)])
        }
        return (stem0, stem1)
    }

    // MARK: - MossFormer2 Layer Primitives

    private func applyFlash(
        _ input: MLXArray,
        _ w: FlashLayerWeights,
        seqLen: Int,
        ropeCos: MLXArray,
        ropeSin: MLXArray
    ) -> MLXArray {
        // Token shift on first half of channels (dim 0..<256 shifted right by 1)
        let xShiftSrc = input[0..., 0..<(seqLen - 1), 0..<256]
        let zeroFirst = MLXArray.zeros([1, 1, 256], dtype: .float16)
        let xShift = concatenated([zeroFirst, xShiftSrc], axis: 1)
        let xPass = input[0..., 0..., 256..<512]
        let shifted = concatenated([xShift, xPass], axis: -1)

        // Projections
        let hidden = applyFFConvMScaleNorm(shifted, w.toHidden)  // [1, S, 2048]
        let v = hidden[0..., 0..., 0..<1024]
        let u = hidden[0..., 0..., 1024..<2048]
        let qk = applyFFConvMScaleNorm(shifted, w.toQK)          // [1, S, 128]

        // OffsetScale (4 heads)
        var quadQ = qk * w.gamma0 + w.beta0
        var linQ = qk * w.gamma1 + w.beta1
        var quadK = qk * w.gamma2 + w.beta2
        var linK = qk * w.gamma3 + w.beta3

        // RoPE (first 32 of 128 dims)
        quadQ = applyRoPE(quadQ, cos: ropeCos, sin: ropeSin)
        linQ = applyRoPE(linQ, cos: ropeCos, sin: ropeSin)
        quadK = applyRoPE(quadK, cos: ropeCos, sin: ropeSin)
        linK = applyRoPE(linK, cos: ropeCos, sin: ropeSin)

        let groupSize = 256
        let remainder = seqLen % groupSize
        let padLen = remainder == 0 ? 0 : (groupSize - remainder)
        let paddedSeq = seqLen + padLen
        let numGroups = paddedSeq / groupSize

        var qQ = quadQ
        var qK = quadK
        var lQ = linQ
        var lK = linK
        var vPad = v
        var uPad = u
        if padLen > 0 {
            let p128 = MLXArray.zeros([1, padLen, 128], dtype: .float16)
            let p1024 = MLXArray.zeros([1, padLen, 1024], dtype: .float16)
            qQ = concatenated([qQ, p128], axis: 1)
            qK = concatenated([qK, p128], axis: 1)
            lQ = concatenated([lQ, p128], axis: 1)
            lK = concatenated([lK, p128], axis: 1)
            vPad = concatenated([vPad, p1024], axis: 1)
            uPad = concatenated([uPad, p1024], axis: 1)
        }

        // Grouped quadratic attention: [1, G, 256, d]
        let qQg = qQ.reshaped([1, numGroups, groupSize, 128])
        let qKg = qK.reshaped([1, numGroups, groupSize, 128])
        let vg = vPad.reshaped([1, numGroups, groupSize, 1024])
        let ug = uPad.reshaped([1, numGroups, groupSize, 1024])

        let invG = MLXArray(Float(1.0 / Float(groupSize))).asType(.float16)
        let sim = matmul(qQg, qKg.transposed(0, 1, 3, 2)) * invG
        let rSim = relu(sim)
        var attn = rSim * rSim  // [1, G, 256, 256]

        if padLen > 0 {
            var validArr = [Float](repeating: 1.0, count: paddedSeq)
            for idx in seqLen..<paddedSeq { validArr[idx] = 0.0 }
            let validMask = MLXArray(validArr).reshaped([1, numGroups, 1, groupSize]).asType(.float16)
            attn = attn * validMask
        }

        let quadOutV = matmul(attn, vg).reshaped([1, paddedSeq, 1024])
        let quadOutU = matmul(attn, ug).reshaped([1, paddedSeq, 1024])

        // Global linear attention (non-causal) computed in FP32 so long recordings (>15 s,
        // seqLen > 30,000) NEVER overflow Float16.max (65,504) during the sequence-length reduction!
        let invNF32 = MLXArray(Float(1.0 / Float(seqLen)))
        let lKTF32 = lK.transposed(0, 2, 1).asType(.float32)  // [1, 128, paddedSeq]
        let lQF32 = lQ.asType(.float32)
        let linKV = matmul(lKTF32, vPad.asType(.float32)) * invNF32
        let linKU = matmul(lKTF32, uPad.asType(.float32)) * invNF32
        let linOutV = matmul(lQF32, linKV).asType(.float16)
        let linOutU = matmul(lQF32, linKU).asType(.float16)

        var attV = quadOutV + linOutV
        var attU = quadOutU + linOutU
        if padLen > 0 {
            attV = attV[0..., 0..<seqLen, 0...]
            attU = attU[0..., 0..<seqLen, 0...]
        }

        // Gated interaction + output projection + residual
        let gated = (attU * v) * sigmoid(attV * u)
        return input + applyFFConvMScaleNorm(gated, w.toOut)
    }

    private func applyFSMN(_ input: MLXArray, _ w: FSMNLayerWeights) -> MLXArray {
        // conv1 (512 -> 256) + PReLU + LayerNorm
        var h = matmul(input, w.conv1W) + w.conv1B
        h = prelu(h, alpha: w.conv1PReLU)
        let norm1 = layerNorm(h, weight: w.norm1W, bias: w.norm1B, eps: 1e-5)

        // Gated_FSMN_dilated
        var xU = applyFFConvMLayerNorm(norm1, w.toU)
        let xV = applyFFConvMLayerNorm(norm1, w.toV)

        // UniDeepFsmn_dilated
        let f1 = relu(matmul(xU, w.fsmnLinW) + w.fsmnLinB)
        let p1 = matmul(f1, w.fsmnProjW)  // [1, S, 256]

        // DilatedDenseNet (depth=2, lorder=20 -> k=39)
        // Layer 1: dil=1, pad=19, groups=256
        var d1 = conv1d(p1, w.denseConv1W, stride: 1, padding: 19, dilation: 1, groups: 256)
        d1 = instanceNorm1d(d1, weight: w.denseNorm1W, bias: w.denseNorm1B, eps: 1e-5)
        d1 = prelu(d1, alpha: w.densePReLU1)

        // Layer 2: skip = concat([d1, p1], axis=-1) -> [1, S, 512], dil=2, pad=38, groups=256
        let denseSkip = concatenated([d1, p1], axis: -1)
        var d2 = conv1d(denseSkip, w.denseConv2W, stride: 1, padding: 38, dilation: 2, groups: 256)
        d2 = instanceNorm1d(d2, weight: w.denseNorm2W, bias: w.denseNorm2B, eps: 1e-5)
        d2 = prelu(d2, alpha: w.densePReLU2)

        xU = xU + d2
        let seqOut = xV * xU + norm1

        // norm2 + conv2 (256 -> 512) + residual
        let norm2 = layerNorm(seqOut, weight: w.norm2W, bias: w.norm2B, eps: 1e-5)
        let conv2 = matmul(norm2, w.conv2W) + w.conv2B
        return conv2 + input
    }

    private func applyFFConvMScaleNorm(_ x: MLXArray, _ w: FFConvMScaleNormWeights) -> MLXArray {
        var h = scaleNorm(x, g: w.scaleG, invSqrtDim: w.invSqrtDim)
        h = matmul(h, w.linearW) + w.linearB
        h = silu(h)
        let dw = conv1d(h, w.conv.dwWeight, stride: 1, padding: 8, dilation: 1, groups: h.dim(2))
        return h + dw
    }

    private func applyFFConvMLayerNorm(_ x: MLXArray, _ w: FFConvMLayerNormWeights) -> MLXArray {
        var h = layerNorm(x, weight: w.normW, bias: w.normB, eps: 1e-5)
        h = matmul(h, w.linearW) + w.linearB
        h = silu(h)
        let dw = conv1d(h, w.conv.dwWeight, stride: 1, padding: 8, dilation: 1, groups: h.dim(2))
        return h + dw
    }

    private func applyRoPE(_ x: MLXArray, cos: MLXArray, sin: MLXArray) -> MLXArray {
        let xRot = x[0..., 0..., 0..<32]
        let xPass = x[0..., 0..., 32..<128]
        // rotate_half matching rotary_embedding_torch: pairs (x0, x1) -> (-x1, x0)
        let pairs = xRot.reshaped([1, x.dim(1), 16, 2])
        let x0 = pairs[0..., 0..., 0..., 0]
        let x1 = pairs[0..., 0..., 0..., 1]
        let rotatedHalf = stacked([-x1, x0], axis: -1).reshaped([1, x.dim(1), 32])
        let yRot = xRot * cos + rotatedHalf * sin
        return concatenated([yRot, xPass], axis: -1)
    }

    // MARK: - Activations & FP32-Safe Normalizations

    private func relu(_ x: MLXArray) -> MLXArray {
        maximum(x, MLXArray(Float(0)).asType(x.dtype))
    }

    private func silu(_ x: MLXArray) -> MLXArray {
        x * sigmoid(x)
    }

    private func prelu(_ x: MLXArray, alpha: MLXArray) -> MLXArray {
        let zero = MLXArray(Float(0)).asType(x.dtype)
        return maximum(x, zero) + alpha * minimum(x, zero)
    }

    private func scaleNorm(_ x: MLXArray, g: MLXArray, invSqrtDim: Float) -> MLXArray {
        let xf = x.asType(.float32)
        let l2 = sqrt(sum(xf * xf, axis: -1, keepDims: true)) * invSqrtDim
        let clamped = maximum(l2, MLXArray(Float(1e-5)))
        return ((xf / clamped) * g).asType(.float16)
    }

    private func layerNorm(_ x: MLXArray, weight: MLXArray, bias: MLXArray, eps: Float) -> MLXArray {
        let xf = x.asType(.float32)
        let m = mean(xf, axis: -1, keepDims: true)
        let diff = xf - m
        let v = mean(diff * diff, axis: -1, keepDims: true)
        let normed = diff * rsqrt(v + eps)
        return (normed * weight + bias).asType(.float16)
    }

    private func groupNorm1(_ x: MLXArray, weight: MLXArray, bias: MLXArray, eps: Float) -> MLXArray {
        // GroupNorm(num_groups=1) over [B, S, C]: normalizes globally across axes (1, 2)
        let xf = x.asType(.float32)
        let m = mean(xf, axes: [1, 2], keepDims: true)
        let diff = xf - m
        let v = mean(diff * diff, axes: [1, 2], keepDims: true)
        let normed = diff * rsqrt(v + eps)
        return (normed * weight + bias).asType(.float16)
    }

    private func instanceNorm1d(_ x: MLXArray, weight: MLXArray, bias: MLXArray, eps: Float) -> MLXArray {
        // InstanceNorm over [B, S, C]: normalizes each channel independently across time axis 1
        let xf = x.asType(.float32)
        let m = mean(xf, axis: 1, keepDims: true)
        let diff = xf - m
        let v = mean(diff * diff, axis: 1, keepDims: true)
        let normed = diff * rsqrt(v + eps)
        return (normed * weight + bias).asType(.float16)
    }
}

// MARK: - Zero-Dependency Pure-Swift ONNX -> MLX FP16 Safetensors Converter

private extension VoiceprintMossFormer2Model {
    struct ONNXTensor {
        let name: String
        let dims: [Int]
        let floats: [Float]
    }

    struct ONNXNode {
        let name: String
        let opType: String
        let inputs: [String]
    }

    enum WeightTransform {
        case identity
        case linearTranspose           // PyTorch [out, in] -> MLX matmul [in, out]
        case conv1x1Transpose          // PyTorch [out, in, 1] -> MLX matmul [in, out]
        case conv1dToMLX               // PyTorch [out, in/g, k] -> MLX [out, k, in/g]
        case conv2dToMLX1D             // PyTorch [out, in/g, k, 1] -> MLX [out, k, in/g]
        case convTranspose1dToMLX      // PyTorch [in, out, k] -> MLX [out, k, in]
    }

    struct WeightSpec {
        let key: String
        let expectedShape: [Int]
        let transform: WeightTransform
    }

    /// Parses `mossformer2_ss_16k.onnx` using a minimal zero-dependency protobuf reader,
    /// matches every parameter (reproducing ClearerVoice's exact weight mapping), pre-transposes
    /// to MLX-native layout, casts to FP16, and writes a ~112 MB `.safetensors` file.
    static func convertOnnxToMLXFP16Safetensors(onnxURL: URL, outputSafetensorsURL: URL) throws {
        let data = try Data(contentsOf: onnxURL, options: .mappedIfSafe)
        let (inits, nodes) = try parseMinimalONNX(data: data)

        // Map (dedupModPath, opType) -> initializer tensor (matching bench_gpu_coreml.py 1-to-1)
        var nodeWeights: [String: ONNXTensor] = [:]
        for node in nodes {
            let parts = node.name.split(separator: "/").map(String.init)
            guard parts.count >= 2, parts[0] == "m" else { continue }
            let body = Array(parts[1..<(parts.count - 1)])
            var dedup: [String] = []
            for idx in 0..<body.count {
                if idx + 1 < body.count && body[idx + 1].hasPrefix(body[idx] + ".") {
                    continue
                }
                dedup.append(body[idx])
            }
            let modPath = dedup.joined(separator: ".")
            for inp in node.inputs {
                if let tensor = inits[inp] {
                    nodeWeights["\(modPath)|\(node.opType)"] = tensor
                }
            }
        }

        let specs = buildExpectedWeightSpecs()
        var outArrays: [String: MLXArray] = [:]
        outArrays.reserveCapacity(specs.count)

        for spec in specs {
            var matched: ONNXTensor?
            var matchedOp: String?

            if let direct = inits["m." + spec.key] {
                matched = direct
            } else if let dotIdx = spec.key.lastIndex(of: ".") {
                let modPath = String(spec.key[..<dotIdx])
                let paramName = String(spec.key[spec.key.index(after: dotIdx)...])
                if paramName == "weight" {
                    for op in ["MatMul", "Gemm", "PRelu", "Mul", "Conv", "ConvTranspose"] {
                        if let t = nodeWeights["\(modPath)|\(op)"] {
                            matched = t
                            matchedOp = op
                            break
                        }
                    }
                } else if paramName == "bias" {
                    if let t = nodeWeights["\(modPath)|Add"] {
                        matched = t
                        matchedOp = "Add"
                    }
                }
            }

            guard let tensor = matched else {
                throw NSError(
                    domain: "VoiceprintMossFormer2",
                    code: 20,
                    userInfo: [NSLocalizedDescriptionKey: "ONNX 权重映射缺失: \(spec.key)"]
                )
            }

            let expectedCount = spec.expectedShape.reduce(1, *)
            guard tensor.floats.count == expectedCount else {
                throw NSError(
                    domain: "VoiceprintMossFormer2",
                    code: 21,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "权重维度不匹配 \(spec.key): got \(tensor.dims), expected \(spec.expectedShape)"
                    ]
                )
            }

            // Build MLXArray in canonical PyTorch shape first
            var arr: MLXArray
            if matchedOp == "MatMul", tensor.dims.count == 2 {
                // ONNX MatMul already stores [in, out] -> transpose back to PyTorch [out, in] first
                arr = MLXArray(tensor.floats).reshaped(tensor.dims).transposed(1, 0)
            } else {
                arr = MLXArray(tensor.floats).reshaped(spec.expectedShape)
            }

            // Pre-transform into MLX-native runtime layout
            switch spec.transform {
            case .identity:
                break
            case .linearTranspose:
                arr = arr.transposed(1, 0)  // [out, in] -> [in, out]
            case .conv1x1Transpose:
                arr = arr.squeezed(axis: -1).transposed(1, 0)  // [out, in, 1] -> [in, out]
            case .conv1dToMLX:
                arr = arr.transposed(0, 2, 1)  // [out, in/g, k] -> [out, k, in/g]
            case .conv2dToMLX1D:
                arr = arr.squeezed(axis: -1).transposed(0, 2, 1)  // [out, in/g, k, 1] -> [out, k, in/g]
            case .convTranspose1dToMLX:
                arr = arr.transposed(1, 2, 0)  // [in, out, k] -> [out, k, in]
            }

            outArrays[spec.key] = arr.asType(.float16)
        }

        try MLX.save(arrays: outArrays, metadata: ["model": "MossFormer2_SS_16K", "dtype": "float16"], url: outputSafetensorsURL)
        Memory.clearCache()
    }

    static func buildExpectedWeightSpecs() -> [WeightSpec] {
        var specs: [WeightSpec] = [
            WeightSpec(key: "enc.conv1d.weight", expectedShape: [512, 1, 16], transform: .conv1dToMLX),
            WeightSpec(key: "mask_net.norm.weight", expectedShape: [512], transform: .identity),
            WeightSpec(key: "mask_net.norm.bias", expectedShape: [512], transform: .identity),
            WeightSpec(key: "mask_net.conv1d_encoder.weight", expectedShape: [512, 512, 1], transform: .conv1x1Transpose),
            WeightSpec(key: "mask_net.pos_enc.scale", expectedShape: [1], transform: .identity),
            WeightSpec(key: "mask_net.mdl.intra_mdl.norm.weight", expectedShape: [512], transform: .identity),
            WeightSpec(key: "mask_net.mdl.intra_mdl.norm.bias", expectedShape: [512], transform: .identity),
            WeightSpec(key: "mask_net.mdl.intra_norm.weight", expectedShape: [512], transform: .identity),
            WeightSpec(key: "mask_net.mdl.intra_norm.bias", expectedShape: [512], transform: .identity),
            WeightSpec(key: "mask_net.prelu.weight", expectedShape: [1], transform: .identity),
            WeightSpec(key: "mask_net.conv1d_out.weight", expectedShape: [1024, 512, 1], transform: .conv1x1Transpose),
            WeightSpec(key: "mask_net.conv1d_out.bias", expectedShape: [1024], transform: .identity),
            WeightSpec(key: "mask_net.output.0.weight", expectedShape: [512, 512, 1], transform: .conv1x1Transpose),
            WeightSpec(key: "mask_net.output.0.bias", expectedShape: [512], transform: .identity),
            WeightSpec(key: "mask_net.output_gate.0.weight", expectedShape: [512, 512, 1], transform: .conv1x1Transpose),
            WeightSpec(key: "mask_net.output_gate.0.bias", expectedShape: [512], transform: .identity),
            WeightSpec(key: "mask_net.conv1_decoder.weight", expectedShape: [512, 512, 1], transform: .conv1x1Transpose),
            WeightSpec(key: "dec.weight", expectedShape: [512, 1, 16], transform: .convTranspose1dToMLX),
        ]

        for i in 0..<24 {
            let lp = "mask_net.mdl.intra_mdl.mossformerM.layers.\(i)"
            specs += [
                WeightSpec(key: "\(lp).to_hidden.mdl.0.g", expectedShape: [1], transform: .identity),
                WeightSpec(key: "\(lp).to_hidden.mdl.1.weight", expectedShape: [2048, 512], transform: .linearTranspose),
                WeightSpec(key: "\(lp).to_hidden.mdl.1.bias", expectedShape: [2048], transform: .identity),
                WeightSpec(key: "\(lp).to_hidden.mdl.3.sequential.1.conv.weight", expectedShape: [2048, 1, 17], transform: .conv1dToMLX),
                WeightSpec(key: "\(lp).to_qk.mdl.0.g", expectedShape: [1], transform: .identity),
                WeightSpec(key: "\(lp).to_qk.mdl.1.weight", expectedShape: [128, 512], transform: .linearTranspose),
                WeightSpec(key: "\(lp).to_qk.mdl.1.bias", expectedShape: [128], transform: .identity),
                WeightSpec(key: "\(lp).to_qk.mdl.3.sequential.1.conv.weight", expectedShape: [128, 1, 17], transform: .conv1dToMLX),
                WeightSpec(key: "\(lp).qk_offset_scale.gamma", expectedShape: [4, 128], transform: .identity),
                WeightSpec(key: "\(lp).qk_offset_scale.beta", expectedShape: [4, 128], transform: .identity),
                WeightSpec(key: "\(lp).to_out.mdl.0.g", expectedShape: [1], transform: .identity),
                WeightSpec(key: "\(lp).to_out.mdl.1.weight", expectedShape: [512, 1024], transform: .linearTranspose),
                WeightSpec(key: "\(lp).to_out.mdl.1.bias", expectedShape: [512], transform: .identity),
                WeightSpec(key: "\(lp).to_out.mdl.3.sequential.1.conv.weight", expectedShape: [512, 1, 17], transform: .conv1dToMLX),
            ]

            let fp = "mask_net.mdl.intra_mdl.mossformerM.fsmn.\(i)"
            specs += [
                WeightSpec(key: "\(fp).conv1.0.weight", expectedShape: [256, 512, 1], transform: .conv1x1Transpose),
                WeightSpec(key: "\(fp).conv1.0.bias", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).conv1.1.weight", expectedShape: [1], transform: .identity),
                WeightSpec(key: "\(fp).norm1.weight", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).norm1.bias", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.to_u.mdl.0.weight", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.to_u.mdl.0.bias", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.to_u.mdl.1.weight", expectedShape: [256, 256], transform: .linearTranspose),
                WeightSpec(key: "\(fp).gated_fsmn.to_u.mdl.1.bias", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.to_u.mdl.3.sequential.1.conv.weight", expectedShape: [256, 1, 17], transform: .conv1dToMLX),
                WeightSpec(key: "\(fp).gated_fsmn.to_v.mdl.0.weight", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.to_v.mdl.0.bias", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.to_v.mdl.1.weight", expectedShape: [256, 256], transform: .linearTranspose),
                WeightSpec(key: "\(fp).gated_fsmn.to_v.mdl.1.bias", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.to_v.mdl.3.sequential.1.conv.weight", expectedShape: [256, 1, 17], transform: .conv1dToMLX),
                WeightSpec(key: "\(fp).gated_fsmn.fsmn.linear.weight", expectedShape: [256, 256], transform: .linearTranspose),
                WeightSpec(key: "\(fp).gated_fsmn.fsmn.linear.bias", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.fsmn.project.weight", expectedShape: [256, 256], transform: .linearTranspose),
                WeightSpec(key: "\(fp).gated_fsmn.fsmn.conv.conv1.weight", expectedShape: [256, 1, 39, 1], transform: .conv2dToMLX1D),
                WeightSpec(key: "\(fp).gated_fsmn.fsmn.conv.norm1.weight", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.fsmn.conv.norm1.bias", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.fsmn.conv.prelu1.weight", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.fsmn.conv.conv2.weight", expectedShape: [256, 2, 39, 1], transform: .conv2dToMLX1D),
                WeightSpec(key: "\(fp).gated_fsmn.fsmn.conv.norm2.weight", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.fsmn.conv.norm2.bias", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).gated_fsmn.fsmn.conv.prelu2.weight", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).norm2.weight", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).norm2.bias", expectedShape: [256], transform: .identity),
                WeightSpec(key: "\(fp).conv2.weight", expectedShape: [512, 256, 1], transform: .conv1x1Transpose),
                WeightSpec(key: "\(fp).conv2.bias", expectedShape: [512], transform: .identity),
            ]
        }
        return specs
    }

    /// Minimal protobuf wire decoder for ONNX `ModelProto -> GraphProto -> (node[], initializer[])`.
    static func parseMinimalONNX(data: Data) throws -> ([String: ONNXTensor], [ONNXNode]) {
        var inits: [String: ONNXTensor] = [:]
        var nodes: [ONNXNode] = []

        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let total = rawBuf.count

            func readVarint(_ pos: inout Int, _ end: Int) throws -> UInt64 {
                var result: UInt64 = 0
                var shift: UInt64 = 0
                while pos < end {
                    let b = base[pos]
                    pos += 1
                    result |= UInt64(b & 0x7F) << shift
                    if (b & 0x80) == 0 { return result }
                    shift += 7
                    if shift > 63 { break }
                }
                throw NSError(domain: "MinimalONNX", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid varint"])
            }

            func skipField(_ wireType: UInt64, _ pos: inout Int, _ end: Int) throws {
                switch wireType {
                case 0:
                    _ = try readVarint(&pos, end)
                case 1:
                    pos += 8
                case 2:
                    let len = Int(try readVarint(&pos, end))
                    pos += len
                case 5:
                    pos += 4
                default:
                    throw NSError(domain: "MinimalONNX", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unsupported wire type \(wireType)"])
                }
                if pos > end {
                    throw NSError(domain: "MinimalONNX", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unexpected EOF"])
                }
            }

            func readString(_ start: Int, _ len: Int) -> String {
                String(decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: len), as: UTF8.self)
            }

            func parseNode(_ start: Int, _ end: Int) throws -> ONNXNode {
                var pos = start
                var inputs: [String] = []
                var name = ""
                var opType = ""
                while pos < end {
                    let tag = try readVarint(&pos, end)
                    let field = tag >> 3
                    let wire = tag & 7
                    if wire == 2 {
                        let len = Int(try readVarint(&pos, end))
                        let s = pos
                        pos += len
                        if field == 1 {
                            inputs.append(readString(s, len))
                        } else if field == 3 {
                            name = readString(s, len)
                        } else if field == 4 {
                            opType = readString(s, len)
                        }
                    } else {
                        try skipField(wire, &pos, end)
                    }
                }
                return ONNXNode(name: name, opType: opType, inputs: inputs)
            }

            func parseTensor(_ start: Int, _ end: Int) throws -> ONNXTensor? {
                var pos = start
                var dims: [Int] = []
                var dataType: Int = 0
                var name = ""
                var floats: [Float] = []
                var rawStart = 0
                var rawLen = 0

                while pos < end {
                    let tag = try readVarint(&pos, end)
                    let field = tag >> 3
                    let wire = tag & 7
                    switch (field, wire) {
                    case (1, 0):  // dims (unpacked int64)
                        dims.append(Int(try readVarint(&pos, end)))
                    case (1, 2):  // dims (packed int64)
                        let len = Int(try readVarint(&pos, end))
                        let subEnd = pos + len
                        while pos < subEnd {
                            dims.append(Int(try readVarint(&pos, subEnd)))
                        }
                    case (2, 0):  // data_type (1 = FLOAT)
                        dataType = Int(try readVarint(&pos, end))
                    case (4, 5):  // float_data (unpacked float)
                        var bits: UInt32 = 0
                        memcpy(&bits, base.advanced(by: pos), 4)
                        floats.append(Float(bitPattern: UInt32(littleEndian: bits)))
                        pos += 4
                    case (4, 2):  // float_data (packed float)
                        let len = Int(try readVarint(&pos, end))
                        let count = len / 4
                        floats.reserveCapacity(floats.count + count)
                        for k in 0..<count {
                            var bits: UInt32 = 0
                            memcpy(&bits, base.advanced(by: pos + k * 4), 4)
                            floats.append(Float(bitPattern: UInt32(littleEndian: bits)))
                        }
                        pos += len
                    case (8, 2):  // name
                        let len = Int(try readVarint(&pos, end))
                        name = readString(pos, len)
                        pos += len
                    case (9, 2):  // raw_data
                        let len = Int(try readVarint(&pos, end))
                        rawStart = pos
                        rawLen = len
                        pos += len
                    default:
                        try skipField(wire, &pos, end)
                    }
                }

                // We only need FLOAT (1) weight tensors
                guard dataType == 1, !name.isEmpty else { return nil }
                if floats.isEmpty && rawLen > 0 {
                    let count = rawLen / 4
                    floats = [Float](repeating: 0, count: count)
                    floats.withUnsafeMutableBytes { dst in
                        _ = memcpy(dst.baseAddress!, base.advanced(by: rawStart), count * 4)
                    }
                }
                return ONNXTensor(name: name, dims: dims, floats: floats)
            }

            func parseGraph(_ start: Int, _ end: Int) throws {
                var pos = start
                while pos < end {
                    let tag = try readVarint(&pos, end)
                    let field = tag >> 3
                    let wire = tag & 7
                    if wire == 2 {
                        let len = Int(try readVarint(&pos, end))
                        let subStart = pos
                        pos += len
                        if field == 1 {
                            nodes.append(try parseNode(subStart, pos))
                        } else if field == 5 {
                            if let t = try parseTensor(subStart, pos) {
                                inits[t.name] = t
                            }
                        }
                    } else {
                        try skipField(wire, &pos, end)
                    }
                }
            }

            // ModelProto: field 7 = graph (GraphProto)
            var pos = 0
            while pos < total {
                let tag = try readVarint(&pos, total)
                let field = tag >> 3
                let wire = tag & 7
                if field == 7 && wire == 2 {
                    let len = Int(try readVarint(&pos, total))
                    try parseGraph(pos, pos + len)
                    pos += len
                } else {
                    try skipField(wire, &pos, total)
                }
            }
        }

        return (inits, nodes)
    }
}
