#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-controller.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
fw="$(cd "${MOMONGA_STAGE:-dist/stage}/Momonga.app/Contents/Frameworks" && pwd -P)"
src=MomongaIME/sources
sources=()
for f in "$src"/*.swift; do
  case "$f" in
    */Main.swift|*/SquirrelDictationBridge.swift|*/SquirrelInputController.swift|*/SquirrelApplicationDelegate.swift|*/SquirrelPanel.swift) ;;
    *) sources+=("$f");;
  esac
done
# Test private lifecycle transitions without changing production access control.
for file in "$src"/{SquirrelDictationBridge,SquirrelInputController,SquirrelPanel,SquirrelApplicationDelegate}.swift Tests/IMK/{TestEnvironment,IntegratedProperties,ControllerProperties,PanelProperties}.swift; do
  printf '#sourceLocation(file: "%s", line: 1)\n' "$file"
  cat "$file"
  printf '\n'
done >"$work/Controller.swift"
swiftc -D IMK_BRIDGE_TESTS -D PANEL_TESTS -parse-as-library -enable-bare-slash-regex -target "$(uname -m)-apple-macos15.0" \
  -import-objc-header "$src/Squirrel-Bridging-Header.h" -I MomongaIME/include \
  "$fw/librime.1.dylib" -Xlinker -rpath -Xlinker "$fw" \
  "${sources[@]}" "$work/Controller.swift" -o "$work/test"
cd "$work"
HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/test" "$work"
