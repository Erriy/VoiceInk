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

## 1. Environment Preflight Check

Run this read-only check first:

```zsh
sw_vers
uname -m
ls -ld /Applications/Xcode.app 2>/dev/null || echo "MISSING: Xcode.app (macOS 15+ SDK required)"
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -version
ls -ld /Applications/VoiceInk.app 2>/dev/null || echo "No existing VoiceInk.app"
ls -ld "$HOME/VoiceInk-Dependencies/whisper.cpp/build-apple/whisper.xcframework" 2>/dev/null || echo "Need to build whisper.xcframework"
```

**Requirements:**
- macOS 15.0+ (Apple Silicon strongly recommended for CoreML / ANE acceleration, ~5–7 ms/sec)
- Full **Xcode.app** installed (Command Line Tools alone cannot build `.xcodeproj`)
- `git` and `cmake` (if `whisper.xcframework` needs to be built from scratch)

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

## 5. Pre-Download the On-Device CoreML Speaker Model (~15 MB, Optional but Recommended)

The app downloads this automatically on first enrollment, but pre-downloading it here makes first-time enrollment instant:

```zsh
MODEL_DIR="$HOME/Library/Application Support/com.prakashjoshipax.VoiceInk/VoiceprintLock/speaker-7eab74f"
REV="7eab74f3463c736418d0eb10296261ae581146c9"
BASE="https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/$REV"
FILES=(
  "FBank.mlmodelc/analytics/coremldata.bin"
  "FBank.mlmodelc/coremldata.bin"
  "FBank.mlmodelc/metadata.json"
  "FBank.mlmodelc/model.mil"
  "FBank.mlmodelc/weights/weight.bin"
  "Embedding.mlmodelc/analytics/coremldata.bin"
  "Embedding.mlmodelc/coremldata.bin"
  "Embedding.mlmodelc/metadata.json"
  "Embedding.mlmodelc/model.mil"
  "Embedding.mlmodelc/weights/weight.bin"
)

if [ ! -f "$MODEL_DIR/Embedding.mlmodelc/weights/weight.bin" ]; then
  for f in "${FILES[@]}"; do
    mkdir -p "$MODEL_DIR/$(dirname "$f")"
    curl -sSL -f "$BASE/$f" -o "$MODEL_DIR/$f"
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

> **macOS Permissions Note**: Because local builds use ad-hoc signing (`-`), macOS may ask the user once to re-grant **Microphone** and **Accessibility** permissions in System Settings after replacing `/Applications/VoiceInk.app`.

---

## 7. Post-Install User Configuration Guide (Share With User After Launch)

Tell the user to complete these 4 steps inside VoiceInk:

1. **Open VoiceInk → `Audio` → `Voiceprint Lock (插件)`** (default state is **OFF**).
2. **Enroll Primary Voiceprint (Anchor)**:
   - Click **「选择 / 预览文案」** to pick from their own mixed Chinese/English history or 5 built-in templates.
   - Click **「录制我的声纹」** (max 60s, relaxed elapsed timer; click **「完成录制」** any time after 6s — ~15–20s of natural speech is ideal).
3. **Toggle ON & Tune Threshold**:
   - Turn ON **「启用声纹锁（仅识别我的声音）」** (also available as a 1-click toggle in the top Menu Bar).
   - Keep **Threshold** at the recommended **`0.35`** (range `0.20 ~ 0.65`). Check the bottom diagnostic line (`上次检测：...`) after a couple of dictations.
4. **Optional Office-Safe Continuous Learning / Extra Mic Support**:
   - Switching mics/headsets or speaking softly? Click **「追加样本」** (max 45s, finish after 4s) in a quiet moment to add a sub-prototype (up to 6).
   - Optionally enable **「自动学习我的声纹变化（办公室防污染模式）」** (default OFF; only learns when 0 blocks dropped, ≥3s, RMS ≥ -32 dBFS, every block ≥ 0.55, anchor similarity `0.58 ~ 0.82`).
   - Anytime you want to revert learned prototypes, click **「清空学习记录」** (immutable primary voiceprint stays intact).

---

## 8. Key Modified Files Reference (For Future Maintenance / Upstream Rebase)

All plugin code is isolated in `VoiceInk/Features/VoiceprintLock/`:
- `VoiceInk/Features/VoiceprintLock/VoiceprintSpeakerModel.swift` — CoreML model downloader, loader/unloader, WAV chunk parser, 10s-tiled embedding & cosine similarity.
- `VoiceInk/Features/VoiceprintLock/VoiceprintLockService.swift` — Toggleable service, immutable anchor + max-6 LRU multi-prototype store, 6-guardrail office auto-learn, offline short/long/faint-audio filter (`-52 dBFS` classify floor, `-42 dBFS` active speech), streaming gate.
- `VoiceInk/Features/VoiceprintLock/VoiceprintPromptHelper.swift` — Smart SwiftData history prompt selector (prioritizing Chinese+English code-switching) + 5 multi-scenario built-in templates.
- `VoiceInk/Features/VoiceprintLock/VoiceprintLockSettingsSection.swift` — SwiftUI settings card embedded in Audio Settings.

Minimal hooks in upstream VoiceInk files:
- `VoiceInk/Features/AudioSettings/Views/AudioSetupView.swift` — embeds `VoiceprintLockSettingsSection()`.
- `VoiceInk/App/MenuBar/MenuBarView.swift` — 1-click Menu Bar toggle.
- `VoiceInk/Features/Recording/Workflows/VoiceInkEngine.swift` — wraps streaming audio callback only when `VoiceprintLockService.shared.isActive`.
- `VoiceInk/Features/Recording/Workflows/TranscriptionPipeline.swift` — always runs offline WAV pre-filter when active (handles streaming `.useBatchFallback` such as Cohere Chinese) + skips AI enhancement on empty text.
- `VoiceInk/Features/Shortcuts/Coordination/ShortcutMonitor.swift` — cancels held modifier-only shortcuts (`Fn`) on any key, `NX_SYSDEFINED` media key (e.g. `Fn + F10`), or extra modifier key (`Fn + Ctrl/Cmd`), without the 1-second timeout limit.
