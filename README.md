> **⚠️ Unofficial Community Fork / 非官方修改版声明**
>
> 本仓库 [`Erriy/VoiceInk`](https://github.com/Erriy/VoiceInk) 是基于 [`Beingpax/VoiceInk`](https://github.com/Beingpax/VoiceInk)（GPL-3.0）的个人增强修改版，**与原作者无官方关联**。如果您认可原版 VoiceInk，欢迎前往 [tryvoiceink.com](https://tryvoiceink.com) 支持原作者。
>
> 🤖 **想让 AI 一键帮你自动备份、编译、安装并配置？直接把 [`AI_SETUP_GUIDE.md`](AI_SETUP_GUIDE.md) 交给 Claude Code / Cursor / Antigravity / Codex 即可自动完成！**

## ✨ 本 Fork 新增特性（What's New）

在完整保留原版 VoiceInk 全部功能与配置的前提下，新增了以下面向**开放式办公室 / 防误触发 / 省 AI 润色费用**的增强能力：

1. **🎙️ 可选本地声纹锁插件（Voiceprint Lock，默认关闭）**
   - **完全可开关、零侵入**：默认关闭，关闭时不加载模型、不占内存、100% 走原版流程；支持在 **Audio 设置页** 和 **顶部菜单栏** 一键热开关。
   - **CAM++ v2 纯本地 CoreML 推理**：采用专为中文及短句优化的 **3D-Speaker CAM++ v2**（192 维声纹，原生支持 `0.4s–60s` 变长输入、无 10 秒硬拼失真），Apple Silicon 单块推理仅需 **~3.2 ms**，无云端上传、零额外第三方依赖。
   - **纯本人无损直通 + 0.5 秒精细柔化切片 + 弱背景音拦截**：
     - **纯本人无损直通**：未检测到旁人活动语音块时直接把原始 WAV 交给 ASR，首尾零切字、100% 保留完整语境；
     - **弱背景音严格拦截**：低至 `-52 dBFS` 的小声手机外放/远处同事说话也会严格校验，纯静音直接拦截；
     - **混合录音精细切除 + 可选 AI 人声抠图（阿里 MossFormer2 · Metal GPU FP16）**：
       - 常规模式采用 **`0.5s` 步长 + 居中 `1.5s` 上下文滑窗 + 双向滞回 + 50ms 能量谷自适应边界收紧 + `20ms` 余弦淡入淡出**；
       - 新增 **MossFormer2_SS_16K（纯 Swift `mlx-swift` Metal GPU FP16，~112 MB，零额外第三方依赖，Apache-2.0）** 支持 3 档切换：**智能混音挽救（默认推荐：平时安静说话 0 毫秒跳过，检测到外放或旁人混音时自动抠图救回）** / **始终开启（M1 Pro / M4 / M5 等高配芯片推荐，每次先抠出本人独立音轨，抗同秒重叠最稳）** / **关闭**；完整兼容 **Cohere Transcribe 2.0 中文批处理兜底**、Parakeet、Whisper 及云端转写模型。

2. **🧠 办公室防污染多原型持续学习（默认关闭）**
   - **不可变主声纹 + 最多 6 个子模板（LRU）**：最初录制的干净主声纹永远只读不被覆盖，支持跨麦克风（如 MacBook 麦 ↔ iPhone/耳机麦）与轻声状态。
   - **6 重办公室防污染护栏**（开启「自动学习」时生效）：零旁人过滤块（`dropped == 0`）、有效人声 `≥ 3 秒`、近讲清晰（`RMS ≥ -32 dBFS`）、逐块得分 `≥ 0.52`、与不可变主声纹锁定 `0.58 ~ 0.86` 防漂移、30 秒冷却 + 上限 6 个。
   - **手动追加样本 & 一键重置**：不开自动学习也可以在安静环境下点 **「追加样本」** 手动补充新麦克风/轻声模板；随时可点 **「清空学习记录」** 1 秒还原为纯主声纹。

3. **📝 智能历史朗读文案库 & 从容录制体验**
   - 自动从你的 VoiceInk 历史转写记录中优先筛选**中英混杂、带数字和语调变化**的真实发言（并自动拼接 2~3 条做智能组合），同时内置 5 套多场景高音素覆盖模板，随时「换一条」。
   - 录制上限放宽至 **60 秒（主声纹）/ 45 秒（追加样本）**，正向计时，录满 6 秒 / 4 秒即可随时点 **「完成录制」**，不再赶时间。

4. **⌨️ `Fn` 组合键与媒体键防误触发 + 空文本不调 AI 润色**
   - 按住 `Fn`（或其他单修饰键快捷键）期间，只要再按下**任意普通键**、**系统媒体键**（`NX_SYSDEFINED`，如 `Fn + F10` 静音、`F11/F12` 音量、亮度等）或**叠加其他修饰键**（`Fn + Ctrl / Cmd`），无论按住多久（解除原版 1 秒窗口限制）都**瞬间取消录音**，不再误触发转写和调用 DeepSeek 等 AI 润色。
   - 转写结果为空文本时自动跳过 AI 润色调用，避免白耗 API 费用。

5. **🚫 禁止合盖/锁屏自动劫持 iPhone 连续互通麦克风（Audio Input 可选开关）**
   - 基于 CoreAudio 传输协议（`ccwl`/`ccwd`）精准识别 iPhone/iPad 连续互通麦克风，新增 **「禁止自动使用 iPhone 连续互通麦克风」** 与 **「严格仅用所选麦克风（不可用时不自动切换）」** 两个开关，避免 MacBook 合盖或锁屏时悄悄连上手机麦。

---

## 📦 新增依赖与开源协议声明（Dependencies & Licenses）

本仓库整体继续遵循 **GNU General Public License v3.0 ([LICENSE](LICENSE))**。完整第三方版权与许可文本见 **[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)**：

| 项目 / 模型 | 用途 | 协议 | 说明 |
| :--- | :--- | :--- | :--- |
| [Beingpax/VoiceInk](https://github.com/Beingpax/VoiceInk) | 上游主项目 | **GPL-3.0** | 保留全部原始版权与许可证 |
| [jnikhil652/dscribe](https://github.com/jnikhil652/dscribe) | 参考改编流式 `VoiceGate` 滑窗门控设计 | **MIT** | `Copyright (c) 2026 Buildverse`，MIT 与 GPL-3.0 兼容 |
| [FluidInference/campplus-coreml](https://huggingface.co/FluidInference/campplus-coreml)（基于阿里 3D-Speaker / FunASR **CAM++** `iic/speech_campplus_sv_zh-cn_16k-common`） | 本地 CoreML 声纹提取模型（`CamPlusPreprocessor_v2.mlmodelc` + `CamPlusPlus_v2.mlmodelc`，约 20 MB） | **FunASR Model License** | **不打包进 Git 仓库**，仅在启用功能时于用户本机按需下载 |
| [modelscope/ClearerVoice-Studio](https://github.com/modelscope/ClearerVoice-Studio) / [iazShadow/mossformer2-ss-16k-onnx](https://huggingface.co/iazShadow/mossformer2-ss-16k-onnx)（**MossFormer2_SS_16K**） | 可选本地 Metal GPU（`mlx-swift` FP16）双人声分离抠图模型（转换后约 112 MB） | **Apache-2.0** | 与 GPL-3.0 完全兼容；**不打包进 Git 仓库**，支持 8 路并发按需下载并纯 Swift 本地转 FP16 |

---

## 📊 实测效果参考（Apple Silicon + CAM++ v2 CoreML + Cohere Transcribe 2.0 + DeepSeek）

| 测试场景 | 实测表现（19 条真实录音基准对比） |
| :--- | :--- |
| **推理耗时** | Apple Silicon CoreML 声纹打分仅 **~3.2 ms / 块**（10 秒录音总过滤耗时 < 0.07 秒）；MossFormer2 Metal GPU 抠图（M4/M5 Pro 约 1–2 秒） |
| **本人正常/轻声/中英混杂/纯英文/极短口令** | 整段相似度 **`0.59 ~ 0.87`**（2 字极短口令「好的」达 **`0.590`**）；所有 0.5s 有效语音块 **100% 通过**（最低 `0.43`），且纯本人录音走无损直通不丢开头字 |
| **手机外放 / 旁人语音（含 -46 dB 小声外放）** | 整段相似度 **`≤ 0.264`**（所有 0.5s 块最高 `0.349`），与本人分差拉大至 **`+0.326`**（零重叠），默认阈值 **`0.38`** 下 **100% 拦截** |
| **夹心混音（外放 → 本人 → 外放，多段穿插）** | 0.5s 居中滑窗呈清晰方波分离（外放 `≤ 0.29` / 本人 `0.60 ~ 0.76`），配合 50ms 能量谷自适应缓冲与 20ms 淡入淡出精准掐头去尾、不切字、无爆音 |
| **同秒重叠强外放（开启阿里 MossFormer2 始终开启 / 智能挽救）** | 纯 Swift `mlx-swift` Metal GPU FP16 约 **1 秒**将本人轨（`0.74~0.82`）与外放轨（`0.08~0.12`）彻底剥离，原本 100% 乱码/被吞噬的录音逐字救回 |
| **`Fn + F10` / `Fn + 方向键` / `Fn + Ctrl` / 手抖 0.3s** | 100% 即时取消，零转写、零 AI 润色消耗，状态机不卡死 |

---

## 🚀 快速使用说明

1. **自动编译安装（推荐）**：直接把 **[AI_SETUP_GUIDE.md](AI_SETUP_GUIDE.md)** 喂给你的 AI 助手自动完成备份、编译、模型预下载、安装与全套配置（内含 **Cohere Transcribe 2.0 + DeepSeek 润色 + `Fn` 按住说话 + 声纹锁录制与 4 步验收** 完整步骤）；或参考原版 [BUILDING.md](BUILDING.md) 使用 Xcode 本地构建。
2. **推荐模型组合**：本地转写推荐 **`Cohere Transcribe 2.0`**（纯离线，中文/中英混杂准确率高），AI 润色可接入你自己的 **DeepSeek**（Custom OpenAI 兼容接口 `https://api.deepseek.com/v1/chat/completions`），快捷键设为 **`Fn` + Push to Talk（按住说话）**。
3. **注册主声纹**：打开 VoiceInk → 左侧 **Audio** → **Voiceprint Lock (插件)** → 可点「选择 / 预览文案」挑历史语句或内置模板 → 点 **「录制我的声纹」**（最长 60 秒，满 6 秒随时可点「完成录制」）。
4. **随时开关与调优**：在 **Audio 设置页** 或 **顶部菜单栏** 一键开启/关闭 **「声纹锁（仅识别我的声音）」**；默认阈值 **`0.38`**（安全区间 `0.35 ~ 0.42`），换麦或轻声可用 **「追加样本」** 或开启 **「自动学习（办公室防污染模式）」**，随时可一键 **「清空学习记录」**。
5. **AI 人声抠图（MossFormer2）按芯片选择建议**：
   - **M4 / M5 Pro & Max**（5 秒约 `~1.2s`，10 秒约 `~2.3s`）：可放心选 **「始终开启」**，或用默认 **「智能混音挽救」**；
   - **M1 / M2 / M3 Pro & Max**（5 秒约 `1.5~2.5s`）：**「智能混音挽救」** 或 **「始终开启」** 均可；
   - **M1 / M2 基础版（如 8 GB Air）**（5 秒约 `2.5~4.5s`）：推荐保持默认 **「智能混音挽救」**（安静 0 延迟，仅外放混音时触发）；
   - **Intel Mac**：建议 **「关闭」**，仅使用 CAM++ v2 声纹锁。

### ⚠️ 常见问题与重新编译后的权限排查（必读）

- **重新编译安装后 `Fn` 快捷键失灵 / 无法自动粘贴 / 麦克风无声**：本地自签名（ad-hoc `-`）重编后 App 签名哈希会变化，macOS 隐私列表里原先勾选的旧记录会变成“看着勾着但实际失效”的状态。请打开 **系统设置 → 隐私与安全性 → 辅助功能（Accessibility）**，**先选中旧的 `VoiceInk` 点左下角 `-` 号彻底删除**，再点 **`+` 号重新添加 `/Applications/VoiceInk.app` 并打开开关**（麦克风权限异常时同理重授，或重启 App 触发弹窗）。
- **升级模型后提示需重录声纹**：新版 CAM++ v2 为 192 维声纹（不兼容早期 256 维声纹文件），在 Audio → Voiceprint Lock 重新点一次 **「录制我的声纹」** 即可。
- **首次开启 MossFormer2 有约 4 秒预热**：首次加载会在后台编译一次 Metal 着色器（仅一次），后续分离即恢复正常速度。
- **高频专业词偶发谐音（如 `声纹锁` / `warning`）**：在左侧 **Dictionary → Vocabulary** 批量添加常用中英术语即可显著提升准确度。

---

<!-- Original Upstream VoiceInk README below -->

<div align="center">
  <img src="VoiceInk/Assets.xcassets/AppIcon.appiconset/256-mac.png" width="180" height="180" />
  <h1>VoiceInk</h1>
  <p>Voice to text app for macOS to transcribe what you say to text almost instantly</p>

  [![License](https://img.shields.io/badge/License-GPL%20v3-blue.svg)](https://www.gnu.org/licenses/gpl-3.0)
  ![Platform](https://img.shields.io/badge/platform-macOS%2015.0%2B-brightgreen)
  [![GitHub release (latest by date)](https://img.shields.io/github/v/release/Beingpax/VoiceInk)](https://github.com/Beingpax/VoiceInk/releases)
  ![GitHub all releases](https://img.shields.io/github/downloads/Beingpax/VoiceInk/total)
  ![GitHub stars](https://img.shields.io/github/stars/Beingpax/VoiceInk?style=social)
  <p>
    <a href="https://tryvoiceink.com">Website</a> •
    <a href="https://www.youtube.com/@tryvoiceink">YouTube</a>
  </p>

  <a href="https://tryvoiceink.com">
    <img src="https://img.shields.io/badge/Download%20Now-Latest%20Version-blue?style=for-the-badge&logo=apple" alt="Download VoiceInk" width="250"/>
  </a>
</div>

---

VoiceInk is a native macOS application that transcribes what you say to text almost instantly. You can find all the information and download the app from [here](https://tryvoiceink.com). 

![VoiceInk Mac App](https://github.com/user-attachments/assets/12367379-83e7-48a6-b52c-4488a6a04bba)

After dedicating the past 5 months to developing this app, I've decided to open source it for the greater good. 

My goal is to make it **the most efficient and privacy-focused voice-to-text solution for macOS** that is a joy to use. While the source code is now open for experienced developers to build and contribute, purchasing a license helps support continued development and gives you access to automatic updates, priority support, and upcoming features.

## Features

- 🎙️ **Accurate Transcription**: Local AI models that transcribe your voice to text with 99% accuracy, almost instantly
- 🔒 **Privacy First**: 100% offline processing ensures your data never leaves your device
- ⚡ **Modes**: Intelligent app detection automatically applies your perfect pre-configured settings based on the app/ URL you're on
- 🧠 **Context Aware**: Smart AI that understands your screen content and adapts to the context
- 🎯 **Global Shortcuts**: Configurable keyboard or mouse shortcuts for quick recording and push-to-talk functionality
- 📝 **Personal Dictionary**: Train the AI to understand your unique terminology with custom words, industry terms, and smart text replacements
- 🔄 **Smart Modes**: Instantly switch between AI-powered modes optimized for different writing styles and contexts
- 🤖 **AI Assistant**: Built-in voice assistant mode for a quick chatGPT like conversational assistant

## Get Started

### Download
Get the latest version with a free trial from [tryvoiceink.com](https://tryvoiceink.com). Your purchase helps me work on VoiceInk full-time and continuously improve it with new features and updates.

#### Homebrew
Alternatively, you can install VoiceInk via `brew`:

```shell
brew install --cask voiceink
```

### Build from Source
As an open-source project, you can build VoiceInk yourself by following the instructions in [BUILDING.md](BUILDING.md). However, the compiled version includes additional benefits like automatic updates, priority support via Discord and email, and helps fund ongoing development.

## Requirements

- macOS 15.0 or later

## Documentation

- [Building from Source](BUILDING.md) - Detailed instructions for building the project
- [Contributing Guidelines](CONTRIBUTING.md) - How to contribute to VoiceInk
- [Code of Conduct](CODE_OF_CONDUCT.md) - Our community standards

## Contributing

This project is **not accepting pull requests** at this time. You're welcome to fork and modify VoiceInk for your own use.

You can still contribute by:
- Reporting bugs via [issues](https://github.com/Beingpax/VoiceInk/issues)
- Suggesting features or enhancements
- Improving documentation via issues

For more details, see our [Contributing Guidelines](CONTRIBUTING.md). For build instructions, see our [Building Guide](BUILDING.md).

## License

This project is licensed under the GNU General Public License v3.0 - see the [LICENSE](LICENSE) file for details.

## Support

If you encounter any issues or have questions, please:
1. Check the existing issues in the GitHub repository
2. Create a new issue if your problem isn't already reported
3. Provide as much detail as possible about your environment and the problem

## Acknowledgments

### Core Technology
- [whisper.cpp](https://github.com/ggerganov/whisper.cpp) - High-performance inference of OpenAI's Whisper model
- [FluidAudio](https://github.com/FluidInference/FluidAudio) - Used for Parakeet model implementation
- [TranscribeCpp for Swift](https://github.com/Beingpax/Transcribe-cpp-swift) - SwiftPM distribution of [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp), used for local GGUF transcription models
- [SenseVoice Small](https://huggingface.co/FunAudioLLM/SenseVoiceSmall) by FunAudioLLM / Alibaba - Multilingual model available under the [FunASR Model Open Source License Agreement](https://github.com/modelscope/FunASR/blob/main/MODEL_LICENSE)

### Essential Dependencies
- [Sparkle](https://github.com/sparkle-project/Sparkle) - Keeping VoiceInk up to date
- [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) - User-customizable keyboard shortcuts
- [LaunchAtLogin](https://github.com/sindresorhus/LaunchAtLogin) - Launch at login functionality
- [MediaRemoteAdapter](https://github.com/ejbills/mediaremote-adapter) - Media playback control during recording
- [Zip](https://github.com/marmelroy/Zip) - File compression and decompression utilities
- [Swift Atomics](https://github.com/apple/swift-atomics) - Low-level atomic operations for thread-safe concurrent programming


---

Made with ❤️ by Pax
