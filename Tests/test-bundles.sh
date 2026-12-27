#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(cd "${MOMONGA_STAGE:-dist/stage}" && pwd -P)"
work="$(mktemp -d /private/tmp/momonga-bundles.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
studio="$stage/小飞鼠.app"
ime="$stage/Momonga.app"
panel="$studio/Contents/Resources/MomongaDictation.app"
arch="${MOMONGA_ARCH:-$(uname -m)}"
check_permissions() {
  local dir="$1" bad
  bad="$(find "$dir" -type d \( ! -perm -0555 -o -perm -0020 -o -perm -0002 \) -print)"
  if [[ -n "$bad" ]]; then
    printf 'Unexpected directory permissions in %s:\n%s\n' "$dir" "$bad" >&2
    exit 1
  fi
  bad="$(find "$dir" -type f \( ! -perm -0444 -o -perm -0020 -o -perm -0002 \) -print)"
  if [[ -n "$bad" ]]; then
    printf 'Unexpected file permissions in %s:\n%s\n' "$dir" "$bad" >&2
    exit 1
  fi
  bad="$(find "$dir/Contents/MacOS" -type f ! -perm -0555 -print)"
  if [[ -n "$bad" ]]; then
    printf 'Unexpected executable permissions in %s:\n%s\n' "$dir" "$bad" >&2
    exit 1
  fi
  bad="$(find "$dir" -type f -name '*.dylib' ! -perm -0555 -print)"
  if [[ -n "$bad" ]]; then
    printf 'Unexpected dylib permissions in %s:\n%s\n' "$dir" "$bad" >&2
    exit 1
  fi
}
# Signed builds use the hardened runtime everywhere. An ad-hoc test build must not: without a
# Team ID, library validation refuses the input method's own librime and it never starts.
adhoc() { codesign -d -v "$1" 2>&1 | grep -x 'Signature=adhoc' >/dev/null; }
adhoc_build=0
if adhoc "$studio"; then adhoc_build=1; fi
check_runtime() {
  local runtime=0 kind=0
  if codesign -d -v "$1" 2>&1 | grep 'flags=.*runtime' >/dev/null; then runtime=1; fi
  if adhoc "$1"; then kind=1; fi
  if [[ "$kind" != "$adhoc_build" || "$runtime" == "$kind" ]]; then
    echo "Expected $([[ "$adhoc_build" == 1 ]] && echo 'an ad-hoc signature without' || echo 'a signature with') the hardened runtime: $1" >&2
    exit 1
  fi
}

# The real sign_code on a tiny program and library. Signed the way an ad-hoc build signs the
# input method and librime, the program must load its library and run.
probe="$work/probe"
mkdir -p "$probe/Frameworks" "$probe/MacOS" "$probe/home" "$probe/tmp"
printf 'int probe_value(void) { return 42; }\n' > "$probe/library.c"
printf '#include <stdio.h>\nint probe_value(void);\nint main(void) { printf("loaded %%d\\n", probe_value()); return 0; }\n' > "$probe/main.c"
xcrun clang -dynamiclib -install_name @rpath/libprobe.1.dylib "$probe/library.c" -o "$probe/Frameworks/libprobe.1.dylib"
xcrun clang "$probe/main.c" -L"$probe/Frameworks" -lprobe.1 -Wl,-rpath,@executable_path/../Frameworks -o "$probe/MacOS/probe"
(
  ROOT="$PWD" MOMONGA_SIGN_ID=- MOMONGA_RELEASE=0 MOMONGA_STAGE="$probe/stage"
  source scripts/build-common.sh
  sign_code "$probe/Frameworks/libprobe.1.dylib" && sign_code "$probe/MacOS/probe"
) > "$probe/sign.log" 2>&1 || { cat "$probe/sign.log" >&2; exit 1; }
if [[ "$(HOME="$probe/home" CFFIXED_USER_HOME="$probe/home" TMPDIR="$probe/tmp/" "$probe/MacOS/probe")" != "loaded 42" ]]; then
  echo "An ad-hoc build cannot load its own library" >&2
  exit 1
fi

[[ "$(lipo -archs "$studio/Contents/MacOS/Momonga")" = "$arch" ]]
[[ "$(lipo -archs "$ime/Contents/MacOS/MomongaIME")" = "$arch" ]]
[[ "$(lipo -archs "$panel/Contents/MacOS/MomongaDictation")" = "$arch" ]]
[[ ! -L "$panel" && -z "$(find "$panel" -type l -print -quit)" ]]
[[ "$(plutil -extract CFBundleIdentifier raw "$panel/Contents/Info.plist")" == app.momonga.inputmethod.DictationPalette ]]
[[ "$(plutil -extract InputMethodType raw "$panel/Contents/Info.plist")" == palette ]]
[[ "$(plutil -extract ComponentInvisibleInSystemUI raw "$panel/Contents/Info.plist")" == true ]]
if plutil -extract ComponentInputModeDict xml1 -o - "$panel/Contents/Info.plist" >/dev/null 2>&1 ||
   plutil -extract MomongaDiagnosticsURL raw "$panel/Contents/Info.plist" >/dev/null 2>&1; then
  echo "The panel must not declare keyboard modes or a diagnostics endpoint" >&2
  exit 1
fi
# The 小飞鼠听写 palette that dictation uses from other input sources.
nm "$panel/Contents/MacOS/MomongaDictation" | grep -F '_OBJC_CLASS_$_MomongaPaletteController' >/dev/null
# V2.1-PAL-38: the palette's key equals the name macOS 27 derives, "<bundle id>.Connection", which is
# also the name its IMKServer registers under.
[[ "$(plutil -extract InputMethodConnectionName raw "$panel/Contents/Info.plist")" == \
   "$(plutil -extract CFBundleIdentifier raw "$panel/Contents/Info.plist").Connection" ]]
grep -F 'IMKServer(name: connectionName(for: endpoint.identifier)' DictationPalette/Main.swift >/dev/null
grep -F 'bundleIdentifier + ".Connection"' DictationPalette/Main.swift >/dev/null
[[ "$(plutil -extract LSBackgroundOnly raw "$panel/Contents/Info.plist")" == true ]]
[[ "$(plutil -extract CFBundleShortVersionString raw "$panel/Contents/Info.plist")" == \
   "$(plutil -extract CFBundleShortVersionString raw "$ime/Contents/Info.plist")" ]]
[[ "$(plutil -extract MomongaEdition raw "$panel/Contents/Info.plist" 2>/dev/null || echo standard)" == \
   "$(plutil -extract MomongaEdition raw "$ime/Contents/Info.plist" 2>/dev/null || echo standard)" ]]
if [[ -e "$stage/dictation" ]]; then
  diff -qr "$stage/dictation/MomongaDictation.app" "$panel"
fi
if plutil -extract MomongaDiagnosticsURL raw -o - "$ime/Contents/Info.plist" >/dev/null 2>&1; then
  echo "The input method must not have a diagnostics endpoint" >&2
  exit 1
fi
if destination="$(plutil -extract MomongaDiagnosticsURL raw -o - "$studio/Contents/Info.plist" 2>/dev/null)"; then
  [[ -n "$destination" && "$destination" == "${MOMONGA_DIAGNOSTICS_URL:-}" ]]
else
  [[ -z "${MOMONGA_DIAGNOSTICS_URL:-}" ]]
fi
# The app writes 长句增强's language model patch on Apple silicon only, where the filter always ships.
plugin="$ime/Contents/Frameworks/rime-plugins/librime-lm-rerank.dylib"
if [[ "$arch" == arm64 ]]; then [[ -f "$plugin" ]]; else [[ ! -e "$plugin" ]]; fi
# No grammar: the runtime's octagram plugin stays out, and so do its models.
[[ ! -e "$ime/Contents/Frameworks/rime-plugins/librime-octagram.dylib" ]]
[[ -z "$(find "$ime" -name '*.gram')" ]]
for component in "$ime"/Contents/Frameworks/*.dylib "$ime"/Contents/Frameworks/rime-plugins/*.dylib "$ime"/Contents/MacOS/rime_*; do
  [[ "$(lipo -archs "$component")" == "$arch" ]]
  check_runtime "$component"
done
check_permissions "$studio"
check_permissions "$ime"
check_permissions "$panel"
bash scripts/check-size.sh "$stage"
for app in "$studio" "$ime" "$panel"; do
  codesign --verify --deep --strict "$app"
  check_runtime "$app"
  codesign -d --entitlements - --xml "$app" > "$work/entitlements" 2>/dev/null
  if grep -Eq 'get-task-allow|disable-library-validation' "$work/entitlements"; then
    echo "Unexpected code signing entitlements" >&2
    exit 1
  fi
  if [[ "$app" == "$studio" ]]; then
    ent_json="$(plutil -convert json -o - "$work/entitlements")"
    if [[ "$ent_json" != '{"com.apple.security.device.audio-input":true}' ]]; then
      echo "Unexpected studio entitlements: $ent_json" >&2
      exit 1
    fi
  elif [[ -s "$work/entitlements" ]]; then
    ent_json="$(plutil -convert json -o - "$work/entitlements")"
    if [[ "$ent_json" != '{}' ]]; then
      echo "Unexpected input method entitlements: $ent_json" >&2
      exit 1
    fi
  fi
  res="$app/Contents/Resources"
  cmp LICENSE "$res/LICENSE.txt"
  if [[ "$app" == "$panel" ]]; then
    cmp MomongaIME/resources/rime-momonga.pdf "$res/rime-momonga.pdf"
    continue
  fi
  cmp Momonga/Resources/Momonga.icns "$res/Momonga.icns"
  cmp THIRD_PARTY_NOTICES.md "$res/THIRD_PARTY_NOTICES.md"
  diff -qr licenses "$res/licenses"
  cmp MomongaIME/MODIFICATIONS.md "$res/MODIFICATIONS.md"
done
diff -qr Momonga/Resources/Runtime "$studio/Contents/Resources/Runtime"
cmp Momonga/Resources/MomongaBattle.png "$studio/Contents/Resources/MomongaBattle.png"
[[ ! -e "$ime/Contents/Resources/MomongaBattle.png" ]]
resources="$ime/Contents/Resources"
cmp MomongaIME/UPSTREAM.md "$resources/UPSTREAM.md"
for lang in zh-Hans zh-Hant en; do
  strings="$resources/$lang.lproj/Localizable.strings"
  cmp "MomongaIME/resources/$lang.lproj/Localizable.strings" "$strings"
  for key in menu_settings menu_voice_dictation menu_dictation_history menu_personal_dictionary \
             "Sync user data" deploy_start deploy_update deploy_success deploy_failure; do
    [[ -n "$(plutil -extract "$key" raw -expect string "$strings")" ]]
  done
done
for pdf in rime-momonga.pdf rime-zhong.pdf; do
  cmp "MomongaIME/resources/$pdf" "$resources/$pdf"
done
swift Tests/IMK/InputIcons.swift "$ime/Contents" "${MOMONGA_ICON:-momonga}"
cmp MomongaIME/data/squirrel.yaml "$ime/Contents/SharedSupport/squirrel.yaml"
for key in CFBundleShortVersionString CFBundleVersion; do
  value="$(plutil -extract "$key" raw "$ime/Contents/Info.plist")"
  [[ -n "$value" && "$value" == "$(plutil -extract "$key" raw "$studio/Contents/Info.plist")" ]]
  [[ "$value" == "$(plutil -extract "$key" raw "$panel/Contents/Info.plist")" ]]
done
ditto -xk "$studio/Contents/Resources/MomongaIME.zip" "$work/embedded"
diff -qr "$ime" "$work/embedded/Momonga.app"
check_permissions "$work/embedded/Momonga.app"
icon_mode=none
if [[ "${MOMONGA_RELEASE:-0}" == 1 ]] || codesign -dvv "$studio" 2>&1 | grep '^Authority=Developer ID Application:' >/dev/null; then
  icon_mode=release
elif [[ "${MOMONGA_ICON:-momonga}" == momonga ]] &&
     codesign -dvv "$studio" 2>&1 | grep '^Authority=Apple Development:' >/dev/null; then
  icon_mode=development
fi
icon_sources=(Momonga/Sources/ReleaseVerifier.swift scripts/IconExecutableCheck.swift)
swiftc -parse-as-library -typecheck "${icon_sources[@]}" scripts/IconVariant.swift
swiftc -parse-as-library "${icon_sources[@]}" Tests/IMK/IconVariants.swift -o "$work/icon-tests"
"$work/icon-tests" "$studio" "$arch" "$work" "$icon_mode"
if [[ "$icon_mode" != none ]]; then
  diff -qr "$ime" "$work/momonga/Momonga.app"
  alternate="$work/zhong/Momonga.app"
  check_permissions "$alternate"
  if [[ -d "$stage/icon-zhong" ]]; then
    diff -qr "$stage/icon-zhong/Momonga.app" "$alternate"
  fi
  if [[ "$icon_mode" == release ]]; then
    xcrun stapler validate "$alternate"
    xcrun stapler validate "$panel"
  fi
  env -u MOMONGA_ICON_SNAPSHOTS swift Tests/IMK/InputIcons.swift "$alternate/Contents" zhong
  codesign --verify --deep --strict "$alternate"
  check_runtime "$alternate"
  codesign -d --entitlements - --xml "$alternate" > "$work/alternate-entitlements" 2>/dev/null
  [[ ! -s "$work/alternate-entitlements" || "$(plutil -convert json -o - "$work/alternate-entitlements")" == '{}' ]]
fi
if [[ "$icon_mode" == release ]]; then
  cat > "$work/main.swift" <<'SWIFT'
import CryptoKit
import Foundation
func L(_ zh: String, _ en: String) -> String { en }
let stage = URL(fileURLWithPath: CommandLine.arguments[1])
let app = stage.appendingPathComponent("小飞鼠.app")
// A staging build may still be awaiting notarization. Packaging performs the full policy check.
let arch = ReleaseVerifier.Architecture(rawValue: CommandLine.arguments[2])!
let studio = try ReleaseVerifier.verify(app, ime: false, assess: false, architecture: arch)
let panel = try ReleaseVerifier.verifyPalette(app.appendingPathComponent("Contents/Resources/MomongaDictation.app"),
                                               assess: false, architecture: arch)
let ime = try ReleaseVerifier.verify(stage.appendingPathComponent("Momonga.app"), ime: true, assess: false, architecture: arch)
let other: ReleaseVerifier.Architecture = arch == .arm64 ? .x86_64 : .arm64
let mismatch = try? ReleaseVerifier.verify(app, ime: false, assess: false, architecture: other)
precondition(mismatch == nil)
precondition(studio == ime && studio == panel && !studio.development)
let key = try ReleaseVerifier.publicKey(in: app)
if let expected = ProcessInfo.processInfo.environment["MOMONGA_UPDATE_PUBLIC_KEY"] {
  precondition(key.rawRepresentation.base64EncodedString() == expected, "Unexpected update key")
}
print("Developer ID signatures, timestamps, matching team and update key passed")
SWIFT
  swiftc "$work/main.swift" Momonga/Sources/ReleaseVerifier.swift -o "$work/verify"
  "$work/verify" "$stage" "$arch"
elif codesign -dvv "$studio" 2>&1 | grep '^Authority=Apple Development:' >/dev/null; then
  cat > "$work/main.swift" <<'SWIFT'
import Foundation
func L(_ zh: String, _ en: String) -> String { en }
let stage = URL(fileURLWithPath: CommandLine.arguments[1])
let arch = ReleaseVerifier.Architecture(rawValue: CommandLine.arguments[2])!
let studio = try ReleaseVerifier.verify(stage.appendingPathComponent("小飞鼠.app"), ime: false, allowDevelopment: true, architecture: arch)
let panel = try ReleaseVerifier.verifyPalette(stage.appendingPathComponent("小飞鼠.app/Contents/Resources/MomongaDictation.app"),
                                               allowDevelopment: true, architecture: arch)
let ime = try ReleaseVerifier.verify(stage.appendingPathComponent("Momonga.app"), ime: true, allowDevelopment: true, architecture: arch)
precondition(studio == ime && studio == panel && studio.development)
let release = try? ReleaseVerifier.verify(stage.appendingPathComponent("小飞鼠.app"), ime: false, assess: false, architecture: arch)
precondition(release == nil)
print("Development identities match and cannot pass the distribution check")
SWIFT
  swiftc "$work/main.swift" Momonga/Sources/ReleaseVerifier.swift -o "$work/verify"
  "$work/verify" "$stage" "$arch"
elif [[ "$adhoc_build" == 1 ]]; then
  cat > "$work/main.swift" <<'SWIFT'
import Foundation
func L(_ zh: String, _ en: String) -> String { en }
let stage = URL(fileURLWithPath: CommandLine.arguments[1])
let arch = ReleaseVerifier.Architecture(rawValue: CommandLine.arguments[2])!
let work = URL(fileURLWithPath: CommandLine.arguments[3])
let app = stage.appendingPathComponent("小飞鼠.app")
let installed = stage.appendingPathComponent("Momonga.app")
let palette = app.appendingPathComponent("Contents/Resources/MomongaDictation.app")
// A local test build checks its own input method as a development build with no team.
let studio = try ReleaseVerifier.verify(app, ime: false, allowDevelopment: true, assess: false, architecture: arch)
let panel = try ReleaseVerifier.verifyPalette(palette, allowDevelopment: true, assess: false, architecture: arch)
let ime = try ReleaseVerifier.verify(installed, ime: true, allowDevelopment: true, assess: false, architecture: arch)
precondition(studio == ime && studio == panel && studio.development && studio.team.isEmpty)
// What the guide and the launch repair install: the embedded copy, checked against the app.
_ = try ReleaseVerifier.extractIME(from: app, identity: studio, to: work.appendingPathComponent("own"), assess: false)
// No check that leaves out allowDevelopment accepts it.
precondition((try? ReleaseVerifier.verify(app, ime: false, assess: false, architecture: arch)) == nil)
precondition((try? ReleaseVerifier.verify(installed, ime: true, assess: false, architecture: arch)) == nil)
precondition((try? ReleaseVerifier.verifyPalette(palette, assess: false, architecture: arch)) == nil)
// A Developer ID app checks its input method with its own identity, so an ad-hoc copy never matches.
let signed = ReleaseVerifier.Identity(team: "ABCDE12345", version: studio.version, build: studio.build,
                                      development: false, architecture: arch)
precondition((try? ReleaseVerifier.extractIME(from: app, identity: signed, to: work.appendingPathComponent("signed"),
                                              assess: false)) == nil)
// The updater checks a downloaded release like this.
precondition((try? ReleaseVerifier.verifyRelease(at: stage, extractingIMETo: work.appendingPathComponent("download"),
                                                 architecture: arch)) == nil)
print("Ad-hoc identities match, and no release check accepts them")
SWIFT
  swiftc "$work/main.swift" Momonga/Sources/ReleaseVerifier.swift -o "$work/verify"
  "$work/verify" "$stage" "$arch" "$work"
fi
echo "Bundle signatures, resources, versions, embedded input method and dictation palette passed"
