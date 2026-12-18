#!/usr/bin/env bash
# Builds, signs and installs /Applications/小飞鼠.app (Momonga — AI voice dictation + Rime companion).
#
# Naming is deliberately distinct from the input method bundle so the two never collide:
#   IMK  : ~/Library/Input Methods/Momonga.app  id=app.momonga.inputmethod.Momonga  exec=MomongaIME
#   App  : /Applications/小飞鼠.app              id=app.momonga.studio              exec=Momonga
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STUDIO_DIR="$ROOT/SquirrelStudio"
SRC="$STUDIO_DIR/Sources"
APP="/Applications/小飞鼠.app"
EXEC_NAME="Momonga"
BUNDLE_ID="app.momonga.studio"
BIN="$APP/Contents/MacOS/$EXEC_NAME"
SIGN_ID="${MOMONGA_SIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/{print $1}' | awk '{print $2}' | head -n 1)}"
BUILD_DIR="$STUDIO_DIR/.build"

echo "==> 1. Compiling $EXEC_NAME (Swift + SwiftUI + AppKit, arm64)..."
mkdir -p "$BUILD_DIR"
swiftc -O \
  -module-name Momonga \
  -parse-as-library \
  -target arm64-apple-macos15.0 \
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
  -lz \
  $(find "$SRC" -name '*.swift' | sort) \
  -o "$BUILD_DIR/$EXEC_NAME"

echo "==> 2. Stopping running instance..."
pkill -x "$EXEC_NAME" 2>/dev/null || true
sleep 0.3

echo "==> 3. Assembling $APP..."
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
  <string>1.2.0</string>
  <key>CFBundleVersion</key>
  <string>3</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.productivity</string>
  <key>LSMinimumSystemVersion</key>
  <string>15.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHumanReadableCopyright</key>
  <string>小飞鼠 Momonga</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>用于听写：仅在按下快捷键时录音，不保存原始音频。</string>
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
"NSMicrophoneUsageDescription" = "用于语音听写：仅在按下快捷键时录音，不保存原始音频。";
STR_ZH
cat > "$APP/Contents/Resources/en.lproj/InfoPlist.strings" << 'STR_EN'
"CFBundleDisplayName" = "Momonga";
"CFBundleName" = "Momonga";
"NSHumanReadableCopyright" = "Momonga";
"NSMicrophoneUsageDescription" = "Used for voice dictation. Audio is recorded only while the shortcut is active and is never saved.";
STR_EN

if [ -f "$STUDIO_DIR/Resources/Momonga.icns" ]; then
  cp "$STUDIO_DIR/Resources/Momonga.icns" "$APP/Contents/Resources/Momonga.icns"
  rm -f "$APP/Contents/Resources/Rime.icns"
fi
if [ -f "$ROOT/squirrel/resources/rime-momonga.pdf" ]; then
  cp "$ROOT/squirrel/resources/rime-momonga.pdf" "$APP/Contents/Resources/rime-momonga.pdf"
fi
if [ -f "$ROOT/squirrel/resources/rime-zhong.pdf" ]; then
  cp "$ROOT/squirrel/resources/rime-zhong.pdf" "$APP/Contents/Resources/rime-zhong.pdf"
fi
if [ -f "$ROOT/squirrel.entitlements" ]; then
  cp "$ROOT/squirrel.entitlements" "$APP/Contents/Resources/squirrel.entitlements"
fi
IME_APP="$HOME/Library/Input Methods/Momonga.app"
if [ -d "$IME_APP" ]; then
  echo "==>   Embedding MomongaIME.zip for standalone 1-click setup..."
  rm -f "$APP/Contents/Resources/MomongaIME.zip"
  ditto -c -k --sequesterRsrc --keepParent "$IME_APP" "$APP/Contents/Resources/MomongaIME.zip"
fi
cp "$BUILD_DIR/$EXEC_NAME" "$BIN"
chmod +x "$BIN"

echo "==> 4. Code-signing..."
# Drop leftovers from an interrupted codesign run (e.g. *.cstemp) so they never get sealed.
find "$APP" -name "*.cstemp" -delete
rm -rf "$APP/Contents/_CodeSignature"
if [ -n "$SIGN_ID" ] && security find-identity -v -p codesigning 2>/dev/null | grep -q "$SIGN_ID"; then
  codesign --force --deep --sign "$SIGN_ID" "$APP"
  echo "Signed with codesigning identity ($SIGN_ID)."
else
  codesign --force --deep --sign - "$APP"
  echo "WARNING: signing identity not found; signed ad-hoc (Microphone/Keychain grants won't persist)."
fi
codesign --verify --deep --strict "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" 2>/dev/null || true

echo "==> Done: $APP ($BUNDLE_ID, executable $EXEC_NAME)"
