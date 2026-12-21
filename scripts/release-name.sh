#!/usr/bin/env bash
# Prints the archive name that in-app updates look for, for the staged 小飞鼠.app.
# Installed copies since 1.3.9 search the latest release for exactly this name.
set -euo pipefail
app="$1/小飞鼠.app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
[[ "$version" =~ ^[0-9]+(\.[0-9]+){2,3}$ ]] || { echo "Invalid version" >&2; exit 1; }
edition="$(/usr/libexec/PlistBuddy -c 'Print :MomongaEdition' "$app/Contents/Info.plist" 2>/dev/null || echo standard)"
case "$edition" in
  standard) name=Momonga ;;
  developer) name=MomongaDev ;;
  *) echo "Unknown edition: $edition" >&2; exit 1 ;;
esac
arch="$(lipo -archs "$app/Contents/MacOS/Momonga")"
[[ "$arch" = arm64 || "$arch" = x86_64 ]] || { echo "Unexpected architecture: $arch" >&2; exit 1; }
echo "$name-v${version}-macOS-${arch}.tar.gz"
