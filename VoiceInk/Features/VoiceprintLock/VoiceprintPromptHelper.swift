import Foundation
import SwiftData

/// Represents a selectable reading prompt for voiceprint enrollment / sample appending.
struct VoiceprintReadingPrompt: Identifiable, Equatable {
    enum Source: String {
        case historyCombo = "历史智能组合"
        case historySingle = "我的历史记录"
        case builtin = "内置模板"
    }

    let id: String
    let title: String
    let badge: String
    let text: String
    let source: Source
}

/// Builds phonetically diverse, Chinese/English-mixed reading prompts from the user's
/// own VoiceInk transcription history plus curated multi-scenario built-in templates.
@MainActor
enum VoiceprintPromptLibrary {

    static let builtinTemplates: [VoiceprintReadingPrompt] = [
        VoiceprintReadingPrompt(
            id: "builtin-tech-mixed",
            title: "中英混杂 · 工作与技术口述",
            badge: "中英混杂",
            text: "今天下午我先把 VoiceInk 的 PR 和 CoreML 声纹过滤跑一遍 benchmark，顺便检查一下 DeepSeek API 的日志，确认没问题后再 merge 到 main 分支。",
            source: .builtin
        ),
        VoiceprintReadingPrompt(
            id: "builtin-short-commands",
            title: "高频短指令 + 停顿节奏",
            badge: "短句停顿",
            text: "好的，确认发送。等一下，先把这个文件备份好。帮我看看报错原因是什么？没问题，直接提交吧，辛苦了！",
            source: .builtin
        ),
        VoiceprintReadingPrompt(
            id: "builtin-tones-dialogue",
            title: "日常对话 · 高低语调与疑问",
            badge: "多语调",
            text: "周末天气怎么样，要不要出去走走？其实我觉得这个方案比之前稳多了，你觉得呢？如果办公室周围比较吵，调高一点阈值应该就刚刚好。",
            source: .builtin
        ),
        VoiceprintReadingPrompt(
            id: "builtin-numbers-time",
            title: "数字时间 · 全音素覆盖",
            badge: "数字节奏",
            text: "明天上午九点半到十一点四十五开产品评审会，需要同步 3 个核心指标、15 秒声纹注册流程，以及 2026 年第四季度的上线排期。",
            source: .builtin
        ),
        VoiceprintReadingPrompt(
            id: "builtin-bilingual",
            title: "中英双语切换 · 流畅过渡",
            badge: "双语切换",
            text: "这个需求的核心目标很简单，we want local speaker verification to filter out background chatter automatically, 这样在开放式办公环境下也能放心用语音输入。",
            source: .builtin
        ),
    ]

    /// Fetches completed history transcriptions and builds smart, acoustically diverse prompt options.
    static func buildHistoryPrompts(from modelContext: ModelContext) -> [VoiceprintReadingPrompt] {
        var descriptor = FetchDescriptor<Transcription>(
            sortBy: [SortDescriptor(\Transcription.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = 120

        guard let records = try? modelContext.fetch(descriptor), !records.isEmpty else {
            return []
        }

        // Keep clean, completed transcripts with meaningful text.
        struct Candidate {
            let id: UUID
            let text: String
            let timestamp: Date
            let hasCJK: Bool
            let hasLatin: Bool
            let hasDigits: Bool
            let hasQuestionOrExclaim: Bool
            let diversityScore: Int
        }

        var seenNormalized = Set<String>()
        var candidates: [Candidate] = []

        for item in records {
            if let status = item.transcriptionStatus, status != TranscriptionStatus.completed.rawValue {
                continue
            }
            let raw = item.text
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard raw.count >= 10,
                raw != Transcription.canceledTranscriptionText,
                !raw.hasPrefix("Transcription Failed:")
            else {
                continue
            }

            let compact = raw.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            let dedupKey = compact.lowercased()
            guard seenNormalized.insert(dedupKey).inserted else { continue }

            let hasCJK = containsCJK(compact)
            let hasLatin = containsLatinWord(compact)
            let hasDigits = compact.rangeOfCharacter(from: .decimalDigits) != nil
            let hasToneMark = compact.contains("？") || compact.contains("?") || compact.contains("！") || compact.contains("!")

            var score = 0
            if hasCJK && hasLatin { score += 50 }       // Strong priority: real Chinese+English code-switching!
            else if hasCJK || hasLatin { score += 15 }
            if hasDigits { score += 10 }
            if hasToneMark { score += 10 }
            if (22...90).contains(compact.count) { score += 20 }
            else if (12...140).contains(compact.count) { score += 10 }

            candidates.append(
                Candidate(
                    id: item.id,
                    text: compact,
                    timestamp: item.timestamp,
                    hasCJK: hasCJK,
                    hasLatin: hasLatin,
                    hasDigits: hasDigits,
                    hasQuestionOrExclaim: hasToneMark,
                    diversityScore: score
                )
            )
        }

        guard !candidates.isEmpty else { return [] }

        let ranked = candidates.sorted {
            if $0.diversityScore != $1.diversityScore {
                return $0.diversityScore > $1.diversityScore
            }
            return $0.timestamp > $1.timestamp
        }

        var prompts: [VoiceprintReadingPrompt] = []

        // 1. Smart combo prompt: stitch 2~3 diverse history sentences into a ~60-95 char reading block
        //    covering mixed Chinese/English + different sentence styles.
        if ranked.count >= 2 {
            var picked: [Candidate] = []
            var totalChars = 0

            // First pick the highest-scoring mixed/diverse candidate (up to 65 chars).
            for cand in ranked where cand.text.count <= 75 {
                if picked.isEmpty {
                    picked.append(cand)
                    totalChars += cand.text.count
                    continue
                }
                if totalChars >= 55 && picked.count >= 2 { break }
                if picked.count >= 3 { break }
                if totalChars + cand.text.count <= 115 {
                    picked.append(cand)
                    totalChars += cand.text.count
                }
            }

            if picked.count >= 2 {
                let joined = picked.map { ensureSentenceEnd($0.text) }.joined(separator: " ")
                let hasMixed = picked.contains { $0.hasCJK && $0.hasLatin }
                    || (picked.contains { $0.hasCJK } && picked.contains { $0.hasLatin })
                prompts.append(
                    VoiceprintReadingPrompt(
                        id: "history-smart-combo",
                        title: "智能组合（你的 \(picked.count) 条真实历史）",
                        badge: hasMixed ? "历史 · 中英混杂" : "历史组合",
                        text: joined,
                        source: .historyCombo
                    )
                )
            }
        }

        // 2. Individual real history sentences (top 12 most diverse recent sentences).
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"

        for cand in ranked.prefix(12) {
            let preview = cand.text.count > 22 ? String(cand.text.prefix(22)) + "…" : cand.text
            let badge: String
            if cand.hasCJK && cand.hasLatin {
                badge = "中英混杂"
            } else if cand.hasLatin {
                badge = "英文"
            } else {
                badge = "中文"
            }
            prompts.append(
                VoiceprintReadingPrompt(
                    id: "history-\(cand.id.uuidString)",
                    title: "\(formatter.string(from: cand.timestamp)) · \(preview)",
                    badge: badge,
                    text: cand.text,
                    source: .historySingle
                )
            )
        }

        return prompts
    }

    private static func containsCJK(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value) {
                return true
            }
        }
        return false
    }

    private static func containsLatinWord(_ text: String) -> Bool {
        var run = 0
        for scalar in text.unicodeScalars {
            if (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value) {
                run += 1
                if run >= 2 { return true }
            } else {
                run = 0
            }
        }
        return false
    }

    private static func ensureSentenceEnd(_ text: String) -> String {
        guard let last = text.last else { return text }
        if "。！？.!?".contains(last) {
            return text
        }
        return text + "。"
    }
}
