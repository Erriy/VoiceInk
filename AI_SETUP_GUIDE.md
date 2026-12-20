# AI Agent Auto-Setup Guide (VoiceInk + Voiceprint Lock Fork)

> **如何使用本文件**：直接把本文件（或仓库链接 `https://github.com/Erriy/VoiceInk`）交给你的 AI 编程助手（如 Claude Code / Cursor / Antigravity / Codex），并对它说：
>
> **「请严格按照 `AI_SETUP_GUIDE.md` 帮我在本机备份原有配置、编译安装并配置好这个带声纹锁插件的 VoiceInk。」**

---

## 0. Agent Execution Rules (Mandatory Safety Guardrails)

If you are an AI agent executing this guide on a user's Mac, **you MUST follow these rules**:

1. **Backup First, Never Overwrite Blindly**: If `/Applications/VoiceInk.app` or `~/Library/Application Support/com.prakashjoshipax.VoiceInk` already exists, create a full timestamped backup AND a 1-click `restore.sh` rollback script **before** replacing `/Applications/VoiceInk.app`.
2. **Never Force-Enable Plugins**: Keep `VoiceprintLock.isEnabled = false` and `VoiceprintLock.isAutoLearnEnabled = false` by default. Let the user enroll their own voice and toggle them ON manually.
3. **Never Commit Personal Data**: Never copy `voiceprint.json`, `.wav` recordings, or API keys into the Git repository.
4. **Use Xcode's `DEVELOPER_DIR`**: If `xcode-select -p` points to `/Library/Developer/CommandLineTools`, prefix `xcodebuild` commands with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` instead of requiring `sudo xcode-select`.

---

## 1. Environment Preflight & Capability Detection (环境与可用能力自动检测)

Run this read-only check first to inspect build prerequisites, Mac hardware, microphones, existing models, and available local AI enhancement engines (such as Ollama):

```zsh
echo "=== OS, Chip & RAM ==="
sw_vers
uname -m
sysctl -n hw.memsize | awk '{printf "RAM: %.0f GB\n", $1/1024/1024/1024}'

echo "=== Xcode & Dependencies ==="
ls -ld /Applications/Xcode.app 2>/dev/null || echo "MISSING: Xcode.app (macOS 15+ SDK required)"
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -version 2>/dev/null || true
ls -ld /Applications/VoiceInk.app 2>/dev/null || echo "No existing VoiceInk.app"
ls -ld "$HOME/VoiceInk-Dependencies/whisper.cpp/build-apple/whisper.xcframework" 2>/dev/null || echo "Need to build whisper.xcframework"

echo "=== Existing Local VoiceInk Models ==="
ls -lh "$HOME/Library/Application Support/com.prakashjoshipax.VoiceInk/TranscribeCpp" 2>/dev/null || echo "No TranscribeCpp models yet"
ls -lh "$HOME/Library/Application Support/com.prakashjoshipax.VoiceInk/WhisperModels" 2>/dev/null || echo "No Whisper models yet"

echo "=== Local AI Enhancement Capabilities (Ollama, etc.) ==="
if command -v ollama >/dev/null 2>&1; then
  echo "Ollama installed:"
  ollama list 2>/dev/null || echo "(Ollama installed but daemon not running)"
else
  echo "Ollama: not installed"
fi

echo "=== Microphones ==="
system_profiler SPAudioDataType 2>/dev/null | grep -E "^\s{8}[^ ]|Default Input Device|Input Channels" | head -n 25 || true
```

**Requirements:**
- macOS 15.0+ (Apple Silicon strongly recommended for CoreML CAM++ v2 acceleration, ~3.2 ms/block)
- Full **Xcode.app** installed (Command Line Tools alone cannot build `.xcodeproj`)
- `git` and `cmake` (if `whisper.xcframework` needs to be built from scratch)

> **Agent Instruction**: Based on the detection results above (RAM size, whether Ollama / local models already exist), present **interactive choices** to the user in Section 7 instead of hardcoding a single model or AI provider!

---

## 2. Backup Existing VoiceInk Installation & User Data (If Present)

If `/Applications/VoiceInk.app` or existing settings exist, run this backup before installing the new build:

```zsh
BACKUP_DIR="$HOME/Documents/VoiceInk-Backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR/ApplicationSupport"

if [ -d "/Applications/VoiceInk.app" ]; then
  ditto "/Applications/VoiceInk.app" "$BACKUP_DIR/VoiceInk.app"
fi

defaults export com.prakashjoshipax.VoiceInk "$BACKUP_DIR/com.prakashjoshipax.VoiceInk.exported.plist" 2>/dev/null || true

APP_SUP="$HOME/Library/Application Support/com.prakashjoshipax.VoiceInk"
if [ -d "$APP_SUP" ]; then
  for item in "$APP_SUP"/*; do
    name="$(basename "$item")"
    # Skip multi-GB read-only ASR model weights to keep backup fast and lightweight
    if [[ "$name" == "TranscribeCpp" || "$name" == "WhisperModels" || "$name" == "VoiceprintLock" ]]; then
      continue
    fi
    ditto "$item" "$BACKUP_DIR/ApplicationSupport/$name"
  done
fi

cat > "$BACKUP_DIR/restore.sh" <<'EOF'
#!/usr/bin/env zsh
set -euo pipefail
BACKUP_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_SUP="$HOME/Library/Application Support/com.prakashjoshipax.VoiceInk"

osascript -e 'tell application "VoiceInk" to quit' 2>/dev/null || true
sleep 1
pkill -x VoiceInk 2>/dev/null || true
sleep 1

if [ -d "$BACKUP_DIR/VoiceInk.app" ]; then
  rm -rf /Applications/VoiceInk.app
  ditto "$BACKUP_DIR/VoiceInk.app" /Applications/VoiceInk.app
fi

if [ -f "$BACKUP_DIR/com.prakashjoshipax.VoiceInk.exported.plist" ]; then
  defaults import com.prakashjoshipax.VoiceInk "$BACKUP_DIR/com.prakashjoshipax.VoiceInk.exported.plist"
fi

mkdir -p "$APP_SUP"
for item in "$BACKUP_DIR/ApplicationSupport"/*; do
  [ -e "$item" ] || continue
  name="$(basename "$item")"
  rm -rf "$APP_SUP/$name"
  ditto "$item" "$APP_SUP/$name"
done

open /Applications/VoiceInk.app
echo "Restored original VoiceInk successfully!"
EOF
chmod +x "$BACKUP_DIR/restore.sh"
echo "Backup saved to: $BACKUP_DIR (rollback via $BACKUP_DIR/restore.sh)"
```

---

## 3. Clone Repository & Build `whisper.xcframework` (If Missing)

```zsh
SRC_DIR="$HOME/Documents/source/VoiceInk"
if [ ! -d "$SRC_DIR/.git" ]; then
  mkdir -p "$(dirname "$SRC_DIR")"
  git clone git@github.com:Erriy/VoiceInk.git "$SRC_DIR" \
    || git clone https://github.com/Erriy/VoiceInk.git "$SRC_DIR"
fi
cd "$SRC_DIR"

# Build whisper.xcframework once into ~/VoiceInk-Dependencies/whisper.cpp if missing
if [ ! -d "$HOME/VoiceInk-Dependencies/whisper.cpp/build-apple/whisper.xcframework" ]; then
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer make whisper
fi
```

---

## 4. Build Release `.app` Locally (No Paid Apple Developer Certificate Needed)

```zsh
set -euo pipefail
cd "$HOME/Documents/source/VoiceInk"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

xcodebuild -project VoiceInk.xcodeproj -scheme VoiceInk -configuration Release \
  -derivedDataPath "$(pwd)/.local-build" \
  -xcconfig LocalBuild.xcconfig \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGN_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=YES \
  DEVELOPMENT_TEAM="" \
  CODE_SIGN_ENTITLEMENTS="$(pwd)/VoiceInk/VoiceInk.local.entitlements" \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) LOCAL_BUILD' \
  -skipPackagePluginValidation \
  -skipMacroValidation \
  build
```

Verify `.local-build/Build/Products/Release/VoiceInk.app` exists and the build ended with `** BUILD SUCCEEDED **`.

---

## 5. Pre-Download the On-Device CoreML Speaker Model (CAM++ v2, ~20 MB, Optional but Recommended)

The app downloads this automatically on first enrollment, but pre-downloading it here makes first-time enrollment instant:

```zsh
MODEL_DIR="$HOME/Library/Application Support/com.prakashjoshipax.VoiceInk/VoiceprintLock/campplus-v2-f316edb"
REV="f316edbc70d9023a94aaf8965538aba4330dc28e"
BASE="https://huggingface.co/FluidInference/campplus-coreml/resolve/$REV"
FILES=(
  "CamPlusPreprocessor_v2.mlmodelc/analytics/coremldata.bin"
  "CamPlusPreprocessor_v2.mlmodelc/coremldata.bin"
  "CamPlusPreprocessor_v2.mlmodelc/metadata.json"
  "CamPlusPreprocessor_v2.mlmodelc/model.mil"
  "CamPlusPreprocessor_v2.mlmodelc/weights/weight.bin"
  "CamPlusPlus_v2.mlmodelc/analytics/coremldata.bin"
  "CamPlusPlus_v2.mlmodelc/coremldata.bin"
  "CamPlusPlus_v2.mlmodelc/metadata.json"
  "CamPlusPlus_v2.mlmodelc/model.mil"
  "CamPlusPlus_v2.mlmodelc/weights/weight.bin"
)

if [ ! -s "$MODEL_DIR/CamPlusPlus_v2.mlmodelc/weights/weight.bin" ]; then
  for f in "${FILES[@]}"; do
    mkdir -p "$MODEL_DIR/$(dirname "$f")"
    curl -sSL -f --retry 5 --retry-all-errors "$BASE/$f" -o "$MODEL_DIR/$f"
  done
fi
du -sh "$MODEL_DIR"
```

---

## 6. Install & Launch `/Applications/VoiceInk.app`

Confirm with the user if VoiceInk is currently running, then install:

```zsh
osascript -e 'tell application "VoiceInk" to quit' 2>/dev/null || true
sleep 1
pkill -x VoiceInk 2>/dev/null || true
sleep 1

rm -rf /Applications/VoiceInk.app
ditto "$HOME/Documents/source/VoiceInk/.local-build/Build/Products/Release/VoiceInk.app" /Applications/VoiceInk.app
xattr -cr /Applications/VoiceInk.app

open /Applications/VoiceInk.app
sleep 2
pgrep -fl "/Applications/VoiceInk.app/Contents/MacOS/VoiceInk"
```

> **⚠️ macOS Permissions Note (IMPORTANT after every local rebuild!)**: Because local builds use ad-hoc signing (`-`), replacing `/Applications/VoiceInk.app` changes its code-signing hash (CDHash). In macOS **System Settings → Privacy & Security → Accessibility**, the old checked `VoiceInk` entry will look enabled **but silently stop working** (`Fn` hotkey unresponsive or auto-paste fails!).
> **Fix**: Do NOT just toggle the checkbox — **select the old `VoiceInk` row, click `-` to completely remove it**, then click `+` to re-add `/Applications/VoiceInk.app` and enable it! Do the same for **Microphone** (or run `tccutil reset Microphone com.prakashjoshipax.VoiceInk` and relaunch) if mic capture stops.

---

## 7. Interactive Post-Install Configuration Guide (按本机环境自选配置)

> **Agent Instruction (Important!)**: Do **NOT** force a single fixed ASR model or AI enhancement provider. Use the environment scan from **Section 1** (RAM, existing downloaded models, whether Ollama is installed) and ask the user to choose from the clear options below (putting the recommended choice first). If the user is unsure between two models, offer to help them test both side-by-side with the same spoken sentence!

### 7.1 macOS System Permissions (系统权限 — 重新编译覆盖安装后必看！)
1. **Accessibility (辅助功能 — 每次本地重编后必须先删旧再重加！)**：
   - 打开「系统设置 → 隐私与安全性 → 辅助功能」；
   - 如果列表里已有旧的 `VoiceInk`，**务必先选中它并点左下角 `-` 号彻底删除**（只关再开往往无效，会导致 `Fn` 按住没反应或识别完无法自动粘贴！）；
   - 再点 **`+` 号** 重新选择 `/Applications/VoiceInk.app` 添加并打开开关。
2. **Microphone (麦克风)**：首次触发录音或录制声纹时点击「允许」；如覆盖安装后麦克风无声，在「隐私与安全性 → 麦克风」重新开关，或在终端执行 `tccutil reset Microphone com.prakashjoshipax.VoiceInk` 后重启 VoiceInk 重新授权。

### 7.2 Step A · 选择本地语音转写模型 (AI Models — 可让用户按内存/语种自选或实测对比)
向用户展示检测到的本机内存与已有模型，提供以下选项：
- **选项 1（推荐 · 16GB+ 内存，中文与中英混杂最佳）**：**`Cohere Transcribe 2.0`**（本地 `transcribe.cpp` GGUF，约 1.3 GB，纯离线运行，实测中文+英文术语混杂最准确、标点自然）。
- **选项 2（轻量/极速 · 8GB 内存或低延迟优先）**：**`Cohere Transcribe 2.0 Nano`** / **`Qwen3-ASR 0.6B`** / **`Parakeet`**（体积更小、出字更快）。
- **选项 3（多语种经典方案）**：**`Whisper`** 系列模型，或用户自备云端转写 API（Groq / Deepgram / Gemini 等）。
- **实测对比建议**：如果用户拿不准，引导用户在 VoiceInk 左侧 **AI Models** 下载 1~2 个候选模型，用同一句中英混杂长句各试一次，直接对比延迟和错字率后再拍板。

### 7.3 Step B · 选择 AI 文本润色方案 (Enhancement — 完全可选，按环境推荐)
根据 Section 1 检测结果（例如本机有没有安装 Ollama）向用户提供 **4 选 1** 方案：
- **方案 1 · 不开启 AI 润色（最简、最快、零费用）**：
  - 直接关闭 AI 润色，仅使用本地转写模型（如 `Cohere Transcribe 2.0` 原生标点和通顺度已经不错）直接上屏，速度最快、无需任何外部服务。
- **方案 2 · VoiceInk 自带本地润色（纯离线零费用）**：
  - 使用 VoiceInk 内置本地模型（如 VoiceInk Refine）完成基础去口癖与格式化，完全不联网。
- **方案 3 · 本机 Ollama 本地润色（若 Section 1 检测到已装 Ollama，纯离线免费）**：
  - 在 VoiceInk Enhancement 中选择 **Ollama**，直接使用本机已有小模型（如 `qwen2.5:3b` / `qwen2.5:7b`）润色，兼顾隐私与零 API 费用。
- **方案 4（推荐 · 润色质量与性价比兼顾）· 云端 DeepSeek / 自有 API**：
  - 选择 **Custom（OpenAI 兼容接口）**（或 OpenAI / Gemini / Claude / Groq 等用户已有账号的提供商）：
    - 以 **DeepSeek** 为例：
      - **Base URL**：`https://api.deepseek.com/v1/chat/completions`
      - **Model**：`deepseek-chat`（或账号可用的快速模型，如 `deepseek-flash`）
      - **API Key**：填入**用户自己的 API Key**（仅存本机 Keychain，切勿写入 Git）
  - 搭配本 Fork 的「空文本自动跳过 AI 润色」+「`Fn` 组合键取消」，日常 API 消耗极低。

### 7.4 Step C · 语音输入快捷键与音频行为 (Shortcuts & Audio)
1. **设置快捷键**（保留用户原有习惯，或采用推荐方案）：
   - **推荐方案**：在 **Settings / Shortcuts** 中将主录音快捷键设为 **`Fn`（Globe）**，触发模式选 **Push to Talk（按住说话）**——按住说话、松手即上屏。
   - **防误触保障**：本 Fork 增强了单修饰键打断机制，按住 `Fn` 后只要再按 `F10`（静音）、`F11/F12`（音量）、方向键或 `Ctrl/Cmd` 等组合键，无论按住多久都会瞬间取消录音，零误触。
2. **音频输入与防串音**：进入左侧 **Audio**：
   - 在 **Audio Input** 选择常用麦克风（推荐选 `Selected Microphone → MacBook Pro 麦克风`，或用 Priority Order 配置多麦优先级）；
   - 按需开启 **「禁止自动使用 iPhone 连续互通麦克风」** 和 **「严格仅用所选麦克风（不可用时不自动切换）」**，防止合盖/锁屏时自动连上 iPhone 连续互通麦克风；
   - 在 **Recording Behavior** 按需开启 **Mute Audio While Recording**（录音时静音系统）或 **Pause Media While Recording**（录音时暂停媒体）。

### 7.5 Step D · 开启声纹锁与录制声纹 (Voiceprint Lock — 默认关闭，按需开启)
1. 打开 VoiceInk 主窗口 → 左侧 **Audio** → 找到 **Voiceprint Lock (插件)** 卡片（**默认关闭**）。
2. **录制主声纹（仅需一次，不可变锚点）**：
   - 点击 **「选择 / 预览文案」**，可从你之前说过的**真实历史语句（中英混杂优先）**或 **5 套内置多场景模板**里挑选文案（支持点「换一条」）；
   - 点击 **「录制我的声纹」**，用平时正常音量和语速从容朗读（上限 **60 秒**，录满 **6 秒**即可随时点高亮的 **「完成录制」**，建议自然读 **15~20 秒**，中途也可点「换一条」多读几句）。
3. **一键开启与阈值微调**：
   - 打开 **「启用声纹锁（仅识别我的声音）」**（也可随时在**顶部菜单栏下拉菜单**一键热开关；关闭时立即释放模型内存）；
   - **严格度阈值**推荐保持默认 **`0.38`**（范围 `0.20 ~ 0.65`，实测安全区间 `0.35 ~ 0.42`）。每次录音后卡片底部会显示 `上次检测：...` 相似度分数，方便根据环境微调。
4. **AI 人声抠图（阿里 MossFormer2 · Metal GPU FP16，默认「智能混音挽救」）**：
   - 建议在声纹锁卡片中点 **「下载抠图模型」**（自动 8 路并发下载并纯 Swift 转为 112 MB FP16 `.safetensors`，零 Python 依赖，下载完成后自动切至默认的 **「智能混音挽救」** 模式）；
   - **按芯片性能选择建议（AI 助手可根据 Section 1 检测到的芯片直接给用户推荐）**：
     | 芯片档位 | 5 秒短句耗时 | 10 秒语音耗时 | 推荐模式 |
     | :--- | :---: | :---: | :--- |
     | **M4 / M5 Pro & Max** | ~1.2 秒 | ~2.3 秒 | **智能混音挽救（默认）** 或 **始终开启（强抗外放首选）** |
     | **M1 / M2 / M3 Pro & Max** | ~1.5–2.5 秒 | ~3–4.5 秒 | **智能混音挽救（默认）** 或 **始终开启** |
     | **M1 / M2 基础版（如 8GB Air）** | ~2.5–4.5 秒 | ~5–8 秒 | **智能混音挽救（强烈推荐：安静 0 延迟，仅混音触发）** |
     | **Intel Mac** | 较慢 | 较慢 | **关闭**（仅用 CAM++ v2 声纹锁） |
   - **常见问题提醒**：
     - 首次启用 MossFormer2 时会在后台花约 4 秒编译一次 Metal 着色器（仅一次），之后恢复正常速度；
     - 建议在左侧 **Dictionary → Vocabulary** 批量加入用户常用专业中英术语，可显著减少谐音错字。
5. **多麦克风 / 轻声 / 办公室持续学习（均可选）**：
   - **手动追加样本（最稳零风险）**：换用耳机/iPhone 麦或模拟办公室轻声说话时，挑安静瞬间点 **「追加样本」**（上限 45 秒，满 4 秒可点完成），最多可存 6 个子模板；
   - **自动学习（默认关闭）**：可按需开启 **「自动学习我的声纹变化（办公室防污染模式）」**，内置 6 重护栏（0 旁人过滤块、≥3 秒、RMS ≥ -32 dBFS、逐块 ≥0.52、锁定主声纹 `0.58~0.86`、30 秒冷却）；
   - **随时无损还原**：点 **「清空学习记录」** 可 1 秒清空所有子模板，保留最初录制的干净主声纹。

### 7.6 Quick 4-Step Verification Checklist (4 步快速验收)
1. **正常长短句**：按住 `Fn` 分别说一段中英混杂长句和 2 字短口令（如「好的」），确认完整上屏、不丢开头字。
2. **纯外放拦截**：自己不出声，手机外放别人说话按住 `Fn` 录 4~5 秒松手，确认弹出「声纹锁已拦截非本人声音」且零输出。
3. **夹心混音**：手机持续外放，按住 `Fn` 先等 2 秒 → 说一句话 → 再等 2 秒松手，确认只输出你中间说的那一句。
4. **`Fn` 组合键防误触**：按住 `Fn` 浮窗出现后再按 `F10` 或 `Ctrl`，确认浮窗瞬间消失取消。

---

## 8. Key Modified Files Reference (For Future Maintenance / Upstream Rebase)

All plugin code is isolated in `VoiceInk/Features/VoiceprintLock/`:
- `VoiceInk/Features/VoiceprintLock/VoiceprintSpeakerModel.swift` — 3D-Speaker **CAM++ v2 CoreML** downloader (with 3x retry), loader/unloader, Kaldi Int16 waveform scaling, per-utterance FBank CMN, flexible `0.4s–60s` 192-dim embedding & cosine similarity.
- `VoiceInk/Features/VoiceprintLock/VoiceprintMossFormer2Model.swift` — Pure-Swift **Apple Silicon Metal GPU (`mlx-swift` FP16)** implementation of Alibaba ClearerVoice `MossFormer2_SS_16K` (2-speaker speech separation, Apache-2.0) + zero-dependency 8-way parallel ONNX downloader & local FP16 `.safetensors` converter.
- `VoiceInk/Features/VoiceprintLock/VoiceprintLockService.swift` — Toggleable service, immutable anchor + max-6 LRU multi-prototype store, 6-guardrail office auto-learn, 3-mode MossFormer2 speech separation (`off` / `autoRescue` / `alwaysOn`), offline `0.5s` centered-window (`1.5s` context) + bidirectional hysteresis + `50ms` energy-valley boundary tightening + `20ms` raised-cosine fade + pure-owner lossless passthrough filter (`-52 dBFS` classify floor, `-42 dBFS` active speech), streaming gate.
- `VoiceInk/Features/VoiceprintLock/VoiceprintPromptHelper.swift` — Smart SwiftData history prompt selector (prioritizing Chinese+English code-switching) + 5 multi-scenario built-in templates.
- `VoiceInk/Features/VoiceprintLock/VoiceprintLockSettingsSection.swift` — SwiftUI settings card embedded in Audio Settings (with upgrade notice when migrating from legacy 256-dim voiceprints).

Minimal hooks in upstream VoiceInk files:
- `VoiceInk/Features/AudioSettings/Views/AudioSetupView.swift` — embeds `VoiceprintLockSettingsSection()` + Continuity/Strict microphone toggles.
- `VoiceInk/Services/AudioDeviceManager.swift` & `AudioDeviceManager+RecordingRouting.swift` — CoreAudio Continuity Microphone detection (`ccwl`/`ccwd`) and strict selected-microphone guard.
- `VoiceInk/App/MenuBar/MenuBarView.swift` — 1-click Menu Bar toggle.
- `VoiceInk/Features/Recording/Workflows/VoiceInkEngine.swift` — wraps streaming audio callback only when `VoiceprintLockService.shared.isActive`.
- `VoiceInk/Features/Recording/Workflows/TranscriptionPipeline.swift` — always runs offline WAV pre-filter when active (handles streaming `.useBatchFallback` such as Cohere Chinese) + skips AI enhancement on empty text.
- `VoiceInk/Features/Shortcuts/Coordination/ShortcutMonitor.swift` — cancels held modifier-only shortcuts (`Fn`) on any key, `NX_SYSDEFINED` media key (e.g. `Fn + F10`), or extra modifier key (`Fn + Ctrl/Cmd`), without the 1-second timeout limit.
