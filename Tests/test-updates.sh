#!/bin/bash
# Offline regression tests. No network, application launches or live Rime data.
set -euo pipefail
cd "$(dirname "$0")/.."
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/backup/app" "$TMP/schema/dicts" "$TMP/nightly"
printf '{}' > "$TMP/backup/app/settings.json"
printf '18.4.1\n' > "$TMP/schema/version.txt"
printf 'import_tables:\n' > "$TMP/schema/wanxiang.dict.yaml"
printf 'schema:\n' > "$TMP/schema/wanxiang.schema.yaml"
printf 'template' > "$TMP/schema/custom_phrase.dict.yaml"
printf 'ignored' > "$TMP/schema/README.md"
for name in abbrev cuoyin diming duoyin en jichu mingren mixed t9_abbrev yiren zi; do
  printf 'nightly' > "$TMP/nightly/$name.dict.yaml"
  printf 'base' > "$TMP/schema/dicts/$name.dict.yaml"
done
for dir in backup schema nightly; do
  ditto -c -k "$TMP/$dir" "$TMP/$dir.zip"
done
mkdir -p "$TMP/小飞鼠.app/Contents/MacOS" "$TMP/Momonga.app/Contents/MacOS"
for executable in 小飞鼠.app/Contents/MacOS/Momonga Momonga.app/Contents/MacOS/MomongaIME; do
  printf 'fixture' > "$TMP/$executable"
  chmod 755 "$TMP/$executable"
done
COPYFILE_DISABLE=1 /usr/bin/tar -czf "$TMP/release.tar.gz" --format=ustar -C "$TMP" 小飞鼠.app Momonga.app
COPYFILE_DISABLE=1 /usr/bin/tar -czf "$TMP/incomplete.tar.gz" --format=ustar -C "$TMP" 小飞鼠.app
cat > "$TMP/main.swift" <<'SWIFT'
import CryptoKit
import Foundation

func L(_ zh: String, _ en: String) -> String { en }
struct AppSettings {
  let autoCheckUpdates = false
  let momongaReleaseRepo = ""
  let autoUpdateWanxiangDicts = false
}
struct SettingsStore {
  static let shared = Self()
  let appSupportDir = FileManager.default.temporaryDirectory
}
struct RimeConfigManager {
  static let shared = Self()
  func isWanxiangInstalled() -> Bool { false }
  func integratePinyin(at root: URL, scheme: PinyinScheme) throws {
    let personal = root.appendingPathComponent("personal.dict.yaml")
    if !FileManager.default.fileExists(atPath: personal.path) {
      try Data("personal".utf8).write(to: personal, options: .withoutOverwriting)
    }
  }
  func deploy() async -> Bool { false }
  func inputMethodPID() -> Int? { nil }
}
struct L10n {
  static let shared = Self()
  let locale = Locale.current
  let isEnglish = true
}

let tmp = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
func file(_ path: String) -> URL { tmp.appendingPathComponent(path) }
func read(_ path: String) -> String? { try? String(contentsOf: file(path), encoding: .utf8) }
func rejects(_ f: () throws -> Void) {
  do { try f(); fatalError("expected rejection") } catch {}
}
try UpdateArchive.extractBackup(file("backup.zip"), to: file("decoded"), allowedPaths: ["app/settings.json"])
precondition(read("decoded/app/settings.json") == "{}")
rejects { try UpdateArchive.extractBackup(file("backup.zip"), to: file("bad"), allowedPaths: []) }
rejects { try UpdateArchive.extractBackup(file("backup.zip"), to: file("large"), allowedPaths: ["app/settings.json"], maxBytes: 1) }
rejects { try UpdateArchive.verify(file("backup.zip"), size: 1, digest: "sha256:bad") }

let root = file("rime")
let base = RemoteAssetInfo(versionLabel: "v18.4.1", updatedAt: Date(), downloadURL: file("schema.zip"),
  sizeBytes: 0, releasePageURL: nil, digest: WanxiangInstall.schemaDigest)
let nightly = RemoteAssetInfo(versionLabel: "dict-nightly", updatedAt: Date(), downloadURL: file("nightly.zip"),
  sizeBytes: 0, releasePageURL: nil)
func install(_ asset: RemoteAssetInfo, _ kind: CloudUpdateKind) throws -> WanxiangInstall.Rollback {
  var batch = WanxiangInstall(root: root, stage: file(UUID().uuidString))
  try batch.prepare(kind, download: asset.downloadURL, asset: asset)
  var undo = WanxiangInstall.Rollback()
  let hashes = try batch.commit(&undo)
  if kind == .wanxiangDicts { precondition(hashes.count == 11) }
  return undo
}
_ = try install(base, .wanxiangSchema)
precondition(read("rime/README.md") == nil)
precondition(read("rime/custom_phrase.dict.yaml") == "template")
try Data("modified".utf8).write(to: file("rime/custom_phrase.dict.yaml"))
let undo = try install(nightly, .wanxiangDicts)
_ = try install(base, .wanxiangSchema)
precondition(read("rime/custom_phrase.dict.yaml") == "modified")
let table = "rime/dicts/jichu.dict.yaml"
precondition(read(table) == read("nightly/jichu.dict.yaml"))
try undo.restore()
precondition(read(table) == read("schema/dicts/jichu.dict.yaml"))

let ice = PinyinScheme.ice
let wanxiang = PinyinScheme.wanxiang
precondition(ice.steps(installed: false, downloadGrammar: true) == [.icePinyin])
precondition(wanxiang.steps(installed: false, downloadGrammar: false) == [.wanxiangSchema, .wanxiangDicts])
precondition(wanxiang.steps(installed: false, downloadGrammar: true) == [.wanxiangSchema, .wanxiangDicts, .wanxiangGrammar])
for scheme in PinyinScheme.allCases {
  precondition(scheme.steps(installed: true, downloadGrammar: true) == [.switchScheme])
}
let custom = "patch:\r\n  schema_list:\r\n    - schema: wanxiang  # keep\r\n  menu/page_size: 7\r\n"
let changed = try ice.selecting(in: custom)
let original = try wanxiang.selecting(in: changed)
precondition(changed.contains("- schema: momonga_ice") && original == custom)
let fromEmpty = try ice.selecting(in: "")
let back = try wanxiang.selecting(in: fromEmpty)
precondition(back == "patch:\n  schema_list: [{schema: wanxiang}]  # Momonga\n")
rejects { _ = try ice.selecting(in: "patch:\n  schema_list:\n    - schema: wanxiang\n    - schema: stroke\n") }
rejects { _ = try ice.selecting(in: "patch: {schema_list: [{schema: custom}]}\n") }
rejects { _ = try ice.selecting(in: "patch:\n  'schema_list/@0': {schema: other}\n") }
let ownGrammar = "patch:\n  grammar/language: local\n"
let unchanged = try PinyinScheme.configuringGrammar(in: ownGrammar, installed: false)
precondition(unchanged == ownGrammar)
let disabled = try PinyinScheme.configuringGrammar(in: "patch: {}\n", installed: false)
let enabled = try PinyinScheme.configuringGrammar(in: disabled, installed: true)
precondition(disabled.contains("grammar/language: null") && enabled == "patch: {}\n")
rejects { _ = try IcePinyin.prepare(archive: file("schema.zip"), at: file("invalid-ice")) }
try Data(custom.utf8).write(to: file("rime/default.custom.yaml"))
for ext in ["schema", "dict"] {
  try Data("ice".utf8).write(to: file("rime/momonga_ice." + ext + ".yaml"))
}
var select = WanxiangInstall(root: root, stage: file(UUID().uuidString))
select.selection = .ice
var switchUndo = WanxiangInstall.Rollback()
_ = try select.commit(&switchUndo)
precondition(read("rime/default.custom.yaml") == changed && switchUndo.backups.count == 1)
try switchUndo.restore()
precondition(read("rime/default.custom.yaml") == custom)
try FileManager.default.removeItem(at: file("rime/default.custom.yaml"))
try FileManager.default.createSymbolicLink(at: file("rime/default.custom.yaml"), withDestinationURL: file("backup/app/settings.json"))
rejects { _ = try select.commit(&switchUndo) }
precondition(read("backup/app/settings.json") == "{}")
print("Pinyin selection, model opt-in, patch preservation and rollback passed")

let archive = file("release.tar.gz")
let transactionID = UUID().uuidString
precondition(TrustedUpdate.launchesInBackground(["Momonga", "--momonga-update", transactionID]))
precondition(TrustedUpdate.launchesInBackground(["Momonga", "--background", "--momonga-update", transactionID]))
precondition(TrustedUpdate.launchesInBackground(["Momonga", "--background"]))
precondition(!TrustedUpdate.launchesInBackground(["Momonga", "--tab", "general"]))
precondition(!TrustedUpdate.launchesInBackground(["Momonga", "--momonga-update", "invalid"]))
precondition(!TrustedUpdate.launchesInBackground(["Momonga", "--momonga-update"]))
let digest = try UpdateArchive.sha256(archive)
let key = Curve25519.Signing.PrivateKey()
let manifest = ReleaseVerifier.manifest(version: "1.3.0", digest: digest)
let signature = try key.signature(for: manifest)
let arch = ReleaseVerifier.Architecture.current
let otherArch: ReleaseVerifier.Architecture = arch == .arm64 ? .x86_64 : .arm64
let name = "Momonga-v1.3.0-macOS-\(arch.rawValue).tar.gz"
let otherName = ReleaseVerifier.archiveName(version: "1.3.0", architecture: otherArch)
let legacyName = "Momonga-v1.3.0-macOS-\(arch.rawValue).zip"
precondition(!key.publicKey.isValidSignature(signature, for: ReleaseVerifier.manifest(version: "1.3.0", digest: digest, architecture: otherArch)))
precondition(manifest == Data("\(name)\n\(digest)\n".utf8))
precondition(!key.publicKey.isValidSignature(signature, for: Data("\(legacyName)\n\(digest)\n".utf8)))
precondition(!key.publicKey.isValidSignature(signature, for: ReleaseVerifier.manifest(version: "1.2.0", digest: digest)))

let apiURL = URL(string: "https://api.github.com/repos/example/test/releases/latest")!
let baseURL = "https://github.com/example/test/releases/download/v1.3.0/"
func releaseInfo(_ names: [String], prefix: String = baseURL) throws -> CoreReleaseInfo {
  let assets: [[String: Any]] = names.map { name in
    ["name": name, "browser_download_url": prefix + name,
     "size": name.hasSuffix(".sig") ? signature.count : 1234, "digest": digest]
  }
  let data = try JSONSerialization.data(withJSONObject: ["tag_name": "v1.3.0", "assets": assets])
  return try WanxiangUpdateManager.parseGitHubRelease(data, apiURL: apiURL)
}
let release = try releaseInfo([otherName, otherName + ".sig", legacyName, name + ".sig", name])
precondition(release.downloadURL?.absoluteString == baseURL + name && release.assetSizeBytes == 1234)
precondition(release.signatureURL?.absoluteString == baseURL + name + ".sig" && release.signatureSize == 64)
let legacy = try releaseInfo([legacyName, legacyName + ".sig"])
precondition(legacy.downloadURL == nil && legacy.signatureURL == nil)
let wrongCPU = try releaseInfo([otherName, otherName + ".sig"])
precondition(wrongCPU.downloadURL == nil && wrongCPU.signatureURL == nil)
let otherRepo = try releaseInfo([name, name + ".sig"], prefix: "https://github.com/example/other/releases/download/v1.3.0/")
precondition(otherRepo.downloadURL == nil && otherRepo.signatureURL == nil)

let unpacked = file("unpacked")
func unpack(_ input: URL, _ sig: Data) throws {
  try TrustedUpdate.extractUpdate(input, to: unpacked, release: release, signature: sig, key: key.publicKey)
}
rejects { try unpack(archive, Data(repeating: 0, count: 64)) }
rejects { try unpack(file("incomplete.tar.gz"), signature) }
precondition(!FileManager.default.fileExists(atPath: unpacked.path))
try unpack(archive, signature)
for path in ["小飞鼠.app/Contents/MacOS/Momonga", "Momonga.app/Contents/MacOS/MomongaIME"] {
  precondition(read("unpacked/" + path) == "fixture")
  precondition(FileManager.default.isExecutableFile(atPath: unpacked.appendingPathComponent(path).path))
}
rejects { try ReleaseVerifier.extractRelease(file("incomplete.tar.gz"), to: file("incomplete")) }
try TrustedUpdate.Swap.script.write(to: file("swap.sh"), atomically: true, encoding: .utf8)
print("Backups, dictionaries, GitHub assets, signed tarball extraction and rollback tests passed")
SWIFT
swiftc -larchive Momonga/Sources/{ReleaseVerifier,TrustedUpdate,UpdateArchive,IcePinyin,PinyinScheme,WanxiangInstall,WanxiangUpdateManager,RimeDeployment}.swift "$TMP/main.swift" -o "$TMP/check"
"$TMP/check" "$TMP"

# Replace LaunchServices with a shell function. The synthetic apps contain
# only a status probe. No GUI or system input method process is involved.
for kind in success failure; do
  stage="$TMP/$kind"
  mkdir -p "$stage/app" "$stage/ime" "$stage/a/next.app" "$stage/i/next.app/Contents/MacOS"
  touch "$stage/app/old" "$stage/ime/old"
  probe="$stage/i/next.app/Contents/MacOS/MomongaIME"
  printf '#!/bin/sh\nexit 0\n' > "$probe"
  if [[ "$kind" = failure ]]; then printf '#!/bin/sh\nexit 1\n' > "$probe"; fi
  chmod +x "$probe"
  if /bin/sh -c 'open() {
      if [ "$1" != -g ]; then echo "Unexpected foreground launch" >&2; exit 2; fi
      if [ "$2" = "$app" ]; then
        if [ "$3" != --args ] || [ "$4" != --background ]; then exit 2; fi
        if [ "$#" = 6 ] && [ "$5" = --momonga-update ] && [ "$6" = "$id" ]; then
          echo "$$" > "$a/ready"
        elif [ "$#" != 4 ]; then exit 2; fi
        echo "$#" > "$app/relaunch"
      fi
    }
    . "$8"' fixture "$stage/app" "$stage/ime" "$stage/a" "$stage/i" sample 99999999 0 "$TMP/swap.sh"; then
    [[ "$kind" = success && "$(cat "$stage/app/relaunch")" = 6 && ! -e "$stage/app/old" && ! -e "$stage/ime/old" && ! -d "$stage/a" && ! -d "$stage/i" ]]
  else
    [[ "$kind" = failure && "$(cat "$stage/app/relaunch")" = 4 && -e "$stage/app/old" && -e "$stage/ime/old" && "$(cat "$stage/a/state")" = rolled-back ]]
  fi
done
echo "Joint installer success and rollback tests passed"
