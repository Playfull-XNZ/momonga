import Foundation

#if !UPDATE_ICON_FIXTURES
func L(_ zh: String, _ en: String) -> String { en }

@main enum CheckIconVariants {
  static func main() throws {
    try IconVariants.run()
  }
}
#endif
enum IconVariants {
  typealias Verifier = ReleaseVerifier
  static let id = Verifier.imeID
  static let ids = [id + ".Hans", id + ".Hant"]
  static let fields = ["tsInputModeMenuIconFileKey", "tsInputModeAlternateMenuIconFileKey", "tsInputModePaletteIconFileKey"]
  typealias Modes = [String: [String: Any]]

  static func modes(_ icon: String) -> Modes {
    var modes = Modes()
    for (index, script) in ["Hans", "Hant"].enumerated() {
      var mode: [String: Any] = [
        "TISInputSourceID": ids[index],
        "TISIntendedLanguage": "zh-" + script,
        "tsInputModeCharacterRepertoireKey": index == 0 ? ["Hans", "Hant"] : ["Hant", "Hans"],
        "tsInputModeDefaultStateKey": index == 0,
        "tsInputModeIsVisibleKey": true,
        "tsInputModePrimaryInScriptKey": true,
        "tsInputModeKeyEquivalentModifiersKey": 4608
      ]
      for field in fields { mode[field] = icon }
      modes[ids[index]] = mode
    }
    return modes
  }

  /// Like the built Info.plist, the icons are templates. The 中 copy must keep that, so both icons
  /// follow the menu bar the same way.
  static func info(_ modes: Modes) -> [String: Any] {
    ["CFBundleIdentifier": id, "TISInputSourceID": id, "CFBundleVersion": "1", "TISIconIsTemplate": true,
     "ComponentInputModeDict": ["tsInputModeListKey": modes, "tsVisibleInputModeOrderedArrayKey": ids]]
  }

  #if !UPDATE_ICON_FIXTURES
  static func checkMetadata() throws {
    let original = modes("rime-momonga.pdf")
    let target = modes("rime-zhong.pdf")
    let before = try Verifier.iconInfo(info(original))
    let after = try Verifier.iconInfo(before.alternate)
    precondition(!before.zhong && after.zhong)
    precondition(NSDictionary(dictionary: before.alternate).isEqual(to: info(target)))
    precondition(NSDictionary(dictionary: after.alternate).isEqual(to: info(target)))
    for key in ids {
      for field in fields + ["TISInputSourceID", "TISIntendedLanguage", "tsInputModeCharacterRepertoireKey",
                             "tsInputModeDefaultStateKey", "tsInputModeIsVisibleKey", "tsInputModePrimaryInScriptKey"] {
        var broken = original
        broken[key]?[field] = target[key == ids[0] ? ids[1] : ids[0]]?[field]
        if ["tsInputModePrimaryInScriptKey", "tsInputModeIsVisibleKey"].contains(field) { broken[key]?[field] = false }
        precondition((try? Verifier.iconInfo(info(broken))) == nil, "Accepted mismatched \(key) \(field)")
      }
    }
    var duplicate = original
    duplicate[id + ".Zhong"] = duplicate[ids[0]]
    precondition((try? Verifier.iconInfo(info(duplicate))) == nil)
    let signedFiles = ["Info.plist", "MacOS/MomongaIME", "_CodeSignature/CodeResources", "Resources/rime.pdf"]
    for development in [true, false] {
      // A stapled ticket lives next to Info.plist, separately from the resource seal.
      let names = signedFiles + (development ? [] : ["CodeResources"])
      precondition(Set(Verifier.iconFiles(development: development)) == Set(names))
      let files = Dictionary(uniqueKeysWithValues: names.map { ($0, Data($0.utf8)) })
      let encoder = PropertyListEncoder()
      let payload = try encoder.encode(files)
      let decoded = try Verifier.decodeIconFiles(payload, development: development)
      precondition(decoded == files)
      precondition((try? Verifier.decodeIconFiles(payload, development: !development)) == nil)
      for key in names {
        var invalid = files
        invalid[key] = Data()
        precondition((try? Verifier.decodeIconFiles(encoder.encode(invalid), development: development)) == nil)
        invalid[key] = nil
        precondition((try? Verifier.decodeIconFiles(encoder.encode(invalid), development: development)) == nil)
        invalid["../" + key] = Data([0x02])
        precondition((try? Verifier.decodeIconFiles(encoder.encode(invalid), development: development)) == nil)
      }
    }
    print("Icon metadata preserves both language IDs and all non-icon fields, rejects mixed icons and unexpected files")
  }

  static func run() throws {
    try checkMetadata()
    let args = CommandLine.arguments
    guard args.count > 1 else { return }
    let app = URL(fileURLWithPath: args[1])
    let arch = Verifier.Architecture(rawValue: args[2])!
    let work = URL(fileURLWithPath: args[3])
    let expected = args[4] != "none"
    precondition(Verifier.hasIconVariants(in: app) == expected)
    precondition(FileManager.default.fileExists(atPath: Verifier.iconPayload(in: app).path) == expected)
    precondition((Bundle(url: app)?.infoDictionary?["MomongaExperimentalIcons"] != nil) == expected)
    guard expected else { return }
    let identity = try Verifier.verify(app, ime: false, allowDevelopment: true, assess: false, architecture: arch)
    precondition(identity.development == (args[4] == "development"))
    for zhong in [false, true] {
      let scratch = work.appendingPathComponent(zhong ? "zhong" : "momonga")
      // The companion may still be awaiting notarization at this stage.
      let ime = try Verifier.extractIconIME(from: app, identity: identity, to: scratch, zhong: zhong, assess: false)
      let actual = try Verifier.usesZhongIcon(in: ime)
      precondition(actual == zhong)
      precondition((try? Verifier.extractIconIME(from: app, identity: identity, to: scratch, zhong: !zhong, assess: false)) == nil)
    }
    let base = work.appendingPathComponent("momonga/Momonga.app/Contents")
    let alternate = work.appendingPathComponent("zhong/Momonga.app/Contents")
    try Verifier.verifyIconExecutables(base.appendingPathComponent("MacOS/MomongaIME"),
                                       alternate.appendingPathComponent("MacOS/MomongaIME"))
    if !identity.development {
      let first = try Data(contentsOf: base.appendingPathComponent("CodeResources"))
      let second = try Data(contentsOf: alternate.appendingPathComponent("CodeResources"))
      precondition(!first.isEmpty && !second.isEmpty)
    }
    print("Both icon variants passed signed extraction and existing destinations were preserved")
  }
  #endif
}
