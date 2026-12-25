import Foundation
import Testing
@testable import VoiceInk

private final class MockUnifiedModel: UnifiedModel, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var loadCount = 0
    private(set) var resetCount = 0
    private(set) var cleanupCount = 0

    func loadModels(from directory: URL) async throws {
        lock.withLock { loadCount += 1 }
    }

    func reset() async throws {
        lock.withLock { resetCount += 1 }
    }

    func cleanup() async {
        lock.withLock { cleanupCount += 1 }
    }
}

struct MemoryManagementTests {
    @Test func mossFormer2ShortClipRunsSinglePass() throws {
        let input = (0..<1_000).map { Float(sin(Double($0) * 0.01)) }
        var chunkCalls = 0
        let (s0, s1) = try VoiceprintMossFormer2Model.separateChunked(
            samples16k: input,
            maxSinglePass: 2_000,
            chunkLength: 1_000,
            overlapLength: 200
        ) { chunk in
            chunkCalls += 1
            return (chunk, chunk.map { -$0 })
        }

        #expect(chunkCalls == 1)
        #expect(s0 == input)
        #expect(s1.count == input.count)
    }

    @Test func mossFormer2LongClipAlignsSwappedSpeakerPermutations() throws {
        // Two orthogonal synthetic speaker signals (different frequencies) over 3.0 s @ 16 kHz.
        let total = 48_000
        let spkA = (0..<total).map { i in Float(sin(2.0 * .pi * 220.0 * Double(i) / 16_000.0)) }
        let spkB = (0..<total).map { i in Float(0.7 * sin(2.0 * .pi * 660.0 * Double(i) / 16_000.0)) }
        let mixed = zip(spkA, spkB).map(+)

        // Simulate a chunked separator that arbitrarily swaps stem order on odd chunks.
        let chunkLen = 16_000
        let overlapLen = 4_000
        let hop = chunkLen - overlapLen
        var chunkIndex = 0

        let (out0, out1) = try VoiceprintMossFormer2Model.separateChunked(
            samples16k: mixed,
            maxSinglePass: 20_000,
            chunkLength: chunkLen,
            overlapLength: overlapLen
        ) { chunk in
            let start = chunkIndex * hop
            let end = start + chunk.count
            let aSlice = Array(spkA[start..<end])
            let bSlice = Array(spkB[start..<end])
            let shouldSwap = (chunkIndex % 2 == 1)
            chunkIndex += 1
            return shouldSwap ? (bSlice, aSlice) : (aSlice, bSlice)
        }

        #expect(chunkIndex >= 3)
        #expect(out0.count == total)
        #expect(out1.count == total)

        var maxErrA: Float = 0
        var maxErrB: Float = 0
        for i in 0..<total {
            maxErrA = max(maxErrA, abs(out0[i] - spkA[i]))
            maxErrB = max(maxErrB, abs(out1[i] - spkB[i]))
        }
        #expect(maxErrA < 1e-4)
        #expect(maxErrB < 1e-4)
    }

    @MainActor
    @Test func unifiedModelCacheUnloadsAndReloadsCleanly() async throws {
        var created: [MockUnifiedModel] = []
        let cache = UnifiedModelCache<MockUnifiedModel> {
            let model = MockUnifiedModel()
            created.append(model)
            return model
        }

        #expect(!cache.isLoaded)

        let first = try await cache.acquire()
        #expect(cache.isLoaded)
        #expect(first.loadCount == 1)
        await cache.release(first)

        await cache.unload()
        #expect(!cache.isLoaded)
        #expect(first.cleanupCount == 1)

        // Calling unload again when already unloaded is a safe no-op.
        await cache.unload()
        #expect(first.cleanupCount == 1)

        // Subsequent acquire transparently reloads a fresh manager.
        let second = try await cache.acquire()
        #expect(cache.isLoaded)
        #expect(second !== first)
        #expect(created.count == 2)
        await cache.release(second)
        await cache.unload()
        #expect(second.cleanupCount == 1)

        // Prewarm loads via serialized access lock and unloads cleanly.
        try await cache.prewarm()
        #expect(cache.isLoaded)
        #expect(created.count == 3)
        await cache.unload()
        #expect(!cache.isLoaded)
        #expect(created[2].cleanupCount == 1)
    }
}
