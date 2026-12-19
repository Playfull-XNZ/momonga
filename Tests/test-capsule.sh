#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-capsule.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
fw="$(cd "${MOMONGA_STAGE:-dist/stage}/Momonga.app/Contents/Frameworks" && pwd -P)"
src=MomongaIME/sources
swiftc -parse-as-library -D MOMONGA_TESTS -Osize -enable-bare-slash-regex \
  -target "$(uname -m)-apple-macos15.0" \
  -import-objc-header "$src/Squirrel-Bridging-Header.h" -I MomongaIME/include \
  "$fw/librime.1.dylib" -Xlinker -rpath -Xlinker "$fw" \
  "$src"/{BridgingFunctions,MacOSKeyCodes,SquirrelConfig,CandidateAppearance,CapsuleStyle,SquirrelCapsuleView}.swift \
  Tests/IMK/CapsuleProperties.swift -o "$work/test"
mkdir -p "$work/home" "$work/tmp"
HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/" "$work/test" "$@"

# Compare every key used by the Swift front end to the bundled runtime's table.
{
  echo '#include <rime/key_table.h>'
  echo '#include <cassert>'
  echo 'int main() {'
  grep -hEo 'XK_[A-Za-z0-9_]+' "$src"/*.swift | LC_ALL=C sort -u |
    sed -E 's/^XK_(.*)$/assert(RimeGetKeycodeByName("\1") == XK_\1);/'
  echo '}'
} > "$work/keys.cc"
clang++ -I MomongaIME/include "$work/keys.cc" "$fw/librime.1.dylib" -Xlinker -rpath -Xlinker "$fw" -o "$work/keys"
"$work/keys"
