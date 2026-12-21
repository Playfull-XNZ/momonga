#!/usr/bin/env bash
# Offscreen screenshots for UI review: every settings page, every first-run guide step, the
# dictation history, the dictation HUD and the shortcut card's states, in Chinese and English,
# light and dark, at 2x.
#
#   bash Tests/render-pages.sh [output-dir]       default: dist/renders (ignored by git)
#   bash Tests/render-pages.sh dist/renders page-polish   only files whose name contains page-polish
#   bash Tests/render-pages.sh dist/renders page-input-,guide-   files whose name contains either
#
# Open <output-dir>/index.html to scan them (a full run rewrites it; a filtered run leaves it). A full
# run takes about 3 minutes, most of it rendering. This is a review tool, not a test suite: it asserts
# nothing and is not part of Tests/run.sh or CI. It needs no stage build, signing, installation,
# network or Keychain. The renderer runs in a temporary HOME, never orders a window in, and reads
# no secrets (see Tests/RenderPages.swift).
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-dist/renders}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
work="$(mktemp -d /private/tmp/momonga-render.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/home" "$work/tmp"
# NSImage(named:) and Bundle.main look beside the executable.
cp MomongaIME/resources/{rime-momonga,rime-zhong}.pdf Momonga/Resources/{MomongaBattle.png,Momonga.icns} "$work/"
# The macOS 27 Command Line Tools lack SwiftUI's macro plugin; build against the 26 SDK like CI.
sdk26=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk
[[ -n "${SDKROOT:-}" || ! -d "$sdk26" ]] || export SDKROOT="$sdk26"
# Embed the release version so pages that show it read the real number instead of 0.0.0, and a
# stand-in report address so 通用 shows the report row a release build has. Renders never send.
cat > "$work/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleShortVersionString</key><string>$(sed -n 's/^MOMONGA_VERSION=//p' scripts/build-common.sh)</string>
  <key>CFBundleVersion</key><string>$(sed -n 's/^MOMONGA_BUILD=//p' scripts/build-common.sh)</string>
  <key>MomongaDiagnosticsURL</key><string>https://reports.example.com/v1/reports</string>
</dict></plist>
PLIST
sources=()
while IFS= read -r -d '' file; do sources+=("$file"); done < <(find Momonga/Sources -name '*.swift' -print0)
start=$(date +%s)
swiftc -parse-as-library -D MOMONGA_TESTS -target "$(uname -m)-apple-macos15.0" \
  -Xlinker -weak_framework -Xlinker FoundationModels -lz -larchive \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$work/Info.plist" \
  MomongaIME/sources/{IMKTransport,CandidateAppearance,CapsuleStyle,SquirrelCapsuleView}.swift "${sources[@]}" \
  Tests/TestDefaults.swift Tests/RenderPages.swift -o "$work/render"
echo "Built in $(( $(date +%s) - start ))s"
HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/" "$work/render" "$out" "${@:2}"
[[ $# -gt 1 ]] || echo "Open $out/index.html"
