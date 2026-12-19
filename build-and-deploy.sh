#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
source "$ROOT/scripts/build-common.sh"
APP="$WORK/Momonga.app"
[[ ! -e "$STAGE/Momonga.app" ]] || { echo "Use a fresh MOMONGA_STAGE directory" >&2; exit 1; }
BUNDLE_ID="app.momonga.inputmethod.Momonga"
EXEC_NAME="MomongaIME"
CONN_NAME="${BUNDLE_ID}_Connection"
SRC="$ROOT/MomongaIME/sources"
INC="$ROOT/MomongaIME/include"
OUT="$WORK/MomongaIME"
ENT="$ROOT/MomongaIME/resources/MomongaIME.entitlements"

# Verify a private copy of the upstream runtime before expanding it.
PKG="$WORK/Squirrel.pkg"
if [[ -n "${MOMONGA_SQUIRREL_PKG:-}" ]]; then
  cp "$MOMONGA_SQUIRREL_PKG" "$PKG"
else
  curl --fail --silent --show-error --location --proto '=https' --retry 2 \
    -H 'Accept: application/octet-stream' \
    https://api.github.com/repos/rime/squirrel/releases/assets/798835418 -o "$PKG"
fi
expected=2ec51af09c108e4b1dbb04e518c114c3e652d399a184b0b5f41f31bc9d4f3346
[[ "$(shasum -a 256 "$PKG" | cut -d ' ' -f1)" == "$expected" ]] || { echo "Squirrel runtime checksum mismatch" >&2; exit 1; }
pkgutil --expand-full "$PKG" "$WORK/runtime"
SEED="$WORK/runtime/Squirrel-component.pkg/Payload/Squirrel.app/Contents"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks"
for dir in SharedSupport Resources Frameworks/rime-plugins; do
  ditto "$SEED/$dir" "$APP/Contents/$dir"
done
# The fallback schemas load grammar:/hant? only when the optional models
# are installed. Wanxiang uses its own separately installed language model.
rm "$APP/Contents/SharedSupport/"{grammar.yaml,zh-hant-t-essay-bgc.gram,zh-hant-t-essay-bgw.gram}
# The pinned runtime lists Quick5 but does not ship its schema.
sed -i '' 's/^  - schema: quick5$/  # Momonga (2026-12-18): quick5 is not bundled./' "$APP/Contents/SharedSupport/default.yaml"
# Default fresh installs (before downloading Wanxiang or Rime Ice) to Simplified Luna Pinyin.
awk '{ if ($0 == "  - schema: luna_pinyin") print "  - schema: luna_pinyin_simp"; print }' \
  "$APP/Contents/SharedSupport/default.yaml" > "$APP/Contents/SharedSupport/default.yaml.tmp" \
  && mv "$APP/Contents/SharedSupport/default.yaml.tmp" "$APP/Contents/SharedSupport/default.yaml"
cp "$SEED/Frameworks/librime.1.dylib" "$APP/Contents/Frameworks/"
cp "$SEED/MacOS/rime_deployer" "$SEED/MacOS/rime_dict_manager" "$APP/Contents/MacOS/"
cp "$ROOT/MomongaIME/data/squirrel.yaml" "$APP/Contents/SharedSupport/"
install_notices

FW="$APP/Contents/Frameworks"

echo "==> Compiling $EXEC_NAME (module-name: $EXEC_NAME)..."
swiftc -Osize \
  -module-name "$EXEC_NAME" \
  -enable-bare-slash-regex \
  -target "$MOMONGA_ARCH-apple-macos15.0" \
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
if ! nm "$OUT" | grep "_OBJC_CLASS_\$__TtC10MomongaIME23SquirrelInputController" >/dev/null; then
  echo "ERROR: Missing _OBJC_CLASS_\$__TtC10MomongaIME23SquirrelInputController in binary!" >&2
  exit 1
fi
echo "OK: _TtC10MomongaIME23SquirrelInputController verified."

case "${MOMONGA_ICON:-momonga}" in
  momonga|zhong) ACTIVE_ICON_FILE="rime-${MOMONGA_ICON:-momonga}.pdf" ;;
  *) echo "Unknown input source icon" >&2; exit 1 ;;
esac

cp "$OUT" "$APP/Contents/MacOS/$EXEC_NAME"
chmod 755 "$APP/Contents/MacOS/$EXEC_NAME"
rm -f "$OUT"

for pdf in rime-momonga.pdf rime-zhong.pdf; do
  if [ -f "$ROOT/MomongaIME/resources/$pdf" ]; then
    cp "$ROOT/MomongaIME/resources/$pdf" "$APP/Contents/Resources/$pdf"
  fi
done
if [ -f "$APP/Contents/Resources/$ACTIVE_ICON_FILE" ]; then
  cp "$APP/Contents/Resources/$ACTIVE_ICON_FILE" "$APP/Contents/Resources/rime.pdf"
fi
cp "$ROOT/Momonga/Resources/Momonga.icns" "$APP/Contents/Resources/Momonga.icns"
rm -f "$APP/Contents/Resources/Rime.icns"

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
	<string>$MOMONGA_VERSION</string>
	<key>CFBundleSignature</key>
	<string>????</string>
	<key>CFBundleVersion</key>
	<string>$MOMONGA_BUILD</string>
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

source "$ROOT/scripts/signed-runtime.sh"
for component in "$FW"/*.dylib "$FW"/rime-plugins/*.dylib "$APP"/Contents/MacOS/rime_*; do
  select_runtime_arch "$component"
  if reuse_signed_component "$component"; then
    echo "Reused verified signature: ${component##*/}"
  else
    chmod 755 "$component"
    sign_code "$component"
  fi
done
chmod -RP u=rwX,go=rX "$APP"
sign_code --entitlements "$ENT" "$APP"
stage_app
