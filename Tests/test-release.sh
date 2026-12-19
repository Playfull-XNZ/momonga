#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(cd "${MOMONGA_STAGE:-dist/stage}" && pwd -P)"
work="$(mktemp -d /private/tmp/momonga-release-check.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
umask 077
bash scripts/pack-apps.sh "$stage" "$work/pair.tar.gz"
bash scripts/check-size.sh "$stage" "$work/pair.tar.gz"
swiftc -parse-as-library Tests/Lifecycle/ReleaseProperties.swift scripts/ReleasePermissions.swift \
  Momonga/Sources/ReleaseVerifier.swift scripts/IconExecutableCheck.swift -o "$work/check"
"$work/check" "$work"
diff -qr "$work/expanded/Momonga.app" "$work/inner/Momonga.app"

# Exercise the companion's BSD find checks on the disposable embedded copy.
# Stop at the compiler so the positive control cannot build or sign an app.
mkdir "$work/bin"
printf '%s\n' '#!/bin/sh' 'echo reached-compiler >&2' 'exit 73' > "$work/bin/swiftc"
chmod 700 "$work/bin/swiftc"
directory="$work/inner/Momonga.app/Contents/Resources"
for mode in 0755 0700 0777; do
  chmod "$mode" "$directory"
  status=0
  PATH="$work/bin:$PATH" MOMONGA_STAGE="$work/inner" MOMONGA_RELEASE=0 MOMONGA_SIGN_ID=- \
    bash Momonga/build.sh > "$work/gate.log" 2>&1 || status=$?
  if [[ "$mode" == 0755 ]]; then
    [[ "$status" == 73 ]] && grep -Fxq 'reached-compiler' "$work/gate.log" && continue
  else
    [[ "$status" == 1 ]] && grep -Fxq 'Staged Momonga.app has unexpected directory permissions:' "$work/gate.log" \
      && grep -Fxq "$directory" "$work/gate.log" && continue
  fi
  cat "$work/gate.log" >&2
  echo "Unexpected companion build result for directory mode $mode (exit $status)" >&2
  exit 1
done
echo "Companion build accepted 0755 and rejected 0700 and 0777 directories"
