import Foundation

enum ProfilePreferencesTests {
  private typealias Profile = ProfilePreferences
  private typealias Snapshot = RimeSettingsSnapshot

  static func run() throws {
    try globals()
    try schemes()
    try invalidProfiles()
    print("Profile preference round trips, scheme isolation and allowlist passed")
  }

  private static func globals() throws {
    var source = Snapshot()
    source.asciiModeApps = ["private.application"]
    source.enableCorrection = true
    source.fuzzyPinyin = [.z]
    source.appearance.capsuleHeight = 48
    source.appearance.capsuleWidth = 240
    source.appearance.capsulePlacement = "inline_right"
    source.appearance.capsuleShowChevron = false
    source.appearance.fontFace = "PingFangSC-Medium"
    source.appearance.fontPoint = 28
    source.appearance.hideStatusPopup = false
    source.appearance.hideMenuStatusIcon = false
    source.appearance.mode = .dark
    source.appearance.glass = .clear
    source.appearance.shape = .rounded
    source.capsLockAction = .noop
    source.shiftLAction = .clear
    source.shiftRAction = .inlineAscii
    let expected: Set<String> = [
      "appearance.capsuleHeight", "appearance.capsuleWidth", "appearance.capsulePlacement",
      "appearance.capsuleShowChevron", "appearance.fontFace", "appearance.fontPoint",
      "appearance.hideStatusPopup", "appearance.hideMenuStatusIcon",
      "appearance.mode", "appearance.glass", "appearance.shape", "appearance.accent",
      "keys.capsLockAction", "keys.shiftLAction", "keys.shiftRAction",
    ]
    var local = Snapshot()
    local.asciiModeApps = ["local.application"]
    for accent in CandidateAppearance.Accent.allCases {
      source.appearance.accent = accent
      let values = Profile.values(source)
      precondition(Set(values.keys) == expected && !values.values.contains("private.application"))
      checkDisplay(values)
      let applied = try Profile.applying(values, to: local)
      precondition(applied.appearance == source.appearance && applied.asciiModeApps == local.asciiModeApps)
      precondition(!applied.enableCorrection && applied.fuzzyPinyin.isEmpty && applied.target == nil)
      precondition(Profile.values(applied) == values)
    }
    source.appearance.fontFace = "private-font"
    precondition(Profile.values(source)["appearance.fontFace"] == nil)
    precondition(Profile.label("appearance.accent") == L("强调色", "Accent Color"))
    precondition(Profile.display("purple", for: "appearance.accent") == L("紫色", "Purple"))
    precondition(Profile.display("true", for: "appearance.hideStatusPopup") == L("关闭", "Off"))
    precondition(Profile.display("false", for: "appearance.hideMenuStatusIcon") == L("开启", "On"))
  }

  private static func schemes() throws {
    let targets: [(String, Snapshot.Target)] = [
      ("ice", .scheme(.ice)), ("wanxiang", .scheme(.wanxiang)), ("bundled", .bundled),
    ]
    for (prefix, target) in targets {
      let local = Snapshot(target: target)
      var source = local
      source.asciiPunctuation = true
      source.emojiEnabled = true
      source.enableCorrection = true
      source.contextReorderEnabled = true
      source.contextualSuggestions = true
      source.backtickMiddleDot = true
      let scheme = Profile.values(source).filter { $0.key.hasPrefix(prefix + ".") }
      checkDisplay(scheme)
      let applied = try Profile.applying(scheme, to: local)
      precondition(applied.asciiPunctuation && applied.emojiEnabled == (target != .bundled))
      precondition(applied.enableCorrection == (target == .scheme(.wanxiang)))
      if target == .scheme(.wanxiang) { precondition(applied == source) }
      for other in [nil] + targets.filter({ $0.1 != target }).map({ Optional($0.1) }) {
        let original = Snapshot(target: other)
        let untouched = try Profile.applying(scheme, to: original)
        precondition(untouched == original)
      }
      let pairs = FuzzyPinyinPair.allCases
      for mask in 0..<(1 << pairs.count) {
        source.fuzzyPinyin = Set(pairs.indices.filter { mask & (1 << $0) != 0 }.map { pairs[$0] })
        let values = Profile.values(source)
        let restored = try Profile.applying(values, to: local)
        precondition(restored.fuzzyPinyin == source.fuzzyPinyin)
        let repeated = try Profile.applying(values, to: restored)
        precondition(repeated == restored)
      }
      source.canEditFuzzyPinyin = false
      precondition(!Profile.values(source).keys.contains { $0.contains(".fuzzy.") })
      let preserved = try Profile.applying([prefix + ".fuzzy.z": "false"], to: source)
      precondition(preserved == source)
    }
    // V2-T5-3: another Mac or an older profile may still list settings that are no
    // longer offered. They change nothing and must not stop the rest from applying.
    let mixed = try Profile.applying(["ice.asciiPunctuation": "true", "wanxiang.asciiPunctuation": "false",
                                      "keys.pageSize": "3", "ice.pagingKeyPreset": "brackets",
                                      "wanxiang.userDictGuardMinCommits": "11"], to: Snapshot(target: .scheme(.ice)))
    var punctuated = Snapshot(target: .scheme(.ice))
    punctuated.asciiPunctuation = true
    precondition(mixed == punctuated)
  }

  private static func checkDisplay(_ values: [String: String]) {
    for (key, value) in values {
      precondition(Profile.label(key) != Profile.label(""))
      precondition(Profile.display(value, for: key) != Profile.display("", for: ""))
    }
  }

  private static func invalidProfiles() throws {
    let invalid = [
      "asciiModeApps": "private.application", "keys.hotKey": "fn", "target": "ice",
      "appearance.fontFace": "private-font", "appearance.fontPoint": "29", "appearance.mode": "unknown",
      "appearance.capsuleHeight": "21", "appearance.capsuleWidth": "601",
      "keys.capsLockAction": "invalid", "keys.shiftLAction": "clear\n",
      "ice.enableCorrection": "true", "bundled.emojiEnabled": "false", "ice.fuzzy.z": "yes",
      "wanxiang.emojiEnabled": "1",
    ]
    for (key, value) in invalid {
      precondition(Profile.display(value, for: key) == L("不可用", "Unavailable"))
      do {
        _ = try Profile.applying(["appearance.accent": "purple", key: value], to: Snapshot())
        preconditionFailure("Invalid setting accepted: " + key)
      } catch {
        precondition(!error.localizedDescription.contains(key))
      }
    }
  }
}
