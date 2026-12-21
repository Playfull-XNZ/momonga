import CryptoKit
import Foundation
import Security

func L(_ zh: String, _ en: String) -> String { en }

// Checks a new release package with the rules that installed 1.4.1 copies apply when
// they update in-app (scripts/legacy/v1.4.1). Compile it only with those frozen files.
//
//   check <archive> <work> --structure
//     Any build, including ad-hoc ones: package layout, bundle identities and versions,
//     icon payload, release feed and signature format. Apple signing is not checked.
//   check <archive> <work> --release <archive.sig>
//     A notarized release: everything 1.4.1 checks, with the key embedded in the app.
@main enum LegacyUpdateCheck {
  static func main() {
    do { try run(Array(CommandLine.arguments.dropFirst())) }
    catch {
      fputs("A 1.4.1 install would refuse this update: \(error.localizedDescription)\n", stderr)
      exit(1)
    }
  }

  static func run(_ args: [String]) throws {
    guard args.count >= 3 else { throw ReleaseVerifier.rejected("Usage: check <archive> <work> --structure | --release <sig>") }
    let archive = URL(fileURLWithPath: args[0])
    let work = URL(fileURLWithPath: args[1])
    let name = archive.lastPathComponent
    guard name.hasPrefix("Momonga-v"), let end = name.range(of: "-macOS-") else {
      throw ReleaseVerifier.rejected("Unexpected archive name \(name)")
    }
    let version = String(name[name.index(name.startIndex, offsetBy: "Momonga-v".count)..<end.lowerBound])
    let tag = "v" + version
    let signature: Data
    let key: Curve25519.Signing.PublicKey?
    switch args[2] {
    case "--structure":
      let throwaway = Curve25519.Signing.PrivateKey()
      let digest = try LegacyUpdater.sha256(archive)
      signature = try throwaway.signature(for: ReleaseVerifier.manifest(version: version, digest: digest))
      key = throwaway.publicKey
    case "--release" where args.count == 4:
      signature = try Data(contentsOf: URL(fileURLWithPath: args[3]))
      key = nil
    default:
      throw ReleaseVerifier.rejected("Unknown mode \(args[2])")
    }
    let release = try feed(archive: archive, signature: signature, tag: tag)
    try LegacyUpdater.checkAssets(release)

    let extracted = work.appendingPathComponent("legacy-extracted")
    let embedded = work.appendingPathComponent("legacy-embedded")
    if let key {
      try LegacyUpdater.extractUpdate(archive, to: extracted, release: release, signature: signature, key: key)
      try checkStructure(app: extracted.appendingPathComponent("小飞鼠.app"), embedded: embedded)
      print("1.4.1 accepts the package layout, bundle identities, icon payload and release feed of \(tag)")
      return
    }
    // Same order as TrustedUpdate.prepare in 1.4.1. The installed app's key must match the new one.
    try ReleaseVerifier.extractRelease(archive, to: extracted)
    let app = extracted.appendingPathComponent("小飞鼠.app")
    let embeddedKey = try ReleaseVerifier.publicKey(in: app)
    try FileManager.default.removeItem(at: extracted)
    try LegacyUpdater.extractUpdate(archive, to: extracted, release: release, signature: signature, key: embeddedKey)
    let (identity, standard) = try ReleaseVerifier.verifyRelease(at: extracted, extractingIMETo: embedded)
    try LegacyUpdater.checkNewer(identity, tag: tag)
    let zhong = try ReleaseVerifier.extractIconIME(from: app, identity: identity,
                                                   to: work.appendingPathComponent("legacy-zhong"), zhong: true)
    guard try !ReleaseVerifier.usesZhongIcon(in: standard), try ReleaseVerifier.usesZhongIcon(in: zhong) else {
      throw ReleaseVerifier.rejected("Icon variants do not match")
    }
    print("1.4.1 accepts the signed \(tag) release, both icon variants and the update key")
  }

  /// The JSON GitHub serves for a release with the archive and its detached signature.
  static func feed(archive: URL, signature: Data, tag: String) throws -> CoreReleaseInfo {
    let api = URL(string: "https://api.github.com/repos/\(LegacyUpdater.repo)/releases/latest")!
    let base = "https://github.com/\(LegacyUpdater.repo)/releases/download/\(tag)/"
    let size = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    let sigDigest = "sha256:" + SHA256.hash(data: signature).map { String(format: "%02x", $0) }.joined()
    let name = archive.lastPathComponent
    let assets: [[String: Any]] = [
      ["name": name, "browser_download_url": base + name, "size": size, "digest": try LegacyUpdater.sha256(archive)],
      ["name": name + ".sig", "browser_download_url": base + name + ".sig", "size": signature.count, "digest": sigDigest],
    ]
    let data = try JSONSerialization.data(withJSONObject: [
      "tag_name": tag, "html_url": "https://github.com/\(LegacyUpdater.repo)/releases/tag/\(tag)", "assets": assets,
    ])
    let release = try LegacyUpdater.parseGitHubRelease(data, apiURL: api)
    guard release.downloadURL?.lastPathComponent == name, release.signatureURL?.lastPathComponent == name + ".sig" else {
      throw ReleaseVerifier.rejected("1.4.1 does not find \(name) and its signature in the release")
    }
    return release
  }

  /// The parts of ReleaseVerifier.verifyRelease that do not depend on an Apple certificate.
  static func checkStructure(app: URL, embedded: URL) throws {
    let studio = try identity(app, id: ReleaseVerifier.studioID, binary: "Momonga")
    let palette = app.appendingPathComponent("Contents/Resources/MomongaDictation.app")
    guard try identity(palette, id: ReleaseVerifier.paletteID, binary: "MomongaDictation") == studio else {
      throw ReleaseVerifier.rejected("1.4.1 requires Contents/Resources/MomongaDictation.app with the app's version and build")
    }
    // Ad-hoc builds carry a single icon. Release builds must carry both (build-common.sh),
    // and the --release check verifies them with 1.4.1's distribution rules.
    let variants = Bundle(url: app)?.infoDictionary?["MomongaExperimentalIcons"] as? Bool == true
    guard !variants || ReleaseVerifier.hasIconVariants(in: app, development: nil) else {
      throw ReleaseVerifier.rejected("1.4.1 requires both input method icon variants")
    }
    try ReleaseVerifier.run("/usr/bin/ditto", ["-xk", app.appendingPathComponent("Contents/Resources/MomongaIME.zip").path, embedded.path])
    let ime = embedded.appendingPathComponent("Momonga.app")
    try ReleaseVerifier.normalizeBundlePermissions(ime)
    guard try identity(ime, id: ReleaseVerifier.imeID, binary: "MomongaIME") == studio,
          try !ReleaseVerifier.usesZhongIcon(in: ime) else {
      throw ReleaseVerifier.rejected("1.4.1 requires the embedded input method with the app's version, build and default icon")
    }
  }

  static func identity(_ bundle: URL, id: String, binary: String) throws -> String {
    var staticCode: SecStaticCode?
    var details: CFDictionary?
    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
    guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &staticCode) == errSecSuccess, let code = staticCode,
          SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess,
          SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &details) == errSecSuccess,
          let info = details as? [String: Any],
          let value = ReleaseVerifier.componentVersion(info, expectedID: id, binary: binary, architecture: .current) else {
      throw ReleaseVerifier.rejected("1.4.1 rejects the bundle metadata or signature of \(bundle.lastPathComponent)")
    }
    return "\(value.version) (\(value.build))"
  }
}
