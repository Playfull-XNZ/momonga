# Momonga (小飞鼠)

Native macOS Rime input method and AI voice dictation companion for Apple Silicon, built on [Rime](https://rime.im) / [Squirrel](https://github.com/rime/squirrel) and [Wanxiang Pinyin](https://github.com/amzxyz/rime-wanxiang).

## Features

- **Native Rime Input Method (`MomongaIME`)**
  - Floating capsule candidate bar with automatic light/dark appearance and expandable candidate grid
  - In-app updates for Wanxiang Pinyin schema, daily dictionaries, and LTS grammar model
  - Background iCloud Drive user dictionary merge sync across Macs (isolated per device)
  - Switchable menu bar icon (Momonga mark or classic `中`)
- **IMK-Bridged Voice Dictation (`Momonga`)**
  - Inserts dictated text directly at the cursor through InputMethodKit — requires Microphone access only (no Accessibility, Input Monitoring, or Screen Recording)
  - Global `Fn`, Right `⌥`, Right `⌘`, or custom shortcut triggers with Smart (hold/tap), Hold, and Toggle modes
  - Multiple ASR backends: Doubao Streaming ASR, Alibaba DashScope, OpenAI-compatible endpoints (Groq, OpenAI, SiliconFlow, custom), local Apple Silicon MLX (`Qwen3-ASR` / `Whisper`), and Apple on-device Speech
  - Optional AI post-processing (Raw / Light / Smart / Custom) via ChatGPT OAuth, OpenAI, DeepSeek, Gemini, Volcengine Ark, OpenRouter, Ollama, or Apple Intelligence
  - Personal vocabulary dictionary, app-aware formatting rules, local usage/cost tracking, and searchable dictation history
- **In-App Self-Updates**
  - Checks [GitHub Releases](https://github.com/XNZ-xnz/momonga/releases) daily on launch and updates both `/Applications/小飞鼠.app` and `~/Library/Input Methods/Momonga.app` atomically

## Requirements

- Apple Silicon Mac (`arm64`)
- macOS 15.0+

## Install

Download the latest `Momonga-vX.Y.Z-macOS-arm64.zip` from [Releases](https://github.com/XNZ-xnz/momonga/releases), extract it, move `小飞鼠.app` into `/Applications`, and launch it to complete the guided input method setup.

## Repository Layout

```text
.
├── SquirrelStudio/         # Companion app & dictation engine (Swift + SwiftUI)
│   ├── Sources/            # App, ASR providers, AI polish, IMK bridge, updater, UI
│   ├── Resources/          # App icon assets
│   └── build-studio.sh     # Build and install /Applications/小飞鼠.app
├── squirrel/               # Customized Squirrel IMK frontend (MomongaIME)
├── build-and-deploy.sh     # Build, sign, and register ~/Library/Input Methods/Momonga.app
├── build-release-zip.sh    # Package Momonga-vX.Y.Z-macOS-arm64.zip for GitHub Releases
└── squirrel.entitlements   # IMK bundle entitlements
```

## Build from Source

### 1. Build the Input Method (`~/Library/Input Methods/Momonga.app`)

Requires `librime.1.dylib` from an existing `Momonga.app` or upstream `Squirrel.app` (override with `LIBRIME_SEED_APP=/path/to/Squirrel.app` if installed elsewhere):

```bash
bash build-and-deploy.sh
```

### 2. Build the Companion App (`/Applications/小飞鼠.app`)

Automatically uses an available `Apple Development` or `Developer ID Application` signing identity (override via `MOMONGA_SIGN_ID`):

```bash
bash SquirrelStudio/build-studio.sh
```

### 3. Package a Release

Bump `CFBundleShortVersionString` and `CFBundleVersion` in `SquirrelStudio/build-studio.sh` and `build-and-deploy.sh`, rebuild both bundles, then package and publish:

```bash
bash build-release-zip.sh
gh release create vX.Y.Z dist/Momonga-vX.Y.Z-macOS-arm64.zip --title "vX.Y.Z"
```

## Credits & License

- Input method frontend is derived from [rime/squirrel](https://github.com/rime/squirrel) under GPL-3.0 (see [`squirrel/LICENSE.txt`](squirrel/LICENSE.txt)).
- Cloud dictionary, schema, and grammar updates are fetched from [amzxyz/rime-wanxiang](https://github.com/amzxyz/rime-wanxiang) and [amzxyz/RIME-LMDG](https://github.com/amzxyz/RIME-LMDG).
