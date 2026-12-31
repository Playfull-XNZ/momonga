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
  bash Tests/Dictionary/prepare-pinyin.sh "$work" base with-model momonga_ice ice-with-model
  # 长句增强 is its language model on Apple silicon, as the app installs it, with 万象 and with 雾凇
  # (V2.1-ICE-8); the filter's report is on, as in the developer edition, for the checks that read it.
  if [[ -d "$work/with-model/lm_rerank" ]]; then
    echo '  lm_rerank/report: true' >> "$work/with-model/wanxiang.custom.yaml"
  fi
  if [[ -d "$work/ice-with-model/lm_rerank" ]]; then
    echo '  lm_rerank/report: true' >> "$work/ice-with-model/momonga_ice.custom.yaml"
  fi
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
for file in "$src"/{SquirrelDictationBridge,SquirrelInputController,SquirrelPanel,SquirrelApplicationDelegate}.swift Tests/IMK/{TestEnvironment,IntegratedProperties,ControllerProperties,PanelProperties,BarProperties,ContinuousInput,DictationPerformance,TypingRecordProperties,TextBeforeCursorProperties}.swift; do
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
  for scheme in base with-model momonga_ice ice-with-model; do
    cp -R "$fw/../SharedSupport" "$scheme/shared"
    echo "Continuous input: $scheme"
    (cd "$scheme"; HOME="$PWD" CFFIXED_USER_HOME="$PWD" TMPDIR="$PWD/" "$work/test" "$PWD" "$scheme")
  done
  exit 0
fi
cp "$fw/../SharedSupport/squirrel.yaml" "$work/factory.yaml"
HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/test" "$work"
swiftc -parse-as-library "$root/Tests/IMK/WebEditorTests.swift" -o "$work/web-editor"
HOME="$work" CFFIXED_USER_HOME="$work" TMPDIR="$work/" "$work/web-editor" "$root/Tests/IMK/Fixtures/SafariDictation.html"
