import Foundation

func L(_ zh: String, _ en: String) -> String { en }

/// Embed only the differences between two independently signed input methods.
@main enum IconVariant {
  static func main() throws {
    let args = CommandLine.arguments
    let invalid = ReleaseVerifier.rejected("Invalid input method icon component")
    guard args.count == 5, let arch = ReleaseVerifier.Architecture(rawValue: args[2]) else { throw invalid }
    let base = URL(fileURLWithPath: args[3])
    let app = URL(fileURLWithPath: args[4])
    let work = app.deletingLastPathComponent()
    let variant = base.deletingLastPathComponent().appendingPathComponent("icon-zhong/Momonga.app")
    let contents = variant.appendingPathComponent("Contents")
    let development = ProcessInfo.processInfo.environment["MOMONGA_RELEASE"] != "1"
    let identity = try ReleaseVerifier.verify(base, ime: true, allowDevelopment: development, assess: false, architecture: arch)
    let profile = try ReleaseVerifier.checkedIcon(in: base)
    guard identity.development == development, !profile.zhong else { throw invalid }
    switch args[1] {
    case "seal":
      guard try ReleaseVerifier.verify(variant, ime: true, allowDevelopment: development, assess: false,
                                       architecture: arch) == identity else { throw invalid }
      let alternate = try ReleaseVerifier.checkedIcon(in: variant)
      guard alternate.zhong, NSDictionary(dictionary: profile.alternate).isEqual(to: alternate.alternate) else {
        throw invalid
      }
      try ReleaseVerifier.verifyIconExecutables(base.appendingPathComponent("Contents/MacOS/MomongaIME"),
                                               contents.appendingPathComponent("MacOS/MomongaIME"))
      var files = [String: Data]()
      for name in ReleaseVerifier.iconFiles(development: development) {
        files[name] = try Data(contentsOf: contents.appendingPathComponent(name))
      }
      let encoder = PropertyListEncoder()
      encoder.outputFormat = .binary
      try encoder.encode(files).write(to: ReleaseVerifier.iconPayload(in: app), options: .withoutOverwriting)
    case "check":
      let restored = try ReleaseVerifier.extractIconIME(from: app, identity: identity,
          to: work.appendingPathComponent("restored"), zhong: true, assess: false)
      try ReleaseVerifier.run("/usr/bin/diff", ["-qr", variant.path, restored.path])
    default: throw invalid
    }
  }
}
