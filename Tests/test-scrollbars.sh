#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-scrollbars.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
swiftc -parse-as-library -target "$(uname -m)-apple-macos15.0" \
  SquirrelStudio/Sources/UI/Design/ThinScroller.swift Tests/test-scrollbars.swift -o "$work/test"
mkdir -p "$work/home" "$work/tmp"
for mode in Always WhenScrolling; do
  HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/" \
    "$work/test" -AppleShowScrollBars "$mode"
done
