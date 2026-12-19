#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(cd "${MOMONGA_STAGE:-dist/stage}" && pwd -P)"
work="$(mktemp -d /private/tmp/momonga-bundles.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
studio="$stage/小飞鼠.app"
ime="$stage/Momonga.app"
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

[[ "$(lipo -archs "$studio/Contents/MacOS/Momonga")" = "$arch" ]]
[[ "$(lipo -archs "$ime/Contents/MacOS/MomongaIME")" = "$arch" ]]
for component in "$ime"/Contents/Frameworks/*.dylib "$ime"/Contents/Frameworks/rime-plugins/*.dylib "$ime"/Contents/MacOS/rime_*; do
  [[ "$(lipo -archs "$component")" == "$arch" ]]
  codesign -d -v "$component" 2>&1 | grep 'flags=.*runtime' >/dev/null
done
check_permissions "$studio"
check_permissions "$ime"
bash scripts/check-size.sh "$stage"
for app in "$studio" "$ime"; do
  codesign --verify --deep --strict "$app"
  codesign -d -v "$app" 2>&1 | grep 'flags=.*runtime' >/dev/null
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
  cmp Momonga/Resources/Momonga.icns "$res/Momonga.icns"
  cmp LICENSE "$res/LICENSE.txt"
  cmp THIRD_PARTY_NOTICES.md "$res/THIRD_PARTY_NOTICES.md"
  diff -qr licenses "$res/licenses"
  cmp MomongaIME/MODIFICATIONS.md "$res/MODIFICATIONS.md"
done
diff -qr Momonga/Resources/Runtime "$studio/Contents/Resources/Runtime"
resources="$ime/Contents/Resources"
cmp MomongaIME/UPSTREAM.md "$resources/UPSTREAM.md"
for lang in zh-Hans zh-Hant en; do
  strings="$resources/$lang.lproj/Localizable.strings"
  cmp "MomongaIME/resources/$lang.lproj/Localizable.strings" "$strings"
  for key in menu_settings menu_voice_dictation menu_dictation_history menu_personal_dictionary \
             Deploy "Sync user data" menu_open_config_folder deploy_start deploy_update deploy_success deploy_failure; do
    [[ -n "$(plutil -extract "$key" raw -expect string "$strings")" ]]
  done
done
for pdf in rime-momonga.pdf rime-zhong.pdf; do
  cmp "MomongaIME/resources/$pdf" "$resources/$pdf"
done
cmp MomongaIME/data/squirrel.yaml "$ime/Contents/SharedSupport/squirrel.yaml"
for key in CFBundleShortVersionString CFBundleVersion; do
  value="$(plutil -extract "$key" raw "$ime/Contents/Info.plist")"
  [[ -n "$value" && "$value" == "$(plutil -extract "$key" raw "$studio/Contents/Info.plist")" ]]
done
ditto -xk "$studio/Contents/Resources/MomongaIME.zip" "$work/embedded"
diff -qr "$ime" "$work/embedded/Momonga.app"
check_permissions "$work/embedded/Momonga.app"
if [[ "${MOMONGA_RELEASE:-0}" == 1 ]] || \
    codesign -dvv "$studio" 2>&1 | grep '^Authority=Developer ID Application:' >/dev/null; then
  cat > "$work/main.swift" <<'SWIFT'
import CryptoKit
import Foundation
func L(_ zh: String, _ en: String) -> String { en }
let stage = URL(fileURLWithPath: CommandLine.arguments[1])
let app = stage.appendingPathComponent("小飞鼠.app")
// A staging build may still be awaiting notarization. Packaging performs the full policy check.
let arch = ReleaseVerifier.Architecture(rawValue: CommandLine.arguments[2])!
let studio = try ReleaseVerifier.verify(app, ime: false, assess: false, architecture: arch)
let ime = try ReleaseVerifier.verify(stage.appendingPathComponent("Momonga.app"), ime: true, assess: false, architecture: arch)
let other: ReleaseVerifier.Architecture = arch == .arm64 ? .x86_64 : .arm64
let mismatch = try? ReleaseVerifier.verify(app, ime: false, assess: false, architecture: other)
precondition(mismatch == nil)
precondition(studio == ime && !studio.development)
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
let ime = try ReleaseVerifier.verify(stage.appendingPathComponent("Momonga.app"), ime: true, allowDevelopment: true, architecture: arch)
precondition(studio == ime && studio.development)
let release = try? ReleaseVerifier.verify(stage.appendingPathComponent("小飞鼠.app"), ime: false, assess: false, architecture: arch)
precondition(release == nil)
print("Development identities match and cannot pass the distribution check")
SWIFT
  swiftc "$work/main.swift" Momonga/Sources/ReleaseVerifier.swift -o "$work/verify"
  "$work/verify" "$stage" "$arch"
fi
echo "Bundle signatures, resources, versions and embedded input method passed"
