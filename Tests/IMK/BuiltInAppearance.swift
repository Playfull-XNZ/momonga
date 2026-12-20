import AppKit

@main @MainActor
enum BuiltInAppearance {
  static func main() throws {
    let fm = FileManager.default
    let root = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
    precondition(root.path.hasPrefix("/private/tmp/momonga-appearance."))
    precondition(root.resolvingSymlinksInPath().path == fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path)
    NSApplication.shared.setActivationPolicy(.prohibited)
    try root.path.withCString { path in
      var traits = RimeTraits.rimeStructInit()
      traits.user_data_dir = path
      traits.log_dir = path
      traits.min_log_level = 2
      traits.setCString(root.appendingPathComponent("shared").path, to: \.shared_data_dir)
      traits.setCString("rime.momonga_appearance_tests", to: \.app_name)
      defer {
        free(UnsafeMutableRawPointer(mutating: traits.shared_data_dir))
        free(UnsafeMutableRawPointer(mutating: traits.app_name))
      }
      let api = sharedRimeAPI
      api.setup(&traits)
      api.deployer_initialize(&traits)
      api.initialize(nil)
      defer { api.finalize() }
      try checkDeployments(root: root)
      try checkPreferences(root: root)
    }
    print("Appearance: native appearance, Rime option isolation, damaged and missing preferences passed")
  }

  static func checkDeployments(root: URL) throws {
    let custom = root.appendingPathComponent("squirrel.custom.yaml")
    let view = SquirrelCapsuleView(frame: .zero)
    checkNative(CapsuleStyle(), view: view)
    let explicit = """
    patch:
      style/capsule: false
      style/candidate_list_layout: stacked
      style/text_orientation: vertical
      style/font_point: 100
      app_options/example.test/ascii_mode: true
      style/color_scheme: day
      style/color_scheme_dark: night
      preset_color_schemes/day: {hilited_candidate_back_color: '0x0000ff', label_font_point: 12}
      preset_color_schemes/night: {hilited_candidate_back_color: '0x00ff00', label_font_point: 11}
    """
    let cases: [String?] = [
      nil, explicit, nil, // First launch, opt in, then delete only the override, keeping the build cache.
      "patch: {style/color_scheme: missing, style/color_scheme_dark: misspelled}",
      "patch: {style/color_scheme: null, style/color_scheme_dark: null}",
      "patch: {style/color_scheme: empty, preset_color_schemes/empty: {}}",
      "patch: {style: {}}"
    ]
    for (index, patch) in cases.enumerated() {
      if let patch {
        try Data(patch.utf8).write(to: custom, options: .atomic)
        // Rime caches deployment inputs with one-second timestamp precision.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(index + 1) * 2)],
                                              ofItemAtPath: custom.path)
      } else if index > 0 { try FileManager.default.removeItem(at: custom) }
      precondition(sharedRimeAPI.deploy_config_file("squirrel.yaml", "config_version"))
      precondition(FileManager.default.contents(atPath: custom.path) == patch.map { Data($0.utf8) })
      let config = SquirrelConfig()
      precondition(config.openBaseConfig())
      precondition(config.getString("keyboard_layout") == "last" && config.getDouble("chord_duration") == 0.1)
      precondition(config.getAppOptions("com.apple.Terminal")["no_inline"] == true)
      if patch == explicit {
        precondition(config.getBool("style/capsule") == false && config.getDouble("style/font_point") == 100)
        precondition(config.getAppOptions("example.test")["ascii_mode"] == true)
      }
      for dark in [false, true, false] {
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        checkNative(CapsuleStyle(appearance: .load()), view: view)
      }
      config.close()
      precondition(!config.isOpen && config.getString("keyboard_layout") == nil)
      precondition(config.getBool("style/capsule") == nil && config.getDouble("chord_duration") == nil)
      precondition(config.getAppOptions("com.apple.Terminal").isEmpty)
    }
  }

  static func checkPreferences(root: URL) throws {
    let url = CandidateAppearance.url(in: root)
    let config = root.appendingPathComponent("squirrel.custom.yaml")
    let original = try Data(contentsOf: config)
    var chosen = CandidateAppearance(capsulePlacement: "inline_right", capsuleWidth: 530, fontPoint: 24)
    chosen.hideStatusPopup = true
    try chosen.save(in: root)
    precondition(CandidateAppearance.load() == chosen)
    precondition(FileManager.default.contents(atPath: config.path) == original)
    let encoded = try Data(contentsOf: url)
    // Without a file the system accent applies. A file that names no accent,
    // or only a former custom swatch, keeps the blue it was shown in.
    precondition(CandidateAppearance().accent == .system && chosen.accent == .system)
    // The 中/英 hint is on unless a saved file turns it off.
    precondition(!CandidateAppearance().hideStatusPopup)
    var fields = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
    for accent in [nil, "custom"] as [String?] {
      fields["accent"] = accent
      try JSONSerialization.data(withJSONObject: fields).write(to: url, options: .atomic)
      precondition(CandidateAppearance.load().accent == .blue)
    }
    for invalid in [Data("{".utf8), encoded + Data(repeating: 32, count: 16_384)] {
      try invalid.write(to: url, options: .atomic)
      precondition(CandidateAppearance.load() == CandidateAppearance())
    }
    chosen.capsuleWidth = Int.max
    chosen.fontFace = "  "
    try JSONEncoder().encode(chosen).write(to: url, options: .atomic)
    precondition(CandidateAppearance.load().capsuleWidth == 600 && CandidateAppearance.load().fontFace == "PingFangSC-Regular")
    try FileManager.default.removeItem(at: url)
    precondition(CandidateAppearance.load() == CandidateAppearance())
  }

  static func checkNative(_ theme: CapsuleStyle, view: SquirrelCapsuleView) {
    precondition(theme.capsuleShowChevron)
    precondition(theme.font.fontName == "PingFangSC-Regular" && theme.font.pointSize == 16)
    precondition(theme.capsuleLabelFont.pointSize == 9 && theme.capsuleItemPaddingX == 4.5)
    precondition(theme.capsuleSelectionColor == CandidateAppearance().accentFill && theme.resolvedHighlightedCandidateTextColor == .white)
    let items = (0..<6).map { CapsuleCandidateItem(globalIndex: $0, text: "小飞鼠") }
    let rows = SquirrelCapsuleView.packRows(items: items, theme: theme, expanded: false)
    precondition(rows.first?.items.count == 5)
    view.configureDynamic(theme: theme, rows: rows, expanded: false, activeRow: 0, activeCol: 0,
                          scrollTopRow: 0, hasMoreCandidates: true, chevronPointsUp: false)
    precondition(view.fittedSize == NSSize(width: 397, height: 28))
    let selection = view.layer?.sublayers?.first { $0.zPosition < 0 }
    view.effectiveAppearance.performAsCurrentDrawingAppearance {
      precondition(selection?.backgroundColor == theme.capsuleSelectionColor.cgColor)
    }
  }
}
