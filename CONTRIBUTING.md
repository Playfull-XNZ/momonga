# Contributing to Momonga

Build both components from the [repository root](docs/guide.md#构建与测试). Include a regression test when changing a provider, installation path or persistence format. Keep examples synthetic. Use a temporary home and isolated Rime directories in tests. Contributions to Momonga code are provided under GPL-3.0-only.

## Testing

Normal Apple Development and Developer ID builds include both signed input method icons. The single picker in Experiments defaults to the flying squirrel. Changes take effect after restarting the Mac. For compile-only tests, `MOMONGA_SIGN_ID=-` stages just the default icon. To test a fixed 中 icon locally, set `MOMONGA_ICON=zhong` for both build scripts and tests. Release builds require the default flying squirrel and its signed 中 variant.

For each architecture, keep both the release archive and the combined app bundles below 50,000,000 bytes each. Bundle size includes the embedded input method. Separately downloaded dictionaries and models are excluded.

Run `bash Tests/run.sh` with `MOMONGA_STAGE` set to the directory containing both staged apps. The suite checks bundle contents and signatures, provider responses, shortcut handling, audio ordering, local worker failure, dictionary deployment through librime, restore failures, sync checkpoints and update rollback. It uses temporary processes and simulated clients. It does not register a macOS input source. The [full suite](Tests/INVARIANTS.md#全量测试入口) includes continuous typing and performance measurements. The first run caches about 426 MB of verified upstream releases. Set `MOMONGA_TEST_ASSETS` to a prefilled cache for offline runs.

Before a release, test a clean installation and an upgrade in a separate macOS account on the minimum and current supported systems. Include both appearances, input source switching, Chrome and Spotlight, secure fields, application changes while dictating, offline operation and an iCloud merge between two devices. Test the signed upgrade and rollback with a previous release.

## Release process

1. Update the version and build in `scripts/build-common.sh`. Review upstream licenses, pinned artifacts and changes to the frontend. Build from a clean tagged commit and record the Xcode and SDK versions.
2. Set `MOMONGA_RELEASE=1`, `MOMONGA_SIGN_ID` to a Developer ID Application identity, and `MOMONGA_UPDATE_PUBLIC_KEY` to the base64-encoded 32-byte Ed25519 public key. Keep the private seed outside the checkout. Never include it in application resources or logs.
3. Build each architecture in a separate, empty `MOMONGA_STAGE`. Set `MOMONGA_ARCH` to `arm64` or `x86_64` for both scripts. Run `bash build-and-deploy.sh` to stage `Momonga.app` and `icon-zhong/Momonga.app`. These use the same executable code and input source IDs with different icons. [Notarize both input methods with Apple](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution/) and staple and validate each ticket before building the companion.
4. Build the companion with `bash Momonga/build.sh`. It embeds the default input method and the signed files needed to reconstruct the 中 variant. Notarize the companion and staple its ticket. Run the test suite on the matching architecture. Verify the companion and both input methods with `syspolicy_check distribution`.
5. Set `MOMONGA_UPDATE_KEY_FILE` to a private file (mode 0600) containing the base64-encoded 32-byte Ed25519 seed. Run `bash build-release.sh "$MOMONGA_STAGE"`. The release tool unpacks the tarball, reconstructs the alternate icon variant, checks the distribution signatures, stapled tickets and executable equivalence, then signs the archive name and SHA-256 digest. The tarball contains only the companion and the default input method at its root.
6. Publish `Momonga-v<version>-macOS-arm64.tar.gz`, `Momonga-v<version>-macOS-x86_64.tar.gz` and their detached `.tar.gz.sig` files together with the SHA-256, release notes and corresponding source. Use tag `v<version>`. Check that the GitHub API returns the expected SHA-256 digests and sizes for both pairs, including two 64-byte signatures. Never upload a `.zip` asset. The v1.2.0 updater attempts to install any ZIP and replaces the input method signature. A tarball directs those users to the release page for manual installation.
7. Include the exact source tree, build instructions, scripts, license notices and sources required for bundled components. Check the [dependency inventory](THIRD_PARTY_NOTICES.md) against the actual binaries and retain corresponding source archives. Keep the tag and release assets immutable.

For repeat releases, set `MOMONGA_SIGNED_RUNTIME` to the path of a previously signed `Momonga.app` containing the target architecture and use the signing certificate's 40-digit SHA-1 fingerprint as `MOMONGA_SIGN_ID`. The build verifies each nested signature against the selected certificate and compares the unsigned bytes for the target architecture with the pinned runtime. It signs changed or missing components and always signs both outer apps. No permanent Keychain access is required.

Publish security changes with migration instructions. A change of update verification key or signing team requires a separately verified manual upgrade.
