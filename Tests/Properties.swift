import Foundation

enum Properties {
  @MainActor static func run(home: URL) async throws {
    let root = home.appendingPathComponent("properties")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try dictionaries()
    try schemes()
    try snapshots(root)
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
              let once = try RimeConfigManager.integratedDictionary(source)
              let twice = try RimeConfigManager.integratedDictionary(once)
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
        let s = reader.loadSnapshot()
        precondition(s == reader.loadSnapshot() && s.fontFace == "A # B" && s.asciiModeApps.isEmpty)
        precondition(s.capsuleWidth == min(600, max(240, width)))
      }
    }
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

  private static func appearanceReset(_ testHome: URL) async throws {
    let home = testHome.appendingPathComponent("properties/appearance")
    let root = home.appendingPathComponent("Library/Rime")
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    // Reuse the disposable YAML validator staged by test-core.sh.
    try fm.createSymbolicLink(at: home.appendingPathComponent("Library/Input Methods"),
                              withDestinationURL: testHome.appendingPathComponent("Library/Input Methods"))
    let manager = RimeConfigManager(home: home, request: { true })
    let failing = RimeConfigManager(home: home, request: { false })
    let theme = root.appendingPathComponent("squirrel.custom.yaml")
    let defaults = root.appendingPathComponent("default.custom.yaml")
    let scheme = root.appendingPathComponent("wanxiang.custom.yaml")
    let stock = RimeSettingsSnapshot()
    precondition(stock.isAppearanceAtDefault && manager.loadSnapshot().isAppearanceAtDefault)
    precondition(stock.capsuleWidth == CapsuleStyle.defaultWidth && stock.capsuleHeight == CapsuleStyle.defaultHeight)
    precondition(stock.fontFace == CapsuleStyle.defaultFontFace && stock.fontPoint == CapsuleStyle.defaultFontPoint)

    for (key, value) in [("color_scheme", "day"), ("color_scheme_dark", "night"),
                        ("capsule_item_padding_x", "18"), ("label_font_point", "12"),
                        ("text_orientation", "vertical"), ("alpha", "0"), ("inline_preedit", "false")] {
      for quote in ["", "'", "\""] {
        let field = quote + "style/" + key + quote
        try Data("patch:\n  \(field): \(value)\n".utf8).write(to: theme)
        let current = manager.loadSnapshot()
        precondition(current.hasAppearanceOverrides && !current.isAppearanceAtDefault)
      }
    }
    let legacy = "patch:\n  style/candidate_list_layout: linear\n  style/inline_preedit: true\n  style/color_scheme: native\n"
    try Data(legacy.utf8).write(to: theme)
    precondition(manager.loadSnapshot().isAppearanceAtDefault)

    for source in ["patch: {style/color_scheme: day, unrelated: true}",
                   "patch:\n  style: {color_scheme: day, unrelated: true}",
                   "patch:\n  style/color_scheme: day\npatch:\n  unrelated: true"] {
      try Data(source.utf8).write(to: theme)
      let saved = await manager.saveAndReload(stock, resetting: .appearance)
      precondition(!saved && (try? Data(contentsOf: theme)) == Data(source.utf8))
    }

    for suffix in ["", "/+"] {
      let group = "  style" + suffix + ":"
      try Data("patch:\n\(group) # keep\n    color_scheme: day\n  other: 1\n".utf8).write(to: theme)
      try Data("patch:\n  menu\(suffix):\n    alternative_select_keys: abc\n  other: 1\n".utf8).write(to: defaults)
      let reset = await manager.saveAndReload(stock, resetting: .appearance)
      let frontend = try String(contentsOf: theme, encoding: .utf8)
      let menu = try String(contentsOf: defaults, encoding: .utf8)
      precondition(reset && frontend.hasPrefix("patch:\n\(group) {} # keep\n  style/"))
      precondition(menu.contains("    alternative_select_keys: abc\n  menu/page_size: 7\n  other: 1"))
      precondition(manager.loadSnapshot().isAppearanceAtDefault)
    }

    for (indent, nl, nested) in [("  ", "\n", false), ("    ", "\r\n", true)] {
      let retained = [
        indent + "style/corner_radius: 13", indent + "app_options/org.example/ascii_mode: true  # keep",
        indent + "app_options/org.other/ascii_mode: false", indent + "preset_color_schemes/day:",
        indent + indent + "label_font_point: 23", indent + "preset_color_schemes/night: {alpha: 0.6}",
        indent + "other:", indent + indent + "style/color_scheme: keep", "another:", indent + "style/alpha: 0.4"
      ].joined(separator: nl)
      let hidden = nested
        ? [indent + "style/+:  # nested", indent + indent + "color_scheme: day",
           indent + indent + "label_font_point: 12", indent + indent + "preserve_me: 1"]
        : [indent + "style/color_scheme: day", indent + "style/label_font_point: 12"]
      let source = (["patch:", indent + "'style/color_scheme_dark': night", indent + "style/capsule_width: 550",
                     indent + "style/capsule_item_padding_x: 21", indent + "style/inline_preedit: false"]
                    + hidden + [retained]).joined(separator: nl)
      let otherSettings = "patch:\n  menu/page_size: 4\n  ascii_composer/switch_key/Shift_L: noop  # keep\n"
      let wx = Data("patch:\n  translator/enable_correction: true  # keep\n".utf8)
      try Data(source.utf8).write(to: theme)
      try Data(otherSettings.utf8).write(to: defaults)
      try wx.write(to: scheme)
      var draft = manager.loadSnapshot()
      draft.asciiModeApps = ["org.unsaved"]
      draft.shiftLAction = .clear
      draft.emojiEnabled = false
      let failed = await failing.saveAndReload(stock, resetting: .appearance)
      precondition(!failed && (try? Data(contentsOf: theme)) == Data(source.utf8))
      precondition((try? Data(contentsOf: defaults)) == Data(otherSettings.utf8))
      let success = await manager.saveAndReload(stock, resetting: .appearance)
      let cleaned = try String(contentsOf: theme, encoding: .utf8)
      let fresh = manager.loadSnapshot()
      precondition(success && fresh.isAppearanceAtDefault && !fresh.hasAppearanceOverrides)
      precondition(cleaned.hasSuffix(retained) && (!nested || cleaned.contains("preserve_me: 1")))
      precondition(!cleaned.contains("color_scheme_dark") && !cleaned.contains("color_scheme: day"))
      precondition(!cleaned.contains("label_font_point: 12") && !cleaned.contains("capsule_item_padding_x"))
      precondition((try? Data(contentsOf: scheme)) == wx)
      precondition((try? String(contentsOf: defaults, encoding: .utf8)) ==
                   otherSettings.replacingOccurrences(of: "page_size: 4", with: "page_size: 7"))
      precondition(fresh.asciiModeApps == ["org.example"] && fresh.shiftLAction == .noop)
      draft.copyAppearance(from: fresh)
      precondition(draft.isAppearanceAtDefault && draft.asciiModeApps == ["org.unsaved"])
      precondition(draft.shiftLAction == .clear && !draft.emojiEnabled)
      let repeated = await manager.saveAndReload(stock, resetting: .appearance)
      precondition(repeated && (try? Data(contentsOf: theme)) == Data(cleaned.utf8))

      try Data(source.utf8).write(to: theme)
      var normal = manager.loadSnapshot()
      normal.fontPoint = 19
      let saved = await manager.saveAndReload(normal)
      let customized = try String(contentsOf: theme, encoding: .utf8)
      precondition(saved && manager.loadSnapshot().hasAppearanceOverrides)
      precondition(customized.contains("color_scheme: day") && customized.contains("'style/color_scheme_dark': night"))
      precondition(customized.contains("label_font_point: 12") && customized.contains("style/inline_preedit: false"))
      let full = await manager.saveAndReload(stock, resetting: .all)
      precondition(full && manager.loadSnapshot().isAppearanceAtDefault)
    }
  }

  private static func installation(_ root: URL) throws {
    let fm = FileManager.default
    for component in ["Profile", "测试 目录", "O'Brien", "é"] {
      let home = root.appendingPathComponent(component)
      let id = UUID()
      let stage = TrustedUpdate.Swap.imeStageDirectory(in: home, id: id)
      precondition(stage.path.hasPrefix(home.path + "/Library/Application Support/") && stage.path.contains(id.uuidString))
      for flags in [[], ["--other"], ["--tab", "general"]] {
        precondition(TrustedUpdate.launchesInBackground(flags + ["--momonga-update", id.uuidString]))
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
      let kept = ["personal.dict.yaml", target.id + ".custom.yaml", "custom_phrase.dict.yaml",
                  "lua/data/predict.userdb.txt", "lua/data/test.userdb/000001.log", "lua/wanxiang/local.notes",
                  "momonga_ice/cn_dicts/Custom_words.txt", "opencc/wanxiang/Custom_local.txt",
                  "default.yaml", "version.txt", "wanxiang.extra.dict.yaml", "lua/data/extra.txt",
                  "lua/data/extra.bin", "lua/wanxiang/extra.lua", "opencc/wanxiang/extra.txt",
                  "opencc/wanxiang_extra.json", "build/" + target.id + "_extra.schema.yaml",
                  "build/" + other.id + ".schema.yaml", other.id + ".schema.yaml"]
      let managed = [target.id + ".schema.yaml", target.id + ".dict.yaml", "build/" + target.id + ".schema.yaml",
                     "build/" + target.id + ".table.bin"]
        + (target == .wanxiang ? ["dicts/zi.dict.yaml", WanxiangInstall.grammarName] : ["build/momonga_ice_en.table.bin"])
      for name in kept + managed {
        let file = dir.appendingPathComponent(name)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(name.utf8).write(to: file)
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
          precondition(bytes == Data(file.utf8), file)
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
            var draft = SpeechGuideDraft(settings: s)
            draft.provider = provider
            let selected = draft.applying(to: s)
            var fixed = selected
            fixed.normalizeProviders()
            precondition(fixed == selected && fixed.dictationEnabled == s.dictationEnabled)
            precondition(fixed.shouldEnableDoubaoDDC == (fixed.asrProvider == .doubao && llm == .asrBuiltIn && mode == .light))
            if !s.dictationEnabled || !s.hasCompletedOnboarding || selected.usesLocalRecognition {
              precondition(!selected.cloudPolishUsesVocabulary)
            }
            let probe = selected.connectionProbe
            precondition(probe.personalTerms.isEmpty && probe.cloudTerms.isEmpty && probe.doubaoBoostingTableID.isEmpty)
            precondition(selected.cloudTerms == ["Example", "小飞鼠"])
          }
        }
      }
    }
  }

  @MainActor private static func usage(_ root: URL) throws {
    let store = UsageLedgerStore(url: root.appendingPathComponent("ledger.json"))
    let s = AppSettings()
    let costs: [(Double, Int64?)] = [(-1, nil), (0, 0), (0.3, 300_000), (4.5, 4_500_000),
                                   (.greatestFiniteMagnitude, nil), (.infinity, nil), (.nan, nil)]
    for (value, expected) in costs {
      let asr = PricingCatalog.computeASRUsage(settings: s, recordedAudioMs: 20,
        result: ASRResult(text: "", providerReportedCostUSD: value))
      let llm = PricingCatalog.computeLLMUsage(settings: s, promptTokens: 12, cachedPromptTokens: 21,
        completionTokens: 9, isEstimatedTokens: false, reportedCostUSD: value)
      let valid = expected != nil
      precondition(asr.costMicros == expected && llm.costMicros == expected)
      precondition(asr.accuracy == (valid ? .exact : .unknown) && asr.accuracy == llm.accuracy)
      precondition(llm.cachedPromptTokens == 12)
      let before = store.allTimeSummary(in: .usd)
      store.record(UsageMetrics(asr: asr, llm: llm, fxRateUSDToCNY: 7))
      let after = store.allTimeSummary(in: .usd)
      precondition(after.sessions == before.sessions + 1 && after.totalTokens == before.totalTokens + 21)
      precondition(after.unpricedCount - before.unpricedCount == (valid ? 0 : 1))
      store.recordLLMOnly(llm, fxRate: 7)
      precondition(store.allTimeSummary(in: .usd).sessions == after.sessions)
    }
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
