#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/Momonga"
SRC="$APP_DIR/Sources"
source "$ROOT/scripts/build-common.sh"
MIC_ZH="用于语音听写：启用听写时录音。没能识别的录音会留在这台 Mac 上，直到识别出来或被删除。本地模型可能使用临时音频文件。"
MIC_EN="Used for voice dictation. A recording that couldn't be recognized stays on this Mac until it is recognized or deleted. Local recognition may use a temporary audio file."
if [[ "$EDITION" == developer ]]; then
  # The developer build keeps each recording on this Mac once its notice was accepted.
  MIC_ZH="用于语音听写：启用听写时录音。开发者版还会把录音存在这台 Mac 上。"
  MIC_EN="Used for voice dictation. The Developer edition also keeps recordings on this Mac."
fi
if [[ -n "${MOMONGA_DIAGNOSTICS_URL:-}" ]]; then
  # Validate with the same parser as the signed client before compiling the app.
  cat "$ROOT/MomongaIME/sources/IMKTransport.swift" - <<'SWIFT' | swift -

if DiagnosticAuthorization.endpoint(ProcessInfo.processInfo.environment["MOMONGA_DIAGNOSTICS_URL"] ?? "") == nil {
  fputs("Invalid diagnostics URL. Expected https://host/v1/reports\n", stderr)
  exit(1)
}
SWIFT
fi
APP="$WORK/小飞鼠.app"
IME_APP="$STAGE/Momonga.app"
PANEL="$STAGE/dictation/MomongaDictation.app"
[[ ! -e "$STAGE/小飞鼠.app" ]] || { echo "Use a fresh MOMONGA_STAGE directory" >&2; exit 1; }
if [[ "$INCLUDE_ICON_VARIANT" == 1 ]]; then
  alternate="$STAGE/icon-zhong/Momonga.app"
  [[ -d "$alternate" && ! -L "$STAGE/icon-zhong" && ! -L "$alternate" ]] || {
    echo "Missing staged icon variant. Build both input methods first." >&2; exit 1
  }
  if [[ "${MOMONGA_RELEASE:-0}" == 1 ]]; then
    for bundle in "$IME_APP" "$alternate" "$PANEL"; do
      xcrun stapler validate "$bundle"
    done
  fi
fi
# Updaters in 1.3.9 to 1.4.1 require this inert bundle. Nothing installs or runs it.
[[ -d "$PANEL" && ! -L "$STAGE/dictation" && ! -L "$PANEL" && -z "$(find "$PANEL" -type l -print -quit)" ]] || {
  echo "Missing or unsafe update stub. Run build-and-deploy.sh in a fresh stage." >&2; exit 1
}
codesign --verify --strict --deep -R='identifier "app.momonga.inputmethod.DictationPalette"' "$PANEL"
[[ "$(lipo -archs "$PANEL/Contents/MacOS/MomongaDictation")" == "$MOMONGA_ARCH" &&
   "$(plutil -extract CFBundleShortVersionString raw "$PANEL/Contents/Info.plist")" == "$MOMONGA_VERSION" &&
   "$(plutil -extract CFBundleVersion raw "$PANEL/Contents/Info.plist")" == "$MOMONGA_BUILD" &&
   "$(codesign -dvv "$PANEL" 2>&1 | grep '^TeamIdentifier=')" == "$(codesign -dvv "$IME_APP" 2>&1 | grep '^TeamIdentifier=')" ]] || {
  echo "Update stub architecture, version or signer mismatch." >&2; exit 1
}
codesign --verify --strict --deep "$IME_APP"
[[ "$(lipo -archs "$IME_APP/Contents/MacOS/MomongaIME")" == "$MOMONGA_ARCH" ]] || {
  echo "Input method architecture does not match MOMONGA_ARCH." >&2; exit 1
}
[[ "$(plutil -extract MomongaEdition raw "$IME_APP/Contents/Info.plist" 2>/dev/null || echo standard)" == "$EDITION" ]] || {
  echo "Input method was not built with MOMONGA_EDITION=$EDITION." >&2; exit 1
}
bad_ime_dirs="$(find "$IME_APP" -type d \( ! -perm -0555 -o -perm -0020 -o -perm -0002 \) -print)"
if [[ -n "$bad_ime_dirs" ]]; then
  printf 'Staged Momonga.app has unexpected directory permissions:\n%s\n' "$bad_ime_dirs" >&2
  exit 1
fi
bad_ime_files="$(find "$IME_APP" -type f \( ! -perm -0444 -o -perm -0020 -o -perm -0002 \) -print)"
if [[ -n "$bad_ime_files" ]]; then
  printf 'Staged Momonga.app has unexpected file permissions:\n%s\n' "$bad_ime_files" >&2
  exit 1
fi
bad_ime_exec="$(find "$IME_APP/Contents/MacOS" -type f ! -perm -0555 -print; find "$IME_APP" -type f -name '*.dylib' ! -perm -0555 -print)"
if [[ -n "$bad_ime_exec" ]]; then
  printf 'Staged Momonga.app has non-executable binaries or dylibs:\n%s\n' "$bad_ime_exec" >&2
  exit 1
fi
EXEC_NAME="Momonga"
BUNDLE_ID="app.momonga.studio"
BIN="$APP/Contents/MacOS/$EXEC_NAME"
sources=("$ROOT/MomongaIME/sources/"{IMKTransport,CandidateAppearance,CapsuleStyle,SquirrelCapsuleView}.swift)
while IFS= read -r -d '' file; do sources+=("$file"); done < <(find "$SRC" -name '*.swift' -print0)
mkdir -p "$APP/Contents/MacOS"
swiftc -Osize \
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
chmod 755 "$BIN"

mkdir -p "$APP/Contents/Resources/zh-Hans.lproj" "$APP/Contents/Resources/en.lproj"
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
  <string>$MIC_ZH</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSSupportsAutomaticTermination</key>
  <false/>
</dict>
</plist>
PLIST_EOF

cat > "$APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" << STR_ZH
"CFBundleDisplayName" = "小飞鼠";
"CFBundleName" = "小飞鼠";
"NSHumanReadableCopyright" = "小飞鼠 Momonga";
"NSMicrophoneUsageDescription" = "$MIC_ZH";
STR_ZH
cat > "$APP/Contents/Resources/en.lproj/InfoPlist.strings" << STR_EN
"CFBundleDisplayName" = "Momonga";
"CFBundleName" = "Momonga";
"NSHumanReadableCopyright" = "Momonga";
"NSMicrophoneUsageDescription" = "$MIC_EN";
STR_EN

cp "$APP_DIR/Resources/Momonga.icns" "$APP/Contents/Resources/Momonga.icns"
cp "$APP_DIR/Resources/MomongaBattle.png" "$APP/Contents/Resources/"
rm -f "$APP/Contents/Resources/Rime.icns"
if [ -f "$ROOT/MomongaIME/resources/rime-momonga.pdf" ]; then
  cp "$ROOT/MomongaIME/resources/rime-momonga.pdf" "$APP/Contents/Resources/rime-momonga.pdf"
fi
if [ -f "$ROOT/MomongaIME/resources/rime-zhong.pdf" ]; then
  cp "$ROOT/MomongaIME/resources/rime-zhong.pdf" "$APP/Contents/Resources/rime-zhong.pdf"
fi
# 万象 comes with the app, so the first word already has the full dictionary.
pinned rime-wanxiang-base.zip 505f97a4cf66fc53a309c94107e76cec276492d0539b81f5ae189421d842b6de \
  https://github.com/amzxyz/rime-wanxiang/releases/download/v18.4.1/rime-wanxiang-base.zip
pinned full.zip 675d23b070be00e1b800f9a6db033ef98f4493cd5b568ed8aa3b3541769c46ac "$(
  sed -n 's/.*static let url = URL(string: "\(.*\)")!.*/\1/p' "$SRC/IcePinyin.swift")"
cp "$WORK/rime-wanxiang-base.zip" "$APP/Contents/Resources/"
python3 -I "$ROOT/scripts/extra-words.py" "$WORK/rime-wanxiang-base.zip" "$WORK/full.zip" \
  "$APP/Contents/Resources/momonga_words.dict.yaml"
ditto "$APP_DIR/Resources/Runtime" "$APP/Contents/Resources/Runtime"
ditto "$PANEL" "$APP/Contents/Resources/MomongaDictation.app"
install_notices
(cd "$STAGE" && /usr/bin/zip -9 -q -X -y -r "$APP/Contents/Resources/MomongaIME.zip" Momonga.app -x '*/.DS_Store' '*/._*')
if [[ "$INCLUDE_ICON_VARIANT" == 1 ]]; then
  swiftc -parse-as-library "$SRC/ReleaseVerifier.swift" "$ROOT/scripts/IconExecutableCheck.swift" \
    "$ROOT/scripts/IconVariant.swift" -o "$WORK/icon-variant"
  "$WORK/icon-variant" seal "$MOMONGA_ARCH" "$IME_APP" "$APP"
  plutil -insert MomongaExperimentalIcons -bool YES "$APP/Contents/Info.plist"
fi
if [[ -n "${MOMONGA_UPDATE_PUBLIC_KEY:-}" ]]; then
  plutil -insert MomongaUpdatePublicKey -string "$MOMONGA_UPDATE_PUBLIC_KEY" "$APP/Contents/Info.plist"
fi
if [[ -n "${MOMONGA_DIAGNOSTICS_URL:-}" ]]; then
  plutil -insert MomongaDiagnosticsURL -string "$MOMONGA_DIAGNOSTICS_URL" "$APP/Contents/Info.plist"
fi
mark_edition "$APP"
chmod -RP u=rwX,go=rX "$APP"
sign_code --entitlements "$APP_DIR/Momonga.entitlements" "$APP"
if [[ "$INCLUDE_ICON_VARIANT" == 1 ]]; then
  "$WORK/icon-variant" check "$MOMONGA_ARCH" "$IME_APP" "$APP"
fi
stage_app
