# 小飞鼠 · Momonga

Momonga combines a Chinese input method for macOS with a dictation and settings app. **The input method is a modified fork of [Rime Squirrel (鼠须管)](https://github.com/rime/squirrel).** This repository maintains the [frontend changes](squirrel/MODIFICATIONS.md) alongside the companion app and build scripts. Momonga is an independent project.

- Type with [Rime](https://rime.im) and optional [Wanxiang Pinyin](https://github.com/amzxyz/rime-wanxiang). The horizontal candidate bar supports inline placement, a capsule selection and an expanded grid.
- Dictate with Apple Speech, local MLX models, Doubao, DashScope or an OpenAI-compatible service. Choose raw transcription or a separate text processing provider.
- Manage personal vocabulary, local history, optional iCloud Drive sync and updates from the companion app.

## Compatibility

Apple Silicon and macOS 15 or later are required. Native glass and the Apple Speech integration require macOS 26 or later. Apple Intelligence also requires an eligible device, language and downloaded model. Dictation needs microphone permission. Standalone right Command and right Option are hold-only shortcuts.

## Dictation shortcuts

Turn on **Enable Dictation** in **Recognition**. Turning it off disables the speech, shortcut and AI Polish settings while keeping your history available.

Under **Shortcuts → Start Dictation**, choose **Add Shortcut** to record another key combination. Click a keycap to replace a shortcut or choose one from the **Remove** menu. Existing settings retain the original shortcut. If another app uses one of your shortcuts, the others still work.

Fn and key combinations share the selected trigger mode. Hold a standalone right Command or right Option for 0.3 seconds to start recording and release it to finish. When dictation is locked, press any configured shortcut to finish. Press Esc to cancel.

## Installation and upgrades

See [Releases](https://github.com/XNZ-xnz/momonga/releases) for published builds. The instructions below describe the current source tree. Earlier releases have a different updater and dictation protocol.

1. Back up `~/Library/Rime` and `~/Library/Application Support/Momonga`. Switch to another input source and quit both components before replacing an existing installation.
2. Open the `Momonga-v<version>-macOS-arm64.tar.gz` archive. Install the companion at `/Applications/小飞鼠.app` and the matching input method at `~/Library/Input Methods/Momonga.app`. On first install, the companion can install its embedded input method.
3. Enable Momonga in System Settings → Keyboard → Input Sources. Sign out and back in if macOS still lists a previous version. Never run two frontends that write to the same Rime user database.
4. Open the companion to configure Pinyin and dictation. Existing MLX users should reinstall the runtime once. Matching model weights can be reused after verification.

Move from v1.2.0 or a development build to a signed release manually. The new updater requires a trusted distribution build, an embedded Ed25519 verification key and a signed release. The companion and input method are upgraded together. To roll back, quit both components, restore the previous matching pair, and restore your settings backup if needed.

## Privacy

For on-device dictation, choose Apple Speech or local MLX, select raw text or a local processor, and leave cloud vocabulary disabled. iCloud sync, software checks and model downloads have separate controls. See [Security and data handling](SECURITY.md) for what leaves the Mac, file locations and reporting guidance.

## Build and test

Use an Apple Silicon Mac with Xcode and the macOS 26 SDK or newer. Use the same signing identity for both builds. By default the scripts select an Apple Development identity. Set `MOMONGA_SIGN_ID=-` for a compile-only build without a certificate.

```bash
export MOMONGA_STAGE="$(mktemp -d)"
bash build-and-deploy.sh
bash SquirrelStudio/build-studio.sh
bash Tests/run.sh
```

Both scripts write to the staging directory and leave installed apps and system services alone. The default location is `dist/stage`. Choose an empty directory for each pair. The input method script downloads a specific Squirrel package, verifies its SHA-256, and extracts the runtime without running its installer. For an offline build, set `MOMONGA_SQUIRREL_PKG` to the matching [package](THIRD_PARTY_NOTICES.md). Set `MOMONGA_ICON=zhong` before building for the 中 input source icon. The icon is part of the signed bundle.

[Contributing](CONTRIBUTING.md) covers tests and release preparation. [Third-party notices](THIRD_PARTY_NOTICES.md) list the engine, plugins, dictionaries, model revisions and upstream licenses.

## License

The Momonga companion, build scripts, tests and project-owned changes to the frontend are licensed under the [GNU General Public License version 3 only](LICENSE) (SPDX `GPL-3.0-only`). The [Squirrel frontend](squirrel/LICENSE.txt) retains its upstream GPL v3 notices. Third-party components and data retain their respective terms.

You may use, modify and redistribute the covered code, including commercially. When distributing a modified version, retain the notices, identify and date the changes, and provide recipients the corresponding source under GPL v3 as required by the license. The software comes without warranty. The project name and logos carry no grant of trademark rights.
