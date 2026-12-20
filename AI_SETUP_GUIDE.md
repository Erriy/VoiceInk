# AI Agent 交互式自动安装与配置向导（VoiceInk 声纹锁 + AI 人声抠图增强版）

> **给用户的使用方式**：直接把本文件（或仓库链接 `https://github.com/Erriy/VoiceInk`）发给你的 AI 编程助手（Claude Code / Cursor / Antigravity / Codex 等），并说：
>
> **「请严格按照 `AI_SETUP_GUIDE.md` 一步步帮我检测环境、备份、编译安装，并一步步引导我完成最佳推荐配置（含声纹锁与 DeepSeek 润色）。」**

---

## 0. 给 AI 助手的执行协议（Mandatory Agent Protocol）

如果你是正在帮用户安装本项目的 AI 助手，**必须严格遵守以下工作流，不要一股脑甩完说明就结束**：

1. **分阶段交互引导（Concierge Mode）**：
   - **阶段 1（环境检测 + 编译前确认方案）**：先运行 Section 1 检测用户 Mac 芯片、内存、Ollama 和已有模型；再向用户展示 **Section 2「🏆 最佳推荐配置」** 及备选方案，让用户拍板（特别是：**是否使用 DeepSeek / 自定义 API Key 润色**、**选哪种本地转写模型**、**MossFormer2 模式**）。
   - **阶段 2（AI 全自动构建安装）**：由你自动完成备份（含一键 `restore.sh`）、克隆、编译 Release、从国内镜像 `hf-mirror.com` 预下载 CAM++ v2 模型、安装启动 `/Applications/VoiceInk.app`，以及按用户确认写入非敏感偏好。
   - **阶段 3（逐步带用户完成界面手点操作）**：系统权限、模型点击、填入用户自己的 API Key、录制本人声纹必须由用户亲自操作——**请按 Section 7 的 Step 1 → Step 5 逐步清晰指示用户点哪里、填什么，每完成一步再继续下一步**。
   - **阶段 4（带用户跑 4 步实测验收）**：把 Section 8 的测试文案直接发给用户照着念，确认效果达标再收工。
2. **安全与隐私铁律**：
   - **先备份再替换**：只要 `/Applications/VoiceInk.app` 或原有配置存在，必须先备份并生成 `restore.sh`。
   - **绝对不代存/提交用户密钥与隐私**：API Key 必须只让用户在 VoiceInk 界面（存入系统 Keychain）填写，或仅临时用于用户本机配置，**严禁写入 Git 仓库或日志文件**；严禁提交 `voiceprint.json` 和 `.wav` 录音。
   - **不强行开启未录声纹的开关**：代码保持 `VoiceprintLock.isEnabled = false` 默认关闭，等用户亲手录完声纹再打开。
   - **使用 Xcode 的 `DEVELOPER_DIR`**：若 `xcode-select -p` 指向 CommandLineTools，编译命令前缀加 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`，无需用户改系统全局设置。

---

## 1. 阶段 1A · 环境与可用能力自动检测（AI 自动执行）

AI 助手先执行以下只读命令，摸清用户的芯片、内存、Xcode、麦克风及本机是否已装 Ollama / 旧版 VoiceInk：

```zsh
echo "=== OS, Chip & RAM ==="
sw_vers
uname -m
sysctl -n machdep.cpu.brand_string 2>/dev/null || true
sysctl -n hw.memsize | awk '{printf "RAM: %.0f GB\n", $1/1024/1024/1024}'

echo "=== Xcode & Dependencies ==="
ls -ld /Applications/Xcode.app 2>/dev/null || echo "MISSING: Xcode.app (需要完整版 Xcode, macOS 15+ SDK)"
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -version 2>/dev/null || true
ls -ld /Applications/VoiceInk.app 2>/dev/null || echo "未检测到已有 VoiceInk.app"
ls -ld "$HOME/VoiceInk-Dependencies/whisper.cpp/build-apple/whisper.xcframework" 2>/dev/null || echo "需要首次构建 whisper.xcframework"

echo "=== Existing Local VoiceInk Models ==="
ls -lh "$HOME/Library/Application Support/com.prakashjoshipax.VoiceInk/TranscribeCpp" 2>/dev/null || echo "暂无 TranscribeCpp 模型"
ls -lh "$HOME/Library/Application Support/com.prakashjoshipax.VoiceInk/WhisperModels" 2>/dev/null || echo "暂无 Whisper 模型"

echo "=== Local AI Enhancement Capabilities (Ollama) ==="
if command -v ollama >/dev/null 2>&1; then
  echo "Ollama 已安装:"
  ollama list 2>/dev/null || echo "(Ollama 已安装但服务未启动)"
else
  echo "Ollama: 未安装"
fi

echo "=== Microphones ==="
system_profiler SPAudioDataType 2>/dev/null | grep -E "^\s{8}[^ ]|Default Input Device|Input Channels" | head -n 25 || true
```

**前置硬要求**：macOS 15.0+、已安装完整版 **Xcode.app**（仅 Command Line Tools 无法编译 `.xcodeproj`）；若缺少 `whisper.xcframework` 还需 `cmake`。

---

## 2. 阶段 1B · 🏆 最佳推荐配置与编译前确认（AI 展示并向用户提问）

检测完环境后，AI 助手把下面这套 **「🏆 作者实测最佳推荐配置」** 展示给用户，并结合刚才检测到的本机芯片/内存，让用户确认是直接采用最佳推荐方案，还是改用其他备选方案：

### 🏆 最佳推荐配置总览（Apple Silicon 16GB+ 实测最稳组合）

| 模块 | 🏆 最佳推荐配置 | 其他可选方案（按本机环境自选） |
| :--- | :--- | :--- |
| **本地语音转写 (ASR)** | **`Cohere Transcribe 2.0`**（纯离线、语言选 `Auto`，中文/中英混杂最准） | 8GB 内存可选 `Cohere Transcribe 2.0 Nano` / `Qwen3-ASR 0.6B` / `Parakeet`；或 `Whisper` / 云端 API |
| **AI 文本润色 (Enhancement)** | **`Custom (OpenAI 兼容)` → DeepSeek**<br>Base URL: `https://api.deepseek.com/v1/chat/completions`<br>Model: `deepseek-chat`（或账号支持的 `deepseek-flash`） | ① **不开启润色**（最快、零费用、直出转写）<br>② **VoiceInk 自带本地 Refine**（纯离线）<br>③ **本机 Ollama**（如 `qwen2.5:3b`，离线免费）<br>④ **其他自有 API**（OpenAI / Gemini / Claude / Groq / 自定义中转） |
| **录音快捷键** | **`Fn (Globe)` + `Push to Talk`（按住说话，松手即上屏）** | 可保留用户原有快捷键习惯 |
| **麦克风与防串音** | 锁定常用麦（如 `MacBook Pro 麦克风`）+ 开启 **「禁止自动使用 iPhone 连续互通麦克风」** + **「严格仅用所选麦克风」**；录音时**无需静音/暂停视频** | 多麦克风用户可用 `Priority Order` 排优先级 |
| **本地声纹锁** | **开启**（3D-Speaker **CAM++ v2 CoreML**，默认阈值 **`0.38`**，国内源 `hf-mirror.com` 自动下载） | 不需要过滤旁人时可随时在菜单栏一键关闭 |
| **AI 人声抠图 (MossFormer2)** | **「智能混音挽救（默认推荐）」**：安静 0 延迟，检测到视频/手机/同事混音自动抠出你的干净人声（国内源 8 路并发下载，~112 MB FP16） | **M4/M5 Pro & Max / M1–M3 Pro & Max** 也可切 **「始终开启」**（强抗同秒叠音）；**Intel Mac** 选 **「关闭」** |
| **声纹持续学习** | 按需开启 **「自动学习（办公室防污染模式）」**（6 重护栏防污染，随时可一键清空） | 默认关闭；换耳机/轻声也可手动点「追加样本」 |

> **AI 助手编译前必须先问用户 2 个问题（确认完再开始编译）**：
> 1. **润色与 API Key 怎么选？**
>    - 选项 A（推荐）：用 **DeepSeek（或你的其他自定义 OpenAI 兼容 API）** 润色 → 提醒用户提前准备好自己的 API Key（没有 DeepSeek Key 可去 [platform.deepseek.com](https://platform.deepseek.com) 申请，或暂时先选 B/C，随时可在软件里补填）。
>    - 选项 B：暂时**不开启 AI 润色**（或用 VoiceInk 自带本地模型 / 本机 Ollama），零费用直接用。
> 2. **转写模型 & MossFormer2 抠图模式怎么选？**
>    - 根据 Section 1 检出的芯片和内存给出针对性建议（16GB+ Apple Silicon 推荐 `Cohere Transcribe 2.0` + MossFormer2「智能混音挽救」或「始终开启」；8GB M1 Air 推荐轻量 ASR + 「智能混音挽救」；Intel Mac 推荐关闭 MossFormer2）。

---

## 3. 阶段 2A · 备份现有 VoiceInk 与配置（AI 自动执行，有旧版时必做）

如果本机已有 `/Applications/VoiceInk.app` 或历史数据，AI 必须先执行完整备份并生成一键回滚脚本 `restore.sh`：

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
    # 跳过数 GB 的只读模型目录，加快备份速度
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
echo "已一键还原到原始 VoiceInk！"
EOF
chmod +x "$BACKUP_DIR/restore.sh"
echo "备份完成: $BACKUP_DIR（如需回滚请执行 $BACKUP_DIR/restore.sh）"
```

---

## 4. 阶段 2B · 拉取源码、构建 `whisper.xcframework` 与编译 Release `.app`（AI 自动执行）

```zsh
set -euo pipefail
SRC_DIR="$HOME/Documents/source/VoiceInk"
if [ ! -d "$SRC_DIR/.git" ]; then
  mkdir -p "$(dirname "$SRC_DIR")"
  git clone git@github.com:Erriy/VoiceInk.git "$SRC_DIR" \
    || git clone https://github.com/Erriy/VoiceInk.git "$SRC_DIR"
fi
cd "$SRC_DIR"

export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

# 若缺少 whisper.xcframework 则首次构建（约需几分钟）
if [ ! -d "$HOME/VoiceInk-Dependencies/whisper.cpp/build-apple/whisper.xcframework" ]; then
  make whisper
fi

# 本地自签名构建 Release（无需付费 Apple 开发者账号）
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

确认输出以 `** BUILD SUCCEEDED **` 结尾且 `.local-build/Build/Products/Release/VoiceInk.app` 存在。

---

## 5. 阶段 2C · 从国内源预下载 CAM++ v2 声纹模型（~20 MB，AI 自动执行）

应用内置下载器也已默认走国内镜像 `hf-mirror.com`，但这里顺手预下载可以让用户首次录制声纹零等待：

```zsh
MODEL_DIR="$HOME/Library/Application Support/com.prakashjoshipax.VoiceInk/VoiceprintLock/campplus-v2-f316edb"
REV="f316edbc70d9023a94aaf8965538aba4330dc28e"
BASE="https://hf-mirror.com/FluidInference/campplus-coreml/resolve/$REV"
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

## 6. 阶段 2D · 安装、写入推荐的非敏感默认项并启动 `/Applications/VoiceInk.app`（AI 自动执行）

按用户阶段 1 的确认，AI 可在启动前帮用户把**非敏感基础开关**直接配好（不触碰任何 API Key，也不强行打开未录声纹的声纹锁）：

```zsh
osascript -e 'tell application "VoiceInk" to quit' 2>/dev/null || true
sleep 1
pkill -x VoiceInk 2>/dev/null || true
sleep 1

rm -rf /Applications/VoiceInk.app
ditto "$HOME/Documents/source/VoiceInk/.local-build/Build/Products/Release/VoiceInk.app" /Applications/VoiceInk.app
xattr -cr /Applications/VoiceInk.app

# 按用户同意写入推荐的非敏感偏好（以下为最佳推荐项，如用户选了其他方案请按用户选择调整）
defaults write com.prakashjoshipax.VoiceInk VoiceInk.avoidContinuityMicrophone -bool true
defaults write com.prakashjoshipax.VoiceInk VoiceInk.strictSelectedMicrophoneOnly -bool true
defaults write com.prakashjoshipax.VoiceInk isSystemMuteEnabled -bool false
defaults write com.prakashjoshipax.VoiceInk SelectedLanguage -string auto

open /Applications/VoiceInk.app
sleep 2
pgrep -fl "/Applications/VoiceInk.app/Contents/MacOS/VoiceInk"
```

---

## 7. 阶段 3 · 逐步指示用户完成界面设置（AI 逐项引导，用户做完一步回「好了」）

> **给 AI 助手的提示**：应用已启动！请按下面 **Step 1 → Step 5** 清晰地指引用户操作，告诉用户每一项该点哪个菜单、选什么值；如果用户遇到任何权限或 Key 问题，立刻帮他排查。

### Step 1 · 重新授予 macOS 系统权限（⚠️ 重编覆盖安装后最容易踩的坑！）
1. **辅助功能（Accessibility，决定 `Fn` 快捷键和自动粘贴是否生效）**：
   - 打开 **系统设置 → 隐私与安全性 → 辅助功能**；
   - **重要**：如果列表里已经有旧的 `VoiceInk`，**千万不要只取消勾选再重勾！必须先选中旧 `VoiceInk`，点击左下角 `-` 号彻底删除**（因为本地自签名编译每次签名哈希都会变，旧条目看着勾着实则已失效）；
   - 再点击 **`+` 号**，选择 `/Applications/VoiceInk.app` 添加并打开开关。
2. **麦克风（Microphone）**：
   - 首次录音或录声纹时弹窗点「允许」；
   - 如果之前装过旧版且录音无声，在 **系统设置 → 隐私与安全性 → 麦克风** 里重新开关，或让 AI 执行 `tccutil reset Microphone com.prakashjoshipax.VoiceInk` 后重启 App 重新弹窗授权。

---

### Step 2 · 下载并启用本地语音转写模型（AI Models）
1. 打开 VoiceInk 主窗口 → 点击左侧 **AI Models**；
2. **最佳推荐（16GB+ 内存）**：找到 **`Cohere Transcribe 2.0`**（本地 `transcribe.cpp` GGUF，约 1.3 GB）→ 点击 **Download** 下载完成后点 **Set as Default**；
   - *(备选：8GB 内存或追求极致体积，可选 `Cohere Transcribe 2.0 Nano` / `Qwen3-ASR 0.6B` / `Parakeet`；若拿不准，可下 2 个各试一句对比)*；
3. 语言设置保持 **`Auto`（自动识别中英混杂）**。

---

### Step 3 · 配置 AI 文本润色与 DeepSeek / 自定义 API Key（Enhancement）
点击 VoiceInk 左侧 **Enhancement**，按用户在阶段 1 选定的方案操作：

- **🏆 最佳推荐方案（DeepSeek / 自定义 OpenAI 兼容 API）**：
  1. 打开顶部的 **AI Enhancement** 开关；
  2. 在 **AI Provider** 下拉框选择 **`Custom`**（OpenAI 兼容接口）；
  3. 填入以下参数（以 DeepSeek 为例，其他中转或模型替换成对应地址即可）：
     - **API Endpoint / Base URL**：`https://api.deepseek.com/v1/chat/completions`
     - **Model Name**：`deepseek-chat`（或你账号可用的快速模型如 `deepseek-flash`）
     - **API Key**：粘贴**你自己的 API Key**（仅存本机系统 Keychain，不会写入任何代码或 Git）；
  4. 点击保存/验证；若暂时没有 Key，可先去 [platform.deepseek.com](https://platform.deepseek.com) 申请，或先暂时关闭 Enhancement，随时再补填。
  5. *(注：如果用户希望 AI 帮忙把 Base URL 和 Model 名预先写进偏好，AI 可辅助核对，但 **API Key 务必由用户亲自在 VoiceInk 界面或 Keychain 输入**)*。

- **备选方案（零费用/纯离线）**：
  - **方案 B（不润色，最快）**：保持 **AI Enhancement** 关闭，直接上屏 `Cohere Transcribe 2.0` 的原生标点输出；
  - **方案 C（本机 Ollama）**：若阶段 1 检测到已装 Ollama，在 Provider 选 **`Ollama`**，选本机模型（如 `qwen2.5:3b`）；
  - **方案 D（VoiceInk 自带本地 Refine）**：选择内置本地模型离线润色。

---

### Step 4 · 快捷键、麦克风锁定与个人词典（Shortcuts / Audio / Dictionary）
1. **设置主快捷键（Settings / Shortcuts）**：
   - 将主录音快捷键设为 **`Fn`（Globe）**，模式选 **`Push to Talk`（按住说话，松手即上屏）**；
   - *(本 Fork 已解除 1 秒限制：按住 `Fn` 期间再按 `F10` 静音、`F11/F12` 音量、方向键或 `Ctrl/Cmd` 都会瞬间取消录音，零误触)*。
2. **确认麦克风设置（左侧 Audio → Audio Input）**：
   - **Microphone Mode** 选 **`Selected Microphone`**，指定你常用的固定麦（如 `MacBook Pro 麦克风`）；
   - 确认已开启 **「禁止自动使用 iPhone 连续互通麦克风」** 和 **「严格仅用所选麦克风（不可用时不自动切换）」**，防止合盖/锁屏时自动劫持手机麦；
   - **Recording Behavior**：保持 **Mute Audio While Recording = 关闭**、**Pause Media While Recording = 关闭**（边看视频边说话不打断视频）。
3. **配置个人业务词典（左侧 Dictionary，显著提升专有名词与中英混说准确率！）**：
   - **Vocabulary（自定义词表 —— 推荐优先使用）**：把你的业务专有名词、内部系统/项目名、同事姓名、中英文技术缩写批量加进去（逗号分隔，例如：`声纹锁, VoiceInk, DeepSeek, CAM++, CoreML, MossFormer2, 灰度集群, warning, PR, CI, GitHub`）。VoiceInk 每次润色时会自动把词表（最多前 500 个词）放进 `<VOCABULARY>` 和识别文本一起发给 DeepSeek，让大模型结合上下文自动把听错的词选回正确拼写。
   - **Word Replacements（词替换 —— 专治固定谐音错字）**：如果本地识别模型总是把某个词稳定听错成固定错字（比如总把 `联调` 听成 `链条`、把 `warning` 听成 `八年`），在这里加一条 `错词 → 正确词` 规则；它会在发给 DeepSeek **之前**做 100% 确定性的硬替换。
   - **Auto-Learn（自动学习）& 屏幕上下文（可选提效）**：开启词典里的 **Auto-Learn** 后，每次你把粘贴出来的错词手动改对，VoiceInk 会记录下来并自动建议写入词替换；开启 **Screen Context（屏幕上下文）** 后，当前窗口里出现的新项目名、人名、代码变量也会在录音时自动抽词并传给 DeepSeek 参考，无需提前录入。

---

### Step 5 · 录制本人声纹 & 开启声纹锁 + 下载 MossFormer2 抠图模型（Audio → Voiceprint Lock）
1. 打开左侧 **Audio** → 滚动到 **Voiceprint Lock (插件)** 卡片；
2. **录制主声纹（仅需一次，永远只读不被污染）**：
   - 点击 **「选择 / 预览文案」**，挑一段中英混杂的模板（也可点「换一条」）；
   - 点击 **「录制我的声纹」**，在相对安静的环境下用平时正常音量和语速从容朗读 **15~20 秒**（上限 60 秒，满 6 秒随时可点 **「完成录制」**）；
3. **打开声纹锁总开关**：
   - 打开 **「启用声纹锁（仅识别我的声音）」**（平时也可在**顶部菜单栏下拉菜单**一键热开关）；
   - **声纹匹配严格度（阈值）** 保持默认 **`0.38`**（安全区间 `0.35 ~ 0.42`）；
4. **下载并启用阿里 MossFormer2 AI 人声抠图（Metal GPU FP16）**：
   - 点击卡片里的 **「下载抠图模型」**（自动走国内源 `hf-mirror.com` 8 路并发下载，约 25 秒，纯 Swift 自动压缩为 ~112 MB FP16 权重，零 Python 依赖）；
   - 下载完成后默认自动切至 **「智能混音挽救」**；用户可根据芯片按需调整：
     | 芯片档位 | 5 秒短句耗时 | 10 秒语音耗时 | 推荐模式 |
     | :--- | :---: | :---: | :--- |
     | **M4 / M5 Pro & Max** | ~1.2 秒 | ~2.3 秒 | **智能混音挽救（默认）** 或 **始终开启（强抗外放首选）** |
     | **M1 / M2 / M3 Pro & Max** | ~1.5–2.5 秒 | ~3–4.5 秒 | **智能混音挽救（默认）** 或 **始终开启** |
     | **M1 / M2 基础版（如 8GB Air）** | ~2.5–4.5 秒 | ~5–8 秒 | **智能混音挽救（强烈推荐：安静 0 延迟，仅混音触发）** |
     | **Intel Mac** | 较慢 | 较慢 | **关闭**（仅用 CAM++ v2 声纹锁） |
   - *(提示：首次开启 MossFormer2 时会在后台花 ~4 秒预热编译一次 Metal 着色器，仅一次)*。
5. **（可选）多麦克风与办公室持续学习**：
   - 按需开启 **「自动学习我的声纹变化（办公室防污染模式）」**（6 重护栏防旁人污染，上限 6 个子模板，随时可点 **「清空学习记录」** 1 秒还原）；换耳机/轻声时也可以手动点 **「追加样本」**。

---

## 8. 阶段 4 · 4 步实测验收（AI 直接发下面文案让用户逐条测试）

全部配置好后，请把以下 4 步发给用户现场实测：

1. **安静长短句 + 纯英文（验 0 毫秒直通 & 不吞首词）**：
   - 按住 `Fn` 依次读：`好的，确认发送。` 和 `Please check the pull request and merge it after CI passes.`
   - **预期**：秒上屏、`Please` 完整保留，卡片底部显示 `原样透传`。
2. **纯外放拦截（验防误触 & 零 API 浪费）**：
   - 自己不出声，手机或电脑外放一段解说视频，按住 `Fn` 录 4~5 秒松手。
   - **预期**：弹出「声纹锁已拦截非本人声音」，零文字输出。
3. **边播视频同秒叠音 / 夹心混音（验 MossFormer2 抠人声）**：
   - 手机或电脑持续外放解说视频（不暂停不静音），按住 `Fn` 先等 2 秒 → 叠着视频声读：`第一件事，先把日志级别调成 warning；第二件事，把超时时间改成 30 秒。` → 再等 2 秒松手。
   - **预期**：视频解说 100% 消失，只干净输出你说的两句话。
4. **`Fn` 组合键防误触**：
   - 按住 `Fn` 浮窗弹出后再按 `F10`（静音）或 `Ctrl`。
   - **预期**：浮窗瞬间消失取消，无输出。

---

## 9. 常见问题与效果调优速查（用户遇到问题时，AI 按此直接排查）

| 遇到的问题 | 原因与解决方法 |
| :--- | :--- |
| **某些业务专有词、项目名、人名或英文缩写识别不准** | 1. 在左侧 **Dictionary → Vocabulary** 加入这些专有词（逗号批量添加），VoiceInk 会自动连同识别文本一起发给 DeepSeek 结合上下文纠偏；<br>2. 如果某词总是被固定听错成同一个错字（如 `链条 → 联调`），加到 **Dictionary → Word Replacements** 做确定性硬替换；<br>3. 开启 **Auto-Learn**（手动改错后自动学会）与 **Screen Context**（自动参考当前屏幕里的名词/代码）。 |
| **重编译安装后按 `Fn` 没反应，或识别完不自动粘贴** | 本地自签名每次重编签名哈希都会变化，macOS 辅助功能旧条目虽显示已勾选但实际失效。前往 **系统设置 → 隐私与安全性 → 辅助功能**，选中旧 `VoiceInk` 点 **`-` 彻底删除**，再点 **`+`** 重新添加 `/Applications/VoiceInk.app`。 |
| **录音无声，或合盖/锁屏后误调用 iPhone 麦克风** | 1. 确认 **Audio → Audio Input** 已锁定本机麦，并开启「禁止自动使用 iPhone 连续互通麦克风」与「严格仅用所选麦克风」；<br>2. 若麦克风授权异常，执行 `tccutil reset Microphone com.prakashjoshipax.VoiceInk` 后重启 App 重新允许。 |
| **自己轻声说话、感冒或换耳机时偶尔被声纹锁误拦截** | 1. 在 **Audio → Voiceprint Lock** 点 **「追加样本」** 补录一段该状态/该麦克风下的语音（不破坏原始干净主声纹）；<br>2. 或开启 **「自动学习（办公室防污染模式）」**；<br>3. 必要时把阈值从 `0.38` 微调到 `0.35~0.36`（不建议低于 `0.34`）。 |
| **旁边视频/同事声音太大，偶有串音漏过** | 1. 确保 **MossFormer2 抠图模型**已下载并启用；<br>2. M1–M5 Pro/Max 芯片可直接切到 **「始终开启」**（强抗同秒叠音）；<br>3. 可将声纹阈值微调至 `0.40~0.42`。 |
| **下载 CAM++ v2 或 MossFormer2 模型很慢 / 超时** | 应用已默认走国内源 `hf-mirror.com`（8 路并发，MossFormer2 约 25 秒下完）并在失败时自动回退 `huggingface.co`。若开了全局代理反而变慢，可临时关闭代理或改用直连重试。 |
| **不想用了，想恢复成安装前的旧版 VoiceInk** | 直接运行阶段 2A 生成的一键还原脚本：`~/Documents/VoiceInk-Backup-*/restore.sh`。 |

---

## 10. 关键改动文件索引（供开发者维护 / Upstream Rebase）

独立插件目录 `VoiceInk/Features/VoiceprintLock/`：
- `VoiceprintSpeakerModel.swift` — 3D-Speaker **CAM++ v2 CoreML** 国内源（`hf-mirror.com` + HF 兜底）下载器、加载/卸载、Kaldi Int16 缩放与 FBank CMN、变长 `0.4s–60s` 192 维声纹推理。
- `VoiceprintMossFormer2Model.swift` — 纯 Swift **Apple Silicon Metal GPU (`mlx-swift` FP16)** 实现的阿里 ClearerVoice `MossFormer2_SS_16K`（Apache-2.0）+ 零依赖 8 路并发国内源下载器与本地 FP16 `.safetensors` 转换器 + FP32 线性注意力防溢出。
- `VoiceprintLockService.swift` — 可开关总控、不可变锚点 + 最多 6 个 LRU 多原型库、6 重防污染自动学习、3 档 MossFormer2 模式（`autoRescue` / `alwaysOn` / `off`）、0.5s 居中滑窗 + 50ms 能量谷边界收紧 + 20ms 淡入淡出 + 纯本人无损直通。
- `VoiceprintPromptHelper.swift` — SwiftData 历史语句智能提取（优先中英混杂）+ 5 套内置多场景模板。
- `VoiceprintLockSettingsSection.swift` — 嵌入 Audio 设置页的 SwiftUI 控制卡片。

上游文件最小侵入挂钩：
- `VoiceInk/Features/AudioSettings/Views/AudioSetupView.swift` — 嵌入 `VoiceprintLockSettingsSection()` 与连续互通麦/严格锁定麦开关。
- `VoiceInk/Infrastructure/Audio/Devices/AudioDeviceManager.swift` & `AudioDeviceManager+RecordingRouting.swift` — CoreAudio 识别 iPhone/iPad 连续互通麦（`ccwl`/`ccwd`）及严格仅用所选麦克风保护。
- `VoiceInk/App/MenuBar/MenuBarView.swift` — 顶部菜单栏一键热开关。
- `VoiceInk/Features/Recording/Workflows/VoiceInkEngine.swift` — 仅在 `VoiceprintLockService.shared.isActive` 时挂载流式声纹门控。
- `VoiceInk/Features/Recording/Workflows/TranscriptionPipeline.swift` — 始终执行离线 WAV 过滤（兼容 Cohere 中文 `.useBatchFallback`）+ 空文本跳过 AI 润色。
- `VoiceInk/Features/Shortcuts/Coordination/ShortcutMonitor.swift` — 单修饰键（`Fn`）按住期间叠加任意键、`NX_SYSDEFINED` 媒体键（如 `Fn + F10`，纯 CoreGraphics `CGEventField` 线程安全解析，避免后台线程调用 `NSEvent(cgEvent:)` 崩溃）或其他修饰键时无时限即时取消录音。
