import Foundation

enum ProfilePreferencesTests {
  private typealias Profile = ProfilePreferences
  private typealias Snapshot = RimeSettingsSnapshot

  static func run() throws {
    try globals()
    try schemes()
    invalidProfiles()
    compatibility()
    print("Profile preference round trips, scheme isolation, allowlist and 1.x compatibility passed")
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
      let applied = Profile.applying(values, to: local)
      precondition(applied.appearance == source.appearance && applied.asciiModeApps == local.asciiModeApps)
      precondition(!applied.enableCorrection && applied.fuzzyPinyin.isEmpty && applied.target == nil)
      precondition(Profile.values(applied) == values)
    }
    source.appearance.fontFace = "private-font"
    precondition(Profile.values(source)["appearance.fontFace"] == nil)
    precondition(Profile.label("appearance.accent") == L("强调色", "Accent Color"))
    // V2-W18-6: the same name as the row on 输入.
    precondition(Profile.label("wanxiang.fuzzy.z") == L("万象 · 模糊拼音 z ↔ zh", "Wanxiang · Fuzzy z ↔ zh"))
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
      source.pinyinLayout = .mspy
      source.traditional = true
      source.fullShape = true
      let scheme = Profile.values(source).filter { $0.key.hasPrefix(prefix + ".") }
      checkDisplay(scheme)
      let applied = Profile.applying(scheme, to: local)
      precondition(applied.asciiPunctuation && applied.emojiEnabled == (target != .bundled))
      // 雾凇's 拼音容错 stays on each Mac: 1.x doesn't know its key.
      precondition(applied.enableCorrection == (target == .scheme(.wanxiang)))
      // So do 拼音方式, 繁体字 and 全角字符, in every 词库.
      precondition(applied.pinyinLayout == .full && !applied.traditional && !applied.fullShape)
      // 外观's own `appearance.shape` is the candidate bar's shape, not 全角字符.
      precondition(!Profile.values(source).keys.contains {
        $0.localizedCaseInsensitiveContains("layout") || $0.contains("tradition")
          || ($0.hasPrefix(prefix + ".") && $0.localizedCaseInsensitiveContains("shape"))
      })
      if target == .scheme(.wanxiang) {
        var synced = source
        synced.pinyinLayout = .full
        synced.traditional = false
        synced.fullShape = false
        precondition(applied == synced)
      }
      for other in [nil] + targets.filter({ $0.1 != target }).map({ Optional($0.1) }) {
        let original = Snapshot(target: other)
        let untouched = Profile.applying(scheme, to: original)
        precondition(untouched == original)
      }
      // r ↔ l stays on each Mac: 1.x doesn't know its key.
      let pairs = FuzzyPinyinPair.allCases
      var kept = local
      kept.fuzzyPinyin = [.r]
      for mask in 0..<(1 << pairs.count) {
        source.fuzzyPinyin = Set(pairs.indices.filter { mask & (1 << $0) != 0 }.map { pairs[$0] })
        let values = Profile.values(source)
        let restored = Profile.applying(values, to: local)
        precondition(restored.fuzzyPinyin == source.fuzzyPinyin.subtracting([.r]))
        let repeated = Profile.applying(values, to: restored)
        precondition(repeated == restored)
        precondition(Profile.applying(values, to: kept).fuzzyPinyin == restored.fuzzyPinyin.union([.r]))
      }
      source.canEditFuzzyPinyin = false
      precondition(!Profile.values(source).keys.contains { $0.contains(".fuzzy.") })
      let preserved = Profile.applying([prefix + ".fuzzy.z": "false"], to: source)
      precondition(preserved == source)
    }
    // V2-T5-3: another Mac or an older profile may still list settings that are no
    // longer offered. They change nothing and don't stop the rest from applying.
    let mixed = Profile.applying(["ice.asciiPunctuation": "true", "wanxiang.asciiPunctuation": "false",
                                  "keys.capsLockAction": "noop", "keys.pageSize": "3", "ice.pagingKeyPreset": "brackets",
                                  "wanxiang.userDictGuardMinCommits": "3"], to: Snapshot(target: .scheme(.ice)))
    var applied = Snapshot(target: .scheme(.ice))
    applied.asciiPunctuation = true
    applied.capsLockAction = .noop
    precondition(mixed == applied)
  }

  private static func checkDisplay(_ values: [String: String]) {
    for (key, value) in values {
      precondition(Profile.label(key) != Profile.label(""))
      precondition(Profile.display(value, for: key) != Profile.display("", for: ""))
    }
  }

  // Values from other versions are skipped one by one. The rest still applies.
  private static func invalidProfiles() {
    let invalid = [
      "asciiModeApps": "private.application", "keys.hotKey": "fn", "target": "ice",
      "appearance.fontFace": "private-font", "appearance.fontPoint": "29", "appearance.mode": "unknown",
      "appearance.capsuleHeight": "21", "appearance.capsuleWidth": "601",
      "keys.pageSize": "9", "keys.capsLockAction": "invalid", "keys.shiftLAction": "clear\n",
      // ice.enableCorrection and *.fuzzy.r would stop 1.x Macs from syncing, so they aren't shared.
      "ice.enableCorrection": "true", "bundled.emojiEnabled": "false", "ice.fuzzy.z": "yes", "wanxiang.fuzzy.r": "true",
      "wanxiang.userDictGuardMinCommits": "11", "wanxiang.emojiEnabled": "1", "ice.pagingKeyPreset": "brackets",
      "appearance.future": "on",
    ]
    var expected = Snapshot()
    expected.appearance.accent = .purple
    for (key, value) in invalid {
      precondition(Profile.display(value, for: key) == L("不可用", "Unavailable"))
      precondition(!Profile.supports(key, value))
      precondition(Profile.applying(["appearance.accent": "purple", key: value], to: Snapshot()) == expected)
    }
    precondition(Profile.applying(invalid, to: Snapshot()) == Snapshot())
  }

  // A Mac still on 1.x stops syncing on any key it does not know, so 2.0 only
  // ever shares keys that 1.x understands.
  private static func compatibility() {
    var older: Set<String> = [
      "appearance.accent", "appearance.capsuleHeight", "appearance.capsulePlacement", "appearance.capsuleShowChevron",
      "appearance.capsuleWidth", "appearance.fontFace", "appearance.fontPoint", "appearance.glass",
      "appearance.hideMenuStatusIcon", "appearance.hideStatusPopup", "appearance.mode", "appearance.shape",
      "keys.capsLockAction", "keys.pageSize", "keys.shiftLAction", "keys.shiftRAction", "wanxiang.backtickMiddleDot",
      "wanxiang.contextReorderEnabled", "wanxiang.contextualSuggestions", "wanxiang.enableCorrection",
      "wanxiang.userDictGuardMinCommits",
    ]
    for prefix in ["wanxiang", "ice", "bundled"] {
      older.formUnion([prefix + ".asciiPunctuation", prefix + ".pagingKeyPreset"])
      older.formUnion(["z", "c", "s", "n", "f", "an", "en", "inIng"].map { prefix + ".fuzzy." + $0 })
      if prefix != "bundled" { older.insert(prefix + ".emojiEnabled") }
    }
    precondition(Set(Profile.keys).isSubset(of: older), "A new shared setting would stop 1.x Macs from syncing")
    precondition(Profile.retired.isSubset(of: older) && Profile.retired.isDisjoint(with: Profile.keys))
  }
}
