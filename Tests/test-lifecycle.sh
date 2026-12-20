#!/usr/bin/env bash
# Install, repair, update, login item, residency and uninstall rules in a temporary home
# folder. Every system call is replaced: no input source, login item, Keychain item,
# LaunchAgent or real app is read or changed.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-lifecycle.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/home" "$work/tmp"
swiftc -parse-as-library -target "$(uname -m)-apple-macos15.0" -larchive \
  Momonga/Sources/{InputMethodInstaller,ReleaseVerifier,TrustedUpdate,UpdateArchive,AppUpdateManager,AppLifecycle,InputIconChoice,InputMethodActivation}.swift \
  Momonga/Sources/UI/App/LoginItem.swift \
  Tests/Lifecycle/LifecycleTests.swift -o "$work/test"
HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/" "$work/test" "$work"
