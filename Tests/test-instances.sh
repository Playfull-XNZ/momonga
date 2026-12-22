#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-instances.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/host"
swiftc -parse-as-library -target "$(uname -m)-apple-macos15.0" -larchive \
  MomongaIME/sources/IMKTransport.swift Momonga/Sources/UI/App/{LaunchHandoff,AppReopen}.swift \
  Momonga/Sources/{TrustedUpdate,ReleaseVerifier,UpdateArchive}.swift \
  Tests/InstanceProperties.swift -o "$work/host/test"
HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/host/test" "$work"
