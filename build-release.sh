#!/usr/bin/env bash
# Package a staged, notarized build. The companion embeds both signed icon
# variants and the corresponding Ed25519 public key.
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
if [[ ! -d "$DIST" ]]; then
  mkdir -m 0755 -p "$DIST"
fi
WORK="$(mktemp -d "$DIST/.momonga-release.XXXXXXXX")"
trap 'rm -rf "$WORK"' EXIT
for bundle in 小飞鼠.app Momonga.app; do
  if [[ ! -d "$INPUT/$bundle" || -L "$INPUT/$bundle" ]]; then
    echo "Missing staged bundle: $bundle" >&2
    exit 1
  fi
done

NAME="$(bash "$ROOT/scripts/release-name.sh" "$INPUT")"
ARCH="$(lipo -archs "$INPUT/小飞鼠.app/Contents/MacOS/Momonga")"
if [[ -e "$DIST/$NAME" || -e "$DIST/$NAME.sig" ]]; then
  echo "Release already exists in dist. Use a new version or move the prior artifacts first." >&2
  exit 1
fi

bash "$ROOT/scripts/pack-apps.sh" "$INPUT" "$WORK/$NAME"
bash "$ROOT/scripts/check-size.sh" "$INPUT" "$WORK/$NAME"
cat > "$WORK/main.swift" <<'SWIFT'
import CryptoKit
import Darwin
import Foundation

func L(_ zh: String, _ en: String) -> String { en }

func runOutput(_ command: String, _ arguments: [String]) throws -> String {
  let task = Process()
  task.executableURL = URL(fileURLWithPath: command)
  task.arguments = arguments
  let pipe = Pipe()
  task.standardOutput = pipe
  task.standardError = pipe
  try task.run()
  let data = pipe.fileHandleForReading.readDataToEndOfFile()
  task.waitUntilExit()
  let text = String(data: data, encoding: .utf8) ?? ""
  guard task.terminationStatus == 0 else {
    throw ReleaseVerifier.rejected("Command failed (\(command)): \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
  }
  return text
}

func verifyNestedIMEComponents(in ime: URL, architecture: ReleaseVerifier.Architecture) throws {
  let fm = FileManager.default
  let fwDir = ime.appendingPathComponent("Contents/Frameworks")
  let pluginsDir = fwDir.appendingPathComponent("rime-plugins")
  let macosDir = ime.appendingPathComponent("Contents/MacOS")

  let fwDylibs = try fm.contentsOfDirectory(at: fwDir, includingPropertiesForKeys: nil)
    .filter { $0.pathExtension == "dylib" }
  let pluginDylibs = try fm.contentsOfDirectory(at: pluginsDir, includingPropertiesForKeys: nil)
    .filter { $0.pathExtension == "dylib" }
  let rimeTools = try fm.contentsOfDirectory(at: macosDir, includingPropertiesForKeys: nil)
    .filter { $0.lastPathComponent.hasPrefix("rime_") }
  guard !fwDylibs.isEmpty, !pluginDylibs.isEmpty, !rimeTools.isEmpty else {
    throw ReleaseVerifier.rejected("Missing expected nested Rime runtime binaries or dylibs in \(ime.path)")
  }
  for component in fwDylibs + pluginDylibs + rimeTools {
    let arches = try runOutput("/usr/bin/lipo", ["-archs", component.path])
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard arches == architecture.rawValue else {
      throw ReleaseVerifier.rejected("Unexpected architecture '\(arches)' for \(component.lastPathComponent) (expected \(architecture.rawValue))")
    }
    let csInfo = try runOutput("/usr/bin/codesign", ["-d", "-v", component.path])
    let hasRuntime = csInfo.split(separator: "\n").contains {
      $0.range(of: "flags=.*runtime", options: .regularExpression) != nil
    }
    guard hasRuntime else {
      throw ReleaseVerifier.rejected("Missing Hardened Runtime flag on \(component.lastPathComponent)")
    }
  }
}

func sign() throws {
  let args = CommandLine.arguments
  let work = URL(fileURLWithPath: args[1])
  let archive = work.appendingPathComponent(args[4])
  let input = work.appendingPathComponent("unpacked")
  let embedded = work.appendingPathComponent("embedded")
  guard let arch = ReleaseVerifier.Architecture(rawValue: args[5]) else {
    throw ReleaseVerifier.rejected("Unsupported release architecture")
  }
  try FileManager.default.createDirectory(at: embedded, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  // Temporarily clear umask only while extracting inside the 0700 work directory so
  // tar --no-same-permissions and ditto preserve the archives' exact stored POSIX modes for inspection.
  let savedMask = umask(0o000)
  let identity: ReleaseVerifier.Identity
  let embeddedIME: URL
  do {
    defer { _ = umask(savedMask) }
    try ReleaseVerifier.extractRelease(archive, to: input, normalizePermissions: false)
    (identity, embeddedIME) = try ReleaseVerifier.verifyRelease(
      at: input, extractingIMETo: embedded, architecture: arch, normalizePermissions: false)
  }
  let unpackedStudio = input.appendingPathComponent("小飞鼠.app")
  let edition = try ReleaseVerifier.edition(of: unpackedStudio)
  guard archive.lastPathComponent == ReleaseVerifier.archiveName(version: identity.version, architecture: arch,
                                                                 edition: edition) else {
    throw ReleaseVerifier.rejected("Archive name does not match the release version and edition")
  }
  let palette = unpackedStudio.appendingPathComponent("Contents/Resources/MomongaDictation.app")
  // Updaters in 1.3.9 to 1.4.1 reject a release unless this inert bundle passes their checks.
  guard try ReleaseVerifier.verifyPalette(palette, architecture: arch) == identity else {
    throw ReleaseVerifier.rejected("The update stub does not match the companion app")
  }
  let stagedIME = URL(fileURLWithPath: args[6])
  try ReleaseVerifier.run("/usr/bin/diff", ["-qr", stagedIME.path, embeddedIME.path])
  let alternate = try ReleaseVerifier.extractIconIME(from: unpackedStudio, identity: identity,
                                                     to: work.appendingPathComponent("alternate"), zhong: true)
  try ReleaseVerifier.verifyIconExecutables(embeddedIME.appendingPathComponent("Contents/MacOS/MomongaIME"),
                                          alternate.appendingPathComponent("Contents/MacOS/MomongaIME"))
  for bundle in [unpackedStudio, embeddedIME, alternate, palette] {
    try verifyPermissions(bundle: bundle)
  }
  for imeBundle in [embeddedIME, alternate] {
    try verifyNestedIMEComponents(in: imeBundle, architecture: arch)
  }
  for bundle in [unpackedStudio, embeddedIME, alternate, palette] {
    try ReleaseVerifier.run("/usr/bin/xcrun", ["stapler", "validate", bundle.path])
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
  let message = ReleaseVerifier.manifest(version: identity.version, digest: digest, architecture: arch, edition: edition)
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
/usr/bin/xcrun swiftc "$WORK/main.swift" "$ROOT/scripts/ReleasePermissions.swift" "$ROOT/scripts/IconExecutableCheck.swift" \
  "$ROOT/Momonga/Sources/ReleaseVerifier.swift" \
  "$ROOT/Momonga/Sources/UpdateArchive.swift" -larchive -o "$WORK/verify"
"$WORK/verify" "$WORK" "$MOMONGA_UPDATE_KEY_FILE" "$ROOT" "$NAME" "$ARCH" "$INPUT/Momonga.app"
# Installed 1.4.1 copies update in-app with their own, older rules. Refuse a release they reject.
# Each copy looks only for its own chip's archive, so check as a Mac with this archive's chip.
# They never see the developer build, whose archive has another name.
if [[ "$NAME" == Momonga-v* ]]; then
  sed "s/static let current = Self\\..*/static let current = Self.$ARCH/" \
    "$ROOT/scripts/legacy/v1.4.1/ReleaseVerifier.swift" > "$WORK/ReleaseVerifier.swift"
  /usr/bin/xcrun swiftc -parse-as-library "$ROOT/scripts/legacy/check-1.4.1-update.swift" \
    "$WORK/ReleaseVerifier.swift" "$ROOT/scripts/legacy/v1.4.1/ReleaseFeed.swift" -o "$WORK/legacy-check"
  mkdir "$WORK/legacy"
  "$WORK/legacy-check" "$WORK/$NAME" "$WORK/legacy" --release "$WORK/$NAME.sig"
fi
chmod 644 "$WORK/$NAME" "$WORK/$NAME.sig"
mv "$WORK/$NAME.sig" "$DIST/$NAME.sig"
mv "$WORK/$NAME" "$DIST/$NAME"
printf 'Publish together:\n%s\n%s\n' "$DIST/$NAME" "$DIST/$NAME.sig"
