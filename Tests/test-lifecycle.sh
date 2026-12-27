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
  Momonga/Sources/{InputMethodInstaller,ReleaseVerifier,TrustedUpdate,UpdateArchive,AppUpdateManager,Download,Mirror,AppLifecycle,Uninstaller,MomongaFilter,SwitchShortcut,InputIconChoice}.swift \
  Momonga/Sources/UI/App/LoginItem.swift \
  Tests/Lifecycle/LifecycleTests.swift -o "$work/test"
# The live input source, login item, Keychain and LaunchServices calls are in *Live.swift files
# and must stay out of this binary.
if nm -u "$work/test" | grep -E '_TIS[A-Za-z]*InputSource|_SecItemDelete|SMAppService|_LSRegisterURL'; then
  echo "Refusing to run lifecycle tests linked against system changes" >&2
  exit 1
fi
HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/" "$work/test" "$work"
# Both deliberate quits go through AppQuit, which lifts an open sheet's hold first (V2.1-PAL-11).
for f in finishUninstall reopen; do
  body="$(awk "/private func $f\\(/,/^  }$/" Momonga/Sources/UI/App/AppDelegate.swift)"
  grep -q 'AppQuit.now()' <<<"$body" || { echo "$f must quit through AppQuit" >&2; exit 1; }
  ! grep -q 'NSApp.terminate' <<<"$body" || { echo "$f calls NSApp.terminate directly" >&2; exit 1; }
done
# The confirmation sheet ends before the closing alert (V2.1-PAL-40).
body="$(awk '/private func finishUninstall\(/,/^  }$/' Momonga/Sources/UI/App/AppDelegate.swift)"
grep -B100 'runModal()' <<<"$body" | grep -q 'AppQuit.closeSheets()' || { echo "finishUninstall must end the sheet before its alert" >&2; exit 1; }
# A stored L() keeps the language of its first read; the app switches language while running
# (V2.1-PAL-23: the palette note stayed Chinese in English).
if grep -rnE 'static let [A-Za-z_]+(: *String)? *= *L\(' Momonga/Sources; then
  echo "A static let holds an L() string: make it a computed var" >&2
  exit 1
fi
