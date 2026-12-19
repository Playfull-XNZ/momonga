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
    }
    print("Appearance: built-in defaults, explicit themes, deletion and missing theme fallback passed")
  }

  static func checkDeployments(root: URL) throws {
    let custom = root.appendingPathComponent("squirrel.custom.yaml")
    let view = SquirrelCapsuleView(frame: .zero)
    checkNative(SquirrelTheme(), view: view)
    checkNative(CapsuleStyle(), view: view)
    let explicit = """
    patch:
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
      defer { config.close() }
      if patch == explicit {
        let file = root.appendingPathComponent("appearance.schema.yaml")
        let yaml = """
        schema: {schema_id: appearance, name: appearance, version: '1'}
        style: {color_scheme: night, color_scheme_dark: day}
        """
        try Data(yaml.utf8).write(to: file)
        precondition(file.path.withCString { sharedRimeAPI.deploy_schema($0) })
        let schema = SquirrelConfig()
        precondition(schema.open(schemaID: "appearance", baseConfig: config))
        defer { schema.close() }
        for dark in [false, true] {
          checkOverride(config, dark: dark, night: dark)
          checkOverride(schema, dark: dark, night: !dark)
        }
        continue
      }
      for dark in [false, true, false] {
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let theme = SquirrelTheme()
        theme.load(config: config, dark: dark)
        checkNative(theme, view: view)
      }
    }
  }

  static func checkOverride(_ config: SquirrelConfig, dark: Bool, night: Bool) {
    let theme = SquirrelTheme()
    theme.load(config: config, dark: dark)
    let color = NSColor(srgbRed: night ? 0 : 1, green: night ? 1 : 0, blue: 0, alpha: 1)
    precondition(!theme.native && theme.capsuleSelectionColor == color)
    precondition(theme.capsuleLabelFont.pointSize == (night ? 11 : 12))
  }

  static func checkNative(_ theme: CapsuleStyle, view: SquirrelCapsuleView) {
    if let ime = theme as? SquirrelTheme {
      precondition(ime.inlinePreedit && ime.capsule && ime.linear && !ime.vertical)
    }
    precondition(theme.native && theme.capsuleShowChevron)
    precondition(theme.font.fontName == "PingFangSC-Regular" && theme.font.pointSize == 16)
    precondition(theme.capsuleLabelFont.pointSize == 9 && theme.capsuleItemPaddingX == 4.5)
    precondition(theme.capsuleSelectionColor == .controlAccentColor && theme.resolvedHighlightedCandidateTextColor == .white)
    let items = (0..<6).map { CapsuleCandidateItem(globalIndex: $0, text: "小飞鼠") }
    let rows = SquirrelCapsuleView.packRows(items: items, theme: theme, expanded: false)
    precondition(rows.first?.items.count == 5)
    view.configureDynamic(theme: theme, rows: rows, expanded: false, activeRow: 0, activeCol: 0,
                          scrollTopRow: 0, hasMoreCandidates: true, chevronPointsUp: false)
    precondition(view.fittedSize == NSSize(width: 397, height: 28))
    let selection = view.layer?.sublayers?.first { $0.zPosition < 0 }
    view.effectiveAppearance.performAsCurrentDrawingAppearance {
      precondition(selection?.backgroundColor == NSColor.controlAccentColor.cgColor)
    }
  }
}
