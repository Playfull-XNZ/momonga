#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
work="$(mktemp -d /private/tmp/momonga-controller.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
fw="$(cd "${MOMONGA_STAGE:-dist/stage}/Momonga.app/Contents/Frameworks" && pwd -P)"
optimization=-Onone
if [[ ${1:-} == --continuous-input ]]; then
  optimization=-Osize
  bash Tests/Dictionary/prepare-pinyin.sh "$work"
fi
src=MomongaIME/sources
sources=(Momonga/Sources/RimeSyncConfiguration.swift)
for f in "$src"/*.swift; do
  case "$f" in
    */Main.swift|*/SquirrelDictationBridge.swift|*/SquirrelInputController.swift|*/SquirrelApplicationDelegate.swift|*/SquirrelPanel.swift) ;;
    *) sources+=("$f");;
  esac
done
# Test private lifecycle transitions without changing production access control.
for file in "$src"/{SquirrelDictationBridge,SquirrelInputController,SquirrelPanel,SquirrelApplicationDelegate}.swift Tests/IMK/{TestEnvironment,IntegratedProperties,ControllerProperties,PanelProperties,ContinuousInput,DictationPerformance}.swift; do
  printf '#sourceLocation(file: "%s", line: 1)\n' "$file"
  cat "$file"
  printf '\n'
done >"$work/Controller.swift"
swiftc "$optimization" -D IMK_BRIDGE_TESTS -D PANEL_TESTS -parse-as-library -enable-bare-slash-regex -target "$(uname -m)-apple-macos15.0" \
  -import-objc-header "$src/Squirrel-Bridging-Header.h" -I MomongaIME/include \
  "$fw/librime.1.dylib" -Xlinker -rpath -Xlinker "$fw" \
  "${sources[@]}" "$work/Controller.swift" -o "$work/test"
cd "$work"
if [[ ${1:-} == --continuous-input ]]; then
  mkdir "$work/dictation"
  (cd "$work/dictation"; HOME="$PWD" CFFIXED_USER_HOME="$PWD" TMPDIR="$PWD/" "$work/test" "$PWD" --dictation)
  for scheme in base with-model momonga_ice; do
    cp -R "$fw/../SharedSupport" "$scheme/shared"
    # Start both runs from the same pristine dictionary, before Rime can learn.
    cp -R "$scheme" "$scheme-on"
    mv "$scheme" "$scheme-off"
    for trace in off on; do
      echo "Continuous input: $scheme diagnostics=$trace"
      (cd "$scheme-$trace"; HOME="$PWD" CFFIXED_USER_HOME="$PWD" TMPDIR="$PWD/" \
        MOMONGA_TEST_TRACE="$trace" "$work/test" "$PWD" "$scheme")
    done
    cmp "$scheme-off/synthetic-client.json" "$scheme-on/synthetic-client.json"
    echo "Continuous input: $scheme identical client marks and insertions with diagnostics off and on"
  done
  exit 0
fi
cp "$fw/../SharedSupport/squirrel.yaml" "$work/factory.yaml"
HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/test" "$work"
swiftc -parse-as-library "$root/Tests/IMK/WebEditorTests.swift" -o "$work/web-editor"
HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/web-editor" "$root/Tests/IMK/Fixtures/SafariDictation.html"
