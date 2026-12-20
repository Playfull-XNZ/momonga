#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-palette.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
for entry in PaletteTests PaletteAppKit; do
  swiftc -parse-as-library -target "$(uname -m)-apple-macos15.0" \
    MomongaIME/sources/IMKTransport.swift DictationPalette/PaletteSession.swift \
    "Tests/IMK/$entry.swift" -o "$work/$entry"
  HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/$entry"
done
# Verify the production ObjC entry point and plist without ever registering the bundle.
MOMONGA_STAGE="$work/stage" MOMONGA_SIGN_ID=- MOMONGA_RELEASE=0 bash scripts/build-dictation-palette.sh
plist="$work/stage/MomongaDictation.app/Contents/Info.plist"
[[ "$(plutil -extract InputMethodType raw -o - "$plist")" == palette ]]
[[ "$(plutil -extract InputMethodServerControllerClass raw -o - "$plist")" == MomongaPaletteController ]]
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$plist")" == app.momonga.inputmethod.DictationPalette ]]
swiftc -parse-as-library -target "$(uname -m)-apple-macos15.0" \
  Momonga/Sources/{ReleaseVerifier,DictationPanelAccess}.swift Tests/PanelAccessTests.swift -o "$work/panel-access"
HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/panel-access"
swiftc -parse-as-library Momonga/Sources/ReleaseVerifier.swift Tests/IMK/PaletteSignatureTests.swift -o "$work/panel-signature"
HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/panel-signature" "$work" "${MOMONGA_ARCH:-$(uname -m)}"
