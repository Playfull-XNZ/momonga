#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STUDIO_DIR="$ROOT/SquirrelStudio"
SRC="$STUDIO_DIR/Sources"
source "$ROOT/scripts/build-common.sh"
APP="$WORK/小飞鼠.app"
IME_APP="$STAGE/Momonga.app"
[[ ! -e "$STAGE/小飞鼠.app" ]] || { echo "Use a fresh MOMONGA_STAGE directory" >&2; exit 1; }
codesign --verify --strict --deep "$IME_APP"
[[ "$(lipo -archs "$IME_APP/Contents/MacOS/MomongaIME")" == "$MOMONGA_ARCH" ]] || {
  echo "Input method architecture does not match MOMONGA_ARCH." >&2; exit 1
}
EXEC_NAME="Momonga"
BUNDLE_ID="app.momonga.studio"
BIN="$APP/Contents/MacOS/$EXEC_NAME"
sources=("$ROOT/squirrel/sources/IMKTransport.swift")
while IFS= read -r -d '' file; do sources+=("$file"); done < <(find "$SRC" -name '*.swift' -print0)
mkdir -p "$APP/Contents/MacOS"
swiftc -O \
  -module-name Momonga \
  -parse-as-library \
  -target "$MOMONGA_ARCH-apple-macos15.0" \
  -sdk "$(xcrun --show-sdk-path)" \
  -framework AppKit \
  -framework SwiftUI \
  -framework Carbon \
  -framework AVFoundation \
  -framework CoreAudio \
  -framework AudioToolbox \
  -framework ApplicationServices \
  -framework Security \
  -framework QuartzCore \
  -framework Speech \
  -Xlinker -weak_framework -Xlinker FoundationModels \
  -lz -larchive "${sources[@]}" -o "$BIN"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/zh-Hans.lproj" "$APP/Contents/Resources/en.lproj"
cat > "$APP/Contents/Info.plist" << PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleLocalizations</key>
  <array>
    <string>en</string>
    <string>zh-Hans</string>
  </array>
  <key>CFBundleDisplayName</key>
  <string>小飞鼠</string>
  <key>CFBundleName</key>
  <string>小飞鼠</string>
  <key>CFBundleExecutable</key>
  <string>$EXEC_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleIconFile</key>
  <string>Momonga</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$MOMONGA_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$MOMONGA_BUILD</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.productivity</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHumanReadableCopyright</key>
  <string>小飞鼠 Momonga</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>用于听写：启用听写时录音。本地模型可能使用临时音频文件。</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSSupportsAutomaticTermination</key>
  <false/>
</dict>
</plist>
PLIST_EOF

cat > "$APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" << 'STR_ZH'
"CFBundleDisplayName" = "小飞鼠";
"CFBundleName" = "小飞鼠";
"NSHumanReadableCopyright" = "小飞鼠 Momonga";
"NSMicrophoneUsageDescription" = "用于语音听写：启用听写时录音。本地模型可能使用临时音频文件。";
STR_ZH
cat > "$APP/Contents/Resources/en.lproj/InfoPlist.strings" << 'STR_EN'
"CFBundleDisplayName" = "Momonga";
"CFBundleName" = "Momonga";
"NSHumanReadableCopyright" = "Momonga";
"NSMicrophoneUsageDescription" = "Used for voice dictation. Local recognition may use a temporary audio file.";
STR_EN

cp "$STUDIO_DIR/Resources/Momonga.icns" "$APP/Contents/Resources/Momonga.icns"
rm -f "$APP/Contents/Resources/Rime.icns"
if [ -f "$ROOT/squirrel/resources/rime-momonga.pdf" ]; then
  cp "$ROOT/squirrel/resources/rime-momonga.pdf" "$APP/Contents/Resources/rime-momonga.pdf"
fi
if [ -f "$ROOT/squirrel/resources/rime-zhong.pdf" ]; then
  cp "$ROOT/squirrel/resources/rime-zhong.pdf" "$APP/Contents/Resources/rime-zhong.pdf"
fi
ditto "$STUDIO_DIR/Resources/Runtime" "$APP/Contents/Resources/Runtime"
install_notices
(cd "$STAGE" && /usr/bin/zip -q -X -y -r "$APP/Contents/Resources/MomongaIME.zip" Momonga.app -x '*/.DS_Store' '*/._*')
if [[ -n "${MOMONGA_UPDATE_PUBLIC_KEY:-}" ]]; then
  plutil -insert MomongaUpdatePublicKey -string "$MOMONGA_UPDATE_PUBLIC_KEY" "$APP/Contents/Info.plist"
fi
sign_code --entitlements "$STUDIO_DIR/studio.entitlements" "$APP"
stage_app
