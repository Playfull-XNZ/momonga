#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$HOME/Library/Input Methods/Momonga.app"
BUNDLE_ID="app.momonga.inputmethod.Momonga"
EXEC_NAME="MomongaIME"
CONN_NAME="${BUNDLE_ID}_Connection"
SRC="$ROOT/squirrel/sources"
INC="$ROOT/squirrel/include"
OUT="$ROOT/.momonga-ime-bin"
ENT="$ROOT/squirrel.entitlements"

# Seed Momonga.app Frameworks & SharedSupport from an existing Squirrel.app if not yet present
if [ ! -d "$APP/Contents/Frameworks" ]; then
  SEED_APP=""
  for candidate in "${LIBRIME_SEED_APP:-}" "$HOME/Library/Input Methods/Squirrel.app" "/Library/Input Methods/Squirrel.app"; do
    if [ -n "$candidate" ] && [ -d "$candidate/Contents/Frameworks" ]; then
      SEED_APP="$candidate"
      break
    fi
  done
  if [ -n "$SEED_APP" ]; then
    echo "==> Seeding $APP runtime libraries from $SEED_APP..."
    mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
    ditto "$SEED_APP/Contents/Frameworks" "$APP/Contents/Frameworks"
    rm -rf "$APP/Contents/Frameworks/Sparkle.framework"
    if [ -d "$SEED_APP/Contents/SharedSupport" ]; then
      ditto "$SEED_APP/Contents/SharedSupport" "$APP/Contents/SharedSupport"
    fi
    if [ -d "$SEED_APP/Contents/Resources" ]; then
      ditto "$SEED_APP/Contents/Resources" "$APP/Contents/Resources"
    fi
    for helper in rime_deployer rime_dict_manager rime-install; do
      if [ -f "$SEED_APP/Contents/MacOS/$helper" ]; then
        cp "$SEED_APP/Contents/MacOS/$helper" "$APP/Contents/MacOS/$helper"
      fi
    done
    [ -f "$SEED_APP/Contents/PkgInfo" ] && cp "$SEED_APP/Contents/PkgInfo" "$APP/Contents/PkgInfo"
  else
    echo "ERROR: librime.1.dylib not found. Install upstream Squirrel.app or set LIBRIME_SEED_APP." >&2
    exit 1
  fi
fi

FW="$APP/Contents/Frameworks"

echo "==> Compiling $EXEC_NAME (module-name: $EXEC_NAME)..."
swiftc -O \
  -module-name "$EXEC_NAME" \
  -enable-bare-slash-regex \
  -target arm64-apple-macos15.0 \
  -sdk "$(xcrun --show-sdk-path)" \
  -import-objc-header "$SRC/Squirrel-Bridging-Header.h" \
  -I "$INC" \
  "$FW/librime.1.dylib" \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -framework AppKit \
  -framework InputMethodKit \
  -framework Carbon \
  -framework UserNotifications \
  -framework QuartzCore \
  "$SRC"/*.swift \
  -o "$OUT"

echo "==> Verifying ObjC controller class name matches Info.plist (${EXEC_NAME}.SquirrelInputController)..."
if ! nm "$OUT" | grep -q "_OBJC_CLASS_\$__TtC10MomongaIME23SquirrelInputController"; then
  echo "ERROR: Missing _OBJC_CLASS_\$__TtC10MomongaIME23SquirrelInputController in binary!" >&2
  exit 1
fi
echo "OK: _TtC10MomongaIME23SquirrelInputController verified."

# Preserve current external icon style (momonga vs zhong)
ACTIVE_ICON_FILE="rime-momonga.pdf"
if [ -f "$APP/Contents/Info.plist" ] && grep -q "rime-zhong.pdf" "$APP/Contents/Info.plist" 2>/dev/null; then
  ACTIVE_ICON_FILE="rime-zhong.pdf"
fi

echo "==> Deploying & signing $APP (icon: $ACTIVE_ICON_FILE)..."
pkill -x "$EXEC_NAME" || true
sleep 0.5

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
rm -f "$APP/Contents/MacOS/Squirrel"
rm -rf "$APP/Contents/Frameworks/Sparkle.framework"
cp "$OUT" "$APP/Contents/MacOS/$EXEC_NAME"
chmod +x "$APP/Contents/MacOS/$EXEC_NAME"
rm -f "$OUT"

for pdf in rime-momonga.pdf rime-zhong.pdf; do
  if [ -f "$ROOT/squirrel/resources/$pdf" ]; then
    cp "$ROOT/squirrel/resources/$pdf" "$APP/Contents/Resources/$pdf"
  fi
done
if [ -f "$APP/Contents/Resources/$ACTIVE_ICON_FILE" ]; then
  cp "$APP/Contents/Resources/$ACTIVE_ICON_FILE" "$APP/Contents/Resources/rime.pdf"
fi
if [ -f "$ROOT/SquirrelStudio/Resources/Momonga.icns" ]; then
  cp "$ROOT/SquirrelStudio/Resources/Momonga.icns" "$APP/Contents/Resources/Momonga.icns"
  rm -f "$APP/Contents/Resources/Rime.icns"
fi

cat > "$APP/Contents/Info.plist" << PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>Momonga</string>
	<key>CFBundleExecutable</key>
	<string>${EXEC_NAME}</string>
	<key>CFBundleIconFile</key>
	<string>Momonga</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleLocalizations</key>
	<array>
		<string>en</string>
		<string>zh-Hans</string>
		<string>zh-Hant</string>
	</array>
	<key>CFBundleName</key>
	<string>Momonga</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.2.0</string>
	<key>CFBundleSignature</key>
	<string>????</string>
	<key>CFBundleVersion</key>
	<string>3</string>
	<key>ComponentInputModeDict</key>
	<dict>
		<key>tsInputModeListKey</key>
		<dict>
			<key>${BUNDLE_ID}.Hans</key>
			<dict>
				<key>TISInputSourceID</key>
				<string>${BUNDLE_ID}.Hans</string>
				<key>TISIntendedLanguage</key>
				<string>zh-Hans</string>
				<key>tsInputModeAlternateMenuIconFileKey</key>
				<string>${ACTIVE_ICON_FILE}</string>
				<key>tsInputModeCharacterRepertoireKey</key>
				<array>
					<string>Hans</string>
					<string>Hant</string>
				</array>
				<key>tsInputModeDefaultStateKey</key>
				<true/>
				<key>tsInputModeIsVisibleKey</key>
				<true/>
				<key>tsInputModeKeyEquivalentModifiersKey</key>
				<integer>4608</integer>
				<key>tsInputModeMenuIconFileKey</key>
				<string>${ACTIVE_ICON_FILE}</string>
				<key>tsInputModePaletteIconFileKey</key>
				<string>${ACTIVE_ICON_FILE}</string>
				<key>tsInputModePrimaryInScriptKey</key>
				<true/>
				<key>tsInputModeScriptKey</key>
				<string>smUnicodeScript</string>
			</dict>
			<key>${BUNDLE_ID}.Hant</key>
			<dict>
				<key>TISInputSourceID</key>
				<string>${BUNDLE_ID}.Hant</string>
				<key>TISIntendedLanguage</key>
				<string>zh-Hant</string>
				<key>tsInputModeAlternateMenuIconFileKey</key>
				<string>${ACTIVE_ICON_FILE}</string>
				<key>tsInputModeCharacterRepertoireKey</key>
				<array>
					<string>Hant</string>
					<string>Hans</string>
				</array>
				<key>tsInputModeDefaultStateKey</key>
				<false/>
				<key>tsInputModeIsVisibleKey</key>
				<true/>
				<key>tsInputModeKeyEquivalentModifiersKey</key>
				<integer>4608</integer>
				<key>tsInputModeMenuIconFileKey</key>
				<string>${ACTIVE_ICON_FILE}</string>
				<key>tsInputModePaletteIconFileKey</key>
				<string>${ACTIVE_ICON_FILE}</string>
				<key>tsInputModePrimaryInScriptKey</key>
				<true/>
				<key>tsInputModeScriptKey</key>
				<string>smUnicodeScript</string>
			</dict>
		</dict>
		<key>tsVisibleInputModeOrderedArrayKey</key>
		<array>
			<string>${BUNDLE_ID}.Hans</string>
			<string>${BUNDLE_ID}.Hant</string>
		</array>
	</dict>
	<key>InputMethodConnectionName</key>
	<string>${CONN_NAME}</string>
	<key>InputMethodServerControllerClass</key>
	<string>${EXEC_NAME}.SquirrelInputController</string>
	<key>InputMethodServerDelegateClass</key>
	<string>${EXEC_NAME}.SquirrelInputController</string>
	<key>LSBackgroundOnly</key>
	<false/>
	<key>LSMinimumSystemVersion</key>
	<string>15.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>TICapsLockLanguageSwitchCapable</key>
	<true/>
	<key>TISInputSourceID</key>
	<string>${BUNDLE_ID}</string>
</dict>
</plist>
PLIST_EOF

# Localize macOS System Settings & Input Menu display name to 小飞鼠 / Momonga
mkdir -p "$APP/Contents/Resources/zh-Hans.lproj" "$APP/Contents/Resources/zh-Hant.lproj" "$APP/Contents/Resources/en.lproj"
cat > "$APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" << IME_ZH
"CFBundleDisplayName" = "小飞鼠";
"CFBundleName" = "小飞鼠";
"${BUNDLE_ID}" = "小飞鼠";
"${BUNDLE_ID}.Hans" = "小飞鼠";
"${BUNDLE_ID}.Hant" = "小飞鼠 - 繁体";
"NSHumanReadableCopyright" = "小飞鼠 Momonga";
IME_ZH
cat > "$APP/Contents/Resources/zh-Hant.lproj/InfoPlist.strings" << IME_TW
"CFBundleDisplayName" = "小飛鼠";
"CFBundleName" = "小飛鼠";
"${BUNDLE_ID}" = "小飛鼠";
"${BUNDLE_ID}.Hans" = "小飛鼠 - 簡體";
"${BUNDLE_ID}.Hant" = "小飛鼠";
"NSHumanReadableCopyright" = "小飛鼠 Momonga";
IME_TW
cat > "$APP/Contents/Resources/en.lproj/InfoPlist.strings" << IME_EN
"CFBundleDisplayName" = "Momonga";
"CFBundleName" = "Momonga";
"${BUNDLE_ID}" = "Momonga";
"${BUNDLE_ID}.Hans" = "Momonga";
"${BUNDLE_ID}.Hant" = "Momonga - Traditional";
"NSHumanReadableCopyright" = "Momonga";
IME_EN

plutil -replace Squirrel -string "小飞鼠" "$APP/Contents/Resources/zh-Hans.lproj/Localizable.strings"
plutil -replace menu_voice_dictation -string "语音听写" "$APP/Contents/Resources/zh-Hans.lproj/Localizable.strings"
plutil -replace menu_dictation_history -string "听写记录…" "$APP/Contents/Resources/zh-Hans.lproj/Localizable.strings"
plutil -replace menu_personal_dictionary -string "个人词典…" "$APP/Contents/Resources/zh-Hans.lproj/Localizable.strings"
plutil -replace menu_settings -string "设置…" "$APP/Contents/Resources/zh-Hans.lproj/Localizable.strings"
plutil -replace "Sync user data" -string "立即同步" "$APP/Contents/Resources/zh-Hans.lproj/Localizable.strings"
plutil -replace menu_open_config_folder -string "打开配置文件夹" "$APP/Contents/Resources/zh-Hans.lproj/Localizable.strings"

plutil -replace Squirrel -string "小飛鼠" "$APP/Contents/Resources/zh-Hant.lproj/Localizable.strings"
plutil -replace menu_voice_dictation -string "語音聽寫" "$APP/Contents/Resources/zh-Hant.lproj/Localizable.strings"
plutil -replace menu_dictation_history -string "聽寫記錄…" "$APP/Contents/Resources/zh-Hant.lproj/Localizable.strings"
plutil -replace menu_personal_dictionary -string "個人詞典…" "$APP/Contents/Resources/zh-Hant.lproj/Localizable.strings"
plutil -replace menu_settings -string "設定…" "$APP/Contents/Resources/zh-Hant.lproj/Localizable.strings"
plutil -replace "Sync user data" -string "立即同步" "$APP/Contents/Resources/zh-Hant.lproj/Localizable.strings"
plutil -replace menu_open_config_folder -string "打開設定檔案夾" "$APP/Contents/Resources/zh-Hant.lproj/Localizable.strings"

plutil -replace Squirrel -string "Momonga" "$APP/Contents/Resources/en.lproj/Localizable.strings"
plutil -replace deploy_success -string "Momonga is ready." "$APP/Contents/Resources/en.lproj/Localizable.strings"
plutil -replace menu_voice_dictation -string "Voice Dictation" "$APP/Contents/Resources/en.lproj/Localizable.strings"
plutil -replace menu_dictation_history -string "Dictation History…" "$APP/Contents/Resources/en.lproj/Localizable.strings"
plutil -replace menu_personal_dictionary -string "Personal Dictionary…" "$APP/Contents/Resources/en.lproj/Localizable.strings"
plutil -replace menu_settings -string "Settings…" "$APP/Contents/Resources/en.lproj/Localizable.strings"
plutil -replace "Sync user data" -string "Sync User Data" "$APP/Contents/Resources/en.lproj/Localizable.strings"
plutil -replace menu_open_config_folder -string "Open Config Folder" "$APP/Contents/Resources/en.lproj/Localizable.strings"

find "$APP" -name "*.cstemp" -delete
rm -rf "$APP/Contents/_CodeSignature"
codesign --force --deep --sign - --entitlements "$ENT" "$APP"
codesign --verify --deep --strict "$APP"

echo "==> Registering & activating ${BUNDLE_ID}.Hans..."
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" 2>/dev/null || true
CACHE_DIR="$(dirname "${TMPDIR%/}")/C"
if ! strings "$CACHE_DIR/com.apple.IntlDataCache.le.kbdx" "$CACHE_DIR/com.apple.IntlDataCache.le" 2>/dev/null | grep -q "${BUNDLE_ID}"; then
  # Only restart imklaunchagent on first-time registration; killing it while apps like Safari are open
  # invalidates their cached XPC broker channel.
  pkill -x imklaunchagent || true
  sleep 0.5
fi
# IMPORTANT: CFURL MUST have isDirectory=true so macOS persists Momonga into IntlDataCache!
/usr/bin/python3 - << 'PYEOF'
import ctypes as c, os, sys
cf = c.CDLL('/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation')
hi = c.CDLL('/System/Library/Frameworks/Carbon.framework/Carbon')
path = os.fsencode(os.path.expanduser('~/Library/Input Methods/Momonga.app'))
cf.CFURLCreateFromFileSystemRepresentation.restype = c.c_void_p
url = cf.CFURLCreateFromFileSystemRepresentation(None, path, c.c_long(len(path)), True)
rc = hi.TISRegisterInputSource(c.c_void_p(url))
print("TISRegisterInputSource:", rc)
if rc != 0:
    sys.exit(1)
PYEOF

swift - << 'EOF'
import AppKit
import Carbon

_ = NSApplication.shared
func find(_ id: String) -> TISInputSource? {
  let list = TISCreateInputSourceList([kTISPropertyInputSourceID as String: id] as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource]
  return list?.first
}

// Enable & select new Momonga input source
if let p = find("app.momonga.inputmethod.Momonga") { _ = TISEnableInputSource(p) }
if let h = find("app.momonga.inputmethod.Momonga.Hans") {
  _ = TISEnableInputSource(h)
  _ = TISSelectInputSource(h)
} else {
  fputs("ERROR: app.momonga.inputmethod.Momonga.Hans missing after registration!\n", stderr)
  exit(1)
}

RunLoop.current.run(until: Date().addingTimeInterval(0.6))
if let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
   let raw = TISGetInputSourceProperty(cur, kTISPropertyInputSourceID) {
  print("CURRENT:", Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String)
}
EOF

rm -f "$HOME/Library/Caches/com.apple.tiswitcher.cache"
pkill -x TextInputMenuAgent || true
pkill -x TextInputSwitcher || true
pkill -9 -x CursorUIViewService || true

echo "==> Verifying IntlDataCache persistence..."
CACHE_DIR="$(dirname "${TMPDIR%/}")/C"
if ! strings "$CACHE_DIR/com.apple.IntlDataCache.le.kbdx" "$CACHE_DIR/com.apple.IntlDataCache.le" 2>/dev/null | grep -q "app.momonga.inputmethod.Momonga"; then
  echo "ERROR: Momonga not persisted in IntlDataCache!" >&2
  exit 1
fi
echo "OK: Momonga persisted in IntlDataCache."

echo "==> Verifying live process & IMK Mach endpoint..."
ps -axo pid,rss,comm | grep -E 'MomongaIME|Squirrel' | grep -v grep || true
launchctl print "gui/$(id -u)" | grep -i "${CONN_NAME}" || true
