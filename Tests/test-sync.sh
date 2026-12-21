#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d /private/tmp/momonga-sync.XXXXXXXX)"
trap 'rm -rf "$root"' EXIT
cat MomongaIME/sources/SquirrelICloudSync.swift Tests/test-sync/SyncTests.swift >"$root/Sync.swift"
swiftc -parse-as-library -target "$(uname -m)-apple-macos15.0" \
  Momonga/Sources/RimeSyncConfiguration.swift "$root/Sync.swift" -o "$root/check"
HOME="$root" CFFIXED_USER_HOME="$root" TMPDIR="$root" "$root/check" "$root"

# Profile sync needs the app sources but not the input method bundle, so it
# also runs where the core suite cannot.
mkdir "$root/profile"
sources=()
while IFS= read -r -d '' file; do sources+=("$file"); done < <(find Momonga/Sources -name '*.swift' -print0)
swiftc -parse-as-library -D MOMONGA_TESTS -target "$(uname -m)-apple-macos15.0" \
  -Xlinker -weak_framework -Xlinker FoundationModels -lz -larchive \
  MomongaIME/sources/{IMKTransport,CandidateAppearance,CapsuleStyle,SquirrelCapsuleView}.swift "${sources[@]}" \
  Tests/{ProfileFilesTests,ProfileMergeTests,ProfilePreferencesTests,ProfileSyncTests}.swift \
  Tests/test-sync/{ProfileServiceTests,ProfileMain}.swift -o "$root/profile/check"
HOME="$root/profile" CFFIXED_USER_HOME="$root/profile" TMPDIR="$root/profile/" "$root/profile/check"
