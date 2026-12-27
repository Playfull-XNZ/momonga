#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d /private/tmp/momonga-bridge-test.XXXXXXXX)"
server=""
palette=""
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
cleanup() {
  if [[ -n "$server" ]]; then kill "$server" 2>/dev/null || true; fi
  if [[ -n "$palette" ]]; then kill "$palette" 2>/dev/null || true; fi
  if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -u "$root/IME.app" >/dev/null 2>&1 || true
    "$LSREGISTER" -u "$root/Studio.app" >/dev/null 2>&1 || true
    "$LSREGISTER" -u "$root/Palette.app" >/dev/null 2>&1 || true
  fi
  rm -rf "$root"
}
trap cleanup EXIT
swiftc -D IMK_BRIDGE_TESTS \
  MomongaIME/sources/{IMKTransport,DictationDelivery,DeveloperLog,PaletteRelay,SquirrelDictationBridge}.swift \
  DictationPalette/PaletteSession.swift \
  Tests/IMK/{TestEnvironment,BridgeTests,BridgeProperties,PaletteEndpointTests}.swift -o "$root/probe"
mkdir "$root/properties"
"$root/probe" "$root/properties" local properties
for app in IME Studio Palette; do
  if [[ $app == IME ]]; then
    exe=MomongaIME
    id=app.momonga.test.ime
  elif [[ $app == Palette ]]; then
    exe=MomongaDictation
    id=app.momonga.test.palette
  else
    exe=Momonga
    id=app.momonga.test.studio
  fi
  bundle="$root/$app.app"
  mkdir -p "$bundle/Contents/MacOS"
  cp "$root/probe" "$bundle/Contents/MacOS/$exe"
  cat > "$bundle/Contents/Info.plist" <<EOF
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleExecutable</key><string>$exe</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
EOF
  # Test fixtures are local and disposable, even when run from a release shell.
  codesign --force --sign - --timestamp=none "$bundle"
done
ime="$root/IME.app/Contents/MacOS/MomongaIME"
panel="$root/Palette.app/Contents/MacOS/MomongaDictation"
studio="$root/Studio.app/Contents/MacOS/Momonga"
# A listener with the companion's signature must never receive a frame.
"$studio" "$root" wrong-server endpoints
for scenario in endpoints relay; do
  "$ime" "$root" keyboard "$scenario" &
  server=$!
  if [[ $scenario == endpoints ]]; then "$studio" "$root" offline endpoints; fi
  "$panel" "$root" palette "$scenario" &
  palette=$!
  "$studio" "$root" studio "$scenario"
  touch "$root/$scenario-done"
  wait "$palette"
  palette=""
  wait "$server"
  server=""
done
"$ime" "$root" palette-wrong-server endpoints
for risk in source app panel retired secure untouched cleared cancelled disconnected restored takenback-app takenback-secure other-input; do
  echo "IMK palette $risk"
  "$ime" "$root" risk-keyboard endpoints "$risk" &
  server=$!
  "$panel" "$root" risk-palette endpoints "$risk" &
  palette=$!
  "$studio" "$root" risk-studio endpoints "$risk"
  touch "$root/$risk-done"
  wait "$palette"
  palette=""
  wait "$server"
  server=""
done
# On first dictation the palette can start after the old 600 ms connect
# budget. Start the clock at prepare, not when the client process launches.
rm -f "$root/ipc-palette/v2.sock"
"$ime" "$root" cold-keyboard endpoints &
server=$!
for _ in {1..300}; do [[ -e "$root/cold-prepare" ]] && break; sleep 0.01; done
[[ -e "$root/cold-prepare" ]]
sleep 0.85
"$panel" "$root" cold-palette endpoints &
palette=$!
wait "$server"
server=""
wait "$palette"
palette=""
for scenario in \
  normal \
  same-app-recycle \
  same-app-recycle-switch-first \
  back-to-back-restore \
  manual-abc-before-restore \
  selection-left \
  manual-abc-before-commit \
  async-not-found-caret \
  non-editable-handoff \
  same-proxy-becomes-editable \
  aborted-not-non-editable \
  activation-masks-secure \
  commit-with-lost-client \
  pre-insert-xpc-same-app-recycle \
  helper-xpc-bundle-match \
  zero-size-origin-rect-not-editable \
  no-double-insert-on-unverified-outer \
  withdrawn-then-reactivated \
  lost-focus-after-prepare \
  spotlight-overlay-rejected \
  socket-wait-over-3s \
  different-app \
  new-process \
  secure \
  reentrant \
  cancel \
  panel-client \
  return-same-field \
  return-same-field-switch-first \
  return-other-field \
  away-at-commit \
  return-from-abc \
  palette-off \
  secure-held-elsewhere \
  learned-words \
  learned-large \
  learned-slow \
  learned-untrusted \
  untrusted; do
  echo "IMK $scenario"
  rm -f "$root/done" "$root/recycle" "$root/recycled" "$root/deactivate" "$root/deactivated" \
        "$root/activating" "$root/activated" "$root/cancelled" "$root/toggle" \
        "$root/drop-client" "$root/client-dropped" "$root/activate-spotlight" "$root/spotlight-active" \
        "$root/ipc/v2.sock"
  "$root/IME.app/Contents/MacOS/MomongaIME" "$root" server "$scenario" &
  server=$!
  for _ in {1..100}; do [[ -S "$root/ipc/v2.sock" ]] && break; sleep 0.02; done
  [[ -S "$root/ipc/v2.sock" ]]
  client="$studio"
  if [[ $scenario == untrusted || $scenario == learned-untrusted ]]; then client="$root/probe"; fi
  "$client" "$root" client "$scenario"
  touch "$root/done"
  wait "$server"
  server=""
done
