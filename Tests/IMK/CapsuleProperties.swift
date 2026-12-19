import AppKit
import Carbon

@main @MainActor
enum CapsuleProperties {
  static func main() throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    checkAPITable()
    for type: any DataSizeable.Type in [
      RimeContext_stdbool.self, RimeTraits.self, RimeCommit.self, RimeStatus_stdbool.self, RimeModule.self
    ] {
      checkSize(type)
    }
    checkModifiers()
    checkCharacters()
    try checkThemes()
    checkLayouts()
    let native = SquirrelTheme()
    precondition(native.native && native.capsuleSelectionColor == .controlAccentColor)
    precondition(native.resolvedHighlightedCandidateTextColor == .white)
    precondition(native.resolvedHighlightedLabelColor == NSColor.white.withAlphaComponent(0.84))
    checkAppearance(native)
    if CommandLine.arguments.contains("--benchmark") { benchmark() }
  }

  // A short table ends exactly at an inaccessible page. Any full-size load
  // from an older runtime therefore fails even under release optimization.
  private static func checkAPITable() {
    let page = Int(getpagesize()), size = MemoryLayout<RimeApi_stdbool>.size
    precondition(size + 8 < page)
    let mem = mmap(nil, page * 2, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)!
    precondition(mem != MAP_FAILED && mprotect(mem + page, page, PROT_NONE) == 0)
    defer { munmap(mem, page * 2) }
    // The four bytes between data_size and the first pointer are padding.
    for length in stride(from: 8, through: size + 8, by: 8) {
      let start = mem + page - length
      memset(start, 0x5a, length)
      start.storeBytes(of: Int32(length - 4), as: Int32.self)
      let copied = loadSafeRimeAPI(start)
      withUnsafeBytes(of: copied) { bytes in
        precondition(bytes.count == size && copied.data_size == Int32(length - 4))
        precondition(bytes[8..<min(length, size)].allSatisfy { $0 == 0x5a })
        precondition(bytes.dropFirst(length).allSatisfy { $0 == 0 })
      }
    }
    for bad in [Int32.min, -1] {
      mem.storeBytes(of: bad, as: Int32.self)
      withUnsafeBytes(of: loadSafeRimeAPI(mem)) { precondition($0.dropFirst(8).allSatisfy { $0 == 0 }) }
    }
    withUnsafeBytes(of: loadSafeRimeAPI(nil)) { precondition($0.dropFirst(8).allSatisfy { $0 == 0 }) }
  }

  private static func checkCharacters() {
    for shift in [false, true] {
      for caps in [false, true] {
        func key(_ code: Int, _ character: Character?) -> UInt32 {
          SquirrelKeycode.osxKeycodeToRime(keycode: UInt16(code), keychar: character, shift: shift, caps: caps)
        }
        for scalar: UInt32 in 32...126 {
          let lower = (97...122).contains(scalar) && shift != caps
          let upper = (65...90).contains(scalar) && shift && caps
          let expected = lower ? scalar - 32 : upper ? scalar + 32 : scalar
          precondition(key(kVK_ANSI_A, Character(UnicodeScalar(scalar)!)) == expected)
        }
        for char: Character? in [nil, "字", "👩‍💻"] {
          precondition(key(kVK_ANSI_A, char) == XK_a && key(kVK_ANSI_0, char) == XK_0)
          precondition(key(kVK_Delete, char) == XK_BackSpace && key(kVK_ForwardDelete, char) == XK_Delete)
          precondition(key(Int(UInt16.max), char) == XK_VoidSymbol)
        }
      }
    }
  }

  // Load real Rime settings with a private staging directory, including a
  // missing semantic color and per-scheme overrides of the global defaults.
  private static func checkThemes() throws {
    let temp = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
    let root = temp.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try root.path.withCString { path in
      var traits = RimeTraits.rimeStructInit()
      traits.user_data_dir = path
      traits.shared_data_dir = path
      traits.staging_dir = path
      traits.prebuilt_data_dir = path
      traits.log_dir = path
      traits.min_log_level = 2
      traits.setCString("rime.momonga_capsule_tests", to: \.app_name)
      defer { free(UnsafeMutableRawPointer(mutating: traits.app_name)) }
      let api = sharedRimeAPI
      api.setup(&traits)
      api.initialize(nil)
      defer { api.finalize() }
      let config = SquirrelConfig()
      for custom in [false, true] {
        let id = custom ? "explicit" : "native"
        let yaml = """
        style:
          color_scheme: native
          font_face: PingFangSC-Regular
          font_point: 16
          capsule_height: 28
          capsule_width: 397
          \(custom ? "label_font_point: 13" : "")
        """
        try Data(yaml.utf8).write(to: root.appendingPathComponent(id + ".schema.yaml"))
        precondition(config.open(schemaID: id, baseConfig: nil))
        for dark in [false, true] {
          let theme = SquirrelTheme()
          theme.load(config: config, dark: dark)
          precondition(theme.native && theme.capsuleLabelFont.pointSize == (custom ? 13 : 9))
          guard !custom else { continue }
          let items = ["得到的", "多大的", "大大大", "淡淡的", "大大的", "到达的"].enumerated().map {
            CapsuleCandidateItem(globalIndex: $0.offset, text: $0.element)
          }
          let rows = SquirrelCapsuleView.packRows(items: items, theme: theme, expanded: false)
          precondition(rows.first?.items.count == 5)
          let view = SquirrelCapsuleView(frame: .zero)
          view.configureDynamic(theme: theme, rows: rows, expanded: false, activeRow: 0, activeCol: 0,
                                scrollTopRow: 0, hasMoreCandidates: true, chevronPointsUp: false)
          precondition(view.fittedSize == NSSize(width: 397, height: 28))
        }
        config.close()
      }
      for value in [-1, 0, 2, 3, 6, 9, 10, 20] {
        let id = "fixture\(value)"
        let yaml = """
        style:
          color_scheme: light
          color_scheme_dark: dark
          capsule_expand_rows: \(value)
          capsule_grid_columns: \(value)
          capsule_show_chevron: true
        preset_color_schemes:
          light:
            candidate_text_color: '0x111111'
          dark:
            candidate_text_color: '0xEEEEEE'
            capsule_show_chevron: false
        """
        try Data(yaml.utf8).write(to: root.appendingPathComponent(id + ".schema.yaml"))
        precondition(config.open(schemaID: id, baseConfig: nil))
        for dark in [false, true] {
          let theme = SquirrelTheme()
          theme.load(config: config, dark: dark)
          precondition(theme.available && !theme.native && theme.capsuleShowChevron != dark)
          precondition(theme.capsuleExpandRows == min(10, max(2, value)))
          precondition(theme.capsuleGridColumns == min(9, max(3, value)))
          precondition(theme.accentCommentTextColor == nil && theme.warningCommentTextColor == nil)
          guard let comment = theme.commentAttrs[.foregroundColor] as? NSColor else { preconditionFailure("Missing comment color") }
          precondition(comment == theme.resolvedCandidateTextColor)
          precondition(abs(comment.redComponent - CGFloat(dark ? 238 : 17) / 255) < 0.001)
          checkAppearance(theme)
        }
        config.close()
        precondition(!config.isOpen && config.getDouble("style/capsule_expand_rows") == nil)
        precondition(!config.has(section: "style") && config.getAppOptions("example.test").isEmpty)
      }
    }
    print("Capsule: character mapping, theme overrides, appearance changes and closed configs passed")
  }

  private static func checkAppearance(_ theme: SquirrelTheme) {
    let view = SquirrelCapsuleView(frame: .zero)
    theme.highlightedBackColor = NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .white : .black
    }
    let items = (0..<19).map { CapsuleCandidateItem(globalIndex: $0, text: "字") }
    for expanded in [false, true] {
      let rows = SquirrelCapsuleView.packRows(items: items, theme: theme, expanded: expanded)
      if expanded { precondition(rows[0].items.count == theme.capsuleGridColumns) }
      for dark in [false, true, false] {
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        for more in [true, false, true] {
          view.configureDynamic(theme: theme, rows: rows, expanded: expanded, activeRow: 0, activeCol: 0,
                                scrollTopRow: 0, hasMoreCandidates: more, chevronPointsUp: false)
          guard let layer = view.layer?.sublayers?.first(where: { $0.zPosition < 0 }) else { preconditionFailure("Missing highlight") }
          view.effectiveAppearance.performAsCurrentDrawingAppearance {
            let expected: NSColor = theme.native ? .controlAccentColor : (dark ? .white : .black)
            precondition(layer.backgroundColor == expected.cgColor)
          }
          precondition(layer.cornerRadius > 0 && layer.cornerRadius * 2 == layer.frame.height)
          let edge = CGPoint(x: view.fittedSize.width - 14, y: view.fittedSize.height / 2)
          precondition((view.hitTestElement(at: edge) == .chevron) == (!expanded && more && theme.capsuleShowChevron))
        }
      }
    }
  }

  private static func checkSize<T: DataSizeable>(_ type: T.Type) {
    let value = T.rimeStructInit()
    precondition(Int(value.data_size) + MemoryLayout<Int32>.size == MemoryLayout<T>.stride)
    withUnsafeBytes(of: value) { bytes in
      precondition(bytes.dropFirst(MemoryLayout<Int32>.size).allSatisfy { $0 == 0 })
    }
  }

  private static func checkModifiers() {
    let flags: [(NSEvent.ModifierFlags, UInt32)] = [
      (.shift, kShiftMask.rawValue), (.capsLock, kLockMask.rawValue),
      (.control, kControlMask.rawValue), (.option, kAltMask.rawValue),
      (.command, kSuperMask.rawValue), (.function, 0), (.numericPad, 0), (.help, 0)
    ]
    for mask in 0..<(1 << flags.count) {
      var modifiers = NSEvent.ModifierFlags()
      var expected: UInt32 = 0
      for (index, pair) in flags.enumerated() where (mask >> index) & 1 == 1 {
        modifiers.insert(pair.0)
        expected |= pair.1
      }
      precondition(SquirrelKeycode.osxModifiersToRime(modifiers: modifiers) == expected)
    }
  }

  private static func checkLayouts() {
    let theme = SquirrelTheme()
    let view = SquirrelCapsuleView(frame: .zero)
    var checks = 0
    for words in [["字"], ["长词", "Cafe\u{301}", "🧑🏽‍💻", "京", "文", "中英混输", "123"], ["你好", "小飞鼠"]] {
      for count in [0, 1, 6, 9, 43, 86] {
        for expanded in [false, true] {
          // Same visible text after deduplication can point at different Rime indices.
          for offset in [0, 17] {
            let items = (0..<count).map { CapsuleCandidateItem(globalIndex: 2 * $0 + offset, text: words[$0 % words.count]) }
            let rows = SquirrelCapsuleView.packRows(items: items, theme: theme, expanded: expanded)
            let packed = rows.flatMap(\.items)
            precondition(packed.elementsEqual(items.prefix(packed.count)) && (expanded ? packed.count == count : rows.count <= 1))
            if count > 0 { precondition(!packed.isEmpty) }
            let lastTop = max(0, rows.count - theme.capsuleExpandRows)
            for (row, group) in rows.enumerated() {
              precondition((1...9).contains(group.items.count))
              let top = min(lastTop, row)
              for (col, item) in group.items.enumerated() {
                view.configureDynamic(theme: theme, rows: rows, expanded: expanded, activeRow: row, activeCol: col,
                                      scrollTopRow: top, hasMoreCandidates: true, chevronPointsUp: false)
                guard let frame = view.selectionFrame else { preconditionFailure("missing selection") }
                let hit = view.hitTestElement(at: CGPoint(x: frame.midX, y: frame.midY))
                precondition(hit == .candidate(row: row, col: col, globalIndex: item.globalIndex))
                precondition(view.fittedSize.width > frame.midX && view.fittedSize.height > frame.midY)
                checks += 1
              }
            }
          }
        }
      }
      view.configureStatus(theme: theme, message: "中")
      precondition(view.selectionFrame == nil && view.hitTestElement(at: .zero) == nil)
    }
    print("Capsule: \(checks) navigation/hit checks, 256 modifier combinations, 5 Rime ABI sizes passed")
  }

  // Isolate selection changes on a fixed candidate list. This excludes panel
  // drawing, client communication, Rime lookup, and animation playback.
  private static func benchmark() {
    let theme = SquirrelTheme()
    let view = SquirrelCapsuleView(frame: .zero)
    let items = (0..<144).map { CapsuleCandidateItem(globalIndex: $0, text: String(UnicodeScalar(0x4e00 + $0)!)) }
    for expanded in [false, true] {
      let rows = SquirrelCapsuleView.packRows(items: items, theme: theme, expanded: expanded)
      let ns = (0..<7).map { _ in
        autoreleasepool {
          let start = DispatchTime.now().uptimeNanoseconds
          for i in 0..<1200 {
            let row = expanded ? i / 6 % 5 : 0
            view.configureDynamic(theme: theme, rows: rows, expanded: expanded, activeRow: row,
                                  activeCol: i % rows[row].items.count, scrollTopRow: 0,
                                  hasMoreCandidates: true, chevronPointsUp: false, animated: true)
          }
          return Double(DispatchTime.now().uptimeNanoseconds - start) / 1200
        }
      }
      print("configureDynamic expanded=\(expanded) median \(ns.sorted()[3]) ns/update")
    }
  }
}
