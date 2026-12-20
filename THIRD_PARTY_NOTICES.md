# Third-Party Notices & Attributions

This repository (`Erriy/VoiceInk`) is an unofficial community fork of **VoiceInk**, licensed under the **GNU General Public License v3.0 (GPL-3.0)** (see [LICENSE](LICENSE)).

Below are the upstream projects, adapted source components, and runtime-downloaded third-party models used by the additions in this fork.

---

## 1. VoiceInk (Upstream Base Project)

- **Repository:** [Beingpax/VoiceInk](https://github.com/Beingpax/VoiceInk)
- **License:** GNU General Public License v3.0 (GPL-3.0)
- **Notes:** All original VoiceInk source code, assets, build tooling, and existing third-party dependencies retain their original copyrights and licenses. Please support the original author at [tryvoiceink.com](https://tryvoiceink.com).

---

## 2. DScribe (`Only my voice` CoreML Speaker Model & VoiceGate Reference)

- **Repository:** [jnikhil652/dscribe](https://github.com/jnikhil652/dscribe)
- **License:** MIT License
- **Used in:** `VoiceInk/Features/VoiceprintLock/VoiceprintSpeakerModel.swift` and `VoiceInk/Features/VoiceprintLock/VoiceprintLockService.swift` (CoreML `FBank.mlmodelc` / `Embedding.mlmodelc` loading, 10-second tiling inference wrapper, and 1-second + 0.5-second sliding-window hysteresis gating logic were adapted and extended for VoiceInk's offline/streaming pipelines and multi-prototype learning).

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

When the optional **Voiceprint Lock** plugin is enrolled or enabled on macOS 15+, the application downloads compiled Core ML speaker embedding models (`FBank.mlmodelc` and `Embedding.mlmodelc`, ~15 MB total) at runtime to:

```text
~/Library/Application Support/com.prakashjoshipax.VoiceInk/VoiceprintLock/speaker-7eab74f/
```

These model weights are **NOT** bundled or distributed in this Git repository.

- **Upstream Models:** pyannote `community-1` / WeSpeaker / BUT Speech@FIT
- **Core ML Conversion:** Fluid Inference — [FluidInference/speaker-diarization-coreml](https://huggingface.co/FluidInference/speaker-diarization-coreml) (pinned revision `7eab74f3463c736418d0eb10296261ae581146c9`)
- **License:** Creative Commons Attribution 4.0 International ([CC-BY-4.0](https://creativecommons.org/licenses/by/4.0/))
