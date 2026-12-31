import Foundation

enum Properties {
  @MainActor static func run(home: URL) async throws {
    let root = home.appendingPathComponent("properties")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try dictionaries()
    try schemes()
    try snapshots(root)
    try await pinyinPreferences(home)
    try await appearanceReset(home)
    try installation(root)
    try schemeRemoval(root)
    try wanxiangReceipt(root)
    try rollback(root)
    await concurrentMutations()
    try providers()
    try usage(root)
    print("Dictionary, patch, snapshot, install, provider and usage properties passed")
  }

  private static func dictionaries() throws {
    for nl in ["\n", "\r\n", "\r"] {
      for indent in ["", "  ", "    "] {
        for quote in ["", "'", "\""] {
          let name = quote + "personal" + quote
          let block = nl + indent + "- base"
          for (list, already) in [(block, false), (block + nl + indent + "- " + name, true),
                                  (" [base, " + name + "]", true), (" [base,]", false), (" []", false)] {
            for body in ["", "小飞鼠\txiao fei shu\t1", "import_tables: []\n...\n- personal"] {
              let tail = ["other:", "  - personal", "...", body].joined(separator: nl)
              let source = "---" + nl + "import_tables:" + list + " # 🐿" + nl + tail
              let once = try PersonalDictionary.integrated(source)
              let twice = try PersonalDictionary.integrated(once)
              precondition(once == twice && once.hasSuffix(tail), "Non-idempotent import: \(source)")
              precondition((once == source) == already, "Wrong import scope: \(source)")
              if !already {
                let expected = list.hasPrefix(nl) ? nl + indent + "- personal" + list
                  : list == " []" ? " [personal]" : " [base,personal]"
                precondition(once == "---" + nl + "import_tables:" + expected + " # 🐿" + nl + tail)
              }
            }
          }
        }
      }
    }
  }

  private static func schemes() throws {
    for target in PinyinScheme.allCases {
      for installed in [true, false] {
        for optIn in [true, false] {
          let plan = target.steps(installed: installed, downloadGrammar: optIn)
          precondition(plan.contains(.wanxiangGrammar) == (!installed && target == .wanxiang && optIn))
          precondition((plan == [.switchScheme]) == installed)
          precondition((plan == [.icePinyin]) == (!installed && target == .ice))
        }
      }
      for nl in ["\n", "\r\n"] {
        for indent in ["  ", "    "] {
          for quote in ["", "'", "\""] {
            let sibling = "other:" + nl + indent + "grammar/language: null" + nl + indent + "schema_list: [{schema: custom}]"
            let prefix = "patch:  # 设置" + nl + indent + "unrelated:" + nl + indent + indent + "grammar/language: null" + nl
            for entry in [" [{schema: VALUE}]", nl + indent + "- schema: VALUE", nl + indent + indent + "- schema: VALUE"] {
              let list = indent + quote + "schema_list" + quote + ":" + entry + "  # 中文 🚀" + nl
              func fixture(_ scheme: PinyinScheme) -> String {
                prefix + list.replacingOccurrences(of: "VALUE", with: quote + scheme.id + quote) + sibling
              }
              for old in PinyinScheme.allCases {
                let src = fixture(old)
                let result = try target.selecting(in: src)
                precondition(PinyinScheme.selectedInPatch(result) == target && result == fixture(target), "\(src)")
                let restored = try old.selecting(in: result)
                let stripped = try PinyinScheme.removingSelection(in: result)
                precondition(src == restored && stripped == prefix + sibling)
              }
            }
            for level in [indent, indent + indent] {
              let list = indent + quote + "schema_list" + quote + ":" + nl + level + "- schema: wanxiang" + nl
              for extra in ["", level + "- schema: stroke" + nl] {
                let src = prefix + list + level + "  name: 万象" + nl + extra + sibling
                precondition(PinyinScheme.selectedInPatch(src) == nil)
                precondition((try? target.selecting(in: src)) == nil)
                precondition((try? PinyinScheme.removingSelection(in: src)) == nil)
              }
            }
            let base = prefix + sibling
            let disabled = try PinyinScheme.configuringGrammar(in: base, installed: false)
            let repeatDisable = try PinyinScheme.configuringGrammar(in: disabled, installed: false)
            let restored = try PinyinScheme.configuringGrammar(in: disabled, installed: true)
            precondition(disabled != base && disabled == repeatDisable && restored == base, "\(base)")
            // 长句增强's model patch touches only its own direct entries, look-alikes elsewhere stay.
            let nested = prefix + indent + indent + "translator/max_sentences: 5" + nl + sibling
              + nl + indent + "lm_rerank/model: elsewhere"
            let untouched = try PinyinScheme.configuringLanguageModel(in: nested, installed: false)
            precondition(untouched == nested)
            for report in [false, true] {
              let on = try PinyinScheme.configuringLanguageModel(in: nested, installed: true, report: report)
              let again = try PinyinScheme.configuringLanguageModel(in: on, installed: true, report: report)
              let other = try PinyinScheme.configuringLanguageModel(in: on, installed: true, report: !report)
              let off = try PinyinScheme.configuringLanguageModel(in: other, installed: false)
              precondition(on != nested && again == on && other != on && off == nested, "\(nested)")
              precondition(on.contains(nl + indent + "'engine/filters/@before 00': lm_rerank_filter  # Momonga" + nl)
                && on.contains("lm_rerank/report: true") == report, on)
              // V2.1-ICE-1: 雾凇's lines also name its character table, 万象's never do: its file is
              // what it was before 雾凇 had them. Going from one to the other adds or takes only that line.
              let wanxiangOn = try PinyinScheme.configuringLanguageModel(in: nested, installed: true, characters: nil, report: report)
              let iceOn = try PinyinScheme.configuringLanguageModel(in: nested, installed: true,
                                                                   characters: PinyinScheme.ice.languageModelCharacters, report: report)
              let iceAgain = try PinyinScheme.configuringLanguageModel(in: iceOn, installed: true,
                                                                      characters: PinyinScheme.ice.languageModelCharacters, report: report)
              let back = try PinyinScheme.configuringLanguageModel(in: iceOn, installed: true, characters: nil, report: report)
              let fromWanxiang = try PinyinScheme.configuringLanguageModel(in: wanxiangOn, installed: true,
                                                                          characters: PinyinScheme.ice.languageModelCharacters, report: report)
              let iceOff = try PinyinScheme.configuringLanguageModel(in: iceOn, installed: false, characters: PinyinScheme.ice.languageModelCharacters)
              let table = nl + indent + "lm_rerank/characters: momonga_ice/cn_dicts/8105.dict.yaml  # Momonga" + nl
              precondition(wanxiangOn == on && !on.contains("lm_rerank/characters") && iceOn.contains(table), iceOn)
              precondition(iceAgain == iceOn && back == on && fromWanxiang == iceOn && iceOff == nested, iceOn)
              precondition(iceOn.replacingOccurrences(of: table, with: nl) == on, iceOn)
            }
          }
        }
      }
    }
  }

  private static func snapshots(_ home: URL) throws {
    let root = home.appendingPathComponent("Library/Rime")
    let build = root.appendingPathComponent("build")
    try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
    let reader = RimeConfigManager(home: home, request: { false })
    let theme = root.appendingPathComponent("squirrel.custom.yaml")
    let mtime = Date(timeIntervalSince1970: 1_600_000_000)
    for width in [100, 240, 390, 391, 390, 600, 999] {
      for indent in ["  ", "    "] {
        let text = ["patch:", indent + "style/capsule_width: 300", indent + "style/capsule_width: \(width) # final",
                    indent + "style/font_face: \"A # B\" # face", indent + "app_options/org.app/ascii_mode: true",
                    indent + "app_options/org.app/ascii_mode: false", indent + "custom:",
                    indent + indent + "app_options/com.nested/ascii_mode: true",
                    "other:", indent + "app_options/com.sibling/ascii_mode: true"].joined(separator: "\r\n")
        try Data(text.utf8).write(to: theme)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: theme.path)
        let native = CandidateAppearance(capsuleWidth: width, fontFace: "A # B")
        precondition(reader.saveAppearance(native))
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: CandidateAppearance.url(in: home).path)
        let s = reader.loadSnapshot()
        precondition(s == reader.loadSnapshot() && s.appearance.fontFace == "A # B" && s.asciiModeApps.isEmpty)
        precondition(s.appearance.capsuleWidth == min(600, max(240, width)))
      }
    }
    for id in ["org.app.a", "org.app.b", "org.app.a"] {
      try Data("patch:\n  app_options/\(id)/ascii_mode: true\n".utf8).write(to: theme)
      try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: theme.path)
      precondition(reader.loadSnapshot().asciiModeApps == [id])
    }
    // Hold the URL and YAML fixed. A previously read URL can cache the old file size.
    let file = CandidateAppearance.url(in: home)
    let first = CandidateAppearance(capsuleWidth: 390)
    let second = CandidateAppearance(capsuleWidth: 391)
    let bytes = try JSONEncoder().encode(first)
    let limit = bytes + Data(repeating: 32, count: 16_384 - bytes.count)
    let states: [(Data?, CandidateAppearance?)] = [
      (bytes, first), (try JSONEncoder().encode(second), second), (Data(count: bytes.count), nil),
      (limit, first), (limit + Data([32]), nil), (nil, nil)
    ]
    // Every ordered pair, including damage, deletion and recovery, at the same mtime.
    for options: Data.WritingOptions in [[], .atomic] {
      for before in states {
        for after in states {
          for (content, expected) in [before, after] {
            if let content {
              try content.write(to: file, options: options)
              try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)
            } else if FileManager.default.fileExists(atPath: file.path) {
              try FileManager.default.removeItem(at: file)
            }
            precondition((try? CandidateAppearance.read(from: file)) == expected)
            let current = reader.loadSnapshot()
            precondition(current.appearance == (expected ?? CandidateAppearance()))
            precondition(current.asciiModeApps == ["org.app.a"] && current == reader.loadSnapshot())
          }
        }
      }
    }
    let target = home.appendingPathComponent("linked.json")
    try bytes.write(to: target)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
    precondition((try? CandidateAppearance.read(from: file)) == nil)
    precondition(reader.loadSnapshot().appearance == CandidateAppearance())
    try FileManager.default.removeItem(at: file)
    try bytes.write(to: file)
    precondition(reader.loadSnapshot().appearance == first)

    // Compiled fallbacks ignore siblings and comments. Each explicit preference wins independently.
    let custom = root.appendingPathComponent("default.custom.yaml")
    for nl in ["\n", "\r\n"] {
      let compiled = ["other:", "  Shift_L: noop", "  page_size: 3", "ascii_composer:", "  switch_key:",
                      "    Shift_L: # skip", "    Shift_L: 'inline_ascii' # 左", "    Shift_L: noop",
                      "    Shift_R: clear", "  other:", "    Caps_Lock: clear", "menu:", "  page_size: 9",
                      "  page_size: 4", "switch_key:", "  Caps_Lock: noop"].joined(separator: nl)
      try Data(compiled.utf8).write(to: build.appendingPathComponent("default.yaml"))
      for mask in 0..<16 {
        let overrides = ["menu/page_size: 5", "ascii_composer/switch_key/Shift_L: clear",
                         "ascii_composer/switch_key/Shift_R: noop", "ascii_composer/switch_key/Caps_Lock: commit_text"]
        let patch = overrides.indices.filter { mask & (1 << $0) != 0 }.map { "  " + overrides[$0] }
        try Data((["patch:"] + patch).joined(separator: nl).utf8).write(to: custom)
        let s = reader.loadSnapshot()
        precondition(s.appearance == first)
        precondition(s.shiftLAction == (mask & 2 != 0 ? .clear : .inlineAscii))
        precondition(s.shiftRAction == (mask & 4 != 0 ? .noop : .clear))
        precondition(s.capsLockAction == (mask & 8 != 0 ? .commitText : .noop))
      }
    }
    try FileManager.default.removeItem(at: custom)
    for scheme in PinyinScheme.allCases {
      try Data("patch:\n  switches/@3/reset: \(scheme == .ice ? 0 : 1)\n".utf8)
        .write(to: root.appendingPathComponent(scheme.id + ".custom.yaml"))
      try Data().write(to: build.appendingPathComponent(scheme.id + ".schema.yaml"))
    }
    for scheme in [PinyinScheme.ice, .wanxiang, .ice] {
      try Data("schema_list:\n  - schema: \(scheme.id)\n".utf8).write(to: build.appendingPathComponent("default.yaml"))
      precondition(reader.loadSnapshot().emojiEnabled == (scheme == .wanxiang))
    }
    let artifact = build.appendingPathComponent("momonga_ice.schema.yaml")
    try FileManager.default.removeItem(at: artifact)
    precondition(reader.loadSnapshot().emojiEnabled)
    try Data().write(to: artifact)
    precondition(!reader.loadSnapshot().emojiEnabled)
  }

  private static func pinyinPreferences(_ testHome: URL) async throws {
    let fm = FileManager.default
    let home = testHome.appendingPathComponent("properties/pinyin-\(UUID())")
    let root = home.appendingPathComponent("Library/Rime")
    let build = root.appendingPathComponent("build")
    try fm.createDirectory(at: build, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: home) }
    try fm.createSymbolicLink(at: home.appendingPathComponent("Library/Input Methods"),
                              withDestinationURL: testHome.appendingPathComponent("Library/Input Methods"))
    let manager = RimeConfigManager(home: home, request: { true })
    // Where each 词库 lists ascii_punct and full_shape; `schemes` checks them in the real ones.
    let samples: [(id: String, target: RimeSettingsSnapshot.Target, punctuation: Int, shape: Int, pairs: Set<FuzzyPinyinPair>)] = [
      ("wanxiang", .scheme(.wanxiang), 1, 2, [.z, .an]),
      ("momonga_ice", .scheme(.ice), 1, 4, [.n, .f]),
      ("luna_pinyin_simp", .bundled, 3, 1, FuzzyPinyinPair.recommended)
    ]
    func patch(_ id: String) -> URL { root.appendingPathComponent(id + ".custom.yaml") }
    func contents(_ id: String) throws -> String { try String(contentsOf: patch(id), encoding: .utf8) }
    func activate(_ id: String) throws {
      let compiled = """
      schema_list:
        - schema: \(id)
      menu:
        page_size: 8
      ascii_composer:
        switch_key:
          Shift_L: inline_ascii
          Shift_R: commit_text
          Caps_Lock: clear
      """
      try Data(compiled.utf8).write(to: build.appendingPathComponent("default.yaml"))
    }
    let defaults = "patch:\n  menu/page_size: 8  # retained\n  menu/alternative_select_keys: abcdefgh\n"
    let frontend = "patch:\n  app_options/org.example/ascii_mode: true  # per-app\n"
    let unrelated = "  translator/max_phrase_length: 7  # retained\n"
    try Data(defaults.utf8).write(to: patch("default"))
    try Data(frontend.utf8).write(to: patch("squirrel"))
    for sample in samples {
      try Data("schema:\n  schema_id: \(sample.id)\n".utf8)
        .write(to: build.appendingPathComponent(sample.id + ".schema.yaml"))
      try Data(("patch:\n" + unrelated).utf8).write(to: patch(sample.id))
    }

    for sample in samples {
      let id = sample.id
      let untouched = ["default", "squirrel"] + samples.map(\.id).filter { $0 != id }
      let before = try untouched.map(contents)
      try activate(id)
      let initial = manager.loadSnapshot()
      precondition(initial.target == sample.target && initial.supportsPinyinOptions)
      precondition(initial.canEditFuzzyPinyin && initial.fuzzyPinyin.isEmpty && !initial.asciiPunctuation && !initial.fullShape)
      precondition(initial.shiftLAction == .inlineAscii && initial.shiftRAction == .commitText && initial.capsLockAction == .clear)
      precondition(initial.emojiEnabled == (sample.target == .scheme(.ice)) && !initial.enableCorrection)

      var draft = initial
      draft.fuzzyPinyin = sample.pairs
      draft.asciiPunctuation = true
      draft.fullShape = true
      if sample.target != .bundled { draft.emojiEnabled.toggle() }
      // 拼音容错: 万象 has its own key. 雾凇's typo rules go first in the list 模糊拼音 uses.
      if sample.target != .bundled { draft.enableCorrection = true }
      let enabled = await manager.saveAndReload(draft)
      let written = try contents(id)
      precondition(enabled && written.contains("switches/@\(sample.punctuation)/reset: 1"))
      precondition(written.contains("speller/algebra/+: [") && written.contains(unrelated))
      let rules = sample.target == .scheme(.ice) ? IcePinyin.correction : []
      precondition(written.contains("speller/algebra/+: " + FuzzyPinyinPair.encode(sample.pairs, correction: rules)! + "\n"))
      precondition(written.contains("translator/enable_correction: true") == (sample.target == .scheme(.wanxiang)))
      // 英文标点 and 全角字符 at their own places, and emoji wherever the 词库 has it.
      var switches = ["switches/@\(sample.punctuation)/reset": "1", "switches/@\(sample.shape)/reset": "1"]
      if sample.target != .bundled { switches["switches/@3/reset"] = draft.emojiEnabled ? "1" : "0" }
      precondition(RimePatchText.values(in: written).filter { $0.key.hasPrefix("switches/") } == switches)
      precondition(RimeConfigManager.fullShapeKey(sample.target) == "switches/@\(sample.shape)/reset")
      let fresh = RimeConfigManager(home: home, request: { true }).loadSnapshot()
      precondition(fresh == draft && manager.loadSnapshot() == fresh)
      precondition((try? untouched.map(contents)) == before, "Pinyin edits changed unrelated settings or pinned Shift defaults")

      // Settings for a scheme that isn't active, such as one still downloading, go
      // to its own file only. The active scheme and the shared files stay as they were.
      for next in samples where next.target != sample.target {
        try activate(next.id)
        var other = manager.snapshot(for: sample.target)
        precondition(other.target == sample.target && other.asciiPunctuation && other.canEditFuzzyPinyin)
        other.fuzzyPinyin = [.inIng]
        let accepted = await manager.saveAndReload(other)
        let saved = manager.snapshot(for: sample.target)
        precondition(accepted && saved.fuzzyPinyin == [.inIng] && saved.enableCorrection == other.enableCorrection)
        precondition((try? untouched.map(contents)) == before, "Settings for \(id) changed \(next.id)")
      }
      try activate(id)
      let back = await manager.saveAndReload(draft)
      precondition(back && manager.loadSnapshot() == fresh)
      let disabled = await manager.saveAndReload(initial)
      let restored = try contents(id)
      precondition(disabled && !restored.contains("speller/algebra/+") && restored.contains(unrelated))
      // Turned off, a switch Momonga turned on says 0, so the 词库's own default can't turn it back on.
      precondition(RimePatchText.values(in: restored)["switches/@\(sample.shape)/reset"] == "0")
      precondition(manager.loadSnapshot() == initial)

      // A hand-written list must survive unrelated edits even when it contains valid Rime rules.
      let custom = sample.target == .bundled
        ? "  'speller/algebra/+': ['derive/^zh/z/']  # personal\n"
        : "  speller/algebra/+:\n    - 'derive/^zh/z/'  # personal\n"
      try Data(("patch:\n" + custom + unrelated).utf8).write(to: patch(id))
      let overwritten = await manager.saveAndReload(draft)
      precondition(!overwritten && (try? contents(id)) == "patch:\n" + custom + unrelated)
      var manual = manager.loadSnapshot()
      precondition(!manual.canEditFuzzyPinyin && manual.fuzzyPinyin.isEmpty)
      manual.asciiPunctuation = true
      let saved = await manager.saveAndReload(manual)
      let preserved = try contents(id)
      precondition(saved && preserved.contains(custom) && preserved.contains(unrelated))
      precondition(manager.loadSnapshot() == manual && (try? untouched.map(contents)) == before)
      // Keep this scheme editable, so later stale writes cannot fail just because of a custom list.
      try Data(restored.utf8).write(to: patch(id))
    }

    // Changing one Shift key must not pin its sibling or replace the user's own annotation.
    let left = "  ascii_composer/switch_key/Shift_L: clear  # left key\n"
    try Data((defaults + left).utf8).write(to: patch("default"))
    var keys = manager.loadSnapshot()
    precondition(keys.shiftLAction == .clear && keys.shiftRAction == .commitText)
    keys.shiftRAction = .noop
    let saved = await manager.saveAndReload(keys)
    let updated = try contents("default")
    precondition(saved && updated.contains(left) && updated.contains("Shift_R: noop") && !updated.contains("Caps_Lock"))
    precondition(manager.loadSnapshot() == keys)
  }

  private static func appearanceFormats(_ home: URL, original: CandidateAppearance) async throws {
    let manager = RimeConfigManager(home: home, request: { preconditionFailure("Unexpected deployment") })
    let defaults = CandidateAppearance()
    precondition(defaults.mode == .system && defaults.accent == .system)
    precondition(defaults.shape == .capsule && defaults.glass == .regular)

    // The first native preferences file predates color, shape and glass controls.
    let legacy = Data("""
    {"capsulePlacement":"inline_right","capsuleWidth":550,"capsuleHeight":31,
     "fontFace":"A # B","fontPoint":20,"capsuleShowChevron":false,
     "hideMenuStatusIcon":false,"hideStatusPopup":false}
    """.utf8)
    let file = CandidateAppearance.url(in: home)
    let fm = FileManager.default
    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try legacy.write(to: file)
    manager.migrateAppearanceIfNeeded()
    // The file names no accent, so it keeps the blue it was shown in.
    var shown = original
    shown.accent = .blue
    precondition(manager.loadSnapshot().appearance == shown)

    let fixture = home.appendingPathComponent("legacy")
    let backup = home.appendingPathComponent("legacy.zip")
    try fm.createDirectory(at: fixture.appendingPathComponent("app"), withIntermediateDirectories: true)
    try legacy.write(to: fixture.appendingPathComponent("app/CandidateAppearance.json"))
    try ReleaseVerifier.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", fixture.path, backup.path])

    var next = original
    for mode in CandidateAppearance.Mode.allCases {
      for shape in CandidateAppearance.Shape.allCases {
        for glass in CandidateAppearance.Glass.allCases {
          for accent in CandidateAppearance.Accent.allCases {
            next.mode = mode
            next.shape = shape
            next.glass = glass
            next.accent = accent
            precondition(manager.saveAppearance(next) && manager.loadSnapshot().appearance == next)
          }
        }
      }
    }
    var old = try JSONSerialization.jsonObject(with: legacy) as! [String: Any]
    old["accent"] = "custom"
    for (rgb, expected) in [(0x007AFF, CandidateAppearance.Accent.blue), (0xFCDD42, .yellow),
                            (0xE59320, .orange), (0x888888, .graphite), (0x1000000, .blue)] {
      old["customRGB"] = rgb
      let decoded = try JSONDecoder().decode(CandidateAppearance.self, from: JSONSerialization.data(withJSONObject: old))
      var migrated = original
      migrated.accent = expected
      precondition(decoded == migrated)
      let rewritten = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as! [String: Any]
      precondition(rewritten["customRGB"] == nil && rewritten["accent"] as? String == expected.rawValue)
    }
    let preview = try manager.previewBackup(from: backup, current: AppSettings())
    precondition(!preview.hasAppSettings && !preview.details.isEmpty)
    _ = try await manager.restoreBackup(preview).get()
    precondition(manager.loadSnapshot().appearance == shown)
    precondition(!fm.fileExists(atPath: home.appendingPathComponent("Library/Rime").path))
  }

  private static func appearanceReset(_ testHome: URL) async throws {
    let home = testHome.appendingPathComponent("properties/appearance")
    let root = home.appendingPathComponent("Library/Rime")
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let manager = RimeConfigManager(home: home, request: { true })
    let independent = RimeConfigManager(home: home, request: { preconditionFailure("Unexpected deployment") })
    let theme = root.appendingPathComponent("squirrel.custom.yaml")
    let defaults = root.appendingPathComponent("default.custom.yaml")
    let file = CandidateAppearance.url(in: home)
    let stock = RimeSettingsSnapshot()
    let migrated = CandidateAppearance(capsulePlacement: "inline_right", capsuleWidth: 550,
                                       capsuleHeight: 31, fontFace: "A # B", fontPoint: 20,
                                       capsuleShowChevron: false, hideMenuStatusIcon: false, hideStatusPopup: false)
    try await appearanceFormats(home.appendingPathComponent("formats"), original: migrated)
    var chosen = migrated
    chosen.mode = .dark
    chosen.accent = .orange
    chosen.shape = .rounded
    chosen.glass = .dense
    precondition(stock.isAppearanceAtDefault && manager.loadSnapshot().isAppearanceAtDefault)
    let nativeHome = home.appendingPathComponent("only-appearance")
    let native = RimeConfigManager(home: nativeHome, request: { preconditionFailure("Unexpected deployment") })
    let archive = nativeHome.appendingPathComponent("appearance.zip")
    precondition(native.saveAppearance(chosen))
    let count = try native.exportBackup(to: archive).get()
    precondition(count == 1 && native.saveAppearance(stock.appearance))
    let preview = try native.previewBackup(from: archive, current: AppSettings())
    let result = try await native.restoreBackup(preview).get()
    precondition(!result.restoredAppSettings && native.loadSnapshot().appearance == chosen)
    precondition(!fm.fileExists(atPath: nativeHome.appendingPathComponent("Library/Rime").path))
    let saved = try Data(contentsOf: archive)
    let prefs = CandidateAppearance.url(in: nativeHome)
    let unknown = try String(contentsOf: prefs, encoding: .utf8).replacingOccurrences(of: "dense", with: "unknown")
    for damaged in [Data(unknown.utf8), Data("{".utf8), Data(count: 16_385)] {
      try damaged.write(to: prefs, options: .atomic)
      precondition(CandidateAppearance.load(in: nativeHome) == CandidateAppearance())
      if case .success = native.exportBackup(to: archive) { preconditionFailure("Invalid appearance exported") }
      precondition((try? Data(contentsOf: archive)) == saved && (try? Data(contentsOf: prefs)) == damaged)
    }
    try chosen.save(in: nativeHome)
    let legacy = """
    patch:
        style/+:
            capsule: false
            capsule_placement: right
            capsule_width: 450
            capsule_height: 31
            font_face: "A # B" # font
            font_point: 20
            capsule_show_chevron: false
            text_orientation: vertical
            candidate_list_layout: stacked
        'style/capsule_width': 550
        status_icon:
            show: true
        show_notifications_when: appropriate
        preset_color_schemes:
            night:
                font_point: 25
        app_options/org.example/ascii_mode: true
    """
    try Data(legacy.utf8).write(to: theme)
    // Migration is explicit at first launch, never part of loading a snapshot.
    precondition(manager.loadSnapshot().isAppearanceAtDefault)
    independent.migrateAppearanceIfNeeded()
    precondition(manager.loadSnapshot().appearance == migrated)
    try fm.removeItem(at: file)
    manager.migrateAppearanceIfNeeded()
    precondition(manager.loadSnapshot().isAppearanceAtDefault)
    precondition((try? Data(contentsOf: theme)) == Data(legacy.utf8))

    // Saving, resetting and loading work without a validator, even if the
    // underlying Rime theme has unsupported YAML, CRLF or duplicate patches.
    for source in [legacy, legacy.replacingOccurrences(of: "\n", with: "\r\n"),
                   "patch: {style/color_scheme: day, unrelated: true}",
                   "patch:\n  style: {color_scheme: day, unrelated: true}",
                   "patch:\n  style/color_scheme: day\npatch:\n  unrelated: true"] {
      try Data(source.utf8).write(to: theme)
      precondition(independent.saveAppearance(chosen))
      precondition(manager.loadSnapshot().appearance == chosen)
      precondition(independent.saveAppearance(stock.appearance) && manager.loadSnapshot().isAppearanceAtDefault)
      precondition((try? Data(contentsOf: theme)) == Data(source.utf8))
      precondition(!fm.fileExists(atPath: defaults.path))
    }

    for (key, value) in [("capsule", "false"), ("color_scheme", "day"), ("color_scheme_dark", "night"),
                         ("capsule_item_padding_x", "18"), ("label_font_point", "12"),
                         ("text_orientation", "vertical"), ("alpha", "0"), ("inline_preedit", "false")] {
      for quote in ["", "'", "\""] {
        let field = quote + "style/" + key + quote
        try Data("patch:\n  \(field): \(value)\n".utf8).write(to: theme)
        precondition(manager.loadSnapshot().isAppearanceAtDefault)
      }
    }

    try fm.createSymbolicLink(at: home.appendingPathComponent("Library/Input Methods"),
                              withDestinationURL: testHome.appendingPathComponent("Library/Input Methods"))
    try Data(legacy.utf8).write(to: theme)
    for suffix in ["", "/+"] {
      try Data("patch:\n  menu\(suffix):\n    alternative_select_keys: abc\n  other: 1\n".utf8).write(to: defaults)
      var draft = manager.loadSnapshot()
      draft.capsLockAction = .noop
      precondition(draft.isAppearanceAtDefault && independent.saveAppearance(chosen))
      let saved = await manager.saveAndReload(draft)
      let menu = try String(contentsOf: defaults, encoding: .utf8)
      precondition(saved && menu.contains("  menu\(suffix):\n    alternative_select_keys: abc\n"))
      precondition(menu.contains("  ascii_composer/switch_key/Caps_Lock: noop\n") && menu.contains("  other: 1\n"))
      precondition(manager.loadSnapshot().appearance == chosen)
      precondition(independent.saveAppearance(CandidateAppearance()))
      precondition(manager.loadSnapshot().capsLockAction == .noop)
      precondition((try? Data(contentsOf: theme)) == Data(legacy.utf8))
    }

    precondition(manager.saveAppearance(chosen))
    let failing = RimeConfigManager(home: home, request: {
      precondition(!independent.saveAppearance(CandidateAppearance(fontPoint: 24)))
      return false
    })
    let failed = await failing.saveAndReload(stock, resetting: .all)
    let previous = manager.loadSnapshot()
    precondition(!failed && previous.appearance == chosen && previous.capsLockAction == .noop)
    let full = await manager.saveAndReload(stock, resetting: .all)
    let fresh = manager.loadSnapshot()
    precondition(full && fresh.isAppearanceAtDefault && fresh.capsLockAction != .noop && fresh.asciiModeApps.isEmpty)
    let source = try String(contentsOf: theme, encoding: .utf8)
    precondition(source.contains("capsule: false") && source.contains("'style/capsule_width': 550"))

    // Simulate an unwritable preferences file. Even after a successful Rime
    // deployment the original settings must survive a failed reset.
    try fm.removeItem(at: file)
    try fm.createDirectory(at: file, withIntermediateDirectories: false)
    precondition(!independent.saveAppearance(chosen))
    let alternate = "patch:\n  menu/page_size: 5\n"
    try Data(alternate.utf8).write(to: defaults)
    let denied = await manager.saveAndReload(stock, resetting: .all)
    precondition(!denied && (try? Data(contentsOf: defaults)) == Data(alternate.utf8))
    try fm.removeItem(at: file)
    precondition(independent.saveAppearance(chosen))
  }

  private static func installation(_ root: URL) throws {
    let fm = FileManager.default
    for component in ["Profile", "测试 目录", "O'Brien", "é"] {
      let home = root.appendingPathComponent(component)
      let id = UUID()
      let stage = TrustedUpdate.Swap.imeStageDirectory(in: home, id: id)
      precondition(stage.path.hasPrefix(home.path + "/Library/Application Support/") && stage.path.contains(id.uuidString))
      for flags in [[], ["--other"], ["--tab", "general"]] {
        precondition(TrustedUpdate.launchesInBackground(flags + ["--background", "--momonga-update", id.uuidString]))
        precondition(!TrustedUpdate.launchesInBackground(flags + ["--momonga-update", id.uuidString]))
        precondition(!TrustedUpdate.launchesInBackground(flags + ["--momonga-update", "invalid"]))
      }
    }
    let dir = root.appendingPathComponent("permissions")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let outside = root.appendingPathComponent("outside")
    try Data().write(to: outside)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outside.path)
    try fm.createSymbolicLink(at: dir.appendingPathComponent("link"), withDestinationURL: outside)
    for mode in 0...0o777 {
      let file = dir.appendingPathComponent("\(mode)")
      try Data().write(to: file)
      try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }
    for _ in 0..<2 {
      try ReleaseVerifier.normalizeBundlePermissions(dir)
      for mode in 0...0o777 {
        let actual = try fm.attributesOfItem(atPath: dir.appendingPathComponent("\(mode)").path)[.posixPermissions] as! Int
        let expected = (mode & ~0o022) | (mode & 0o111 == 0 ? 0o444 : 0o555)
        precondition(actual == expected, "mode \(mode) became \(actual)")
      }
      let untouched = try fm.attributesOfItem(atPath: outside.path)[.posixPermissions] as! Int
      precondition(untouched == 0o600)
    }
  }

  private static func schemeRemoval(_ root: URL) throws {
    let fm = FileManager.default
    for target in PinyinScheme.allCases {
      let other: PinyinScheme = target == .wanxiang ? .ice : .wanxiang
      let dir = root.appendingPathComponent("remove-" + target.id)
      // V2.1-ICE-2: 长句增强 is one setting for both 词库, so either 词库 goes without its model, its
      // status or the other's lines.
      let model = [LanguageModel.statusPath] + LanguageModel.Form.allCases.flatMap(LanguageModel.files).map(\.path)
      let kept = ["personal.dict.yaml", target.id + ".custom.yaml", other.id + ".custom.yaml", "custom_phrase.dict.yaml",
                  "lua/data/predict.userdb.txt", "lua/data/test.userdb/000001.log", "lua/wanxiang/local.notes",
                  "momonga_ice/cn_dicts/Custom_words.txt", "opencc/wanxiang/Custom_local.txt",
                  "default.yaml", "version.txt", "wanxiang.extra.dict.yaml", "lua/data/extra.txt",
                  "lua/data/extra.bin", "lua/wanxiang/extra.lua", "opencc/wanxiang/extra.txt",
                  "opencc/wanxiang_extra.json", "build/" + target.id + "_extra.schema.yaml",
                  "build/" + other.id + ".schema.yaml", other.id + ".schema.yaml"]
        // 2.0's grammar is only deleted where Momonga knows it installed it (`retireGrammar`).
        + (target == .wanxiang ? [WanxiangInstall.grammarName] : []) + model
      let managed = [target.id + ".schema.yaml", target.id + ".dict.yaml", "build/" + target.id + ".schema.yaml",
                     "build/" + target.id + ".table.bin"]
        + (target == .wanxiang ? ["dicts/zi.dict.yaml"] : ["build/momonga_ice_en.table.bin", IcePinyin.characterTable])
      // The other 词库's file with 长句增强's lines, as Momonga writes them.
      let lines = try other.configuringLanguageModel(in: "patch:\n  menu/page_size: 7\n", installed: true)
      func contents(_ name: String) -> Data { Data((name == other.id + ".custom.yaml" ? lines : name).utf8) }
      for name in kept + managed {
        let file = dir.appendingPathComponent(name)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents(name).write(to: file)
      }
      let config = dir.appendingPathComponent("build/default.yaml")
      let single = "schema_list:\n    - schema: \(other.id)\n"
      for gap in ["", "    # comment\n", "\n"] {
        try Data((single + gap + "    - schema: \(target.id)\n").utf8).write(to: config)
        precondition(PinyinScheme.deployed(at: dir) == nil)
        do {
          try WanxiangInstall.removeInactiveScheme(target, at: dir)
          preconditionFailure("Ambiguous removal: \(target)")
        } catch {}
      }
      try Data(single.utf8).write(to: config)
      if target == .wanxiang { precondition(WanxiangInstall.installedVersion(at: dir) == "version.txt") }
      for _ in 0..<2 {
        try WanxiangInstall.removeInactiveScheme(target, at: dir)
        precondition(WanxiangInstall.installedVersion(at: dir).isEmpty)
        for file in kept {
          let bytes = try Data(contentsOf: dir.appendingPathComponent(file))
          precondition(bytes == contents(file), file)
        }
        for file in managed { precondition(!fm.fileExists(atPath: dir.appendingPathComponent(file).path)) }
      }
    }
  }

  private static func wanxiangReceipt(_ root: URL) throws {
    let fm = FileManager.default
    let home = root.appendingPathComponent("scheme-reinstall")
    let dir = home.appendingPathComponent("Library/Rime")
    let manager = RimeConfigManager(home: home, request: { true })
    func file(_ path: String) -> URL { dir.appendingPathComponent(path) }
    try fm.createDirectory(at: file("build"), withIntermediateDirectories: true)
    try Data("schema_list:\n  - schema: momonga_ice\n".utf8).write(to: file("build/default.yaml"))
    try Data().write(to: file("build/momonga_ice.schema.yaml"))
    try Data("existing".utf8).write(to: file("default.yaml"))
    try Data("99.0.0".utf8).write(to: file("version.txt"))
    func install(_ version: String) throws -> WanxiangInstall.Rollback {
      let stage = home.appendingPathComponent(UUID().uuidString)
      try fm.createDirectory(at: stage, withIntermediateDirectories: true)
      var batch = WanxiangInstall(root: dir, stage: stage)
      batch.hasSchema = true
      for path in ["default.yaml", "version.txt", "wanxiang.schema.yaml", "wanxiang.dict.yaml",
                   "lua/wanxiang/installed.lua", "lua/data/edited.txt", "opencc/wanxiang/Custom_local.txt"] {
        let source = stage.appendingPathComponent(UUID().uuidString)
        let text = path == "wanxiang.dict.yaml" ? "---\nimport_tables: []\n...\n" : version
        try Data(text.utf8).write(to: source)
        batch.files[path] = source
      }
      var undo = WanxiangInstall.Rollback()
      _ = try batch.commit(&undo, manager: manager)
      return undo
    }
    for version in ["v1", "v2"] {
      precondition(WanxiangInstall.installedVersion(at: dir).isEmpty)
      _ = try install(version)
      try install("aborted").restore()
      precondition(WanxiangInstall.installedVersion(at: dir) == version)
      try Data("edited".utf8).write(to: file("lua/data/edited.txt"))
      try WanxiangInstall.removeInactiveScheme(.wanxiang, at: dir)
      for path in ["wanxiang.schema.yaml", "wanxiang.dict.yaml", "lua/wanxiang/installed.lua"] {
        precondition(!fm.fileExists(atPath: file(path).path), path)
      }
      for (path, value) in [("default.yaml", "existing"), ("version.txt", "99.0.0"), ("lua/data/edited.txt", "edited"),
                            ("opencc/wanxiang/Custom_local.txt", "v1")] {
        let bytes = try Data(contentsOf: file(path))
        precondition(bytes == Data(value.utf8), path)
      }
      precondition(PinyinScheme.deployed(at: dir) == .ice)
    }
  }

  private static func rollback(_ root: URL) throws {
    let fm = FileManager.default
    let build = root.appendingPathComponent("build")
    try fm.createDirectory(at: build, withIntermediateDirectories: true)
    let compiled = build.appendingPathComponent("default.yaml")
    let source = root.appendingPathComponent("old")
    let target = root.appendingPathComponent("default.custom.yaml")
    try Data("compiled".utf8).write(to: compiled)
    try Data("old".utf8).write(to: source)
    try Data("new".utf8).write(to: target)
    let now = Date()
    let undo = WanxiangInstall.Rollback(root: root, backups: [(target, source)])
    for offset in [-10.0, 0, 0.999, 10] {
      let artifact = now.addingTimeInterval(offset)
      try fm.setAttributes([.modificationDate: artifact], ofItemAtPath: compiled.path)
      let before = try fm.attributesOfItem(atPath: target.path)[.modificationDate] as! Date
      try undo.restore()
      let after = try fm.attributesOfItem(atPath: target.path)[.modificationDate] as! Date
      let restored = try Data(contentsOf: target)
      precondition(restored == Data("old".utf8))
      precondition(floor(after.timeIntervalSince1970) > floor(max(before, artifact).timeIntervalSince1970))
    }
  }

  private actor MutationProbe {
    enum Failure: Error { case expected }
    private var running = false
    private var seen = Set<Int>()
    func write(_ id: Int) async throws {
      precondition(!running && seen.insert(id).inserted && RimeMutations.hasActiveMutation)
      running = true
      defer { running = false }
      for _ in 0...id % 4 { await Task.yield() }
      if id % 3 == 0 { throw Failure.expected }
    }
  }

  private static func concurrentMutations() async {
    let gate = RimeMutations()
    let probe = MutationProbe()
    await withTaskGroup(of: Void.self) { tasks in
      for id in 0..<64 {
        tasks.addTask {
          do {
            try await gate.run { try await probe.write(id) }
            precondition(id % 3 != 0)
          } catch MutationProbe.Failure.expected { precondition(id % 3 == 0) }
          catch { preconditionFailure("Unexpected error: \(error)") }
        }
      }
    }
    precondition(!RimeMutations.hasActiveMutation)
  }

  private static func providers() throws {
    for provider in ASRProviderKind.allCases {
      for mode in PolishMode.allCases {
        for llm in LLMProviderPreset.allCases {
          for mask in 0..<8 {
            var s = AppSettings()
            s.llmProvider = llm
            s.llmBaseURL = mask & 1 == 0 ? "http://127.0.0.1:11434" : "https://example.org/v1"
            s.dictationEnabled = mask & 2 != 0
            s.hasCompletedOnboarding = mask & 4 != 0
            s.allowCloudVocabulary = true
            s.personalTerms = ["Example", "example", "  ", "小飞鼠"]
            s.doubaoBoostingTableID = "fixture"
            s.polishMode = mode
            // Choosing an engine the way updateSettings does.
            var selected = s
            selected.asrProvider = provider
            selected.normalizeProviders()
            var fixed = selected
            fixed.normalizeProviders()
            precondition(fixed == selected && fixed.dictationEnabled == s.dictationEnabled)
            precondition(fixed.shouldEnableDoubaoDDC == (fixed.asrProvider == .doubao && llm == .asrBuiltIn && mode == .light))
            precondition(selected.polishMode == s.polishMode && selected.llmProvider == s.llmProvider)
            let probe = selected.connectionProbe
            precondition(probe.personalTerms.isEmpty && probe.cloudTerms.isEmpty && probe.doubaoBoostingTableID.isEmpty)
            precondition(selected.cloudTerms == ["Example", "小飞鼠"])
          }
        }
      }
    }
  }

  @MainActor private static func usage(_ root: URL) throws {
    // Usage keeps minutes per month and engine, polish counts per service, and survives a reload.
    let folder = root.appendingPathComponent("usage-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let legacy = ["usage_ledger.json", "usage_ledger-unreadable-\(UUID().uuidString).json"]
    for name in legacy + ["history.json"] { try Data("{}".utf8).write(to: folder.appendingPathComponent(name)) }
    let stats = UsageStats(directory: folder)
    for name in legacy { precondition(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)) }
    precondition(FileManager.default.fileExists(atPath: folder.appendingPathComponent("history.json").path))
    let december = DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 12, day: 21).date!
    let november = DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 11, day: 30).date!
    for (engine, ms, date) in [("doubao", 600_000, december), ("groq", 1_200_000, december), ("apple", 60_000, december),
                               ("doubao", -5, december), ("doubao", 60_000, november)] {
      stats.recordSpeech(engine: engine, ms: ms, on: date)
    }
    stats.recordPolish(service: "deepseek", on: december)
    stats.recordPolish(service: "deepseek", on: december)
    let month = stats.month(of: december)
    precondition(month.speechMs == ["doubao": 600_000, "groq": 1_200_000, "apple": 60_000] && month.polishCalls == ["deepseek": 2])
    let estimate = UsageStats.estimate(month, models: ["groq": "whisper-large-v3-turbo"])
    precondition(abs(estimate[.cny]! - 10.0 / 60) < 1e-9 && abs(estimate[.usd]! - 0.8 / 60) < 1e-9 && estimate.count == 2)
    // Groq is priced by model: another model costs more, and one without a known price isn't estimated.
    precondition(abs(UsageStats.estimate(month, models: ["groq": "whisper-large-v3"])[.usd]! - 2.22 / 60) < 1e-9)
    precondition(UsageStats.estimate(month, models: ["groq": "distil-whisper"])[.usd] == nil)
    precondition(UsageStats.estimate(UsageStats.Month(speechMs: ["apple": 600_000, "custom": 600_000])).isEmpty)
    precondition(UsageStats(directory: folder).months == stats.months && stats.months.count == 2)
    for day in 0..<30 { stats.recordPolish(service: "openai", on: december.addingTimeInterval(Double(day) * -40 * 86_400)) }
    precondition(stats.months.count == 13 && stats.month(of: december).polishCalls["openai"] == 1)
    try Data("{\"2026-12\":{\"speechMs\":{\"doubao\":\"x\"}},\"2026-11\":{\"speechMs\":{\"doubao\":5}}}".utf8)
      .write(to: folder.appendingPathComponent("usage.json"))
    precondition(UsageStats(directory: folder).months.keys.sorted() == ["2026-11"])
    for x in Int8.min...Int8.max {
      for y in Int8.min...Int8.max {
        let exact = max(0, Int(x)) + max(0, Int(y))
        precondition(x.addingUsage(y) == Int8(clamping: exact))
      }
    }
    for x in [0, 1, Int.max / 2, Int.max] {
      for y in [0, 1, Int.max / 2, Int.max] {
        precondition(x.addingUsage(y) == y.addingUsage(x) && x.addingUsage(y) >= max(x, y))
      }
    }
  }
}
