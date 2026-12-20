#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d /private/tmp/momonga-bridge-test.XXXXXXXX)"
server=""
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
cleanup() {
  if [[ -n "$server" ]]; then kill "$server" 2>/dev/null || true; fi
  if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -u "$root/IME.app" >/dev/null 2>&1 || true
    "$LSREGISTER" -u "$root/Studio.app" >/dev/null 2>&1 || true
  fi
  rm -rf "$root"
}
trap cleanup EXIT
swiftc -D IMK_BRIDGE_TESTS \
  MomongaIME/sources/{IMKTransport,DictationDelivery,SquirrelDictationBridge}.swift \
  Tests/IMK/{TestEnvironment,BridgeTests,BridgeProperties}.swift -o "$root/probe"
mkdir "$root/properties"
"$root/probe" "$root/properties" local properties
for app in IME Studio; do
  if [[ $app == IME ]]; then
    exe=MomongaIME
    id=app.momonga.test.ime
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
studio="$root/Studio.app/Contents/MacOS/Momonga"
# A listener with the companion's signature must never receive a frame.
"$studio" "$root" wrong-server endpoints
mkdir "$root/legacy"
touch "$root/legacy/marked.json" "$root/legacy/req-00000000-0000-0000-0000-000000000001.json" "$root/legacy/keep"
for scenario in \
  normal \
  same-app-recycle \
  same-app-recycle-switch-first \
  back-to-back-restore \
  manual-abc-before-restore \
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
  secure-held-elsewhere \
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
  if [[ $scenario == untrusted ]]; then client="$root/probe"; fi
  "$client" "$root" client "$scenario"
  touch "$root/done"
  wait "$server"
  server=""
done
[[ ! -e "$root/legacy/marked.json" && ! -e "$root/legacy/req-00000000-0000-0000-0000-000000000001.json" && -e "$root/legacy/keep" ]]
