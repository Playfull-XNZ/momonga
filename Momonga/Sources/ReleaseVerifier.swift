import CryptoKit
import Foundation
import Security

/// Every release has two builds with the same code, bundle IDs and version. Only MomongaEdition
/// in the signed Info.plist of the app and its input method tells them apart. Each updates to itself.
enum Edition: String {
  /// The public build. Its bundles don't have the key.
  case standard
  /// For people who help find problems. It can keep dictations, typing and logs on this Mac.
  case developer

  static let current = (try? named(in: Bundle.main.infoDictionary)) ?? .standard

  /// A build with a name this version doesn't know is neither, so it can't replace one of them.
  static func named(in info: [String: Any]?) throws -> Edition {
    guard let name = info?["MomongaEdition"] else { return .standard }
    guard let edition = (name as? String).flatMap(Edition.init) else {
      throw ReleaseVerifier.rejected(L("未知的小飞鼠版本类型", "Unknown Momonga edition"))
    }
    return edition
  }
}

/// Release builds and the updater share the same validation rules.
enum ReleaseVerifier {
  static let studioID = "app.momonga.studio"
  static let imeID = "app.momonga.inputmethod.Momonga"
  static let paletteID = "app.momonga.inputmethod.DictationPalette"

  enum Architecture: String, CaseIterable {
    case arm64, x86_64

    #if arch(arm64)
    static let current = Self.arm64
    #elseif arch(x86_64)
    static let current = Self.x86_64
    #else
    #error("Unsupported macOS architecture")
    #endif

    var cpuType: Int {
      switch self {
      case .arm64: return Int(CPU_TYPE_ARM64)
      case .x86_64: return Int(CPU_TYPE_X86_64)
      }
    }
  }

  struct Identity: Equatable {
    let team: String
    let version: String
    let build: Int
    let development: Bool
    let architecture: Architecture
    var edition = Edition.standard
  }

  static let errorDomain = "Momonga.Release"

  static func rejected(_ reason: String) -> NSError {
    NSError(domain: errorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
  }

  static func run(_ command: String, _ arguments: [String]) throws {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: command)
    task.arguments = arguments
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    try task.run()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else {
      throw rejected(L("发布校验失败（\(command)）", "Release validation failed (\(command))"))
    }
  }

  static func verify(_ app: URL, ime: Bool, allowDevelopment: Bool = false, assess: Bool = true,
                     architecture: Architecture = .current) throws -> Identity {
    try verify(app, expectedID: ime ? imeID : studioID, binary: ime ? "MomongaIME" : "Momonga",
               allowDevelopment: allowDevelopment, assess: assess, architecture: architecture)
  }

  /// The 小飞鼠听写 palette that every release carries and the installer puts next to the input method.
  static func verifyPalette(_ app: URL, allowDevelopment: Bool = false, assess: Bool = true,
                            architecture: Architecture = .current) throws -> Identity {
    try verify(app, expectedID: paletteID, binary: "MomongaDictation",
               allowDevelopment: allowDevelopment, assess: assess, architecture: architecture)
  }

  private static func verify(_ app: URL, expectedID: String, binary: String, allowDevelopment: Bool,
                             assess: Bool, architecture: Architecture) throws -> Identity {
    let invalid = rejected(L("发布者签名、权限或应用包格式无效（\(expectedID)）", "Invalid publisher, permissions or bundle format (\(expectedID))"))
    var staticCode: SecStaticCode?
    var details: CFDictionary?
    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
    guard try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
          SecStaticCodeCreateWithPath(app as CFURL, [], &staticCode) == errSecSuccess, let code = staticCode,
          SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &details) == errSecSuccess,
          let info = details as? [String: Any] else { throw invalid }
    let signatureFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
    let team: String
    let development: Bool
    var rule = "identifier \"\(expectedID)\""
    if allowDevelopment && signatureFlags & SecCodeSignatureFlags.adhoc.rawValue != 0 {
      // A local test build (MOMONGA_SIGN_ID=-) has no certificate and no team. Only a development
      // check accepts it, and a signed app checks its input method with its own identity.
      guard info[kSecCodeInfoCertificates as String] == nil,
            (info[kSecCodeInfoTeamIdentifier as String] as? String ?? "").isEmpty else { throw invalid }
      team = ""
      development = true
    } else {
      guard let signer = info[kSecCodeInfoTeamIdentifier as String] as? String, !signer.isEmpty,
            let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first,
            let name = SecCertificateCopySubjectSummary(leaf) as? String else { throw invalid }
      team = signer
      development = allowDevelopment && name.hasPrefix("Apple Development:")
      rule = "anchor apple generic and " + rule
      if !development {
        rule += " and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        let runtime: UInt32 = 0x10000 // CS_RUNTIME
        guard signatureFlags & runtime != 0, info[kSecCodeInfoTimestamp as String] != nil,
              entitlements?["com.apple.security.get-task-allow"] as? Bool != true,
              entitlements?["com.apple.security.cs.disable-library-validation"] as? Bool != true else { throw invalid }
      }
    }
    var requirement: SecRequirement?
    guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
          SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
          let value = componentVersion(info, expectedID: expectedID, binary: binary, architecture: architecture)
    else { throw invalid }
    if !development && assess { try run("/usr/bin/syspolicy_check", ["distribution", app.path]) }
    return Identity(team: team, version: value.version, build: value.build, development: development,
                    architecture: architecture, edition: value.edition)
  }

  // NSBundle can cache old versions across an atomic replacement at the same URL.
  // Read the metadata from the same code object used for signature verification.
  static func componentVersion(_ info: [String: Any], expectedID: String, binary: String,
                               architecture: Architecture) -> (version: String, build: Int, edition: Edition)? {
    guard let plist = info[kSecCodeInfoPList as String] as? [String: Any],
          plist["CFBundleIdentifier"] as? String == expectedID,
          plist["CFBundleExecutable"] as? String == binary,
          let executable = info[kSecCodeInfoMainExecutable as String] as? URL,
          executable.lastPathComponent == binary,
          let arches = CFBundleCopyExecutableArchitecturesForURL(executable as CFURL) as? [NSNumber],
          arches.map(\.intValue) == [architecture.cpuType],
          FileManager.default.isExecutableFile(atPath: executable.path),
          let version = plist["CFBundleShortVersionString"] as? String,
          version.range(of: #"^[0-9]{1,9}(\.[0-9]{1,9}){2,3}$"#, options: .regularExpression) != nil,
          let raw = plist["CFBundleVersion"] as? String,
          let build = Int(raw), build > 0,
          let edition = try? Edition.named(in: plist) else { return nil }
    if expectedID == paletteID {
      guard plist["InputMethodType"] as? String == "palette",
            plist["InputMethodServerControllerClass"] as? String == "MomongaPaletteController",
            plist["ComponentInvisibleInSystemUI"] as? Bool == true,
            plist["ComponentInputModeDict"] == nil else { return nil }
    }
    return (version, build, edition)
  }

  static func publicKey(in app: URL) throws -> Curve25519.Signing.PublicKey {
    guard let encoded = Bundle(url: app)?.infoDictionary?["MomongaUpdatePublicKey"] as? String,
          let key = Data(base64Encoded: encoded) else {
      throw rejected(L("缺少更新校验公钥", "Missing update verification key"))
    }
    return try Curve25519.Signing.PublicKey(rawRepresentation: key)
  }

  /// Installed copies look for exactly this name. The developer build sorts after the public ones.
  static func archiveName(version: String, architecture: Architecture = .current,
                          edition: Edition = .current) -> String {
    "Momonga\(edition == .developer ? "Dev" : "")-v\(version)-macOS-\(architecture.rawValue).tar.gz"
  }

  static func manifest(version: String, digest: String, architecture: Architecture = .current,
                       edition: Edition = .current) -> Data {
    Data("\(archiveName(version: version, architecture: architecture, edition: edition))\n\(digest)\n".utf8)
  }

  /// Normalizes extracted bundle permissions so LaunchServices / `imklaunchagent` can always
  /// read and execute installed bundles regardless of restrictive archive modes or umask,
  /// without following symlinks or disturbing code signatures.
  static func normalizeBundlePermissions(_ bundle: URL) throws {
    try run("/bin/chmod", ["-RP", "a+rX,go-w", bundle.path])
  }

  /// For locally built archives or downloads whose detached signature has passed.
  static func extractRelease(_ archive: URL, to directory: URL, normalizePermissions: Bool = true) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    try run("/usr/bin/tar", ["-xzf", archive.path, "--no-same-owner", "--no-same-permissions",
                             "--no-acls", "--no-fflags", "--no-xattrs", "--no-mac-metadata", "-C", directory.path])
    let app = directory.appendingPathComponent("小飞鼠.app")
    guard try fm.contentsOfDirectory(atPath: directory.path) == ["小飞鼠.app"],
          try app.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType == .directory else {
      throw rejected(L("安装包应只包含小飞鼠应用", "Expected only Momonga in the release archive"))
    }
    if normalizePermissions { try normalizeBundlePermissions(app) }
  }

  static func extractIME(from app: URL, identity: Identity, to directory: URL, assess: Bool = true,
                         normalizePermissions: Bool = true) throws -> URL {
    // The enclosing app has already passed static-code validation. Its
    // resource seal covers every byte of this embedded archive.
    let archive = app.appendingPathComponent("Contents/Resources/MomongaIME.zip")
    try run("/usr/bin/ditto", ["-xk", archive.path, directory.path])
    let ime = directory.appendingPathComponent("Momonga.app")
    if normalizePermissions {
      try normalizeBundlePermissions(ime)
    }
    guard try verify(ime, ime: true, allowDevelopment: identity.development, assess: assess, architecture: identity.architecture) == identity else {
      throw rejected(L("内置输入法与应用签名版本不一致", "Embedded input method does not match the companion app"))
    }
    return ime
  }

  static func verifyRelease(at folder: URL, extractingIMETo destination: URL,
                            architecture: Architecture = .current,
                            normalizePermissions: Bool = true) throws -> (identity: Identity, ime: URL) {
    let app = folder.appendingPathComponent("小飞鼠.app")
    let identity = try verify(app, ime: false, architecture: architecture)
    let palette = app.appendingPathComponent("Contents/Resources/MomongaDictation.app")
    guard try verifyPalette(palette, architecture: architecture) == identity else {
      throw rejected(L("听写组件与应用签名版本不一致", "Dictation palette does not match the companion app"))
    }
    _ = try readIconFiles(in: app, development: false)
    let ime = try extractIME(from: app, identity: identity, to: destination,
                             normalizePermissions: normalizePermissions)
    guard try !usesZhongIcon(in: ime) else { throw invalidIcon }
    return (identity, ime)
  }
}

extension ReleaseVerifier {
  // These are the only files that may differ after re-signing. Everything else comes from
  // the normal, fully verified MomongaIME.zip in the same companion.
  static let iconFiles = ["Info.plist", "MacOS/MomongaIME", "_CodeSignature/CodeResources", "Resources/rime.pdf"]
  static func iconFiles(development: Bool) -> [String] {
    // The distribution variant carries its own stapled notarization ticket.
    development ? iconFiles : iconFiles + ["CodeResources"]
  }
  static func iconPayload(in app: URL) -> URL {
    app.appendingPathComponent("Contents/Resources/MomongaIME-zhong.plist")
  }

  private static var invalidIcon: NSError {
    rejected(L("输入法图标组件校验失败", "Input method icon verification failed"))
  }

  static func hasIconVariants(in app: URL, development: Bool? = nil) -> Bool {
    (try? readIconFiles(in: app, development: development)) != nil
  }

  private static func readIconFiles(in app: URL, development: Bool?) throws -> [String: Data] {
    guard Bundle(url: app)?.infoDictionary?["MomongaExperimentalIcons"] as? Bool == true else {
      throw invalidIcon
    }
    let payload = iconPayload(in: app)
    let archive = app.appendingPathComponent("Contents/Resources/MomongaIME.zip")
    for file in [archive, payload] {
      let value = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
      guard value.isRegularFile == true, value.isSymbolicLink == false, let size = value.fileSize,
            size > 0, file != payload || size < 4 * 1024 * 1024 else { throw invalidIcon }
    }
    return try decodeIconFiles(Data(contentsOf: payload), development: development)
  }

  static func decodeIconFiles(_ data: Data, development: Bool? = true) throws -> [String: Data] {
    let files = try PropertyListDecoder().decode([String: Data].self, from: data)
    let expected = iconFiles(development: development ?? (files["CodeResources"] == nil))
    guard files.count == expected.count,
          expected.allSatisfy({ files[$0]?.isEmpty == false }) else { throw invalidIcon }
    return files
  }

  // The build tool and the installer use identical rules for the only
  // permitted plist differences. Read from disk to avoid NSBundle caching.
  static func iconInfo(_ original: [String: Any]) throws -> (zhong: Bool, alternate: [String: Any]) {
    let ids = ["Hans", "Hant"].map { imeID + "." + $0 }
    guard original["CFBundleIdentifier"] as? String == imeID,
          original["TISInputSourceID"] as? String == imeID,
          var component = original["ComponentInputModeDict"] as? [String: Any],
          component["tsVisibleInputModeOrderedArrayKey"] as? [String] == ids,
          var modes = component["tsInputModeListKey"] as? [String: [String: Any]],
          Set(modes.keys) == Set(ids),
          let icon = modes[ids[0]]?["tsInputModeMenuIconFileKey"] as? String,
          ["rime-momonga.pdf", "rime-zhong.pdf"].contains(icon) else { throw invalidIcon }
    for id in ids {
      let simplified = id == ids[0]
      guard var mode = modes[id], mode["TISInputSourceID"] as? String == id,
            mode["TISIntendedLanguage"] as? String == (simplified ? "zh-Hans" : "zh-Hant"),
            mode["tsInputModeCharacterRepertoireKey"] as? [String] == (simplified ? ["Hans", "Hant"] : ["Hant", "Hans"]),
            mode["tsInputModePrimaryInScriptKey"] as? Bool == true,
            mode["tsInputModeDefaultStateKey"] as? Bool == simplified,
            mode["tsInputModeIsVisibleKey"] as? Bool == true else { throw invalidIcon }
      for key in ["tsInputModeMenuIconFileKey", "tsInputModeAlternateMenuIconFileKey", "tsInputModePaletteIconFileKey"] {
        guard mode[key] as? String == icon else { throw invalidIcon }
        mode[key] = "rime-zhong.pdf"
      }
      modes[id] = mode
    }
    component["tsInputModeListKey"] = modes
    var alternate = original
    alternate["ComponentInputModeDict"] = component
    return (icon == "rime-zhong.pdf", alternate)
  }

  static func checkedIcon(in ime: URL) throws -> (zhong: Bool, alternate: [String: Any]) {
    let contents = ime.appendingPathComponent("Contents")
    let data = try Data(contentsOf: contents.appendingPathComponent("Info.plist"))
    guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
      throw invalidIcon
    }
    let result = try iconInfo(info)
    let resources = contents.appendingPathComponent("Resources")
    let file = result.zhong ? "rime-zhong.pdf" : "rime-momonga.pdf"
    let pdf = try Data(contentsOf: resources.appendingPathComponent(file))
    guard !pdf.isEmpty, try Data(contentsOf: resources.appendingPathComponent("rime.pdf")) == pdf else {
      throw invalidIcon
    }
    return result
  }

  static func usesZhongIcon(in ime: URL) throws -> Bool { try checkedIcon(in: ime).zhong }

  static func extractIconIME(from app: URL, identity: Identity, to directory: URL,
                             zhong: Bool, assess: Bool = true) throws -> URL {
    let fm = FileManager.default
    guard try verify(app, ime: false, allowDevelopment: identity.development, assess: assess, architecture: identity.architecture) == identity,
          directory.isFileURL, !directory.resolvingSymlinksInPath().pathComponents.contains("Input Methods") else {
      throw invalidIcon
    }
    let files = try readIconFiles(in: app, development: identity.development)
    if !fm.fileExists(atPath: directory.path) {
      try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    let attrs = try fm.attributesOfItem(atPath: directory.path)
    guard attrs[.type] as? FileAttributeType == .typeDirectory,
          (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o700,
          (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
          try fm.contentsOfDirectory(atPath: directory.path).isEmpty else { throw invalidIcon }
    let baseDir = zhong ? directory.appendingPathComponent("base") : directory
    let base = try extractIME(from: app, identity: identity, to: baseDir, assess: assess)
    let baseline = try checkedIcon(in: base)
    guard !baseline.zhong else { throw invalidIcon }
    guard zhong else { return base }

    // A separate path keeps the base's NSBundle and static-code caches out of
    // the final verification. No file from an installed copy is read or edited.
    let result = directory.appendingPathComponent("Momonga.app")
    try fm.moveItem(at: base, to: result)
    try fm.removeItem(at: baseDir)
    let contents = result.resolvingSymlinksInPath().appendingPathComponent("Contents")
    for name in iconFiles(development: identity.development) {
      let target = contents.appendingPathComponent(name)
      guard let data = files[name], target.resolvingSymlinksInPath().path == target.standardizedFileURL.path,
            try target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw invalidIcon }
      try data.write(to: target, options: .atomic)
      try fm.setAttributes([.posixPermissions: name == "MacOS/MomongaIME" ? 0o755 : 0o644], ofItemAtPath: target.path)
    }
    guard try verify(result, ime: true, allowDevelopment: identity.development, assess: assess, architecture: identity.architecture) == identity else {
      throw invalidIcon
    }
    let alternative = try checkedIcon(in: result)
    guard alternative.zhong, NSDictionary(dictionary: baseline.alternate).isEqual(to: alternative.alternate) else {
      throw invalidIcon
    }
    return result
  }
}
