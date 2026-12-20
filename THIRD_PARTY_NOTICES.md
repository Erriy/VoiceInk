# Third-Party Notices & Attributions

This repository (`Erriy/VoiceInk`) is an unofficial community fork of **VoiceInk**, licensed under the **GNU General Public License v3.0 (GPL-3.0)** (see [LICENSE](LICENSE)).

Below are the upstream projects, adapted source components, and runtime-downloaded third-party models used by the additions in this fork.

---

## 1. VoiceInk (Upstream Base Project)

- **Repository:** [Beingpax/VoiceInk](https://github.com/Beingpax/VoiceInk)
- **License:** GNU General Public License v3.0 (GPL-3.0)
- **Notes:** All original VoiceInk source code, assets, build tooling, and existing third-party dependencies retain their original copyrights and licenses. Please support the original author at [tryvoiceink.com](https://tryvoiceink.com).

---

## 2. DScribe (`Only my voice` VoiceGate Reference)

- **Repository:** [jnikhil652/dscribe](https://github.com/jnikhil652/dscribe)
- **License:** MIT License
- **Used in:** `VoiceInk/Features/VoiceprintLock/VoiceprintLockService.swift` (streaming sliding-window hysteresis `VoiceGate` design pattern was adapted and extended for VoiceInk's offline 0.5s centered-window smooth gating, streaming pipeline, and multi-prototype learning).

```text
MIT License

Copyright (c) 2026 Buildverse

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 3. On-Device Speaker Embedding Models (Downloaded at Runtime Only)

When the optional **Voiceprint Lock** plugin is enrolled or enabled on macOS 15+, the application downloads compiled Core ML speaker embedding models (`CamPlusPreprocessor_v2.mlmodelc` and `CamPlusPlus_v2.mlmodelc`, ~20 MB total) at runtime to:

```text
~/Library/Application Support/com.prakashjoshipax.VoiceInk/VoiceprintLock/campplus-v2-f316edb/
```

These model weights are **NOT** bundled or distributed in this Git repository.

- **Upstream Model:** Alibaba DAMO Academy / 3D-Speaker / FunASR **CAM++** (`iic/speech_campplus_sv_zh-cn_16k-common`)
- **Core ML Conversion:** Fluid Inference — [FluidInference/campplus-coreml](https://huggingface.co/FluidInference/campplus-coreml) (pinned revision `f316edbc70d9023a94aaf8965538aba4330dc28e`)
- **License:** [3D-Speaker / ModelScope FunASR Model License](https://modelscope.cn/models/iic/speech_campplus_sv_zh-cn_16k-common) (Core ML conversion repo by Fluid Inference)

---

## 4. On-Device Speech Separation Model — MossFormer2_SS_16K (Downloaded at Runtime Only)

When the user optionally enables **AI Speech Separation (MossFormer2 · Metal GPU)** inside Voiceprint Lock settings, the application downloads the `MossFormer2_SS_16K` weights at runtime, converts them locally into Apple Silicon MLX FP16 `.safetensors` (~112 MB), and stores them at:

```text
~/Library/Application Support/com.prakashjoshipax.VoiceInk/VoiceprintLock/mossformer2-ss-16k-fp16/
```

These model weights are **NOT** bundled or distributed in this Git repository.

- **Upstream Architecture & Weights:** Alibaba DAMO Academy / [modelscope/ClearerVoice-Studio](https://github.com/modelscope/ClearerVoice-Studio) (`MossFormer2_SS_16K`, ICASSP 2024)
- **ONNX Distribution Source:** [iazShadow/mossformer2-ss-16k-onnx](https://huggingface.co/iazShadow/mossformer2-ss-16k-onnx) (pinned revision `291614c7539242b840e9662f18f8b2d551255461`)
- **Swift MLX Inference Engine:** Pure-Swift `mlx-swift` Metal GPU FP16 implementation in `VoiceInk/Features/VoiceprintLock/VoiceprintMossFormer2Model.swift` (adapted from ClearerVoice-Studio's Apache-2.0 PyTorch architecture)
- **License:** Apache License, Version 2.0 ([Apache-2.0](https://www.apache.org/licenses/LICENSE-2.0)) — compatible with GPL-3.0
