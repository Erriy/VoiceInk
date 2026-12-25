import Accelerate
import CoreML
import Foundation
import os

/// On-device Core ML speaker embedding model:
/// 3D-Speaker / FunASR CAM++ (`iic/speech_campplus_sv_zh-cn_16k-common`),
/// Core ML v2 conversion by Fluid Inference (`FluidInference/campplus-coreml`).
///
/// Key advantages:
/// - Native flexible input length (0.4 s – 60 s, zero 10-second tiling distortion)
/// - 192-dim L2-normalized embeddings, ~3.2 ms per inference on Apple Silicon
/// - Downloaded on demand (~20 MB) and loaded into memory ONLY when Voiceprint Lock is active.
enum VoiceprintSpeakerModel {
    static let modelID = "campplus-v2-f316edb"
    static let embeddingDimension = 192
    static let revision = "f316edbc70d9023a94aaf8965538aba4330dc28e"
    private static let baseURLs = [
        "https://hf-mirror.com/FluidInference/campplus-coreml/resolve/\(revision)/",
        "https://huggingface.co/FluidInference/campplus-coreml/resolve/\(revision)/",
    ]
    private static let files = [
        "CamPlusPreprocessor_v2.mlmodelc/analytics/coremldata.bin",
        "CamPlusPreprocessor_v2.mlmodelc/coremldata.bin",
        "CamPlusPreprocessor_v2.mlmodelc/metadata.json",
        "CamPlusPreprocessor_v2.mlmodelc/model.mil",
        "CamPlusPreprocessor_v2.mlmodelc/weights/weight.bin",
        "CamPlusPlus_v2.mlmodelc/analytics/coremldata.bin",
        "CamPlusPlus_v2.mlmodelc/coremldata.bin",
        "CamPlusPlus_v2.mlmodelc/metadata.json",
        "CamPlusPlus_v2.mlmodelc/model.mil",
        "CamPlusPlus_v2.mlmodelc/weights/weight.bin",
    ]

    static let sampleRate = 16_000
    private static let minSamples = 6_400     // 0.4 s (guarantees >= 32 fbank frames)
    private static let maxSamples = 960_000   // 60.0 s (model upper bound)

    static var rootDirectory: URL {
        AppDirectories.downloads.appendingPathComponent("VoiceprintLock", isDirectory: true)
    }

    static var modelDirectory: URL {
        rootDirectory.appendingPathComponent(modelID, isDirectory: true)
    }

    private static let idleUnloadDelay: Duration = .seconds(300)
    private static let lock = NSLock()
    private static var preprocessorModel: MLModel?
    private static var embeddingModel: MLModel?
    private static var activeEmbedCount = 0
    private static var pendingUnload = false
    private static var idleUnloadGeneration: UInt64 = 0
    private static var idleUnloadTask: Task<Void, Never>?
    private static var memoryPressureSource: DispatchSourceMemoryPressure?
    private static let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "VoiceprintSpeakerModel")

    static var isDownloaded: Bool {
        let fm = FileManager.default
        return files.allSatisfy { rel in
            let path = modelDirectory.appendingPathComponent(rel).path
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                let size = attrs[.size] as? NSNumber
            else {
                return false
            }
            return size.int64Value > 0
        }
    }

    static var diskSizeBytes: Int64 {
        let fm = FileManager.default
        return files.reduce(0) { sum, rel in
            let path = modelDirectory.appendingPathComponent(rel).path
            let size = (try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
            return sum + size
        }
    }

    static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        let tmpDir = rootDirectory.appendingPathComponent(".speaker-tmp-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        progress(0)
        for (idx, rel) in files.enumerated() {
            // Try domestic mirror (hf-mirror.com) first, falling back to huggingface.co only if needed.
            var lastError: Error?
            var downloaded = false
            sourceLoop: for base in baseURLs {
                guard let url = URL(string: base + rel) else { continue }
                for attempt in 1...3 {
                    do {
                        let (tempFile, resp) = try await URLSession.shared.download(from: url)
                        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                            try? fm.removeItem(at: tempFile)
                            throw NSError(
                                domain: "VoiceprintSpeakerModel",
                                code: http.statusCode,
                                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) while downloading \(rel)"]
                            )
                        }
                        let dst = tmpDir.appendingPathComponent(rel)
                        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if fm.fileExists(atPath: dst.path) {
                            try fm.removeItem(at: dst)
                        }
                        try fm.moveItem(at: tempFile, to: dst)
                        downloaded = true
                        break sourceLoop
                    } catch {
                        lastError = error
                        if attempt < 3 {
                            try? await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
                        }
                    }
                }
            }
            if !downloaded {
                throw lastError ?? NSError(
                    domain: "VoiceprintSpeakerModel",
                    code: 12,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to download \(rel)"]
                )
            }
            progress(Double(idx + 1) / Double(files.count))
        }

        unload()
        if fm.fileExists(atPath: modelDirectory.path) {
            try fm.removeItem(at: modelDirectory)
        }
        try fm.moveItem(at: tmpDir, to: modelDirectory)
        logger.notice("CAM++ v2 CoreML speaker model downloaded to \(modelDirectory.path, privacy: .public)")
    }

    private static func installMemoryPressureMonitorIfNeededLocked() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        source.setEventHandler {
            logger.notice("Memory pressure received; unloading CAM++ v2 speaker model")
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

    private static func unloadIfIdle(generation: UInt64) {
        var dropped: (MLModel?, MLModel?) = (nil, nil)
        let didUnload: Bool = lock.withLock {
            guard idleUnloadGeneration == generation,
                activeEmbedCount == 0,
                preprocessorModel != nil || embeddingModel != nil
            else {
                return false
            }
            idleUnloadTask?.cancel()
            idleUnloadTask = nil
            dropped = (preprocessorModel, embeddingModel)
            preprocessorModel = nil
            embeddingModel = nil
            pendingUnload = false
            return true
        }
        if didUnload {
            autoreleasepool {
                _ = dropped
                dropped = (nil, nil)
            }
            logger.notice("CAM++ v2 CoreML speaker model idle-unloaded")
        }
    }

    private static func loadLockedIfNeeded() throws -> (prep: MLModel, emb: MLModel) {
        installMemoryPressureMonitorIfNeededLocked()
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        idleUnloadGeneration &+= 1
        if let prep = preprocessorModel, let emb = embeddingModel {
            return (prep, emb)
        }

        guard isDownloaded else {
            throw NSError(
                domain: "VoiceprintSpeakerModel",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "CAM++ v2 speaker model is not downloaded"]
            )
        }

        let (prep, emb): (MLModel, MLModel) = try autoreleasepool {
            let prepCfg = MLModelConfiguration()
            prepCfg.computeUnits = .cpuOnly
            let prep = try MLModel(
                contentsOf: modelDirectory.appendingPathComponent("CamPlusPreprocessor_v2.mlmodelc"),
                configuration: prepCfg
            )

            let embCfg = MLModelConfiguration()
            embCfg.computeUnits = .cpuAndGPU
            let emb = try MLModel(
                contentsOf: modelDirectory.appendingPathComponent("CamPlusPlus_v2.mlmodelc"),
                configuration: embCfg
            )
            return (prep, emb)
        }

        preprocessorModel = prep
        embeddingModel = emb
        pendingUnload = false
        logger.notice("CAM++ v2 CoreML speaker model loaded")
        return (prep, emb)
    }

    static func load() throws {
        lock.lock()
        defer { lock.unlock() }
        _ = try loadLockedIfNeeded()
        if activeEmbedCount == 0 {
            scheduleIdleUnloadLocked()
        }
    }

    private static func acquireModels() throws -> (prep: MLModel, emb: MLModel) {
        lock.lock()
        defer { lock.unlock() }
        let models = try loadLockedIfNeeded()
        activeEmbedCount += 1
        return models
    }

    static func unload() {
        var dropped: (MLModel?, MLModel?) = (nil, nil)
        let didUnload: Bool = lock.withLock {
            idleUnloadTask?.cancel()
            idleUnloadTask = nil
            idleUnloadGeneration &+= 1
            if activeEmbedCount > 0 {
                pendingUnload = true
                return false
            }
            guard preprocessorModel != nil || embeddingModel != nil else {
                pendingUnload = false
                return false
            }
            dropped = (preprocessorModel, embeddingModel)
            preprocessorModel = nil
            embeddingModel = nil
            pendingUnload = false
            return true
        }
        if didUnload {
            autoreleasepool {
                _ = dropped
                dropped = (nil, nil)
            }
            logger.notice("CAM++ v2 CoreML speaker model unloaded")
        }
    }

    /// Computes an L2-normalized 192-dim speaker embedding vector for 16 kHz mono Float32 samples in [-1, 1].
    static func embed(_ samples: [Float]) throws -> [Float] {
        guard !samples.isEmpty else {
            throw NSError(
                domain: "VoiceprintSpeakerModel",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Empty audio samples"]
            )
        }

        let (prep, emb) = try acquireModels()

        defer {
            var dropped: (MLModel?, MLModel?) = (nil, nil)
            let didUnload: Bool = lock.withLock {
                activeEmbedCount = max(0, activeEmbedCount - 1)
                if pendingUnload && activeEmbedCount == 0 {
                    dropped = (preprocessorModel, embeddingModel)
                    preprocessorModel = nil
                    embeddingModel = nil
                    pendingUnload = false
                    idleUnloadTask?.cancel()
                    idleUnloadTask = nil
                    idleUnloadGeneration &+= 1
                    return dropped.0 != nil || dropped.1 != nil
                }
                if activeEmbedCount == 0 && (preprocessorModel != nil || embeddingModel != nil) {
                    scheduleIdleUnloadLocked()
                }
                return false
            }
            if didUnload {
                autoreleasepool {
                    _ = dropped
                    dropped = (nil, nil)
                }
                logger.notice("CAM++ v2 CoreML speaker model deferred-unloaded")
            }
        }

        return try autoreleasepool {
            // Clamp length natively to [0.4 s, 60.0 s] without 10-second tiling distortion.
            let buf: [Float]
            if samples.count < minSamples {
                var padded = [Float](repeating: 0, count: minSamples)
                var off = 0
                while off < minSamples {
                    let n = min(samples.count, minSamples - off)
                    padded.replaceSubrange(off..<(off + n), with: samples.prefix(n))
                    off += n
                }
                buf = padded
            } else if samples.count > maxSamples {
                buf = Array(samples.suffix(maxSamples))
            } else {
                buf = samples
            }

            // Kaldi fbank preprocessor expects Int16-scale float waveform (-32768 ... 32767).
            let waveArr = try MLMultiArray(shape: [1, NSNumber(value: buf.count)], dataType: .float32)
            let wPtr = waveArr.dataPointer.assumingMemoryBound(to: Float.self)
            var scale: Float = 32768.0
            buf.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    vDSP_vsmul(base, 1, &scale, wPtr, 1, vDSP_Length(buf.count))
                }
            }

            let prepIn = try MLDictionaryFeatureProvider(dictionary: ["waveform": MLFeatureValue(multiArray: waveArr)])
            let prepOut = try prep.prediction(from: prepIn)
            guard let featsRaw = prepOut.featureValue(for: "features")?.multiArrayValue else {
                throw NSError(
                    domain: "VoiceprintSpeakerModel",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Missing preprocessor features output"]
                )
            }

            // Subtract per-utterance mean per mel band (80 bands) as required by 3D-Speaker / FunASR CAM++.
            let shape = featsRaw.shape.map { $0.intValue }
            let frameCount = shape.count == 3 ? shape[1] : shape[0]
            let melCount = shape.count == 3 ? shape[2] : shape[1]
            guard frameCount > 0, melCount > 0 else {
                throw NSError(
                    domain: "VoiceprintSpeakerModel",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "Empty fbank features"]
                )
            }

            let normed = try MLMultiArray(
                shape: [1, NSNumber(value: frameCount), NSNumber(value: melCount)],
                dataType: .float32
            )
            let dst = normed.dataPointer.assumingMemoryBound(to: Float.self)
            let src = featsRaw.dataPointer.assumingMemoryBound(to: Float.self)
            let strides = featsRaw.strides.map { $0.intValue }
            let sT = shape.count == 3 ? strides[1] : strides[0]
            let sF = shape.count == 3 ? strides[2] : strides[1]

            var means = [Float](repeating: 0, count: melCount)
            for t in 0..<frameCount {
                let srcRow = t * sT
                let dstRow = t * melCount
                for f in 0..<melCount {
                    let v = src[srcRow + f * sF]
                    dst[dstRow + f] = v
                    means[f] += v
                }
            }
            let invT = 1.0 / Float(frameCount)
            for f in 0..<melCount { means[f] *= invT }
            for t in 0..<frameCount {
                let dstRow = t * melCount
                for f in 0..<melCount {
                    dst[dstRow + f] -= means[f]
                }
            }

            let embIn = try MLDictionaryFeatureProvider(dictionary: ["feats": MLFeatureValue(multiArray: normed)])
            let embOut = try emb.prediction(from: embIn)
            guard let embArr = embOut.featureValue(for: "embedding")?.multiArrayValue else {
                throw NSError(
                    domain: "VoiceprintSpeakerModel",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Missing embedding output"]
                )
            }

            let dim = embArr.count
            var vec = [Float](repeating: 0, count: dim)
            for i in 0..<dim { vec[i] = embArr[i].floatValue }

            var normSq: Float = 0
            vDSP_svesq(vec, 1, &normSq, vDSP_Length(dim))
            let norm = sqrtf(normSq)
            if norm > 0 {
                var inv = 1.0 / norm
                vDSP_vsmul(vec, 1, &inv, &vec, 1, vDSP_Length(dim))
            }
            return vec
        }
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        let n = min(a.count, b.count)
        guard n > 0 else { return 0 }
        var dot: Float = 0
        var na: Float = 0
        var nb: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(n))
        vDSP_svesq(a, 1, &na, vDSP_Length(n))
        vDSP_svesq(b, 1, &nb, vDSP_Length(n))
        let denom = sqrtf(na) * sqrtf(nb)
        return denom > 0 ? dot / denom : 0
    }

    static func rmsDBFS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return -120 }
        var meanSq: Float = 0
        vDSP_measqv(samples, 1, &meanSq, vDSP_Length(samples.count))
        let rms = sqrtf(meanSq)
        return rms > 1e-6 ? 20.0 * log10f(rms) : -120
    }

    static func floats(pcm16: Data) -> [Float] {
        let count = pcm16.count / 2
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        pcm16.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<count {
                let sample = base.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                out[i] = Float(sample) / 32768.0
            }
        }
        return out
    }

    static func int16Samples(pcm16: Data) -> [Int16] {
        let count = pcm16.count / 2
        guard count > 0 else { return [] }
        var out = [Int16](repeating: 0, count: count)
        pcm16.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<count {
                out[i] = base.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
            }
        }
        return out
    }

    /// Reads 16-bit PCM payload from a RIFF/WAVE file (handles metadata/FLLR chunks from ExtAudioFile).
    static func readWavPCM16Data(from url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        guard data.count >= 44,
            data.prefix(4) == Data("RIFF".utf8),
            data.dropFirst(8).prefix(4) == Data("WAVE".utf8)
        else {
            throw NSError(
                domain: "VoiceprintSpeakerModel",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: "Invalid WAV header in \(url.lastPathComponent)"]
            )
        }

        var offset = 12
        while offset + 8 <= data.count {
            let chunkID = String(data: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let chunkSize = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self) })
            offset += 8
            if chunkID == "data" {
                let end = min(offset + chunkSize, data.count)
                return Data(data[offset..<end])
            }
            offset += chunkSize + (chunkSize % 2)
        }

        throw NSError(
            domain: "VoiceprintSpeakerModel",
            code: 21,
            userInfo: [NSLocalizedDescriptionKey: "Missing WAV data chunk in \(url.lastPathComponent)"]
        )
    }

    /// Writes 16 kHz mono 16-bit PCM samples to a standard WAV file.
    static func writeWavPCM16(_ samples: [Int16], to url: URL) throws {
        let dataSize = UInt32(samples.count * 2)
        let riffSize = UInt32(36) + dataSize
        var header = Data(capacity: 44 + Int(dataSize))

        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { header.append(contentsOf: $0) }
        }

        header.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))               // PCM fmt chunk size
        appendLE(UInt16(1))                // PCM format
        appendLE(UInt16(1))                // Mono
        appendLE(UInt32(sampleRate))       // 16 kHz
        appendLE(UInt32(sampleRate * 2))   // Byte rate
        appendLE(UInt16(2))                // Block align
        appendLE(UInt16(16))               // Bits per sample
        header.append(contentsOf: "data".utf8)
        appendLE(dataSize)

        samples.withUnsafeBytes { raw in
            header.append(contentsOf: raw)
        }
        try header.write(to: url, options: .atomic)
    }
}
