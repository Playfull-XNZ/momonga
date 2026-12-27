#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-palette.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
for entry in PaletteTests PaletteAppKit; do
  swiftc -parse-as-library -target "$(uname -m)-apple-macos15.0" \
    MomongaIME/sources/IMKTransport.swift DictationPalette/PaletteSession.swift \
    "Tests/IMK/$entry.swift" -o "$work/$entry"
  HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/$entry"
done
# The palette session must never link the input source catalog or keyboard events.
if nm -u "$work/PaletteTests" | grep -E '_TIS[A-Za-z]*InputSource|_CGEventPost|_AXUI'; then
  echo "The palette session must not select sources, post events or use Accessibility" >&2
  exit 1
fi
# Verify the production ObjC entry point and plist without ever registering the bundle.
MOMONGA_STAGE="$work/stage" MOMONGA_SIGN_ID=- MOMONGA_RELEASE=0 bash scripts/build-dictation-palette.sh
plist="$work/stage/MomongaDictation.app/Contents/Info.plist"
# V2.1-PAL-9: the palette selects, enables or deselects nothing, posts no events, uses no
# Accessibility or pasteboard and never kills a process. It only exits cleanly.
if nm -u "$work/stage/MomongaDictation.app/Contents/MacOS/MomongaDictation" |
   grep -E '_TIS(Select|Deselect|Enable|Disable|Register)InputSource|_CGEventPost|_AXUI|NSPasteboard|^_kill$'; then
  echo "The palette must not change input sources, post events or kill processes" >&2
  exit 1
fi
# Nothing in the product may force an input source on, rewrite the enabled list or simulate keys.
if grep -rnE 'TISEnableInputSourceWithOptions|AppleEnabledThirdPartyInputSources|CGEventPost|AXUIElement' \
   Momonga/Sources MomongaIME/sources DictationPalette; then
  echo "Forbidden input source, event or Accessibility call" >&2
  exit 1
fi
[[ "$(plutil -extract InputMethodType raw -o - "$plist")" == palette ]]
[[ "$(plutil -extract InputMethodServerControllerClass raw -o - "$plist")" == MomongaPaletteController ]]
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$plist")" == app.momonga.inputmethod.DictationPalette ]]
swiftc -parse-as-library -target "$(uname -m)-apple-macos15.0" \
  MomongaIME/sources/IMKTransport.swift Momonga/Sources/DictationPaletteAccess.swift Tests/PaletteAccessTests.swift -o "$work/palette-access"
# The live catalog calls are in DictationPaletteAccessLive.swift and must stay out of this binary.
if nm -u "$work/palette-access" | grep -E '_TIS[A-Za-z]*InputSource'; then
  echo "Refusing to run palette access tests linked against the input source catalog" >&2
  exit 1
fi
HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/palette-access"
swiftc -parse-as-library Momonga/Sources/ReleaseVerifier.swift Tests/IMK/PaletteSignatureTests.swift -o "$work/panel-signature"
HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/panel-signature" "$work" "${MOMONGA_ARCH:-$(uname -m)}"
