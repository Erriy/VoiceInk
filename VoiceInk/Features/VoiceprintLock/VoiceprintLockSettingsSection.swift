import SwiftData
import SwiftUI

/// Optional, toggleable Voiceprint Lock settings section displayed in Audio Settings.
@MainActor
struct VoiceprintLockSettingsSection: View {
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var service = VoiceprintLockService.shared

    private enum PromptSourceTab: String, CaseIterable {
        case history = "我的历史语句"
        case builtin = "内置多场景模板"
    }

    @State private var promptSource: PromptSourceTab = .history
    @State private var historyPrompts: [VoiceprintReadingPrompt] = []
    @State private var selectedPromptID: String = ""
    @State private var isPromptPickerExpanded = false

    private var activePrompts: [VoiceprintReadingPrompt] {
        switch promptSource {
        case .history:
            return historyPrompts.isEmpty ? VoiceprintPromptLibrary.builtinTemplates : historyPrompts
        case .builtin:
            return VoiceprintPromptLibrary.builtinTemplates
        }
    }

    private var currentPrompt: VoiceprintReadingPrompt {
        activePrompts.first(where: { $0.id == selectedPromptID })
            ?? activePrompts.first
            ?? VoiceprintPromptLibrary.builtinTemplates[0]
    }

    var body: some View {
        SettingsSection(
            footer: "可选插件（默认关闭）。采用 3D-Speaker CAM++ v2 CoreML 声纹引擎（~20 MB，~3.2ms/块）+ 可选阿里 MossFormer2 Metal GPU 人声抠图（~112 MB FP16）；纯本人录音原样透传零损耗，关闭时不占内存且完全恢复原版流程。"
        ) {
            // 1. Master ON/OFF toggle
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("启用声纹锁（仅识别我的声音）")
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Toggle("", isOn: $service.isEnabled)
                    .labelsHidden()
                    .disabled(!service.hasVoiceprint || !service.isModelDownloaded || service.isBusy)
            }

            // 2. Voiceprint enrollment, manual append & reset controls
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if service.isEnrolling {
                        let elapsed = Int(service.enrollmentElapsed)
                        let maxSec = Int(service.activeEnrollmentDuration)
                        let label = service.activeEnrollmentKind == .initial ? "正在录制主声纹" : "正在追加状态样本"
                        let canFinish = service.enrollmentElapsed >= service.activeMinEarlyStopDuration
                        let hint = canFinish
                            ? "已录 \(elapsed) 秒（读完随时点「完成录制」，上限 \(maxSec) 秒）"
                            : "已录 \(elapsed) 秒（至少 \(Int(service.activeMinEarlyStopDuration)) 秒，不着急慢慢读）"
                        Text("\(label) · \(hint)")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.red)
                    } else if service.isDownloadingModel {
                        Text("正在下载本地声纹模型… \(Int((service.downloadProgress * 100).rounded()))%")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if service.isProcessingEnrollment {
                        Text("正在提取本地声纹向量…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(voiceprintSummary)
                            .font(.subheadline)
                            .foregroundStyle(service.hasVoiceprint ? .primary : .secondary)
                    }

                    Spacer()

                    if service.isEnrolling {
                        Button("完成录制") {
                            service.finishEnrollment()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(service.enrollmentElapsed < service.activeMinEarlyStopDuration)

                        Button("取消") {
                            service.cancelEnrollment()
                        }
                    } else {
                        Button(service.hasVoiceprint ? "重录主声纹" : "录制我的声纹") {
                            refreshPromptsIfNeeded()
                            service.startEnrollment(kind: .initial)
                        }
                        .disabled(service.isBusy)

                        if service.hasVoiceprint {
                            Button("追加样本") {
                                refreshPromptsIfNeeded()
                                service.startEnrollment(kind: .appendSample)
                            }
                            .help("在安静环境下补充当前麦克风、轻声或换耳机后的声音状态（最多 6 个子模板，随时可点完成录制）")
                            .disabled(service.isBusy)

                            if service.subPrototypeCount > 0 {
                                Button("清空学习记录") {
                                    service.resetLearnedPrototypes()
                                }
                                .help("清空所有自动/手动追加的子模板，恢复为纯初始主声纹")
                                .disabled(service.isBusy)
                            }

                            Button("删除声纹") {
                                service.removeVoiceprint()
                            }
                            .disabled(service.isBusy)
                        }
                    }
                }

                // Smart reading prompt card: always visible while enrolling, collapsible preview otherwise
                if service.isEnrolling || isPromptPickerExpanded {
                    readingPromptCard
                } else {
                    HStack(spacing: 8) {
                        Text("朗读文案：\(currentPrompt.badge) · \(currentPrompt.title)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Spacer()

                        Button("选择 / 预览文案") {
                            refreshPromptsIfNeeded()
                            isPromptPickerExpanded = true
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }

                if service.isEnrolling {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.secondary.opacity(0.2))
                            Capsule()
                                .fill(Color.accentColor)
                                .frame(width: max(6, geo.size.width * CGFloat(service.enrollmentAudioLevel)))
                        }
                    }
                    .frame(height: 6)
                }

                if service.needsReEnrollmentForModelUpgrade && !service.isEnrolling {
                    Text("已升级为更精准的 CAM++ v2 CoreML 声纹引擎（速度翻倍、中英文区分度大幅提升），请点击「录制我的声纹」重新注册一次主声纹即可开启。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                if let msg = service.statusMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                if let err = service.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            // 3. AI Speech Separation (MossFormer2 Metal GPU FP16) — 3-way mode
            VStack(alignment: .leading, spacing: 8) {
                SettingsPicker(
                    "AI 人声抠图（MossFormer2 · Metal GPU）",
                    selection: $service.separationMode,
                    options: VoiceprintLockService.SeparationMode.allCases,
                    title: { $0.displayName }
                )
                .disabled(!service.hasVoiceprint || !service.isEnabled || service.isBusy)

                Text(service.separationMode.shortDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    if service.isDownloadingSeparationModel {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(service.separationDownloadStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ProgressView(value: service.separationDownloadProgress)
                        }
                    } else if service.isSeparationModelDownloaded {
                        let mb = String(format: "%.0f MB", Double(service.separationModelSizeBytes) / 1_000_000.0)
                        Text("MossFormer2 本地模型已就绪（FP16 · \(mb) · Apple Silicon Metal GPU）")
                            .font(.caption)
                            .foregroundStyle(.green)
                        Spacer()
                        Button("清理模型") {
                            service.deleteSeparationModel()
                        }
                        .controlSize(.small)
                        .disabled(service.isBusy)
                    } else {
                        Text(
                            service.separationMode == .off
                                ? "按需下载（~112 MB FP16），可把强外放视频/同事重叠声中的本人音色单独抠出。"
                                : "尚未下载 MossFormer2 模型（~112 MB FP16），下载完成后立即生效。"
                        )
                        .font(.caption)
                        .foregroundStyle(service.separationMode == .off ? Color.secondary : Color.orange)
                        Spacer()
                        Button("下载抠图模型") {
                            service.downloadSeparationModel()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(service.isBusy)
                    }
                }
            }

            // 4. Office-safe continuous auto-learning switch (Default OFF)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动学习我的声纹变化（办公室防污染模式）")
                    Text("默认关闭。开启后仅在 0 旁人干扰、≥3 秒、近讲清晰、逐块 ≥0.52 且锁定初始主声纹 (0.58~0.86) 时才自动追加子模板（最多 \(VoiceprintLockService.maxSubPrototypes) 个，可随时一键清空）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Toggle("", isOn: $service.isAutoLearnEnabled)
                    .labelsHidden()
                    .disabled(!service.hasVoiceprint || !service.isEnabled || service.isBusy)
            }

            // 4. Strictness slider (threshold)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("声纹匹配严格度（阈值）")
                    Spacer()
                    Text(String(format: "%.2f", service.threshold))
                        .font(.body.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Slider(
                    value: Binding(
                        get: { Double(service.threshold) },
                        set: { service.threshold = Float($0) }
                    ),
                    in: 0.20...0.65,
                    step: 0.01
                )
                .disabled(!service.hasVoiceprint)

                HStack {
                    Text("宽松 (0.20 · 防误切短句)")
                    Spacer()
                    Text("推荐 0.38")
                    Spacer()
                    Text("严格 (0.65 · 强力拦截)")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            // 5. Blocked notification toggle & diagnostic feedback
            Toggle("拦截非本人声音时弹出提示", isOn: $service.notifyWhenBlocked)
                .disabled(!service.isEnabled)

            if service.lastFilterSummary != nil || service.lastLearnSummary != nil {
                VStack(alignment: .leading, spacing: 3) {
                    if let summary = service.lastFilterSummary {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let learn = service.lastLearnSummary {
                        Text(learn)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            HStack(spacing: 6) {
                Text("Voiceprint Lock (插件)")
                Text(service.isActive ? "已开启" : "已关闭")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (service.isActive ? Color.green : Color.secondary).opacity(0.15),
                        in: Capsule()
                    )
                    .foregroundStyle(service.isActive ? .green : .secondary)
            }
        } accessory: {
            EmptyView()
        }
        .onAppear {
            service.refreshState()
            refreshPrompts(preserveSelection: true)
        }
    }

    // MARK: - Smart Reading Prompt Card

    @ViewBuilder
    private var readingPromptCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("", selection: $promptSource) {
                    ForEach(PromptSourceTab.allCases, id: \.self) { tab in
                        let label = tab == .history && !historyPrompts.isEmpty
                            ? "\(tab.rawValue) (\(historyPrompts.count))"
                            : tab.rawValue
                        Text(label).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 270)
                .onChange(of: promptSource) { _, _ in
                    selectedPromptID = activePrompts.first?.id ?? ""
                }

                Spacer()

                Button("换一条") {
                    cyclePrompt()
                }
                .controlSize(.small)

                if !service.isEnrolling {
                    Button("收起") {
                        isPromptPickerExpanded = false
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }

            if promptSource == .history && historyPrompts.isEmpty {
                Text("暂无足够长度的历史转写记录，已自动切换为内置中英混杂模板；日常多用几次后即可直接挑选你说过的话。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    Menu {
                        ForEach(activePrompts) { item in
                            Button {
                                selectedPromptID = item.id
                            } label: {
                                let prefix = item.id == currentPrompt.id ? "✓ " : ""
                                Text("\(prefix)[\(item.badge)] \(item.title)")
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("[\(currentPrompt.badge)] \(currentPrompt.title)")
                                .font(.caption)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                        }
                    }
                    .menuStyle(.borderlessButton)

                    Spacer()

                    if promptSource == .history {
                        Button("刷新历史") {
                            refreshPrompts(preserveSelection: false)
                        }
                        .buttonStyle(.link)
                        .font(.caption2)
                    }
                }
            }

            Text(
                service.isEnrolling
                    ? (service.activeEnrollmentKind == .initial
                        ? "请用平时正常音量和语速朗读："
                        : "请保持安静背景，用要补充的麦克风或语速/轻声状态朗读：")
                    : "朗读参考文案（可点击「录制我的声纹」或「追加样本」照着读）："
            )
            .font(.caption2)
            .foregroundStyle(.secondary)

            Text("「\(currentPrompt.text)」")
                .font(.callout)
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(.vertical, 4)
    }

    private func refreshPromptsIfNeeded() {
        if historyPrompts.isEmpty {
            refreshPrompts(preserveSelection: true)
        }
    }

    private func refreshPrompts(preserveSelection: Bool) {
        let fetched = VoiceprintPromptLibrary.buildHistoryPrompts(from: modelContext)
        historyPrompts = fetched
        if fetched.isEmpty {
            promptSource = .builtin
        } else if !preserveSelection || selectedPromptID.isEmpty {
            promptSource = .history
        }

        if !preserveSelection || !activePrompts.contains(where: { $0.id == selectedPromptID }) {
            selectedPromptID = activePrompts.first?.id ?? ""
        }
    }

    private func cyclePrompt() {
        let list = activePrompts
        guard !list.isEmpty else { return }
        if let idx = list.firstIndex(where: { $0.id == currentPrompt.id }) {
            selectedPromptID = list[(idx + 1) % list.count].id
        } else {
            selectedPromptID = list[0].id
        }
    }

    private var statusSubtitle: String {
        if !service.hasVoiceprint {
            return "请先点击下方「录制我的声纹」完成一次注册，之后可随时开关。"
        }
        if !service.isModelDownloaded {
            return "本地 CAM++ v2 CoreML 声纹模型未下载，录制时会自动下载（约 20 MB）。"
        }
        return service.isEnabled
            ? "当前生效：转写前自动校验本地声纹，旁人声音将被拦截或静音。"
            : "当前已关闭：不加载声纹模型，完全使用原版 VoiceInk 流程。"
    }

    private var voiceprintSummary: String {
        if let profile = service.profile {
            let sizeMB = Double(service.modelSizeBytes) / (1024 * 1024)
            let formattedDate = profile.createdAt.formatted(date: .abbreviated, time: .shortened)
            return String(
                format: "已注册主声纹（%.1f 秒 · %@）· 子模板 %d/%d · 模型 %.1f MB",
                profile.durationSeconds,
                formattedDate,
                profile.prototypes.count,
                VoiceprintLockService.maxSubPrototypes,
                sizeMB
            )
        }
        if service.isModelDownloaded {
            let sizeMB = Double(service.modelSizeBytes) / (1024 * 1024)
            return String(format: "模型已就绪（%.1f MB），尚未录制声纹", sizeMB)
        }
        return "尚未录制声纹（首次录制会自动下载约 20 MB 本地 CAM++ v2 模型）"
    }
}
