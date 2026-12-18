#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d /private/tmp/momonga-sync.XXXXXXXX)"
trap 'rm -rf "$root"' EXIT
swiftc -parse-as-library -target "$(uname -m)-apple-macos15.0" \
  MomongaIME/sources/SquirrelICloudSync.swift Tests/test-sync/SyncTests.swift -o "$root/check"
HOME="$root" CFFIXED_USER_HOME="$root" TMPDIR="$root" "$root/check" "$root"
