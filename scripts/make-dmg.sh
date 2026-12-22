#!/usr/bin/env bash
# A disk image for people downloading 小飞鼠 by hand: the app and a link to 应用程序, to drag it onto.
# In-app updates never use it: they read the .tar.gz named by release-name.sh, and the image must
# never be listed in ModelScope's app/latest.json (the app rejects a list with any other file).
# The release build calls this when MOMONGA_DMG=1.
#   bash scripts/make-dmg.sh <staging-directory> <output-directory>
# Prints the image's path. With MOMONGA_DMG_SIGN_ID set it is also signed with that identity;
# notarizing and stapling the image are the release build's next steps.
set -euo pipefail
[[ $# -eq 2 ]] || { echo "Usage: $0 <staging-directory> <output-directory>" >&2; exit 2; }
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
stage="$(cd "$1" && pwd -P)"
out="$(cd "$2" && pwd -P)"
app="$stage/小飞鼠.app"
[[ -d "$app" && ! -L "$app" ]] || { echo "Missing staged 小飞鼠.app" >&2; exit 1; }
name="$(bash "$ROOT/scripts/release-name.sh" "$stage" --dmg)"
image="$out/$name"
[[ ! -e "$image" ]] || { echo "$image already exists" >&2; exit 1; }
work="$(mktemp -d "${TMPDIR:-/tmp}/momonga-dmg.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir "$work/root"
ditto "$app" "$work/root/小飞鼠.app"
ln -s /Applications "$work/root/应用程序"
# ULMO (lzma) is the smallest that every supported macOS opens; 15 and later read it.
hdiutil create -quiet -volname "小飞鼠" -srcfolder "$work/root" -fs APFS -format ULMO "$image"
if [[ -n "${MOMONGA_DMG_SIGN_ID:-}" ]]; then
  codesign --sign "$MOMONGA_DMG_SIGN_ID" --timestamp "$image"
fi
echo "$image"
