import Foundation
import Security

func L(_ zh: String, _ en: String) -> String { en }

@main enum PaletteSignatureTests {
  static func main() throws {
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    let arch = ReleaseVerifier.Architecture(rawValue: CommandLine.arguments[2])!
    let original = root.appendingPathComponent("stage/MomongaDictation.app")
    let app = root.appendingPathComponent("MomongaDictation.app")
    let fm = FileManager.default
    try fm.copyItem(at: original, to: app)
    let cached = Bundle(url: app)!
    let build = Int(cached.infoDictionary!["CFBundleVersion"] as! String)!
    for expected in [build, build + 1, build] {
      let copy = root.appendingPathComponent("new.app")
      try fm.copyItem(at: original, to: copy)
      try ReleaseVerifier.run("/usr/bin/plutil", ["-replace", "CFBundleVersion", "-string", String(expected),
                                                  copy.appendingPathComponent("Contents/Info.plist").path])
      try ReleaseVerifier.run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", copy.path])
      _ = try fm.replaceItemAt(app, withItemAt: copy)
      var code: SecStaticCode?
      var details: CFDictionary?
      guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &details) == errSecSuccess,
            let info = details as? [String: Any] else { preconditionFailure() }
      let current = ReleaseVerifier.componentVersion(info, expectedID: ReleaseVerifier.paletteID,
                                                     binary: "MomongaDictation", architecture: arch)
      precondition(current?.build == expected)
      let other: ReleaseVerifier.Architecture = arch == .arm64 ? .x86_64 : .arm64
      precondition(ReleaseVerifier.componentVersion(info, expectedID: ReleaseVerifier.paletteID,
                                                   binary: "MomongaDictation", architecture: other) == nil)
      // An ad-hoc build is only ever a development copy: a release check refuses it.
      precondition((try? ReleaseVerifier.verifyPalette(app, allowDevelopment: false, assess: false, architecture: arch)) == nil)
      let local = try ReleaseVerifier.verifyPalette(app, allowDevelopment: true, assess: false, architecture: arch)
      precondition(local.development && local.team.isEmpty && local.build == expected)
    }
    withExtendedLifetime(cached) {}
    print("Palette version tracks same-path replacement and rollback, ad-hoc signatures only for development")
  }
}
