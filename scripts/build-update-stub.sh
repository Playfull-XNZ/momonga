#!/usr/bin/env bash
# Updaters in 1.3.9 to 1.4.1 refuse a companion without this signed bundle.
# It does nothing, is never installed and registers no input source.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
: "${MOMONGA_STAGE:?Use an isolated staging directory}"
source "$ROOT/scripts/build-common.sh"
[[ ! -e "$STAGE/MomongaDictation.app" && ! -L "$STAGE/MomongaDictation.app" ]] || exit 2
APP="$WORK/MomongaDictation.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>MomongaDictation</string>
  <key>CFBundleIdentifier</key><string>app.momonga.inputmethod.DictationPalette</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$MOMONGA_VERSION</string>
  <key>CFBundleVersion</key><string>$MOMONGA_BUILD</string>
  <key>LSBackgroundOnly</key><true/>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>InputMethodServerControllerClass</key><string>MomongaPaletteController</string>
  <key>InputMethodType</key><string>palette</string>
  <key>ComponentInvisibleInSystemUI</key><true/>
</dict></plist>
PLIST
mark_edition "$APP"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE.txt"
printf 'int main(void) { return 0; }\n' |
  clang -x c -Os -arch "$MOMONGA_ARCH" -mmacosx-version-min=15.0 -o "$APP/Contents/MacOS/MomongaDictation" -
sign_code "$APP"
stage_app
