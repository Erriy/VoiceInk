import Accelerate
import CoreML
import Foundation
import os

/// On-device Core ML speaker embedding model (pyannote community-1 / WeSpeaker,
/// Core ML conversion by Fluid Inference, CC-BY-4.0; integration adapted from MIT-licensed DScribe).
///
/// The model is downloaded on demand and loaded into memory ONLY when Voiceprint Lock is active.
enum VoiceprintSpeakerModel {
    static let revision = "7eab74f3463c736418d0eb10296261ae581146c9"
    private static let baseURL = "https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/\(revision)/"
    private static let files = [
        "FBank.mlmodelc/analytics/coremldata.bin",
        "FBank.mlmodelc/coremldata.bin",
        "FBank.mlmodelc/metadata.json",
        "FBank.mlmodelc/model.mil",
        "FBank.mlmodelc/weights/weight.bin",
        "Embedding.mlmodelc/analytics/coremldata.bin",
        "Embedding.mlmodelc/coremldata.bin",
        "Embedding.mlmodelc/metadata.json",
        "Embedding.mlmodelc/model.mil",
        "Embedding.mlmodelc/weights/weight.bin",
    ]

    static let sampleRate = 16_000

    static var rootDirectory: URL {
        AppDirectories.downloads.appendingPathComponent("VoiceprintLock", isDirectory: true)
    }

    static var modelDirectory: URL {
        rootDirectory.appendingPathComponent("speaker-7eab74f", isDirectory: true)
    }

    private static let lock = NSLock()
    private static var fbankModel: MLModel?
    private static var embeddingModel: MLModel?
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
            guard let url = URL(string: baseURL + rel) else {
                throw NSError(
                    domain: "VoiceprintSpeakerModel",
                    code: 10,
                    userInfo: [NSLocalizedDescriptionKey: "Invalid download URL for \(rel)"]
                )
            }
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
            try fm.moveItem(at: tempFile, to: dst)
            progress(Double(idx + 1) / Double(files.count))
        }

        unload()
        if fm.fileExists(atPath: modelDirectory.path) {
            try fm.removeItem(at: modelDirectory)
        }
        try fm.moveItem(at: tmpDir, to: modelDirectory)
        logger.notice("Voiceprint CoreML speaker model downloaded to \(modelDirectory.path, privacy: .public)")
    }

    static func deleteModel() {
        unload()
        try? FileManager.default.removeItem(at: modelDirectory)
    }

    static func load() throws {
        lock.lock()
        defer { lock.unlock() }
        if fbankModel != nil && embeddingModel != nil { return }

        guard isDownloaded else {
            throw NSError(
                domain: "VoiceprintSpeakerModel",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "Speaker model is not downloaded"]
            )
        }

        let fbankCfg = MLModelConfiguration()
        fbankCfg.computeUnits = .cpuOnly
        let fbank = try MLModel(
            contentsOf: modelDirectory.appendingPathComponent("FBank.mlmodelc"),
            configuration: fbankCfg
        )

        let embCfg = MLModelConfiguration()
        embCfg.computeUnits = .all
        let emb = try MLModel(
            contentsOf: modelDirectory.appendingPathComponent("Embedding.mlmodelc"),
            configuration: embCfg
        )

        fbankModel = fbank
        embeddingModel = emb
        logger.notice("Voiceprint CoreML speaker model loaded")
    }

    static func unload() {
        lock.lock()
        fbankModel = nil
        embeddingModel = nil
        lock.unlock()
    }

    /// Computes an L2-normalized speaker embedding vector for 16 kHz mono Float32 samples in [-1, 1].
    static func embed(_ samples: [Float]) throws -> [Float] {
        guard !samples.isEmpty else {
            throw NSError(
                domain: "VoiceprintSpeakerModel",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Empty audio samples"]
            )
        }
        try load()

        lock.lock()
        let fbank = fbankModel
        let emb = embeddingModel
        lock.unlock()

        guard let fbank, let emb else {
            throw NSError(
                domain: "VoiceprintSpeakerModel",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Speaker models not loaded"]
            )
        }

        // Fixed 10s (160,000 samples) input required by FBank.mlmodelc; tile shorter audio.
        let targetCount = 160_000
        var buf = [Float](repeating: 0, count: targetCount)
        if samples.count >= targetCount {
            buf.replaceSubrange(0..<targetCount, with: samples.suffix(targetCount))
        } else {
            var offset = 0
            while offset < targetCount {
                let n = min(samples.count, targetCount - offset)
                buf.replaceSubrange(offset..<(offset + n), with: samples.prefix(n))
                offset += n
            }
        }

        let audioArr = try MLMultiArray(shape: [1, 1, NSNumber(value: targetCount)], dataType: .float32)
        let audioPtr = audioArr.dataPointer.assumingMemoryBound(to: Float.self)
        buf.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                audioPtr.update(from: base, count: targetCount)
            }
        }

        let fbankIn = try MLDictionaryFeatureProvider(dictionary: ["audio": MLFeatureValue(multiArray: audioArr)])
        let fbankOut = try fbank.prediction(from: fbankIn)
        guard let fbankFeatures = fbankOut.featureValue(for: "fbank_features")?.multiArrayValue else {
            throw NSError(
                domain: "VoiceprintSpeakerModel",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Missing fbank_features output"]
            )
        }

        let weightsCount = 589
        let weightsArr = try MLMultiArray(shape: [1, NSNumber(value: weightsCount)], dataType: .float32)
        let wPtr = weightsArr.dataPointer.assumingMemoryBound(to: Float.self)
        for i in 0..<weightsCount { wPtr[i] = 1.0 }

        let embIn = try MLDictionaryFeatureProvider(dictionary: [
            "fbank_features": MLFeatureValue(multiArray: fbankFeatures),
            "weights": MLFeatureValue(multiArray: weightsArr),
        ])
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
