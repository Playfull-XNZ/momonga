#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(cd "${MOMONGA_STAGE:-dist/stage}" && pwd -P)"
work="$(mktemp -d /private/tmp/momonga-bundles.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
studio="$stage/小飞鼠.app"
ime="$stage/Momonga.app"
for app in "$studio" "$ime"; do
  codesign --verify --deep --strict "$app"
  codesign -d -v "$app" 2>&1 | grep 'flags=.*runtime' >/dev/null
  codesign -d --entitlements - --xml "$app" > "$work/entitlements" 2>/dev/null
  if grep -Eq 'get-task-allow|disable-library-validation' "$work/entitlements"; then
    echo "Unexpected code signing entitlements" >&2
    exit 1
  fi
  res="$app/Contents/Resources"
  cmp SquirrelStudio/Resources/Momonga.icns "$res/Momonga.icns"
  cmp LICENSE "$res/LICENSE.txt"
  cmp THIRD_PARTY_NOTICES.md "$res/THIRD_PARTY_NOTICES.md"
  diff -qr licenses "$res/licenses"
  cmp squirrel/MODIFICATIONS.md "$res/MODIFICATIONS.md"
done
diff -qr SquirrelStudio/Resources/Runtime "$studio/Contents/Resources/Runtime"
cmp squirrel/data/squirrel.yaml "$ime/Contents/SharedSupport/squirrel.yaml"
for key in CFBundleShortVersionString CFBundleVersion; do
  value="$(plutil -extract "$key" raw "$ime/Contents/Info.plist")"
  [[ -n "$value" && "$value" == "$(plutil -extract "$key" raw "$studio/Contents/Info.plist")" ]]
done
ditto -xk "$studio/Contents/Resources/MomongaIME.zip" "$work/embedded"
diff -qr "$ime" "$work/embedded/Momonga.app"
if [[ "${MOMONGA_RELEASE:-0}" == 1 ]] || \
    codesign -dvv "$studio" 2>&1 | grep '^Authority=Developer ID Application:' >/dev/null; then
  cat > "$work/main.swift" <<'SWIFT'
import CryptoKit
import Foundation
let stage = URL(fileURLWithPath: CommandLine.arguments[1])
let app = stage.appendingPathComponent("小飞鼠.app")
// A staging build may still be awaiting notarization. Packaging performs the full policy check.
let studio = try ReleaseVerifier.verify(app, ime: false, assess: false)
let ime = try ReleaseVerifier.verify(stage.appendingPathComponent("Momonga.app"), ime: true, assess: false)
precondition(studio == ime && !studio.development)
let key = try ReleaseVerifier.publicKey(in: app)
if let expected = ProcessInfo.processInfo.environment["MOMONGA_UPDATE_PUBLIC_KEY"] {
  precondition(key.rawRepresentation.base64EncodedString() == expected, "Unexpected update key")
}
print("Developer ID signatures, timestamps, matching team and update key passed")
SWIFT
  swiftc "$work/main.swift" SquirrelStudio/Sources/ReleaseVerifier.swift -o "$work/verify"
  "$work/verify" "$stage"
elif codesign -dvv "$studio" 2>&1 | grep '^Authority=Apple Development:' >/dev/null; then
  cat > "$work/main.swift" <<'SWIFT'
import Foundation
let stage = URL(fileURLWithPath: CommandLine.arguments[1])
let studio = try ReleaseVerifier.verify(stage.appendingPathComponent("小飞鼠.app"), ime: false, allowDevelopment: true)
let ime = try ReleaseVerifier.verify(stage.appendingPathComponent("Momonga.app"), ime: true, allowDevelopment: true)
precondition(studio == ime && studio.development)
let release = try? ReleaseVerifier.verify(stage.appendingPathComponent("小飞鼠.app"), ime: false, assess: false)
precondition(release == nil)
print("Development identities match and cannot pass the distribution check")
SWIFT
  swiftc "$work/main.swift" SquirrelStudio/Sources/ReleaseVerifier.swift -o "$work/verify"
  "$work/verify" "$stage"
fi
echo "Bundle signatures, resources, versions and embedded input method passed"
