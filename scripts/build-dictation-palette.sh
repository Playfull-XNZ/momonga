#!/usr/bin/env bash
# Stage the 小飞鼠听写 palette, which dictation uses when another input source is selected.
# Building it never registers an input source. The installer copies it next to Momonga.app.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
: "${MOMONGA_STAGE:?Use an isolated staging directory}"
source "$ROOT/scripts/build-common.sh"
[[ ! -e "$STAGE/MomongaDictation.app" && ! -L "$STAGE/MomongaDictation.app" ]] || exit 2
APP="$WORK/MomongaDictation.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/DictationPalette/Info.plist" "$APP/Contents/"
plutil -replace CFBundleShortVersionString -string "$MOMONGA_VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$MOMONGA_BUILD" "$APP/Contents/Info.plist"
mark_edition "$APP"
cp "$ROOT/MomongaIME/resources/rime-momonga.pdf" "$APP/Contents/Resources/"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE.txt"
swiftc -parse-as-library -Osize -module-name MomongaDictation \
  -target "$MOMONGA_ARCH-apple-macos15.0" -enable-bare-slash-regex \
  "$ROOT/MomongaIME/sources/IMKTransport.swift" "$ROOT/MomongaIME/sources/DeveloperLog.swift" "$ROOT"/DictationPalette/*.swift \
  -o "$APP/Contents/MacOS/MomongaDictation"
nm "$APP/Contents/MacOS/MomongaDictation" | grep -F '_OBJC_CLASS_$_MomongaPaletteController' >/dev/null
sign_code "$APP"
stage_app
