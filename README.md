> **⚠️ Unofficial Community Fork / 非官方修改版声明**
>
> 本仓库 [`Erriy/VoiceInk`](https://github.com/Erriy/VoiceInk) 是基于 [`Beingpax/VoiceInk`](https://github.com/Beingpax/VoiceInk)（GPL-3.0）的个人增强修改版，**与原作者无官方关联**。如果您认可原版 VoiceInk，欢迎前往 [tryvoiceink.com](https://tryvoiceink.com) 支持原作者。
>
> 🤖 **想让 AI 一键帮你自动备份、编译、安装并配置？直接把 [`AI_SETUP_GUIDE.md`](AI_SETUP_GUIDE.md) 交给 Claude Code / Cursor / Antigravity / Codex 即可自动完成！**

## ✨ 本 Fork 新增特性（What's New）

在完整保留原版 VoiceInk 全部功能与配置的前提下，新增了以下面向**开放式办公室 / 防误触发 / 省 AI 润色费用**的增强能力：

1. **🎙️ 可选本地声纹锁插件（Voiceprint Lock，默认关闭）**
   - **完全可开关、零侵入**：默认关闭，关闭时不加载模型、不占内存、100% 走原版流程；支持在 **Audio 设置页** 和 **顶部菜单栏** 一键热开关。
   - **纯本地 CoreML 推理**：运行在 Apple Neural Engine 上，单秒音频推理耗时仅 **~5–7 ms**，无云端上传、零额外第三方依赖。
   - **短句防切字 + 弱背景音拦截 + 混合录音掐头去尾**：
     - 1~3 秒短口令（如「好的」「确认发送」）采用整段前景校验，不丢开头字；
     - 低至 `-52 dBFS` 的小声手机外放/远处同事说话也会严格校验，纯静音直接拦截；
     - 长录音支持双向滞回分段过滤，把前后与中间夹杂的旁人/外放人声精准静音，同时兼容 **Cohere Transcribe 2.0 中文批处理兜底**、Parakeet、Whisper 及云端转写模型。

2. **🧠 办公室防污染多原型持续学习（默认关闭）**
   - **不可变主声纹 + 最多 6 个子模板（LRU）**：最初录制的干净主声纹永远只读不被覆盖，支持跨麦克风（如 MacBook 麦 ↔ iPhone/耳机麦）与轻声状态。
   - **6 重办公室防污染护栏**（开启「自动学习」时生效）：零旁人过滤块（`dropped == 0`）、有效人声 `≥ 3 秒`、近讲清晰（`RMS ≥ -32 dBFS`）、逐秒块得分 `≥ 0.55`、与不可变主声纹锁定 `0.58 ~ 0.82` 防漂移、30 秒冷却 + 上限 6 个。
   - **手动追加样本 & 一键重置**：不开自动学习也可以在安静环境下点 **「追加样本」** 手动补充新麦克风/轻声模板；随时可点 **「清空学习记录」** 1 秒还原为纯主声纹。

3. **📝 智能历史朗读文案库 & 从容录制体验**
   - 自动从你的 VoiceInk 历史转写记录中优先筛选**中英混杂、带数字和语调变化**的真实发言（并自动拼接 2~3 条做智能组合），同时内置 5 套多场景高音素覆盖模板，随时「换一条」。
   - 录制上限放宽至 **60 秒（主声纹）/ 45 秒（追加样本）**，正向计时，录满 6 秒 / 4 秒即可随时点 **「完成录制」**，不再赶时间。

4. **⌨️ `Fn` 组合键与媒体键防误触发 + 空文本不调 AI 润色**
   - 按住 `Fn`（或其他单修饰键快捷键）期间，只要再按下**任意普通键**、**系统媒体键**（`NX_SYSDEFINED`，如 `Fn + F10` 静音、`F11/F12` 音量、亮度等）或**叠加其他修饰键**（`Fn + Ctrl / Cmd`），无论按住多久（解除原版 1 秒窗口限制）都**瞬间取消录音**，不再误触发转写和调用 DeepSeek 等 AI 润色。
   - 转写结果为空文本时自动跳过 AI 润色调用，避免白耗 API 费用。

---

## 📦 新增依赖与开源协议声明（Dependencies & Licenses）

本仓库整体继续遵循 **GNU General Public License v3.0 ([LICENSE](LICENSE))**。完整第三方版权与许可文本见 **[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)**：

| 项目 / 模型 | 用途 | 协议 | 说明 |
| :--- | :--- | :--- | :--- |
| [Beingpax/VoiceInk](https://github.com/Beingpax/VoiceInk) | 上游主项目 | **GPL-3.0** | 保留全部原始版权与许可证 |
| [jnikhil652/dscribe](https://github.com/jnikhil652/dscribe) | 参考改编 CoreML 声纹调用与 `VoiceGate` 滑窗门控逻辑 | **MIT** | `Copyright (c) 2026 Buildverse`，MIT 与 GPL-3.0 兼容 |
| [FluidInference/speaker-diarization-coreml](https://huggingface.co/FluidInference/speaker-diarization-coreml)（基于 pyannote `community-1` / WeSpeaker） | 本地 CoreML 声纹提取模型（`FBank.mlmodelc` + `Embedding.mlmodelc`，约 15 MB） | **CC-BY-4.0** | **不打包进 Git 仓库**，仅在启用功能时于用户本机按需下载 |

---

## 📊 实测效果参考（Apple Silicon + Cohere Transcribe 2.0 + DeepSeek）

| 测试场景 | 实测表现 |
| :--- | :--- |
| **推理耗时** | Apple Silicon CoreML / ANE 约 **5–7 ms / 秒音频**（10 秒录音总过滤耗时 < 0.08 秒，几乎无感） |
| **本人正常/轻声/中英混杂/纯英文/换麦** | 相似度 **`0.49 ~ 0.73`**，稳定通过；2 字极短口令（「好的」）约 **`0.38`**，不丢字 |
| **手机外放 / 旁人语音（含 -46 dB 小声外放）** | 相似度 **`-0.01 ~ 0.28`**，推荐阈值 **`0.35`** 下 100% 拦截 |
| **夹心混音（外放 → 本人 → 外放，多段穿插）** | 精准掐头去尾并挖空中间外放，只输出本人说话内容 |
| **`Fn + F10` / `Fn + 方向键` / `Fn + Ctrl` / 手抖 0.3s** | 100% 即时取消，零转写、零 AI 润色消耗，状态机不卡死 |

---

## 🚀 快速使用说明

1. **自动编译安装（推荐）**：直接把 **[AI_SETUP_GUIDE.md](AI_SETUP_GUIDE.md)** 喂给你的 AI 助手自动完成备份、编译、模型预下载、安装与全套配置（内含 **Cohere Transcribe 2.0 + DeepSeek 润色 + `Fn` 按住说话 + 声纹锁录制与 4 步验收** 完整步骤）；或参考原版 [BUILDING.md](BUILDING.md) 使用 Xcode 本地构建。
2. **推荐模型组合**：本地转写推荐 **`Cohere Transcribe 2.0`**（纯离线，中文/中英混杂准确率高），AI 润色可接入你自己的 **DeepSeek**（Custom OpenAI 兼容接口 `https://api.deepseek.com/v1/chat/completions`），快捷键设为 **`Fn` + Push to Talk（按住说话）**。
3. **注册主声纹**：打开 VoiceInk → 左侧 **Audio** → **Voiceprint Lock (插件)** → 可点「选择 / 预览文案」挑历史语句或内置模板 → 点 **「录制我的声纹」**（最长 60 秒，满 6 秒随时可点「完成录制」）。
4. **随时开关与调优**：在 **Audio 设置页** 或 **顶部菜单栏** 一键开启/关闭 **「声纹锁（仅识别我的声音）」**；默认阈值 **`0.35`**，换麦或轻声可用 **「追加样本」** 或开启 **「自动学习（办公室防污染模式）」**，随时可一键 **「清空学习记录」**。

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
