#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(cd "${MOMONGA_STAGE:-dist/stage}" && pwd -P)"
work="$(mktemp -d /private/tmp/momonga-release-check.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
umask 077
bash scripts/pack-apps.sh "$stage" "$work/release.tar.gz"
# Check the archive itself, independently of the updater's extraction rules.
roots="$(LC_ALL=en_US.UTF-8 /usr/bin/tar -tzf "$work/release.tar.gz" | cut -d/ -f1 | sort -u)"
if [[ "$roots" != "小飞鼠.app" ]]; then
  printf 'Expected only 小飞鼠.app in Finder, got\n%s\n' "$roots" >&2
  exit 1
fi
bash scripts/check-size.sh "$stage" "$work/release.tar.gz"
swiftc -parse-as-library Tests/Lifecycle/ReleaseProperties.swift scripts/ReleasePermissions.swift \
  Momonga/Sources/ReleaseVerifier.swift scripts/IconExecutableCheck.swift -o "$work/check"
"$work/check" "$work"
diff -qr "$stage/Momonga.app" "$work/inner/Momonga.app"
# People on 1.4.1 update in-app with the frozen 1.4.1 rules. Check the package with them.
name="$(bash scripts/release-name.sh "$stage")"
ln "$work/release.tar.gz" "$work/$name"
mkdir "$work/legacy"
swiftc -parse-as-library scripts/legacy/check-1.4.1-update.swift \
  scripts/legacy/v1.4.1/ReleaseVerifier.swift scripts/legacy/v1.4.1/ReleaseFeed.swift -o "$work/legacy-check"
"$work/legacy-check" "$work/$name" "$work/legacy" --structure
mkdir "$work/no-panel" "$work/legacy-no-panel"
ditto "$work/expanded/小飞鼠.app" "$work/no-panel/小飞鼠.app"
rm -rf "$work/no-panel/小飞鼠.app/Contents/Resources/MomongaDictation.app"
bash scripts/pack-apps.sh "$work/no-panel" "$work/no-panel/$name"
if "$work/legacy-check" "$work/no-panel/$name" "$work/legacy-no-panel" --structure 2>/dev/null; then
  echo "The 1.4.1 check accepted a package without the dictation panel" >&2
  exit 1
fi
palette="$work/expanded/小飞鼠.app/Contents/Resources/MomongaDictation.app"
codesign --verify --deep --strict "$palette"
ditto "$palette" "$work/inner/dictation/MomongaDictation.app"
# A damaged embedded panel must invalidate both the payload and its host.
binary="$palette/Contents/MacOS/MomongaDictation"
mv "$binary" "$work/held-panel"
for bundle in "$palette" "$work/expanded/小飞鼠.app"; do
  if codesign --verify --deep --strict "$bundle" 2>/dev/null; then
    echo "Accepted a missing dictation panel executable" >&2
    exit 1
  fi
done
mv "$work/held-panel" "$binary"
codesign --verify --deep --strict "$work/expanded/小飞鼠.app"

# Exercise the companion's BSD find checks on the disposable embedded copy.
# Stop at the compiler so the positive control cannot build or sign an app.
mkdir "$work/bin"
printf '%s\n' '#!/bin/sh' 'echo reached-compiler >&2' 'exit 73' > "$work/bin/swiftc"
chmod 700 "$work/bin/swiftc"
if MOMONGA_STAGE="$work/inner" MOMONGA_RELEASE=0 MOMONGA_SIGN_ID=- \
    MOMONGA_DIAGNOSTICS_URL=https://invalid..example:65536/v1/reports \
    bash Momonga/build.sh > "$work/gate.log" 2>&1 || ! grep -Fq 'Invalid diagnostics URL' "$work/gate.log"; then
  echo "Build must reject diagnostic endpoints that the runtime cannot use" >&2
  exit 1
fi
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
