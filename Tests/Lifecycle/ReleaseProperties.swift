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
    try ReleaseVerifier.extractRelease(root.appendingPathComponent("pair.tar.gz"), to: extracted, normalizePermissions: false)
    let studio = extracted.appendingPathComponent("小飞鼠.app")
    try ReleaseVerifier.run("/usr/bin/ditto", ["-xk", studio.appendingPathComponent("Contents/Resources/MomongaIME.zip").path, embedded.path])
    for app in [studio, extracted.appendingPathComponent("Momonga.app"), embedded.appendingPathComponent("Momonga.app")] {
      try verifyPermissions(bundle: app)
      try ReleaseVerifier.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    }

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
}
