import CryptoKit
import Foundation
import Security

/// Release builds and the updater share the same validation rules.
enum ReleaseVerifier {
  static let studioID = "app.momonga.studio"
  static let imeID = "app.momonga.inputmethod.Momonga"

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
  }

  static func rejected(_ reason: String) -> NSError {
    NSError(domain: "Momonga.Release", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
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
    let expectedID = ime ? imeID : studioID
    let invalid = rejected(L("发布者签名、权限或应用包格式无效（\(expectedID)）", "Invalid publisher, permissions or bundle format (\(expectedID))"))
    var staticCode: SecStaticCode?
    var details: CFDictionary?
    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
    guard try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
          SecStaticCodeCreateWithPath(app as CFURL, [], &staticCode) == errSecSuccess, let code = staticCode,
          SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &details) == errSecSuccess,
          let info = details as? [String: Any],
          let team = info[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty,
          let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first,
          let name = SecCertificateCopySubjectSummary(leaf) as? String else { throw invalid }
    let development = allowDevelopment && name.hasPrefix("Apple Development:")
    var requirement: SecRequirement?
    var rule = "anchor apple generic and identifier \"\(expectedID)\""
    if !development {
      rule += " and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
      let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
      let runtime: UInt32 = 0x10000 // CS_RUNTIME
      guard let signatureFlags = info[kSecCodeInfoFlags as String] as? NSNumber,
            signatureFlags.uint32Value & runtime != 0, info[kSecCodeInfoTimestamp as String] != nil,
            entitlements?["com.apple.security.get-task-allow"] as? Bool != true,
            entitlements?["com.apple.security.cs.disable-library-validation"] as? Bool != true else { throw invalid }
    }
    guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
          SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
          let bundle = Bundle(url: app), bundle.bundleIdentifier == expectedID,
          bundle.executableArchitectures?.map({ $0.intValue }) == [architecture.cpuType],
          let executable = bundle.executableURL,
          executable.lastPathComponent == (ime ? "MomongaIME" : "Momonga"),
          FileManager.default.isExecutableFile(atPath: executable.path),
          let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String,
          version.range(of: #"^[0-9]{1,9}(\.[0-9]{1,9}){2,3}$"#, options: .regularExpression) != nil,
          let raw = bundle.infoDictionary?["CFBundleVersion"] as? String,
          let build = Int(raw), build > 0 else { throw invalid }
    if !development && assess { try run("/usr/bin/syspolicy_check", ["distribution", app.path]) }
    return Identity(team: team, version: version, build: build, development: development, architecture: architecture)
  }

  static func publicKey(in app: URL) throws -> Curve25519.Signing.PublicKey {
    guard let encoded = Bundle(url: app)?.infoDictionary?["MomongaUpdatePublicKey"] as? String,
          let key = Data(base64Encoded: encoded) else {
      throw rejected(L("缺少更新校验公钥", "Missing update verification key"))
    }
    return try Curve25519.Signing.PublicKey(rawRepresentation: key)
  }

  static func archiveName(version: String, architecture: Architecture = .current) -> String {
    "Momonga-v\(version)-macOS-\(architecture.rawValue).tar.gz"
  }

  static func manifest(version: String, digest: String, architecture: Architecture = .current) -> Data {
    Data("\(archiveName(version: version, architecture: architecture))\n\(digest)\n".utf8)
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
    guard Set(try fm.contentsOfDirectory(atPath: directory.path)) == ["小飞鼠.app", "Momonga.app"] else {
      throw rejected(L("发布压缩包根目录缺少小飞鼠应用或输入法组件", "Expected the companion and input method at the release archive root"))
    }
    if normalizePermissions {
      try normalizeBundlePermissions(directory.appendingPathComponent("小飞鼠.app"))
      try normalizeBundlePermissions(directory.appendingPathComponent("Momonga.app"))
    }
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

  static func verifyPair(at folder: URL, scratch: URL, architecture: Architecture = .current,
                         normalizePermissions: Bool = true) throws -> Identity {
    let app = folder.appendingPathComponent("小飞鼠.app")
    let ime = folder.appendingPathComponent("Momonga.app")
    let identity = try verify(app, ime: false, architecture: architecture)
    guard try verify(ime, ime: true, architecture: architecture) == identity else {
      throw rejected(L("发布包中的应用与输入法组件不匹配", "Mismatched release bundles"))
    }
    let embedded = try extractIME(from: app, identity: identity, to: scratch,
                                  normalizePermissions: normalizePermissions)
    try run("/usr/bin/diff", ["-qr", ime.path, embedded.path])
    return identity
  }
}
