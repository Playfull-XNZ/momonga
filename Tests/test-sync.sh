#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d /private/tmp/momonga-sync.XXXXXXXX)"
trap 'rm -rf "$root"' EXIT
cat MomongaIME/sources/SquirrelICloudSync.swift Tests/test-sync/SyncTests.swift >"$root/Sync.swift"
swiftc -parse-as-library -target "$(uname -m)-apple-macos15.0" \
  Momonga/Sources/RimeSyncConfiguration.swift "$root/Sync.swift" -o "$root/check"
HOME="$root" CFFIXED_USER_HOME="$root" TMPDIR="$root" "$root/check" "$root"
