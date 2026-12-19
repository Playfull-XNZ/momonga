#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-sources.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
# Remove the system import so even a newly added TIS call must resolve to the local catalog.
sed '/^import InputMethodKit$/d' MomongaIME/sources/InputSource.swift >"$work/Installer.swift"
swiftc -parse-as-library "$work/Installer.swift" Tests/IMK/SourceProperties.swift -o "$work/test"
"$work/test" >"$work/log"
echo 'Input source parent/mode, registration, selection and ownership properties passed'
