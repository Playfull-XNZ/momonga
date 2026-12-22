import Foundation

enum ProfilePreferencesTests {
  private typealias Profile = ProfilePreferences
  private typealias Snapshot = RimeSettingsSnapshot

  static func run() throws {
    try globals()
    try schemes()
    try typing()
    invalidProfiles()
    retired()
    print("Profile preference round trips, scheme isolation, 拼音方式 and 繁体字, allowlist and retired keys passed")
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
      "keys.capsLockAction", "keys.shiftLAction", "keys.shiftRAction", "pinyin.layout", "pinyin.traditional",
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
      precondition(applied.asciiPunctuation && applied.emojiEnabled == (target != .bundled) && applied.fullShape)
      // V2-L1-5: 雾凇's 拼音容错 too. The built-in pinyin has none.
      precondition(applied.enableCorrection == (target != .bundled))
      // 拼音方式 and 繁体字 are one setting for both 词库, outside each 词库's keys.
      precondition(applied.pinyinLayout == .full && !applied.traditional)
      if target == .scheme(.wanxiang) {
        var synced = source
        synced.pinyinLayout = .full
        synced.traditional = false
        precondition(applied == synced)
      }
      for other in [nil] + targets.filter({ $0.1 != target }).map({ Optional($0.1) }) {
        let original = Snapshot(target: other)
        let untouched = Profile.applying(scheme, to: original)
        precondition(untouched == original)
      }
      // Every pair, r ↔ l too (V2-L1-5).
      let pairs = FuzzyPinyinPair.allCases
      var kept = local
      kept.fuzzyPinyin = [.r]
      for mask in 0..<(1 << pairs.count) {
        source.fuzzyPinyin = Set(pairs.indices.filter { mask & (1 << $0) != 0 }.map { pairs[$0] })
        let values = Profile.values(source)
        let restored = Profile.applying(values, to: local)
        precondition(restored.fuzzyPinyin == source.fuzzyPinyin)
        let repeated = Profile.applying(values, to: restored)
        precondition(repeated == restored)
        precondition(Profile.applying(values, to: kept).fuzzyPinyin == restored.fuzzyPinyin)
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

  /// V2-L1-5: 拼音方式 and 繁体字 sync in every 词库. Spelling rules of the user's own (自定义)
  /// are neither shared nor replaced.
  private static func typing() throws {
    var source = Snapshot(target: .scheme(.ice))
    source.pinyinLayout = .flypy
    source.traditional = true
    let values = Profile.values(source).filter { $0.key.hasPrefix("pinyin.") }
    precondition(values == ["pinyin.layout": "flypy", "pinyin.traditional": "true"])
    checkDisplay(values)
    precondition(Profile.display("flypy", for: "pinyin.layout") == PinyinLayout.flypy.title)
    precondition(Profile.label("pinyin.traditional") == L("繁体字", "Traditional Characters"))
    precondition(Profile.label("wanxiang.fullShape") == L("万象 · 全角字符", "Wanxiang · Full-Width Characters"))
    for target in [Snapshot.Target.scheme(.wanxiang), .scheme(.ice), .bundled] {
      let applied = Profile.applying(values, to: Snapshot(target: target))
      precondition(applied.pinyinLayout == .flypy && applied.traditional)
    }
    var own = Snapshot(target: .scheme(.wanxiang))
    own.pinyinLayout = nil
    own.canEditFuzzyPinyin = false
    precondition(Profile.values(own)["pinyin.layout"] == nil)
    let kept = Profile.applying(values, to: own)
    precondition(kept.pinyinLayout == nil && kept.traditional)
    for bad in ["", "Full", "shuangpin", "nil"] { precondition(!Profile.supports("pinyin.layout", bad)) }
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
      "bundled.enableCorrection": "true", "bundled.emojiEnabled": "false", "ice.fuzzy.z": "yes", "wanxiang.fuzzy.r": "1",
      "pinyin.layout": "qwerty", "pinyin.traditional": "yes",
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

  // Keys 1.x shared that this version no longer has stay in the folder, unreported.
  private static func retired() {
    precondition(Profile.retired.isDisjoint(with: Profile.keys))
    for key in Profile.retired { precondition(!Profile.supports(key, "3")) }
  }
}
