# Security and data handling

## Reporting a problem

Use **Report a vulnerability** under the repository Security tab when available. If private reporting is unavailable, open an issue requesting a private contact channel. Share only the affected version and a general description in public. Keep credentials, recordings, transcripts, dictionaries, configuration files and personal paths out of reports and screenshots.

## Data flows

| Feature | Data and destination |
| --- | --- |
| Pinyin | Rime reads and writes configuration, vocabulary and learned rankings in `~/Library/Rime`. Enabling iCloud Drive sync exports Rime sync files to the configured iCloud folder. |
| On-device speech | Apple Speech or a local MLX worker processes the audio. MLX uses a private temporary WAV file. The app removes it after use and checks for leftovers on startup. Runtime and model files are stored under `~/Library/Application Support/Momonga/LocalASR`, downloaded from GitHub, PyPI and Hugging Face. |
| Cloud speech | The selected provider receives audio. Compatible providers can receive personal terms when cloud vocabulary is enabled. |
| Text processing | The selected processor can receive the transcript, formatting instructions, enabled context and opted-in vocabulary. Switching from cloud to on-device speech automatically turns off cloud text processing. The operator of a local HTTP endpoint controls any onward forwarding. |
| Dictation insertion | The two signed components exchange text through a local Unix socket. They check the peer identity and active session. If a target changes, review the draft before retrying. A deferred switch may have no input client at recording start, so a field within the same process cannot always be identified. |
| History and settings | The companion stores settings, usage totals, safety backup zips (`Backups/`), and optional history under `~/Library/Application Support/Momonga`. Turning history storage off removes its saved history file. Re-enabling it applies to future recordings. Optional clipboard copying uses the system pasteboard. Enabling launch at login writes `~/Library/LaunchAgents/app.momonga.studio.plist`. |
| Experimental diagnostics | Sharing is off by default. Local export works without sharing and excludes target app IDs when sharing is off. One explicit opt-in enables usage and failure reports to the configured HTTPS endpoint. Up to 64 typed events cover the last two minutes, with relative times, target app IDs, versions, CPU architecture, feature state and aggregate audio duration, pause count and total pause time. No text, transcripts, candidates, audio samples, keystrokes, credentials, window titles, raw logs or device IDs. App IDs can reveal usage habits. Changing endpoints invalidates consent. See the [private inbox](SupportServer/README.md) for retention and deployment. |
| Credentials | API keys and OAuth tokens use macOS Keychain. Service credentials are scoped to their provider and network origin. Changing an address may require entering the key again. ChatGPT OAuth sign-in briefly binds a loopback (`127.0.0.1`) HTTP listener to receive the browser callback and validates the PKCE `state` parameter. |
| Updates | The app contacts GitHub for release metadata and selected downloads. Schema and grammar upgrades require reviewed digests. Dictionary updates accept a fixed set of data tables and verify the release asset digest. Application updates require both Apple distribution validation and the embedded update key. |

## Backups and recovery

Exported ZIPs can contain personal terms, configuration, custom instructions and service URLs. Store them privately. Backups do not include Keychain entries, recordings, learned user databases or history. Keep a separate copy of your Rime folder while the input method is stopped.

Only import trusted configuration. The importer keeps the local installation ID, sync location, update source and history policy. Importing companion settings turns off dictation, cloud vocabulary sharing, and cloud processing when local recognition is selected. Review destinations before re-enabling these features.

An interrupted application update can leave a hidden `.momonga-update-<UUID>` directory beside each bundle. If automatic rollback fails, quit both components and keep both directories. Check `transaction.plist` and `state` beside the companion, then restore the two matching `previous.app` bundles or reinstall a verified pair. Preserve the Rime user folder.
