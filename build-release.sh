#!/usr/bin/env bash
# Package a staged, notarized build. The companion must already embed
# the same input method and the corresponding Ed25519 public key.
set -euo pipefail
umask 077

if [[ $# -ne 1 ]]; then
  echo "Usage: MOMONGA_UPDATE_KEY_FILE=<base64-seed-file> $0 <staging-directory>" >&2
  exit 2
fi
: "${MOMONGA_UPDATE_KEY_FILE:?Provide a private Ed25519 seed file outside the checkout}"
ROOT="$(cd "$(dirname "$0")" && pwd -P)"
INPUT="$(cd "$1" && pwd -P)"
DIST="$ROOT/dist"
mkdir -p "$DIST"
WORK="$(mktemp -d "$DIST/.momonga-release.XXXXXXXX")"
trap 'rm -rf "$WORK"' EXIT
for bundle in 小飞鼠.app Momonga.app; do
  if [[ ! -d "$INPUT/$bundle" || -L "$INPUT/$bundle" ]]; then
    echo "Missing staged bundle: $bundle" >&2
    exit 1
  fi
done

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INPUT/小飞鼠.app/Contents/Info.plist")"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){2,3}$ ]] || { echo "Invalid version" >&2; exit 1; }
ARCH="$(lipo -archs "$INPUT/小飞鼠.app/Contents/MacOS/Momonga")"
[[ "$ARCH" = arm64 || "$ARCH" = x86_64 ]] || { echo "Unexpected architecture: $ARCH" >&2; exit 1; }
NAME="Momonga-v${VERSION}-macOS-${ARCH}.tar.gz"
if [[ -e "$DIST/$NAME" || -e "$DIST/$NAME.sig" ]]; then
  echo "Release already exists in dist. Use a new version or move the prior artifacts first." >&2
  exit 1
fi

# v1.2.0 attempts to re-sign the input method from any ZIP release asset.
# USTAR keeps modes and excludes extended records with local metadata.
COPYFILE_DISABLE=1 /usr/bin/tar -czf "$WORK/$NAME" --format=ustar \
  --uid 0 --gid 0 --numeric-owner --no-acls --no-fflags --no-xattrs --no-mac-metadata \
  --exclude '.DS_Store' --exclude '._*' -C "$INPUT" 小飞鼠.app Momonga.app
bash "$ROOT/scripts/check-size.sh" "$INPUT" "$WORK/$NAME"
cat > "$WORK/main.swift" <<'SWIFT'
import CryptoKit
import Foundation

func L(_ zh: String, _ en: String) -> String { en }
func sign() throws {
  let args = CommandLine.arguments
  let work = URL(fileURLWithPath: args[1])
  let archive = work.appendingPathComponent(args[4])
  let input = work.appendingPathComponent("unpacked")
  try ReleaseVerifier.extractRelease(archive, to: input)
  guard let arch = ReleaseVerifier.Architecture(rawValue: args[5]) else {
    throw ReleaseVerifier.rejected("Unsupported release architecture")
  }
  let identity = try ReleaseVerifier.verifyPair(at: input, scratch: work.appendingPathComponent("embedded"), architecture: arch)
  guard archive.lastPathComponent == ReleaseVerifier.archiveName(version: identity.version, architecture: arch) else {
    throw ReleaseVerifier.rejected("Archive name does not match the release version")
  }
  for name in ["小飞鼠.app", "Momonga.app"] {
    try ReleaseVerifier.run("/usr/bin/xcrun", ["stapler", "validate", input.appendingPathComponent(name).path])
  }
  let publicKey = try ReleaseVerifier.publicKey(in: input.appendingPathComponent("小飞鼠.app"))
  let keyURL = URL(fileURLWithPath: args[2]).resolvingSymlinksInPath()
  let attributes = try FileManager.default.attributesOfItem(atPath: keyURL.path)
  guard !keyURL.path.hasPrefix(args[3] + "/"), attributes[.type] as? FileAttributeType == .typeRegular,
        let permissions = attributes[.posixPermissions] as? NSNumber, permissions.intValue & 0o077 == 0,
        let seed = Data(base64Encoded: try String(contentsOf: keyURL, encoding: .utf8)
                          .trimmingCharacters(in: .whitespacesAndNewlines)) else {
    throw ReleaseVerifier.rejected("Use a private seed file outside the checkout (mode 0600)")
  }
  let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
  let digest = try UpdateArchive.sha256(archive)
  let message = ReleaseVerifier.manifest(version: identity.version, digest: digest, architecture: arch)
  let sig = try key.signature(for: message)
  guard publicKey.isValidSignature(sig, for: message) else {
    throw ReleaseVerifier.rejected("Signing key does not match the embedded update public key")
  }
  try sig.write(to: archive.appendingPathExtension("sig"), options: .atomic)
  print(digest)
}
do { try sign() }
catch { fputs("Release refused: \(error.localizedDescription)\n", stderr); exit(1) }
SWIFT
/usr/bin/xcrun swiftc "$WORK/main.swift" "$ROOT/Momonga/Sources/ReleaseVerifier.swift" \
  "$ROOT/Momonga/Sources/UpdateArchive.swift" -larchive -o "$WORK/verify"
"$WORK/verify" "$WORK" "$MOMONGA_UPDATE_KEY_FILE" "$ROOT" "$NAME" "$ARCH"
mv "$WORK/$NAME.sig" "$DIST/$NAME.sig"
mv "$WORK/$NAME" "$DIST/$NAME"
printf 'Publish together:\n%s\n%s\n' "$DIST/$NAME" "$DIST/$NAME.sig"
