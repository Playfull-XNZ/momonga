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
printf 'schema:\nkey_binder:\n  bindings:\n    - {when: always, accept: Shift+space, select: .next}\n' > "$TMP/schema/wanxiang.schema.yaml"
printf 'template' > "$TMP/schema/custom_phrase.dict.yaml"
printf 'ignored' > "$TMP/schema/README.md"
for name in abbrev cuoyin diming duoyin en jichu mingren mixed t9_abbrev yiren zi; do
  printf 'nightly' > "$TMP/nightly/$name.dict.yaml"
  printf 'base' > "$TMP/schema/dicts/$name.dict.yaml"
done
# The backup as the app packs it (ProfileBackup): a file's extended attributes, which macOS can add
# to any new file (com.apple.provenance), go to __MACOSX, which restoring skips. One is always there.
# 万象's archives come without any.
xattr -w app.momonga.test 1 "$TMP/backup/app/settings.json"
ditto -c -k --sequesterRsrc "$TMP/backup" "$TMP/backup.zip"
for dir in schema nightly; do
  ditto -c -k --norsrc --noextattr "$TMP/$dir" "$TMP/$dir.zip"
done
mkdir -p "$TMP/小飞鼠.app/Contents/MacOS" "$TMP/Momonga.app/Contents/MacOS"
for executable in 小飞鼠.app/Contents/MacOS/Momonga Momonga.app/Contents/MacOS/MomongaIME; do
  printf 'fixture' > "$TMP/$executable"
  chmod 755 "$TMP/$executable"
done
make_release_fixture() {
  local output="$1" root="$2"
  shift 2
  COPYFILE_DISABLE=1 /usr/bin/tar -czf "$TMP/$output.tar.gz" --format=ustar -C "$root" "$@"
}
mkdir -p "$TMP/小飞鼠.app/Contents/Resources" "$TMP/linked" "$TMP/plain"
(cd "$TMP" && /usr/bin/zip -q -X -r 小飞鼠.app/Contents/Resources/MomongaIME.zip Momonga.app)
ln -s "$TMP/小飞鼠.app" "$TMP/linked/小飞鼠.app"
printf 'file' > "$TMP/plain/小飞鼠.app"
make_release_fixture release "$TMP" 小飞鼠.app
make_release_fixture two-apps "$TMP" 小飞鼠.app Momonga.app
make_release_fixture stray "$TMP" 小飞鼠.app backup.zip
make_release_fixture ime-only "$TMP" Momonga.app
make_release_fixture linked "$TMP/linked" 小飞鼠.app
make_release_fixture plain "$TMP/plain" 小飞鼠.app
make_release_fixture empty "$TMP" -T /dev/null
printf 'invalid' > "$TMP/corrupt.tar.gz"

# Restrictive-mode fixtures (0700 dirs/executables, 0600 files, plus an external symlink)
# to verify ReleaseVerifier.extractRelease and extractIME normalize bundle modes without following symlinks.
printf 'secret' > "$TMP/outside-secret.txt"
chmod 600 "$TMP/outside-secret.txt"
mkdir -p "$TMP/restrictive/"{小飞鼠,Momonga}.app/Contents/{MacOS,Resources}
printf 'app-bin' > "$TMP/restrictive/小飞鼠.app/Contents/MacOS/Momonga"
printf 'ime-bin' > "$TMP/restrictive/Momonga.app/Contents/MacOS/MomongaIME"
printf 'plist' > "$TMP/restrictive/小飞鼠.app/Contents/Info.plist"
printf 'plist' > "$TMP/restrictive/Momonga.app/Contents/Info.plist"
ln -s "$TMP/outside-secret.txt" "$TMP/restrictive/Momonga.app/Contents/Resources/link.txt"
ln -s "$TMP/outside-secret.txt" "$TMP/restrictive/小飞鼠.app/Contents/Resources/link.txt"
chmod 700 "$TMP/restrictive/小飞鼠.app/Contents/MacOS/Momonga" "$TMP/restrictive/Momonga.app/Contents/MacOS/MomongaIME"
chmod 600 "$TMP/restrictive/小飞鼠.app/Contents/Info.plist" "$TMP/restrictive/Momonga.app/Contents/Info.plist"
chmod 700 "$TMP/restrictive/"{小飞鼠,Momonga}.app{,/Contents,/Contents/MacOS,/Contents/Resources}
(cd "$TMP/restrictive" && /usr/bin/zip -q -X -y -r 小飞鼠.app/Contents/Resources/MomongaIME.zip Momonga.app)
chmod 600 "$TMP/restrictive/小飞鼠.app/Contents/Resources/MomongaIME.zip"
make_release_fixture restrictive-release "$TMP/restrictive" 小飞鼠.app
# 长句增强's Neural Engine form in small, packed by the script that packs the real one, and the same
# with a stray file and with one missing. The real archive is checked too when the test assets
# have it.
ane="$TMP/ane"
mkdir -p "$ane/gpt2_ane.mlmodelc/analytics" "$ane/gpt2_ane.mlmodelc/weights"
printf 'analytics' > "$ane/gpt2_ane.mlmodelc/analytics/coremldata.bin"
printf 'coremldata' > "$ane/gpt2_ane.mlmodelc/coremldata.bin"
printf 'program' > "$ane/gpt2_ane.mlmodelc/model.mil"
head -c 300000 /dev/zero | tr '\0' w > "$ane/gpt2_ane.mlmodelc/weights/weight.bin"
printf 'tables' > "$ane/gpt2_ane_aux.bin"
cp -R "$ane" "$TMP/ane-extra"
printf 'stray' > "$TMP/ane-extra/gpt2_ane.mlmodelc/extra.bin"
cp -R "$ane" "$TMP/ane-missing"
rm "$TMP/ane-missing/gpt2_ane.mlmodelc/model.mil"
for name in ane ane-extra ane-missing; do
  /usr/bin/python3 -I scripts/pack-language-model.py "$TMP/$name" "$TMP/$name.zip" > /dev/null
done
neural_engine="${MOMONGA_TEST_ASSETS:-$HOME/Library/Caches/app.momonga.tests/pinyin}/gpt2-ane-v1.zip"
[[ -f "$neural_engine" ]] || neural_engine=""
cat > "$TMP/main.swift" <<'SWIFT'
import CryptoKit
import Darwin
import Foundation

func L(_ zh: String, _ en: String) -> String { en }
struct AppSettings {
  let autoCheckUpdates = false
  let autoUpdateWanxiangDicts = false
}
struct SettingsStore {
  static let shared = Self()
  let appSupportDir = FileManager.default.temporaryDirectory
}
// Setup state is exercised in the core suite. Keep this archive fixture isolated
// from the system keyboard and the user's typing preferences.
struct PinyinPlan {
  let choice: PinyinScheme?
  let includeGrammar: Bool
}
enum InputMethodStartup {
  enum Failure: Error { case unavailable }
  @MainActor static func ensureRunning() async throws -> Int32 {
    preconditionFailure("Archive tests must not start the input method")
  }
}
struct RimeConfigManager {
  static let shared = Self()
  enum IMKInstallState { case ready }
  func imkInstallState() -> IMKInstallState {
    preconditionFailure("Archive tests must not inspect the system keyboard")
  }
  func isWanxiangInstalled() -> Bool { false }
  func installedSquirrel() -> URL? { nil }
  func integratePinyin(at root: URL, scheme: PinyinScheme) throws {
    // Like the real one, it also rewrites saved words with readings from the new dictionaries.
    let personal = root.appendingPathComponent("personal.dict.yaml")
    let saved = (try? String(contentsOf: personal, encoding: .utf8)) ?? ""
    try Data((saved.isEmpty ? "personal" : saved + "+").utf8).write(to: personal)
  }
  func deploy() async -> Bool { false }
  func inputMethodPID() -> Int32? { nil }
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
// V2-T5-4..6: a first install starts with emoji, 「·」 and Shift+space left to the app.
// An update keeps what the user chose since.
let firstPatch = read("rime/wanxiang.custom.yaml") ?? ""
for line in ["switches/@3/reset: 1", "'punctuator/half_shape/`': '·'", "key_binder/bindings/@0/when: never  # Momonga"] {
  precondition(firstPatch.contains("  " + line + "\n"))
}
try Data(firstPatch.replacingOccurrences(of: "reset: 1", with: "reset: 0").utf8).write(to: file("rime/wanxiang.custom.yaml"))
try Data("modified".utf8).write(to: file("rime/custom_phrase.dict.yaml"))
let undo = try install(nightly, .wanxiangDicts)
_ = try install(base, .wanxiangSchema)
precondition(read("rime/custom_phrase.dict.yaml") == "modified")
precondition(read("rime/wanxiang.custom.yaml") == firstPatch.replacingOccurrences(of: "reset: 1", with: "reset: 0"))
let table = "rime/dicts/jichu.dict.yaml"
precondition(read(table) == read("nightly/jichu.dict.yaml"))
// V2-T5-7: undoing an install also puts back the personal words it rewrote.
let personalBefore = read("rime/personal.dict.yaml")
let schemaUndo = try install(base, .wanxiangSchema)
precondition(personalBefore != nil && read("rime/personal.dict.yaml") == personalBefore! + "+")
try schemaUndo.restore()
precondition(read("rime/personal.dict.yaml") == personalBefore)
// Simulate compiled build/ artifact strictly newer than original backup mtime;
// WanxiangInstall.Rollback.restore() must bump restored YAML mtime above build/.
let buildDir = file("rime/build")
try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
let buildArtifact = buildDir.appendingPathComponent("default.yaml")
try Data("compiled\n".utf8).write(to: buildArtifact)
let buildTime = Date().addingTimeInterval(5)
try FileManager.default.setAttributes([.modificationDate: buildTime], ofItemAtPath: buildArtifact.path)
try undo.restore()
precondition(read(table) == read("schema/dicts/jichu.dict.yaml"))
let restoredMtime = try file(table).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
precondition(restoredMtime.timeIntervalSince1970.rounded(.down) > buildTime.timeIntervalSince1970.rounded(.down))
try FileManager.default.removeItem(at: buildDir)

let ice = PinyinScheme.ice
let wanxiang = PinyinScheme.wanxiang
precondition(ice.steps(installed: false, downloadGrammar: true) == [.icePinyin])
// V2-T5-8: a first install is the pinned base alone. Daily dictionaries are an update the user asks for.
precondition(wanxiang.steps(installed: false, downloadGrammar: false) == [.wanxiangSchema])
precondition(wanxiang.steps(installed: false, downloadGrammar: true) == [.wanxiangSchema, .wanxiangGrammar])
for scheme in PinyinScheme.allCases {
  precondition(scheme.steps(installed: true, downloadGrammar: true) == [.switchScheme])
}
let custom = "patch:\r\n  schema_list:\r\n    - schema: wanxiang  # keep\r\n  menu/page_size: 7\r\n"
let changed = try ice.selecting(in: custom)
let original = try wanxiang.selecting(in: changed)
precondition(changed.contains("- schema: momonga_ice") && original == custom)
// Non-ASCII / multi-byte comments + 4-space YAML must never crash or corrupt indices.
let multiByte = "patch:\n    schema_list:\n        - schema: wanxiang  # 万象拼音 ✨\n    menu/page_size: 7\n"
let switchedMultiByte = try ice.selecting(in: multiByte)
precondition(switchedMultiByte.contains("        - schema: momonga_ice  # 万象拼音 ✨"))
let backMultiByte = try wanxiang.selecting(in: switchedMultiByte)
precondition(backMultiByte == multiByte)
func checkSchemaRoundTrips() throws {
  for indent in ["  ", "    "] {
    for newline in ["\n", "\r\n"] {
      for schema in ["schema_list: [{schema: wanxiang}]", "schema_list:" + newline + indent + indent + "- schema: wanxiang"] {
        for suffix in ["", newline] {
          let text = ["patch:", indent + "menu/page_size: 7", indent + schema + "  # 万象",
                      indent + "key_binder:", indent + indent + "bindings: []",
                      indent + "translator/dictionary: wanxiang"].joined(separator: newline) + suffix
          let changed = try ice.selecting(in: text)
          let repeated = try ice.selecting(in: changed)
          let restored = try wanxiang.selecting(in: changed)
          precondition(changed.contains("momonga_ice") && repeated == changed && restored.utf8.elementsEqual(text.utf8))
        }
      }
    }
  }
}
try checkSchemaRoundTrips()
let fourSpaceEmptyList = "patch:\n    menu/page_size: 7\n"
let fourSpaceInserted = try ice.selecting(in: fourSpaceEmptyList)
precondition(fourSpaceInserted.contains("\n    schema_list: [{schema: momonga_ice}]"))
let fromEmpty = try ice.selecting(in: "")
let back = try wanxiang.selecting(in: fromEmpty)
precondition(back == "patch:\n  schema_list: [{schema: wanxiang}]  # Momonga\n")
rejects { _ = try ice.selecting(in: "patch:\n  schema_list:\n    - schema: wanxiang\n    - schema: stroke\n") }
rejects { _ = try ice.selecting(in: "patch: {schema_list: [{schema: custom}]}\n") }
rejects { _ = try ice.selecting(in: "patch:\n  'schema_list/@0': {schema: other}\n") }
let ownGrammar = "patch:\n  grammar/language: local\n"
let unchanged = try PinyinScheme.configuringGrammar(in: ownGrammar, installed: false)
precondition(unchanged == ownGrammar)
// Unrelated grammar/* tuning must still allow disabling an uninstalled grammar model (preserving 4-space indent).
let grammarTuning = "patch:\n    grammar/collocation_max_length: 5\n"
let disabledWithTuning = try PinyinScheme.configuringGrammar(in: grammarTuning, installed: false)
precondition(disabledWithTuning.contains("    grammar/language: null"))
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
// Verify TrustedUpdate.Swap stages IME outside ~/Library/Input Methods/.
let fakeHome = file("fake-home")
let fakeSwap = TrustedUpdate.Swap(
  app: URL(fileURLWithPath: "/Applications/小飞鼠.app"),
  ime: fakeHome.appendingPathComponent("Library/Input Methods/Momonga.app"),
  home: fakeHome
)
precondition(!fakeSwap.imeStage.path.contains("/Library/Input Methods/"))
precondition(fakeSwap.imeStage.path.hasPrefix(fakeHome.appendingPathComponent("Library/Application Support/Momonga/.update-").path))

// Build just the checked icon metadata. Neither fixture is an executable IME.
func iconFixture(_ name: String, zhong: Bool) throws -> URL {
  let root = file("icons/" + name)
  let contents = root.appendingPathComponent("Contents")
  let resources = contents.appendingPathComponent("Resources")
  try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
  let artwork = zhong ? "rime-zhong.pdf" : "rime-momonga.pdf"
  let info = IconVariants.info(IconVariants.modes(artwork))
  try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    .write(to: contents.appendingPathComponent("Info.plist"))
  for path in ["rime.pdf", artwork] {
    try Data(artwork.utf8).write(to: resources.appendingPathComponent(path))
  }
  return root
}
let standard = try iconFixture("default", zhong: false)
let alternate = try iconFixture("alternate", zhong: true)
for zhong in [false, true] {
  let current = try iconFixture("installed-\(zhong)", zhong: zhong)
  var extracts = 0
  let result = try TrustedUpdate.imeForUpdate(replacing: current, standard: standard) {
    extracts += 1
    return alternate
  }
  precondition(result == (zhong ? alternate : standard) && extracts == (zhong ? 1 : 0))
  rejects { _ = try TrustedUpdate.imeForUpdate(replacing: current, standard: alternate) { standard } }
  if zhong {
    rejects {
      _ = try TrustedUpdate.imeForUpdate(replacing: current, standard: standard) {
        throw CocoaError(.fileReadCorruptFile)
      }
    }
  }
  try Data("bad fallback".utf8).write(to: current.appendingPathComponent("Contents/Resources/rime.pdf"))
  rejects { _ = try TrustedUpdate.imeForUpdate(replacing: current, standard: standard) { alternate } }
}
print("Updates preserve both installed icons and reject missing, inconsistent or wrong artwork")

// Verify RimeDirectoryLock creates .momonga-rime.lock and supports reentrant calls without deadlock.
let lockRoot = file("lock-rime")
let lockOK = try RimeDirectoryLock.withLock(at: lockRoot) {
  try RimeDirectoryLock.withLock(at: lockRoot) {
    FileManager.default.fileExists(atPath: lockRoot.appendingPathComponent(RimeDirectoryLock.lockFilename).path)
  }
}
precondition(lockOK)
precondition(!TrustedUpdate.launchesInBackground(["Momonga", "--momonga-update", transactionID]))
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
func releaseInfo(_ names: [String], prefix: String = baseURL, edition: Edition = .current) throws -> CoreReleaseInfo {
  let assets: [[String: Any]] = names.map { name in
    ["name": name, "browser_download_url": prefix + name,
     "size": name.hasSuffix(".sig") ? signature.count : 1234, "digest": digest]
  }
  let data = try JSONSerialization.data(withJSONObject: ["tag_name": "v1.3.0", "assets": assets])
  return try AppUpdate.parseGitHubRelease(data, apiURL: apiURL, edition: edition)
}
let release = try releaseInfo([otherName, otherName + ".sig", name + ".sig", name])
precondition(release.downloadURL?.absoluteString == baseURL + name && release.assetSizeBytes == 1234)
precondition(release.signatureURL?.absoluteString == baseURL + name + ".sig" && release.signatureSize == 64)
let mismatched = try releaseInfo([name, otherName + ".sig"])
precondition(mismatched.downloadURL == release.downloadURL && mismatched.signatureURL == nil)
let legacy = try releaseInfo([legacyName, legacyName + ".sig"])
precondition(legacy.downloadURL == nil && legacy.signatureURL == nil)
let wrongCPU = try releaseInfo([otherName, otherName + ".sig"])
precondition(wrongCPU.downloadURL == nil && wrongCPU.signatureURL == nil)
let otherRepo = try releaseInfo([name, name + ".sig"], prefix: "https://github.com/example/other/releases/download/v1.3.0/")
precondition(otherRepo.downloadURL == nil && otherRepo.signatureURL == nil)

// Both builds of a release sit side by side. Each finds, verifies and installs only its own.
precondition(Edition.current == .standard)
let devName = "MomongaDev-v1.3.0-macOS-\(arch.rawValue).tar.gz"
precondition(ReleaseVerifier.archiveName(version: "1.3.0", edition: .developer) == devName)
precondition(ReleaseVerifier.manifest(version: "1.3.0", digest: digest, edition: .developer) == Data("\(devName)\n\(digest)\n".utf8))
let both = [devName, devName + ".sig", name, name + ".sig"]
let publicBuild = try releaseInfo(both)
precondition(publicBuild.downloadURL == release.downloadURL && publicBuild.signatureURL == release.signatureURL)
let devBuild = try releaseInfo(both, edition: .developer)
precondition(devBuild.downloadURL?.absoluteString == baseURL + devName)
precondition(devBuild.signatureURL?.absoluteString == baseURL + devName + ".sig")
// A release without a package for this build is not an update for it.
let publicOnly = try releaseInfo([name, name + ".sig"], edition: .developer)
precondition(publicOnly.downloadURL == nil && publicOnly.signatureURL == nil)
precondition(AppUpdate.isNewer(release, than: "v1.2.0") && AppUpdate.isNewer(devBuild, than: "v1.2.0"))
precondition(!AppUpdate.isNewer(release, than: "v1.3.0") && !AppUpdate.isNewer(publicOnly, than: "v1.2.0"))
let devSignature = try key.signature(for: ReleaseVerifier.manifest(version: "1.3.0", digest: digest, edition: .developer))
rejects { try TrustedUpdate.extractUpdate(archive, to: file("mixed"), release: release, signature: devSignature, key: key.publicKey) }
rejects {
  try TrustedUpdate.extractUpdate(archive, to: file("mixed"), release: devBuild, signature: signature,
                                  key: key.publicKey, edition: .developer)
}
try TrustedUpdate.extractUpdate(archive, to: file("developer"), release: devBuild, signature: devSignature,
                                key: key.publicKey, edition: .developer)
for (info, expected) in [([:], .standard), (["MomongaEdition": "standard"], .standard),
                         (["MomongaEdition": "developer"], .developer)] as [([String: Any], Edition)] {
  let found = try Edition.named(in: info)
  precondition(found == expected)
}
rejects { _ = try Edition.named(in: ["MomongaEdition": "beta"]) }
rejects { _ = try Edition.named(in: ["MomongaEdition": true]) }

// V2-DL-5..7: the release list on ModelScope. Only this build's files are taken, the addresses
// are Momonga's own, and anything unexpected makes the whole list unusable.
func feed(_ edit: (inout [String: Any]) -> Void = { _ in }, assets: [[String: Any]]? = nil) -> Data {
  var names: [String] = []
  for flavor in [Edition.standard, .developer] {
    for chip in ReleaseVerifier.Architecture.allCases {
      let archive = ReleaseVerifier.archiveName(version: "1.3.0", architecture: chip, edition: flavor)
      names += [archive, archive + ".sig"]
    }
  }
  var object: [String: Any] = ["version": "1.3.0", "build": 21, "tag": "v1.3.0", "assets": assets ?? names.map { name in
    ["name": name, "path": "app/v1.3.0/" + name, "size": name.hasSuffix(".sig") ? 64 : 1234,
     "sha256": String((name == "Momonga-v1.3.0-macOS-\(arch.rawValue).tar.gz" ? digest : "sha256:" + String(repeating: "a", count: 64)).dropFirst(7))]
  }]
  edit(&object)
  return try! JSONSerialization.data(withJSONObject: object)
}
let copy = try AppUpdate.parseMirrorFeed(feed())
precondition(copy.latestTag == "v1.3.0" && copy.digest == digest && copy.assetSizeBytes == 1234 && copy.signatureSize == 64)
precondition(copy.downloadURL?.absoluteString == "https://github.com/Playfull-XNZ/momonga/releases/download/v1.3.0/" + name)
precondition(copy.signatureURL?.absoluteString == "https://github.com/Playfull-XNZ/momonga/releases/download/v1.3.0/" + name + ".sig")
let devCopy = try AppUpdate.parseMirrorFeed(feed(), edition: .developer)
precondition(devCopy.downloadURL?.lastPathComponent == devName && devCopy.digest != digest)
// Downloads ask ModelScope's copy first, GitHub second.
precondition(AppUpdate.sources(copy.downloadURL!, tag: copy.latestTag).map(\.absoluteString) == [
  "https://www.modelscope.cn/models/Playfull/momonga-downloads/resolve/master/app/v1.3.0/" + name, copy.downloadURL!.absoluteString])
// The copy's list says the same as GitHub's would, apart from GitHub's own dates.
let fromGitHub = try AppUpdate.parseGitHubRelease(JSONSerialization.data(withJSONObject: ["tag_name": "v1.3.0", "assets": [name, name + ".sig"].map {
  ["name": $0, "browser_download_url": "https://github.com/Playfull-XNZ/momonga/releases/download/v1.3.0/" + $0,
   "size": $0.hasSuffix(".sig") ? 64 : 1234, "digest": $0.hasSuffix(".sig") ? copy.signatureDigest! : digest]
}]), apiURL: AppUpdate.apiURL)
precondition(fromGitHub.downloadURL == copy.downloadURL && fromGitHub.signatureURL == copy.signatureURL && fromGitHub.digest == copy.digest
  && fromGitHub.signatureDigest == copy.signatureDigest && fromGitHub.assetSizeBytes == copy.assetSizeBytes)
// A list without this build's files is no update for it.
let onlyOther = try AppUpdate.parseMirrorFeed(feed(assets: [["name": otherName, "path": "app/v1.3.0/" + otherName, "size": 1, "sha256": String(repeating: "b", count: 64)]]))
precondition(onlyOther.downloadURL == nil && !AppUpdate.isNewer(onlyOther, than: "v1.2.0"))
let entry = { (change: [String: Any]) -> [[String: Any]] in
  var asset: [String: Any] = ["name": name, "path": "app/v1.3.0/" + name, "size": 1234, "sha256": String(digest.dropFirst(7))]
  asset.merge(change) { $1 }
  return [asset]
}
let hostile: [Data] = [
  Data("not json".utf8), Data("[]".utf8), Data(repeating: 0x20, count: AppUpdate.feedLimit + 1),
  feed { $0["tag"] = "v1.3.1" }, feed { $0["version"] = "1.3.0/../x"; $0["tag"] = "v1.3.0/../x" },
  feed { $0["assets"] = "none" }, feed { $0.removeValue(forKey: "tag") },
  feed(assets: Array(repeating: entry([:])[0], count: 2)),
  feed(assets: entry(["path": "app/v1.3.0/../../files/" + name])), feed(assets: entry(["path": "/app/v1.3.0/" + name])),
  feed(assets: entry(["path": "https://evil.example/" + name])), feed(assets: entry(["path": "app/v1.2.0/" + name])),
  feed(assets: entry(["name": "../" + name, "path": "app/v1.3.0/../" + name])), feed(assets: entry(["name": "evil.sh", "path": "app/v1.3.0/evil.sh"])),
  feed(assets: entry(["size": 0])), feed(assets: entry(["size": -5])), feed(assets: entry(["size": "1234"])), feed(assets: entry(["size": 1 << 40])),
  feed(assets: entry(["sha256": String(repeating: "A", count: 64)])), feed(assets: entry(["sha256": String(repeating: "a", count: 63)])),
  feed(assets: entry(["sha256": digest])), feed(assets: Array(repeating: entry([:])[0], count: 17)),
]
// FI-4: the disk image for people is published beside the archives but never listed here: a list
// that names it is refused whole, by every version that reads this list.
let dmg = ReleaseVerifier.archiveName(version: "1.3.0", architecture: arch, edition: .standard).replacingOccurrences(of: ".tar.gz", with: ".dmg")
let withImage = feed { object in
  var assets = object["assets"] as! [[String: Any]]
  assets.append(["name": dmg, "path": "app/v1.3.0/" + dmg, "size": 41_000_000, "sha256": String(repeating: "c", count: 64)])
  object["assets"] = assets
}
rejects { _ = try AppUpdate.parseMirrorFeed(withImage) }
// On GitHub the image sits beside the archive and changes nothing.
let gitHubWithImage = try AppUpdate.parseGitHubRelease(JSONSerialization.data(withJSONObject: ["tag_name": "v1.3.0", "assets": [dmg, name, name + ".sig"].map {
  ["name": $0, "browser_download_url": "https://github.com/Playfull-XNZ/momonga/releases/download/v1.3.0/" + $0,
   "size": $0.hasSuffix(".sig") ? 64 : 1234, "digest": $0.hasSuffix(".sig") ? copy.signatureDigest! : digest]
}]), apiURL: AppUpdate.apiURL)
precondition(gitHubWithImage.downloadURL == fromGitHub.downloadURL && gitHubWithImage.digest == fromGitHub.digest)
for (index, data) in hostile.enumerated() {
  do { _ = try AppUpdate.parseMirrorFeed(data); fatalError("Hostile release list \(index) accepted") } catch {}
}
// Which list wins. GitHub is asked only when ModelScope has nothing newer.
let older = try AppUpdate.parseMirrorFeed(feed { $0["version"] = "1.2.0"; $0["tag"] = "v1.2.0"; $0["assets"] = [] })
let unreachable = URLError(.cannotConnectToHost)
nonisolated(unsafe) var askedGitHub = 0
func pick(_ mirror: CoreReleaseInfo?, _ github: CoreReleaseInfo?, local: String = "v1.2.0") async throws -> CoreReleaseInfo {
  try await AppUpdate.latest(local: local, mirror: {
    guard let mirror else { throw unreachable }
    return mirror
  }, github: {
    askedGitHub += 1
    guard let github else { throw unreachable }
    return github
  })
}
var picked = try await pick(copy, fromGitHub)
precondition(picked == copy && askedGitHub == 0)
picked = try await pick(nil, fromGitHub)
precondition(picked == fromGitHub && askedGitHub == 1)
// ModelScope's copy is late: GitHub's newer release is found. GitHub unreachable: up to date.
picked = try await pick(older, fromGitHub)
precondition(picked == fromGitHub && askedGitHub == 2)
let upToDate = try await pick(older, nil)
precondition(upToDate == older && !AppUpdate.isNewer(upToDate, than: "v1.2.0") && askedGitHub == 3)
picked = try await pick(copy, fromGitHub, local: "v1.3.0")
precondition(picked == copy && askedGitHub == 4)
picked = try await pick(onlyOther, fromGitHub)
precondition(picked == fromGitHub)
// GitHub trickles: ModelScope's answer comes once GitHub's few seconds are up.
let started = Date()
picked = try await AppUpdate.latest(local: "v1.2.0", githubWithin: 0.3, mirror: { older }, github: {
  try await Task.sleep(for: .seconds(20))
  return fromGitHub
})
precondition(picked == older && Date().timeIntervalSince(started) < 3)
do { _ = try await pick(nil, nil); fatalError("Two unreachable lists gave an answer") } catch let error as URLError {
  precondition(error.code == .cannotConnectToHost)
}
// The trust chain doesn't change with the list: the signature covers the name and digest, so a
// list with other bytes, or another build's signature, is refused whichever source gave it.
var forged = copy
forged.digest = "sha256:" + String(repeating: "a", count: 64)
rejects { try TrustedUpdate.extractUpdate(archive, to: file("forged"), release: forged, signature: signature, key: key.publicKey) }
rejects { try TrustedUpdate.extractUpdate(archive, to: file("forged"), release: copy, signature: devSignature, key: key.publicKey) }
try TrustedUpdate.extractUpdate(archive, to: file("from-copy"), release: copy, signature: signature, key: key.publicKey)

// V2-DL-8: downloads reach GitHub's releases and ModelScope, and nothing else.
for allowed in ["https://github.com/a/b", "https://release-assets.githubusercontent.com/x", "https://objects.githubusercontent.com/x",
                "https://www.modelscope.cn/models/x", "https://cdn-lfs-cn-1.modelscope.cn/prod/x", "https://CDN-LFS-CN-BEIJING-2.modelscope.cn/x"] {
  precondition(Mirror.trusted(URL(string: allowed)), allowed)
}
for refused in ["http://www.modelscope.cn/x", "http://github.com/x", "https://modelscope.cn/x", "https://evil.modelscope.cn/x",
                "https://cdn-lfs-cn-.modelscope.cn/x", "https://cdn-lfs-cn-1.b.modelscope.cn/x", "https://x.cdn-lfs-cn-1.modelscope.cn/x",
                "https://cdn-lfs-cn-1.modelscope.cn.evil.example/x", "https://www.modelscope.cn.evil.example/x",
                "https://www.modelscope.cn:8443/x", "https://user@www.modelscope.cn/x", "https://cdn-lfs-us-1.modelscope.cn/x",
                "https://api.github.com/x", "https://github.com.evil.example/x", "ftp://github.com/x"] {
  precondition(!Mirror.trusted(URL(string: refused)), refused)
}
precondition(!Mirror.trusted(nil))
precondition(Mirror.isSource(URL(string: "https://www.modelscope.cn/models/Playfull/momonga-downloads/resolve/master/app/v1.3.0/" + name)!))
precondition(Mirror.isSource(URL(string: "https://github.com/amzxyz/rime-wanxiang/releases/download/dict-nightly/base-dicts.zip")!))
for refused in ["https://www.modelscope.cn/models/someone/else/resolve/master/x.zip", "https://github.com/a/b/archive/main.zip",
                "https://www.modelscope.cn/models/Playfull/momonga-downloads/resolve/master/../../other/x"] {
  precondition(!Mirror.isSource(URL(string: refused)!), refused)
}
// V2-DL-9: pinned files come from ModelScope first, under their digest; anything else only from GitHub.
let files = "https://www.modelscope.cn/models/Playfull/momonga-downloads/resolve/master/files/"
for (pinned, folder) in [(WanxiangInstall.baseURL, "505f97a4cf66fc53"), (LanguageModel.ggufURL, "b72e0c8728e05454"),
                         (IcePinyin.url, "675d23b070be00e1")] {
  let entry = Mirror.pinned.first { $0.url == pinned }!
  precondition(Mirror.sources(for: pinned, digest: entry.digest) == [URL(string: files + folder + "/" + pinned.lastPathComponent)!, pinned])
  precondition(Mirror.sources(for: pinned, digest: nil) == [pinned])
}
let nightlyURL = URL(string: "https://github.com/amzxyz/rime-wanxiang/releases/download/dict-nightly/base-dicts.zip")!
precondition(Mirror.sources(for: nightlyURL, digest: "sha256:" + String(repeating: "c", count: 64)) == [nightlyURL])
// A newer asset with a pinned file's digest is that file: it comes from ModelScope too.
precondition(Mirror.sources(for: nightlyURL, digest: WanxiangInstall.schemaDigest) == [URL(string: files + "505f97a4cf66fc53/rime-wanxiang-base.zip")!, nightlyURL])
// V2-DL-11: 长句增强 installs from its pinned entries, without a date from GitHub: either form of
// its language model, and nothing else (2.0's grammar least of all).
var modelBatch = WanxiangInstall(root: root, stage: file(UUID().uuidString))
let pinnedModel = file("pinned.gguf")
try Data("gguf".utf8).write(to: pinnedModel)
try modelBatch.prepare(.wanxiangGrammar, download: pinnedModel, asset: RemoteAssetInfo(versionLabel: "v1", updatedAt: nil,
  downloadURL: LanguageModel.ggufURL, sizeBytes: LanguageModel.gguf.size, releasePageURL: nil, digest: LanguageModel.gguf.digest))
precondition(modelBatch.modelForm == .cpu && modelBatch.files == [LanguageModel.gguf.path: pinnedModel])
rejects {
  var grammar = WanxiangInstall(root: root, stage: file(UUID().uuidString))
  try grammar.prepare(.wanxiangGrammar, download: pinnedModel, asset: RemoteAssetInfo(versionLabel: "LTS", updatedAt: nil,
    downloadURL: URL(string: "https://github.com/amzxyz/rime-wanxiang-data/releases/download/LTS/" + WanxiangInstall.grammarName)!,
    sizeBytes: 383_924_268, releasePageURL: nil, digest: "sha256:8faf066988a00fdd" + String(repeating: "0", count: 48)))
}
// V2-N3-11: 长句增强's CPU form is pinned. ModelScope's copy is asked first and GitHub when that
// fails; what arrived stays, and the next try continues it.
let model = file("gpt2.gguf")
nonisolated(unsafe) var askedFor: [String] = []
nonisolated(unsafe) var partSizes: [Int64] = []
let failing: Download.Fetch = { url, destination, _, _, _ in
  askedFor.append(url.absoluteString)
  let part = destination.appendingPathExtension("part")
  partSizes.append(((try? FileManager.default.attributesOfItem(atPath: part.path))?[.size] as? Int64) ?? 0)
  if partSizes.count == 1 { try Data("half".utf8).write(to: part) }
  throw URLError(.cannotConnectToHost)
}
for _ in 0..<2 {
  do {
    try await WanxiangUpdateManager.keptFile(LanguageModel.ggufURL, at: model, size: LanguageModel.gguf.size,
                                             digest: LanguageModel.gguf.digest, fetch: failing)
    fatalError("A model no source delivered was installed")
  } catch let error as URLError {
    precondition(error.code == .cannotConnectToHost)
  }
}
let modelCopy = files + "b72e0c8728e05454/gpt2.gguf"
precondition(askedFor == [modelCopy, LanguageModel.ggufURL.absoluteString, modelCopy, LanguageModel.ggufURL.absoluteString], "\(askedFor)")
precondition(partSizes == [0, 4, 4, 4], "\(partSizes)")
// The same two sources: GitHub delivers when ModelScope fails (a small stand-in for the model).
let standIn = Data("model".utf8), standInFile = file("stand-in.gguf")
try standIn.write(to: standInFile)
let standInDigest = try UpdateArchive.sha256(standInFile)
try FileManager.default.removeItem(at: standInFile)
askedFor = []
let delivered = try await Download.file(from: Mirror.sources(for: LanguageModel.ggufURL, digest: LanguageModel.gguf.digest),
                                        to: standInFile, size: 5, digest: standInDigest) { url, destination, _, _, _ in
  askedFor.append(url.host ?? "")
  guard url.host == "github.com" else { throw URLError(.cannotConnectToHost) }
  try standIn.write(to: destination)
}
precondition(delivered == 1 && askedFor == ["www.modelscope.cn", "github.com"] && (try? Data(contentsOf: standInFile)) == standIn,
             "\(askedFor)")
// A whole file already there isn't fetched again.
try await WanxiangUpdateManager.keptFile(LanguageModel.ggufURL, at: standInFile, size: 5, digest: standInDigest) { _, _, _, _, _ in
  fatalError("A whole file was fetched again")
}
print("ModelScope release lists, hostile lists, the newer of two lists, download hosts and pinned sources passed")

// 长句增强's Neural Engine form comes in one zip, made by scripts/pack-language-model.py and unpacked
// by macOS's libarchive. Only the pinned files come out, each checked; a stray file, a missing one
// or other bytes stop the install, and the error names the file. Its address is a placeholder
// until it is uploaded: ModelScope's folder for its digest, with no other source.
precondition(LanguageModel.archiveURL.absoluteString == files + "adcb84230a1ce950/gpt2-ane-v1.zip")
precondition(Mirror.isSource(LanguageModel.archiveURL)
             && Mirror.sources(for: LanguageModel.archiveURL, digest: LanguageModel.archiveDigest) == [LanguageModel.archiveURL])
precondition(LanguageModel.downloadSize(.neuralEngine) == LanguageModel.archiveSize && LanguageModel.downloadSize(.cpu) == LanguageModel.gguf.size)
let neuralEngineNames = LanguageModel.neuralEngineFiles.map { String($0.path.dropFirst(LanguageModel.folder.count + 1)) }
let small = try neuralEngineNames.map { name in
  let url = file("ane/" + name)
  return LanguageModel.File(path: LanguageModel.folder + "/" + name, size: Int64(try Data(contentsOf: url).count),
                            digest: try UpdateArchive.sha256(url))
}
let smallUnpacked = try LanguageModel.unpack(file("ane.zip"), into: file("ane-unpacked"), expected: small)
precondition(smallUnpacked.count == small.count)
for (name, pinned) in zip(neuralEngineNames, small) {
  let unpackedBytes = try Data(contentsOf: smallUnpacked[pinned.path]!), packedBytes = try Data(contentsOf: file("ane/" + name))
  precondition(unpackedBytes == packedBytes, name)
}
func unpackFailure(_ archive: String, _ expected: [LanguageModel.File]) -> String {
  do {
    _ = try LanguageModel.unpack(file(archive), into: file(UUID().uuidString), expected: expected)
    fatalError("\(archive) was unpacked")
  } catch {
    return error.localizedDescription
  }
}
var unpackError = unpackFailure("ane-extra.zip", small)
precondition(unpackError == "The language model archive contains an unexpected file: gpt2_ane.mlmodelc/extra.bin. Try again later.", unpackError)
unpackError = unpackFailure("ane-missing.zip", small)
precondition(unpackError == "The language model archive is missing gpt2_ane.mlmodelc/model.mil. Try again later.", unpackError)
var otherBytes = small
otherBytes[small.count - 1] = LanguageModel.File(path: small[small.count - 1].path, size: small[small.count - 1].size,
                                                 digest: "sha256:" + String(repeating: "0", count: 64))
unpackError = unpackFailure("ane.zip", otherBytes)
precondition(unpackError == "The language model’s gpt2_ane_aux.bin isn’t what Momonga expects. Try again later.", unpackError)
// The real archive, from a loopback stand-in for its address that cuts the first answer halfway,
// fetched as 长句增强 fetches it, then installed with the 词库 on a new Mac with a Neural Engine.
if CommandLine.arguments.count > 2, !CommandLine.arguments[2].isEmpty {
  let server = Process(), output = Pipe(), input = Pipe()
  server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
  server.arguments = ["-I", "-u", "Tests/RangeServer.py", CommandLine.arguments[2]]
  server.standardOutput = output
  server.standardInput = input
  try server.run()
  defer { server.terminate() }
  guard let port = String(data: output.fileHandleForReading.availableData, encoding: .utf8)
    .flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { fatalError("Range server did not start") }
  let kept = file("GrammarDownloads/gpt2-ane-v1.zip")
  try FileManager.default.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
  try await WanxiangUpdateManager.keptFile(URL(string: "http://127.0.0.1:\(port)/file")!, at: kept, size: LanguageModel.archiveSize,
                                           digest: LanguageModel.archiveDigest,
                                           fetch: Download.stream { $0?.scheme == "http" && $0?.host == "127.0.0.1" })
  let modelRoot = file("rime-model")
  var newInstall = WanxiangInstall(root: modelRoot, stage: file(UUID().uuidString))
  try newInstall.prepare(.wanxiangSchema, download: base.downloadURL, asset: base)
  try newInstall.prepare(.wanxiangGrammar, download: kept, asset: RemoteAssetInfo(versionLabel: "v1", updatedAt: nil,
    downloadURL: LanguageModel.archiveURL, sizeBytes: LanguageModel.archiveSize, releasePageURL: nil, digest: LanguageModel.archiveDigest))
  precondition(newInstall.modelForm == .neuralEngine)
  var newUndo = WanxiangInstall.Rollback()
  _ = try newInstall.commit(&newUndo)
  precondition(LanguageModel.installed(at: modelRoot) == [.neuralEngine])
  for pinned in LanguageModel.neuralEngineFiles {
    try UpdateArchive.verify(modelRoot.appendingPathComponent(pinned.path), size: pinned.size, digest: pinned.digest)
  }
  let modelPatch = (try? String(contentsOf: modelRoot.appendingPathComponent("wanxiang.custom.yaml"), encoding: .utf8)) ?? ""
  precondition(modelPatch.contains("\n  lm_rerank/model: lm_rerank/gpt2.gguf  # Momonga\n")
               && modelPatch.contains("\n  grammar/language: null  # Momonga\n"), modelPatch)
  print("长句增强's Neural Engine archive downloaded from a loopback stand-in, continued after a cut, unpacked and installed")
} else {
  print("No gpt2-ane-v1.zip in the test assets: the real archive was not downloaded or installed")
}
print("长句增强's archive: only its pinned files, each checked, and errors that name the file passed")

let unpacked = file("unpacked")
func unpack(_ input: URL, _ sig: Data) throws {
  try TrustedUpdate.extractUpdate(input, to: unpacked, release: release, signature: sig, key: key.publicKey)
}
rejects { try unpack(archive, Data(repeating: 0, count: 64)) }
rejects { try unpack(file("restrictive-release.tar.gz"), signature) }
precondition(!FileManager.default.fileExists(atPath: unpacked.path))
try unpack(archive, signature)
let roots = try FileManager.default.contentsOfDirectory(atPath: unpacked.path)
precondition(roots == ["小飞鼠.app"])
let executable = "unpacked/小飞鼠.app/Contents/MacOS/Momonga"
precondition(read(executable) == "fixture" && FileManager.default.isExecutableFile(atPath: file(executable).path))
let embedded = "小飞鼠.app/Contents/Resources/MomongaIME.zip"
precondition(FileManager.default.contentsEqual(atPath: file(embedded).path, andPath: unpacked.appendingPathComponent(embedded).path))

// A correctly signed archive must still expand to one actual app directory.
for fixture in ["two-apps", "stray", "ime-only", "linked", "plain", "empty", "corrupt"] {
  let input = file(fixture + ".tar.gz")
  let hash = try UpdateArchive.sha256(input)
  var info = release
  info.digest = hash
  let sig = try key.signature(for: ReleaseVerifier.manifest(version: "1.3.0", digest: hash))
  rejects {
    try TrustedUpdate.extractUpdate(input, to: file("rejected-" + fixture), release: info, signature: sig, key: key.publicKey)
  }
}

// Verify ReleaseVerifier.extractRelease and extractIME normalize 0700/0600 entries to 0755/0644
// without following symlinks outside the bundle.
func posixMode(_ url: URL) -> UInt16 {
  let attrs = try! FileManager.default.attributesOfItem(atPath: url.path)
  return (attrs[.posixPermissions] as! NSNumber).uint16Value & 0o777
}
let previousUmask = umask(0o077)
do {
  defer { _ = umask(previousUmask) }
  let normRelease = file("norm-release")
  try ReleaseVerifier.extractRelease(file("restrictive-release.tar.gz"), to: normRelease)
  precondition(posixMode(normRelease.appendingPathComponent("小飞鼠.app")) == 0o755)
  precondition(posixMode(normRelease.appendingPathComponent("小飞鼠.app/Contents/MacOS/Momonga")) == 0o755)
  precondition(posixMode(normRelease.appendingPathComponent("小飞鼠.app/Contents/Info.plist")) == 0o644)
  precondition(posixMode(normRelease.appendingPathComponent(embedded)) == 0o644)
  precondition(posixMode(file("outside-secret.txt")) == 0o600)

  // Confirm raw ditto preserves restrictive 0700/0600 modes, whereas extractIME normalizes them before verify().
  let rawIME = file("raw-ime")
  try FileManager.default.createDirectory(at: rawIME, withIntermediateDirectories: true)
  try ReleaseVerifier.run("/usr/bin/ditto", ["-xk", normRelease.appendingPathComponent(embedded).path, rawIME.path])
  precondition(posixMode(rawIME.appendingPathComponent("Momonga.app")) == 0o700)
  precondition(posixMode(rawIME.appendingPathComponent("Momonga.app/Contents/MacOS/MomongaIME")) == 0o700)
  precondition(posixMode(rawIME.appendingPathComponent("Momonga.app/Contents/Info.plist")) == 0o600)

  let normIME = file("norm-ime")
  try FileManager.default.createDirectory(at: normIME, withIntermediateDirectories: true)
  let dummyIdentity = ReleaseVerifier.Identity(team: "TEST", version: "1.3.0", build: 1, development: true, architecture: .current)
  rejects { _ = try ReleaseVerifier.extractIME(from: normRelease.appendingPathComponent("小飞鼠.app"), identity: dummyIdentity, to: normIME, assess: false) }
  precondition(posixMode(normIME.appendingPathComponent("Momonga.app")) == 0o755)
  precondition(posixMode(normIME.appendingPathComponent("Momonga.app/Contents/MacOS/MomongaIME")) == 0o755)
  precondition(posixMode(normIME.appendingPathComponent("Momonga.app/Contents/Info.plist")) == 0o644)
  precondition(posixMode(file("outside-secret.txt")) == 0o600)
}

// Verify normalizePermissions: false preserves stored 0700/0600 archive modes under umask(0o000)
// so release packaging detects defective bundle permissions rather than masking them.
let savedAuditMask = umask(0o000)
do {
  defer { _ = umask(savedAuditMask) }
  let unnormRelease = file("unnorm-release")
  try ReleaseVerifier.extractRelease(file("restrictive-release.tar.gz"), to: unnormRelease, normalizePermissions: false)
  precondition(posixMode(unnormRelease.appendingPathComponent("小飞鼠.app")) == 0o700)
  precondition(posixMode(unnormRelease.appendingPathComponent("小飞鼠.app/Contents/MacOS/Momonga")) == 0o700)
  precondition(posixMode(unnormRelease.appendingPathComponent("小飞鼠.app/Contents/Info.plist")) == 0o600)
  precondition(posixMode(unnormRelease.appendingPathComponent(embedded)) == 0o600)

  let unnormIME = file("unnorm-ime")
  try FileManager.default.createDirectory(at: unnormIME, withIntermediateDirectories: true)
  let dummyIdentity = ReleaseVerifier.Identity(team: "TEST", version: "1.3.0", build: 1, development: true, architecture: .current)
  rejects {
    _ = try ReleaseVerifier.extractIME(
      from: unnormRelease.appendingPathComponent("小飞鼠.app"),
      identity: dummyIdentity,
      to: unnormIME,
      assess: false,
      normalizePermissions: false
    )
  }
  precondition(posixMode(unnormIME.appendingPathComponent("Momonga.app")) == 0o700)
  precondition(posixMode(unnormIME.appendingPathComponent("Momonga.app/Contents/MacOS/MomongaIME")) == 0o700)
  precondition(posixMode(unnormIME.appendingPathComponent("Momonga.app/Contents/Info.plist")) == 0o600)
}

try TrustedUpdate.Swap.script.write(to: file("swap.sh"), atomically: true, encoding: .utf8)
print("Backups, dictionaries, GitHub assets, signed tarball extraction, mode normalization and rollback tests passed")
SWIFT
swiftc -larchive -D UPDATE_ICON_FIXTURES Tests/IMK/IconVariants.swift \
  Momonga/Sources/{ReleaseVerifier,TrustedUpdate,UpdateArchive,AppUpdateManager,Download,Mirror,PinnedFiles,IcePinyin,PinyinScheme,SchemeArchiveCache,PinyinPackageDownloads}.swift \
  Momonga/Sources/{WanxiangInstall,LanguageModel,PersonalDictionary,WanxiangUpdateManager,RimeDeployment,RimeDefaults,MomongaFilter,RimePatchText,FuzzyPinyin,PinyinLayout,IcePinyinLayouts,RimeSyncConfiguration}.swift \
  "$TMP/main.swift" -o "$TMP/check"
"$TMP/check" "$TMP" "$neural_engine"

# Replace LaunchServices (`open` and `lsregister`) with local stubs.
# No GUI or system input method process is involved.
FAKE_LSREGISTER="$TMP/fake-lsregister"
cat > "$FAKE_LSREGISTER" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$LSREG_LOG"
case "$1" in
  -u) echo "Forbidden lsregister -u invocation" >&2; exit 99 ;;
  -f) exit 0 ;;
  *) echo "Unexpected lsregister args: $*" >&2; exit 98 ;;
esac
SH
chmod +x "$FAKE_LSREGISTER"

for kind in success deploying failure; do
  stage="$TMP/$kind"
  mkdir -p "$stage/app" "$stage/ime" "$stage/a/next.app" "$stage/i/next.app/Contents/MacOS" "$stage/tmp"
  touch "$stage/app/old" "$stage/ime/old"
  printf '0\n' > "$stage/tmp/momonga_ime_launch.json"
  probe="$stage/i/next.app/Contents/MacOS/MomongaIME"
  if [[ "$kind" = success ]]; then
    printf '#!/bin/sh\nexit 0\n' > "$probe"
  elif [[ "$kind" = deploying ]]; then
    # Return exit code 2 (deploying) 3 times, then 0 (healthy).
    cat > "$probe" <<SH
#!/bin/sh
if [ "\$1" = "--health-check" ]; then
  c=0
  [ -f "$stage/deploy-count" ] && c=\$(cat "$stage/deploy-count")
  c=\$((c+1))
  echo "\$c" > "$stage/deploy-count"
  if [ "\$c" -le 3 ]; then exit 2; fi
fi
exit 0
SH
  else
    # Failure probe simulates a newly written crash-loop marker before failing health check.
    cat > "$probe" <<SH
#!/bin/sh
if [ "\$1" = "--health-check" ]; then
  printf '9999999999999\n' > "$stage/tmp/momonga_ime_launch.json"
  exit 1
fi
exit 0
SH
  fi
  chmod +x "$probe"
  lsreg_log="$stage/lsreg.log"
  : > "$lsreg_log"
  if TMPDIR="$stage/tmp/" LSREGISTER="$FAKE_LSREGISTER" LSREG_LOG="$lsreg_log" /bin/sh -c 'open() {
      if [ "$1" != -g ]; then echo "Unexpected foreground launch" >&2; exit 2; fi
      if [ "$2" = "$ime" ]; then
        if [ -e "${TMPDIR%/}/momonga_ime_launch.json" ]; then
          echo "momonga_ime_launch.json was not cleared before launching IME" >&2
          exit 3
        fi
      fi
      if [ "$2" = "$app" ]; then
        if [ "$3" != --args ] || [ "$4" != --background ]; then exit 2; fi
        if [ "$#" = 6 ] && [ "$5" = --momonga-update ] && [ "$6" = "$id" ]; then
          echo "$$" > "$a/ready"
        elif [ "$#" != 4 ]; then exit 2; fi
        echo "$#" > "$app/relaunch"
      fi
    }
    . "$8"' fixture "$stage/app" "$stage/ime" "$stage/a" "$stage/i" sample 99999999 0 "$TMP/swap.sh"; then
    [[ ( "$kind" = success || "$kind" = deploying ) && "$(cat "$stage/app/relaunch")" = 6 && ! -e "$stage/app/old" && ! -e "$stage/ime/old" && ! -d "$stage/a" && ! -d "$stage/i" ]]
    grep -Fx -- "-f $stage/ime" "$lsreg_log" >/dev/null
    ! grep -q -- "-u" "$lsreg_log"
    if [[ "$kind" = deploying ]]; then
      [[ "$(cat "$stage/deploy-count")" -ge 4 ]]
    fi
  else
    [[ "$kind" = failure && "$(cat "$stage/app/relaunch")" = 4 && -e "$stage/app/old" && -e "$stage/ime/old" && "$(cat "$stage/a/state")" = rolled-back ]]
    [[ "$(cat "$stage/a/failed-at")" = launching ]]
    [[ ! -e "$stage/tmp/momonga_ime_launch.json" ]]
    # Both forward swap and rollback must call lsregister -f (at least 2 invocations, never -u).
    [[ "$(grep -Fxc -- "-f $stage/ime" "$lsreg_log")" -ge 2 ]]
    ! grep -q -- "-u" "$lsreg_log"
  fi
done

# Run the production swap with synthetic PIDs, no real signals and no wall-clock
# delays. Fail each move or launch once, then retry with a fresh transaction.
# The restored app reads the last step before the rollback from failed-at.
failed_step() {
  case "$1" in
    ime-timeout) echo prepared ;;
    move-*) echo switching ;;
    *) echo launching ;;
  esac
}
check_swap_recovery() {
  local fault="$1" stage="$TMP/fault-$1" attempt status
  mkdir -p "$stage/app" "$stage/ime" "$stage/tmp"
  touch "$stage/app/old" "$stage/ime/old"
  for attempt in "$fault" retry; do
    mkdir -p "$stage/a/next.app" "$stage/i/next.app/Contents/MacOS"
    touch "$stage/a/next.app/new" "$stage/i/next.app/new"
    cat > "$stage/i/next.app/Contents/MacOS/MomongaIME" <<'SH'
#!/bin/sh
case "$FAULT/$1" in
  register/--register-input-source) exit 1 ;;
  late-health/--health-check) [ ! -s "$WORK/a/ready" ] || exit 1 ;;
esac
exit 0
SH
    chmod +x "$stage/i/next.app/Contents/MacOS/MomongaIME"
    status=0
    WORK="$stage" FAULT="$attempt" TMPDIR="$stage/tmp/" LSREGISTER="$FAKE_LSREGISTER" LSREG_LOG="$stage/log" /bin/sh -c '
      sleep() { :; }
      ps() { :; }
      kill() {
        [ "$1" = -0 ] || return 1
        case "$2" in
          101) [ "$FAULT" = parent ] ;;
          102) [ "$FAULT" = ime-timeout ] ;;
          103) [ "$FAULT" != stale ] ;;
          *) return 1 ;;
        esac
      }
      moves=0
      mv() {
        if [ "$1" != -f ]; then
          moves=$((moves + 1))
          [ "$FAULT" != "move-$moves" ] || return 1
        fi
        /bin/mv "$@"
      }
      open() {
        [ "$1" = -g ] || exit 88
        if [ "$2" = "$ime" ]; then
          [ "$FAULT" != ime-open ] || [ -e "$ime/old" ]
        elif [ "$#" = 6 ]; then
          [ "$FAULT" != studio-open ] || return 1
          if [ "$FAULT" != missing ]; then echo 103 > "$a/ready"; fi
        else
          [ -f "$app/old" ] && [ -f "$ime/old" ] && touch "$WORK/restarted"
        fi
      }
      . "$8"' fixture "$stage/app" "$stage/ime" "$stage/a" "$stage/i" sample 101 102 "$TMP/swap.sh" || status=$?
    if [[ "$attempt" = retry ]]; then
      [[ "$status" = 0 && -f "$stage/app/new" && -f "$stage/ime/new" && ! -e "$stage/a" && ! -e "$stage/i" ]]
    else
      [[ "$status" = 1 && -f "$stage/app/old" && -f "$stage/ime/old" ]]
      if [[ "$attempt" = parent ]]; then
        [[ ! -e "$stage/a" && ! -e "$stage/i" && ! -e "$stage/restarted" && ! -e "$stage/log" ]]
      else
        [[ "$(cat "$stage/a/state")" = rolled-back && -e "$stage/restarted" ]]
        [[ "$(cat "$stage/a/failed-at")" = "$(failed_step "$attempt")" ]]
        mv "$stage/a" "$stage/failed-app"
        mv "$stage/i" "$stage/failed-ime"
      fi
    fi
  done
}
for fault in parent ime-timeout move-{1..4} register ime-open studio-open missing stale late-health; do
  check_swap_recovery "$fault"
done
echo "Swap failures, rollback and clean retry passed"

# Compile shared mock IME binary for live-process stop_ime and rollback-wait tests.
cat > "$TMP/mock_ime.c" <<'C'
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static volatile sig_atomic_t got_term = 0;
static void on_term(int sig) { (void)sig; got_term = 1; }
int main(int argc, char **argv) {
  const char *pidfile = argc > 2 ? argv[2] : getenv("MOCK_IME_PIDFILE");
  const char *exitedfile = argc > 3 ? argv[3] : getenv("MOCK_IME_EXITED");
  if (argc > 1 && strcmp(argv[1], "--serve") == 0) {
    signal(SIGTERM, on_term);
    FILE *f = pidfile ? fopen(pidfile, "w") : NULL;
    if (f) { fprintf(f, "%d\n", getpid()); fclose(f); }
    for (int i = 0; i < 400 && !got_term; i++) usleep(50000);
    const char *delay_us = getenv("MOCK_IME_EXIT_DELAY_US");
    if (delay_us && atoi(delay_us) > 0) usleep((useconds_t)atoi(delay_us));
    FILE *e = exitedfile ? fopen(exitedfile, "w") : NULL;
    if (e) { fprintf(e, "exited\n"); fclose(e); }
    return 0;
  }
  if (argc > 1 && strcmp(argv[1], "--quit") == 0) {
    FILE *f = pidfile ? fopen(pidfile, "r") : NULL;
    int pid = 0;
    if (f) { fscanf(f, "%d", &pid); fclose(f); }
    if (pid > 1) kill(pid, SIGTERM);
    return 0;
  }
  if (argc > 1 && strcmp(argv[1], "--health-check") == 0) {
    return getenv("MOCK_IME_HEALTHY") ? 0 : 1;
  }
  return 0;
}
C
/usr/bin/cc -O2 "$TMP/mock_ime.c" -o "$TMP/mock_ime"

# Verify live-oldime swap terminates a real pre-existing IME process via stop_ime "$oldime"
# AND post-mv stop_ime 0 terminates a late-respawned pre-swap IME before launching the new bundle.
stage="$TMP/live-oldime"
mkdir -p "$stage/app" "$stage/ime/Contents/MacOS" "$stage/a/next.app" "$stage/i/next.app/Contents/MacOS" "$stage/tmp"
touch "$stage/app/old" "$stage/ime/old"
cp "$TMP/mock_ime" "$stage/ime/Contents/MacOS/MomongaIME"
cp "$TMP/mock_ime" "$stage/i/next.app/Contents/MacOS/MomongaIME"
chmod +x "$stage/ime/Contents/MacOS/MomongaIME" "$stage/i/next.app/Contents/MacOS/MomongaIME"
"$stage/ime/Contents/MacOS/MomongaIME" --serve "$stage/old.pid" "$stage/old.exited" >/dev/null 2>&1 &
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  [ -s "$stage/old.pid" ] && break
  sleep 0.05
done
old_ime_pid="$(cat "$stage/old.pid")"
kill -0 "$old_ime_pid" 2>/dev/null
lsreg_log="$stage/lsreg.log"
: > "$lsreg_log"
TMPDIR="$stage/tmp/" LSREGISTER="$FAKE_LSREGISTER" LSREG_LOG="$lsreg_log" \
  MOCK_IME_HEALTHY=1 STAGE_DIR="$stage" OLD_IME_PID="$old_ime_pid" \
  /bin/sh -c '
    mv() {
      if [ "$1" = "$ime" ] && [ "$2" = "$i/previous.app" ]; then
        if kill -0 "$OLD_IME_PID" 2>/dev/null || [ ! -f "$STAGE_DIR/old.exited" ]; then
          echo "stop_ime failed to terminate pre-existing oldime before mv" >&2
          exit 4
        fi
        # Simulate imklaunchagent respawning the pre-swap IME binary right before mv.
        "$ime/Contents/MacOS/MomongaIME" --serve "$STAGE_DIR/respawn.pid" "$STAGE_DIR/respawn.exited" >/dev/null 2>&1 &
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
          [ -s "$STAGE_DIR/respawn.pid" ] && break
          sleep 0.05
        done
      fi
      /bin/mv "$@"
    }
    open() {
      if [ "$1" != -g ]; then echo "Unexpected foreground launch" >&2; exit 2; fi
      if [ "$2" = "$ime" ]; then
        rpid="$(cat "$STAGE_DIR/respawn.pid" 2>/dev/null || true)"
        if [ -z "$rpid" ] || kill -0 "$rpid" 2>/dev/null || [ ! -f "$STAGE_DIR/respawn.exited" ]; then
          echo "post-mv stop_ime 0 failed to stop late-respawned pre-swap IME" >&2
          exit 5
        fi
      fi
      if [ "$2" = "$app" ]; then
        if [ "$3" != --args ] || [ "$4" != --background ]; then exit 2; fi
        if [ "$#" = 6 ] && [ "$5" = --momonga-update ] && [ "$6" = "$id" ]; then
          echo "$$" > "$a/ready"
        elif [ "$#" != 4 ]; then exit 2; fi
        echo "$#" > "$app/relaunch"
      fi
    }
    . "$8"' fixture "$stage/app" "$stage/ime" "$stage/a" "$stage/i" sample 99999999 "$old_ime_pid" "$TMP/swap.sh"
[[ "$(cat "$stage/app/relaunch")" = 6 && ! -e "$stage/app/old" && ! -e "$stage/ime/old" && ! -d "$stage/a" && ! -d "$stage/i" ]]
[[ -f "$stage/old.exited" && -f "$stage/respawn.exited" ]]
respawn_pid="$(cat "$stage/respawn.pid")"
! kill -0 "$old_ime_pid" 2>/dev/null
! kill -0 "$respawn_pid" 2>/dev/null

# Verify rollback() waits for a live MomongaIME binary to exit on --quit BEFORE swapping failed.app out,
# AND post-restore stop_ime 0 terminates any late-respawned failed IME before relaunching the restored bundle.
stage="$TMP/rollback-wait"
mkdir -p "$stage/app" "$stage/ime" "$stage/a/next.app" "$stage/i/next.app/Contents/MacOS" "$stage/tmp"
touch "$stage/app/old" "$stage/ime/old"
cp "$TMP/mock_ime" "$stage/i/next.app/Contents/MacOS/MomongaIME"
chmod +x "$stage/i/next.app/Contents/MacOS/MomongaIME"
lsreg_log="$stage/lsreg.log"
: > "$lsreg_log"
if TMPDIR="$stage/tmp/" LSREGISTER="$FAKE_LSREGISTER" LSREG_LOG="$lsreg_log" \
   MOCK_IME_PIDFILE="$stage/live.pid" MOCK_IME_EXITED="$stage/live.exited" MOCK_IME_EXIT_DELAY_US=400000 \
   STAGE_DIR="$stage" \
   /bin/sh -c '
     mv() {
       if [ "$1" = "$ime" ] && [ "$2" = "$i/failed.app" ]; then
         # Simulate imklaunchagent respawning the failing IME binary right before restore swaps it out.
         MOCK_IME_EXIT_DELAY_US=0 "$ime/Contents/MacOS/MomongaIME" --serve "$STAGE_DIR/late.pid" "$STAGE_DIR/late.exited" >/dev/null 2>&1 &
         for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
           [ -s "$STAGE_DIR/late.pid" ] && break
           sleep 0.05
         done
       fi
       /bin/mv "$@"
     }
     open() {
       if [ "$1" != -g ]; then exit 2; fi
       if [ "$2" = "$ime" ]; then
         if [ -f "$STAGE_DIR/late.pid" ]; then
           lpid="$(cat "$STAGE_DIR/late.pid")"
           if kill -0 "$lpid" 2>/dev/null || [ ! -f "$STAGE_DIR/late.exited" ]; then
             echo "rollback post-restore stop_ime 0 failed to stop late-respawned IME" >&2
             exit 6
           fi
         elif [ -x "$ime/Contents/MacOS/MomongaIME" ] && [ ! -f "$MOCK_IME_PIDFILE" ]; then
           "$ime/Contents/MacOS/MomongaIME" --serve >/dev/null 2>&1 &
           for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$MOCK_IME_PIDFILE" ] && break; sleep 0.05; done
         fi
       fi
       if [ "$2" = "$app" ]; then echo "$#" > "$app/relaunch"; fi
     }
     . "$8"' fixture "$stage/app" "$stage/ime" "$stage/a" "$stage/i" sample 99999999 0 "$TMP/swap.sh"; then
  echo "Expected rollback-wait test to roll back" >&2
  exit 1
fi
[[ "$(cat "$stage/a/state")" = rolled-back && -e "$stage/ime/old" && -f "$stage/live.exited" && -f "$stage/late.exited" ]]
live_pid="$(cat "$stage/live.pid")"
late_pid="$(cat "$stage/late.pid")"
! kill -0 "$live_pid" 2>/dev/null
! kill -0 "$late_pid" 2>/dev/null
echo "Joint installer success, deploying-wait, launch-guard, lsregister, live-oldime, post-mv stop_ime and rollback-wait tests passed"

# A 1.4.1 install updates to this version with its own, frozen swapper. Run that script
# against this version's launch receipt: the new app must write `ready` and still be alive
# at the swapper's one-second check, or 1.4.1 rolls the update back. The new input method
# must also keep the flags the old swapper runs. It is never started here.
for flag in --register-input-source --health-check --quit; do
  grep -Fq "\"$flag\"" MomongaIME/sources/Main.swift || { echo "The 1.4.1 updater runs MomongaIME $flag" >&2; exit 1; }
done
cat > "$TMP/ack.swift" <<'SWIFT'
import Foundation
func L(_ zh: String, _ en: String) -> String { en }
@main enum Receipt {
  static func main() {
    TrustedUpdate.acknowledgeLaunch()
    // Stands in for the app staying open until the swap commits, or quitting at once.
    if ProcessInfo.processInfo.environment["RECEIPT_EXIT_AT_ONCE"] == nil { Thread.sleep(forTimeInterval: 3) }
  }
}
SWIFT
swiftc -parse-as-library -larchive Momonga/Sources/{ReleaseVerifier,TrustedUpdate,UpdateArchive}.swift \
  "$TMP/ack.swift" -o "$TMP/receipt"
legacy_swap() {
  local stage="$1" id
  id="$(uuidgen)"
  mkdir -p "$stage/Applications/小飞鼠.app" "$stage/Input Methods/Momonga.app" "$stage/tmp"
  touch "$stage/Applications/小飞鼠.app/old" "$stage/Input Methods/Momonga.app/old"
  local app="$stage/Applications/小飞鼠.app" a="$stage/Applications/.momonga-update-$id" i="$stage/ime-stage/.update-$id"
  mkdir -p "$a/next.app/Contents/MacOS" "$i/next.app/Contents/MacOS"
  cp "$TMP/receipt" "$a/next.app/Contents/MacOS/Momonga"
  printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>app.momonga.test.receipt</string><key>CFBundleExecutable</key><string>Momonga</string></dict></plist>' \
    > "$a/next.app/Contents/Info.plist"
  printf '#!/bin/sh\necho "$*" >> "%s/ime.log"\nexit 0\n' "$stage" > "$i/next.app/Contents/MacOS/MomongaIME"
  chmod +x "$i/next.app/Contents/MacOS/MomongaIME"
  : > "$stage/lsreg.log"
  TMPDIR="$stage/tmp/" LSREGISTER="$FAKE_LSREGISTER" LSREG_LOG="$stage/lsreg.log" STAGE="$stage" /bin/sh -c '
    open() {
      [ "$1" = -g ] || exit 2
      if [ "$2" = "$app" ]; then
        echo "$*" >> "$STAGE/open.log"
        [ "$#" = 4 ] && return 0
        [ "$3 $4 $5 $6" = "--args --background --momonga-update $id" ] || exit 2
        "$app/Contents/MacOS/Momonga" --background --momonga-update "$id" &
      fi
    }
    . "$8"' fixture "$app" "$stage/Input Methods/Momonga.app" "$a" "$i" "$id" 99999999 0 scripts/legacy/v1.4.1/swap.sh
}
stage="$TMP/legacy-commit"
legacy_swap "$stage"
[[ -x "$stage/Applications/小飞鼠.app/Contents/MacOS/Momonga" && ! -e "$stage/Applications/小飞鼠.app/old" ]]
[[ -z "$(ls -A "$stage/Applications" | grep -v '^小飞鼠.app$')" && ! -e "$stage/ime-stage/.update-"* ]]
grep -Fxq -- "--register-input-source" "$stage/ime.log"
stage="$TMP/legacy-quit"
if RECEIPT_EXIT_AT_ONCE=1 legacy_swap "$stage" 2>"$TMP/legacy-quit.log"; then
  echo "The 1.4.1 swapper must roll back when the new app quits right after its receipt" >&2
  exit 1
fi
[[ -e "$stage/Applications/小飞鼠.app/old" && "$(cat "$stage/Applications/.momonga-update-"*/state)" = rolled-back ]]
echo "1.4.1 swapper: commits this version's launch receipt, rolls back an app that quits at once"
