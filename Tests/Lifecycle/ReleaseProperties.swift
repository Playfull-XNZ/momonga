import Darwin
import Foundation

func L(_ zh: String, _ en: String) -> String { en }

@main enum ReleaseProperties {
  static func main() throws {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    let extracted = root.appendingPathComponent("expanded")
    let embedded = root.appendingPathComponent("inner")
    let saved = umask(0)
    defer { _ = umask(saved) }
    try ReleaseVerifier.extractRelease(root.appendingPathComponent("release.tar.gz"), to: extracted, normalizePermissions: false)
    guard try fm.contentsOfDirectory(atPath: extracted.path) == ["小飞鼠.app"] else {
      throw ReleaseVerifier.rejected("Finder should show only 小飞鼠.app after extraction")
    }
    func checkBundle(_ bundle: URL) throws {
      try verifyPermissions(bundle: bundle)
      try ReleaseVerifier.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path])
    }
    let studio = extracted.appendingPathComponent("小飞鼠.app")
    try checkBundle(studio)
    try ReleaseVerifier.run("/usr/bin/ditto", ["-xk", studio.appendingPathComponent("Contents/Resources/MomongaIME.zip").path, embedded.path])
    guard try fm.contentsOfDirectory(atPath: embedded.path) == ["Momonga.app"] else {
      throw ReleaseVerifier.rejected("Expected only Momonga.app in the embedded input method archive")
    }
    let ime = embedded.appendingPathComponent("Momonga.app")
    try checkBundle(ime)
    try checkBundleRecovery(studio: studio, ime: ime, root: root)
    try checkIconPayload()
    // Installed copies since 1.3.9 verify the detached signature over exactly these bytes.
    precondition(ReleaseVerifier.manifest(version: "2.0.0", digest: "sha256:00", architecture: .x86_64)
      == Data("Momonga-v2.0.0-macOS-x86_64.tar.gz\nsha256:00\n".utf8))
    try checkIconExecutables(in: root)

    // Exercise the actual pre-signing gate, independent of signature validation.
    let fixture = root.appendingPathComponent("fixture")
    for relative in ["Contents", "Contents/Resources/data", "Contents/MacOS/tool", "Contents/Frameworks/lib.dylib"] {
      let entry = fixture.appendingPathComponent(relative)
      try fm.createDirectory(at: entry.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
      if relative == "Contents" { try fm.createDirectory(at: entry, withIntermediateDirectories: false) }
      else { try Data().write(to: entry) }
      for mode in 0...0o777 {
        guard chmod(entry.path, mode_t(mode)) == 0 else { preconditionFailure() }
        let required = relative.hasSuffix("/data") && mode & 0o111 == 0 ? 0o444 : 0o555
        let expected = mode & 0o022 == 0 && mode & required == required
        let accepted = (try? verifyPermissions(bundle: fixture)) != nil
        precondition(accepted == expected, "Incorrect permission gate at \(relative) mode \(String(mode, radix: 8))")
      }
      try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entry.path)
    }
    print("Release archive, embedded IME, signatures and 2048 permission cases passed")
  }

  // Only mutate the re-extracted copies. A broken component must fail verification
  // independently of intact peers, and restoring the original must suffice.
  static func checkBundleRecovery(studio: URL, ime: URL, root: URL) throws {
    let fm = FileManager.default
    let backup = root.appendingPathComponent("held")
    for (bundle, relative) in [(studio, "Resources/MomongaIME.zip"), (ime, "Frameworks/librime.1.dylib"),
                               (ime, "Resources/rime.pdf")] {
      let entry = bundle.appendingPathComponent("Contents/" + relative)
      let mode = try fm.attributesOfItem(atPath: entry.path)[.posixPermissions] as! NSNumber
      try fm.setAttributes([.posixPermissions: 0o666], ofItemAtPath: entry.path)
      precondition((try? verifyPermissions(bundle: bundle)) == nil)
      try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: entry.path)
      try verifyPermissions(bundle: bundle)
      let args = ["--verify", "--deep", "--strict", bundle.path]
      try fm.moveItem(at: entry, to: backup)
      precondition((try? ReleaseVerifier.run("/usr/bin/codesign", args)) == nil, "Accepted missing \(relative)")
      try fm.moveItem(at: backup, to: entry)
      try ReleaseVerifier.run("/usr/bin/codesign", args)
    }
  }

  // Distribution carries a separate stapled ticket at Contents/CodeResources.
  // It must never be confused with the resource seal inside _CodeSignature.
  static func checkIconPayload() throws {
    let development = ["Info.plist", "MacOS/MomongaIME", "_CodeSignature/CodeResources", "Resources/rime.pdf"]
    let distribution = development + ["CodeResources"]
    // The alternate art is already sealed in the base IME. A payload may not replace it.
    let candidates = distribution + ["Resources/rime-zhong.pdf"]
    let encoder = PropertyListEncoder()
    for mask in 0..<(1 << candidates.count) {
      var files = [String: Data]()
      for (i, name) in candidates.enumerated() where mask & (1 << i) != 0 { files[name] = Data(name.utf8) }
      let data = try encoder.encode(files)
      let dev = Set(files.keys) == Set(development)
      let release = Set(files.keys) == Set(distribution)
      // Only the display preflight may accept either payload before checking the signer.
      let cases: [(Bool?, Bool)] = [(true, dev), (false, release), (nil, dev || release)]
      for (mode, valid) in cases {
        let result = try? ReleaseVerifier.decodeIconFiles(data, development: mode)
        precondition(result == (valid ? files : nil), "Unexpected acceptance for mask \(mask), mode \(String(describing: mode))")
      }
    }
    print("Icon payload: 192 preflight, development and distribution file combinations passed")
  }

  // Only sign disposable copies of this test executable, never a staged app.
  static func checkIconExecutables(in root: URL) throws {
    let original = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[0]))
    func signed(_ bytes: Data, _ name: String) throws -> URL {
      let url = root.appendingPathComponent(name)
      try bytes.write(to: url, options: .withoutOverwriting)
      try ReleaseVerifier.run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none",
                                                    "--identifier", "test.momonga." + name, url.path])
      return url
    }
    let first = try signed(original, "first")
    let second = try signed(original, "other")
    let before = try [first, second].map { try Data(contentsOf: $0) }
    precondition(before[0] != before[1])
    try ReleaseVerifier.verifyIconExecutables(first, second)

    // Change one byte of a string literal while retaining a valid Mach-O of the same size.
    let marker = Data("momonga-icon-test-sentinel".utf8)
    guard let location = original.range(of: marker) else { preconditionFailure("Missing fixture marker") }
    var changed = original
    changed[location.lowerBound] ^= 1
    let third = try signed(changed, "third")
    let modified = try Data(contentsOf: third)
    precondition(modified.count == before[0].count)
    precondition((try? ReleaseVerifier.verifyIconExecutables(first, third)) == nil)
    let link = root.appendingPathComponent("linked")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: second)
    precondition((try? ReleaseVerifier.verifyIconExecutables(first, link)) == nil)
    let after = try [first, second, third].map { try Data(contentsOf: $0) }
    precondition(after == before + [modified], "Verification altered a signed executable")
    print("Icon executables: distinct signatures allowed, different content rejected, originals preserved")
  }
}
