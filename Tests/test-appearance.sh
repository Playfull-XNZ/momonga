#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-appearance.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
app="$(cd "${MOMONGA_STAGE:-dist/stage}/Momonga.app/Contents" && pwd -P)"
fw="$app/Frameworks"
src=MomongaIME/sources
mkdir "$work/shared" "$work/tmp"
cp "$app/SharedSupport/squirrel.yaml" "$work/shared/"
swiftc -parse-as-library -enable-bare-slash-regex -target "$(uname -m)-apple-macos15.0" \
  -import-objc-header "$src/Squirrel-Bridging-Header.h" -I MomongaIME/include \
  "$fw/librime.1.dylib" -Xlinker -rpath -Xlinker "$fw" \
  "$src"/{BridgingFunctions,CandidateAppearance,CapsuleStyle,SquirrelConfig,SquirrelCapsuleView}.swift \
  Tests/IMK/BuiltInAppearance.swift -o "$work/test"
cd "$work"
HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/tmp/" "$work/test"
