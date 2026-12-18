#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-core.XXXXXXXX)"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
cleanup() {
  if [[ -x "$LSREGISTER" && -d "$work/home/Library/Input Methods/Momonga.app" ]]; then
    "$LSREGISTER" -u "$work/home/Library/Input Methods/Momonga.app" >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT
ime="${MOMONGA_STAGE:-dist/stage}/Momonga.app"
[[ -x "$ime/Contents/MacOS/MomongaIME" ]] || { echo "Build the input method first." >&2; exit 1; }
mkdir -p "$work/home/Library/Input Methods"
validator="$work/home/Library/Input Methods/Momonga.app"
ditto "$ime" "$validator"
# An ad-hoc CI binary has no Team ID for library validation. Re-sign only
# the disposable YAML validator copy. Keep both staged bundles hardened.
if codesign -dv "$validator" 2>&1 | grep '^Signature=adhoc$' >/dev/null; then
  codesign --force --sign - --timestamp=none --options 0 "$validator"
fi
sources=()
while IFS= read -r -d '' file; do sources+=("$file"); done < <(find Momonga/Sources -name '*.swift' -print0)
swiftc -parse-as-library -D MOMONGA_TESTS -target "$(uname -m)-apple-macos15.0" \
  -Xlinker -weak_framework -Xlinker FoundationModels -lz -larchive \
  MomongaIME/sources/IMKTransport.swift "${sources[@]}" Tests/{ProviderTests,HotKeyManagerTests,CoreTests}.swift -o "$work/test"
"$work/test" "$work/home"
bash Tests/test-dictionary.sh "$work/home"
