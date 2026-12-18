#!/usr/bin/env bash
# Package both /Applications/小飞鼠.app and ~/Library/Input Methods/Momonga.app
# into a verified GitHub Release .zip compatible with Momonga's in-app self-updater.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
DIST_DIR="$ROOT/dist"
STAGE="$ROOT/.release-zip-stage"
STUDIO_APP="/Applications/小飞鼠.app"
IME_APP="$HOME/Library/Input Methods/Momonga.app"

if [ ! -d "$STUDIO_APP" ]; then
  echo "ERROR: $STUDIO_APP not found. Run ./SquirrelStudio/build-studio.sh first." >&2
  exit 1
fi
if [ ! -d "$IME_APP" ]; then
  echo "ERROR: $IME_APP not found. Run ./build-and-deploy.sh first." >&2
  exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$STUDIO_APP/Contents/Info.plist")"
OUT_ZIP="$DIST_DIR/Momonga-v${VERSION}-macOS-arm64.zip"

echo "==> 1. Verifying signatures and binaries..."
codesign --verify --deep --strict "$STUDIO_APP"
codesign --verify --deep --strict "$IME_APP"
if ! nm "$IME_APP/Contents/MacOS/MomongaIME" | grep -q "_OBJC_CLASS_\$__TtC10MomongaIME23SquirrelInputController"; then
  echo "ERROR: $IME_APP is missing _TtC10MomongaIME23SquirrelInputController!" >&2
  exit 1
fi

echo "==> 2. Staging bundles..."
rm -rf "$STAGE"
mkdir -p "$STAGE" "$DIST_DIR"
ditto "$STUDIO_APP" "$STAGE/小飞鼠.app"
ditto "$IME_APP" "$STAGE/Momonga.app"

echo "==> 3. Creating $OUT_ZIP..."
rm -f "$OUT_ZIP"
ditto -c -k --sequesterRsrc --keepParent "$STAGE" "$OUT_ZIP"
rm -rf "$STAGE"

SIZE_HUMAN="$(du -h "$OUT_ZIP" | awk '{print $1}')"
echo "==> Done: $OUT_ZIP ($SIZE_HUMAN)"
echo "    Upload this archive to a GitHub Release (tag v${VERSION})."
echo "    Forks can customize the update source in 小飞鼠 → 通用 → 云端更新."
