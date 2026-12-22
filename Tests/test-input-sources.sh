#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-sources.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
# Remove the system import so even a newly added TIS call must resolve to the local catalog.
sed '/^import InputMethodKit$/d' MomongaIME/sources/InputSource.swift >"$work/Installer.swift"
swiftc -parse-as-library "$work/Installer.swift" Tests/IMK/SourceProperties.swift -o "$work/test"
"$work/test" >"$work/log"
echo 'Input sources: 27 catalog states, 192 duplicate histories, registration, selection and ownership passed'
swiftc -parse-as-library -D CHECK_ICON_PROBE Tests/IMK/IconProbeWait.swift -o "$work/probe"
"$work/probe"

# Acknowledgement is asynchronous on macOS 27. Compile the production
# transaction without Carbon so the tests cannot touch the user's sources.
sed '/^import Carbon$/d' Momonga/Sources/InputMethodActivation.swift >"$work/Activation.swift"
# Keep the real asynchronous loop, using an in-process notification center
# and a recording KeyboardApproval. No Launch Services call is linked here.
{
  echo 'import Foundation'
  sed -n '/^@MainActor enum InputMethodSession/,$p' Momonga/Sources/InputMethodSession.swift |
    sed 's/DistributedNotificationCenter.default()/KeyboardApproval.center/'
} >"$work/Session.swift"
grep -q 'let center = KeyboardApproval.center' "$work/Session.swift"
swiftc -parse-as-library "$work/Activation.swift" "$work/Session.swift" Momonga/Sources/InputMethodProbe.swift \
  Tests/IMK/ActivationTests.swift -o "$work/activation"
"$work/activation" "$work"

# Exercise the macOS 27 launch specification without invoking Launch Services.
swiftc -parse-as-library -target "$(uname -m)-apple-macos15.0" \
  Momonga/Sources/{InputMethodActivation,InputMethodSession}.swift \
  Tests/IMK/KeyboardApprovalTests.swift -o "$work/approval"
"$work/approval"
