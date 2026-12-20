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
    checkStyles()
    checkLayouts()
    checkExpandedBounds()
    let native = CapsuleStyle()
    precondition(native.appearance.accent == .system && native.capsuleSelectionColor == CandidateAppearance().accentFill)
    precondition(native.resolvedHighlightedCandidateTextColor == .white)
    precondition(native.resolvedHighlightedLabelColor == NSColor.white.withAlphaComponent(0.84))
    checkAppearance(native)
    checkColorsAndShapes()
    checkGlassSurface()
    checkAppearance(CapsuleStyle(appearance: CandidateAppearance(capsuleShowChevron: false)))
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

  private static func checkStyles() {
    for width in [Int.min, 239, 240, 397, 600, 601, Int.max] {
      for height in [Int.min, 21, 22, 28, 48, 49, Int.max] {
        for point in [Int.min, 11, 12, 16, 28, 29, Int.max] {
          let value = CandidateAppearance(capsulePlacement: "bad", capsuleWidth: width, capsuleHeight: height,
                                          fontFace: "missing-test-font", fontPoint: point)
          let style = CapsuleStyle(appearance: value)
          precondition(style.appearance.normalized == style.appearance && style.capsulePlacement == .auto)
          precondition(style.capsuleWidth == CGFloat(max(240, min(600, width))))
          precondition(style.capsuleHeight == CGFloat(max(22, min(48, height))))
          precondition(style.font.fontName == "PingFangSC-Regular" && style.font.pointSize == CGFloat(max(12, min(28, point))))
          precondition(style.capsuleLabelFont.pointSize == max(8, (style.font.pointSize * 0.54).rounded()))
        }
      }
    }
    print("Capsule: 343 style bounds, fallback fonts and native appearance changes passed")
  }

  private static func checkColorsAndShapes() {
    let accents = CandidateAppearance.Accent.allCases
    precondition(accents == [.system, .blue, .purple, .pink, .red, .orange, .yellow, .green, .graphite])
    precondition(Set(accents.compactMap(\.rgb)).count == 8)
    for accent in accents {
      if let rgb = accent.rgb { precondition(CandidateAppearance.Accent.nearest(to: rgb) == accent) }
      for shape in CandidateAppearance.Shape.allCases {
        let style = CapsuleStyle(appearance: .init(accent: accent, shape: shape))
        precondition(style.resolvedHighlightedCandidateTextColor == .white)
        precondition(style.resolvedHighlightedLabelColor == NSColor.white.withAlphaComponent(0.84))
        precondition(style.resolvedCandidateTextColor == .labelColor && style.resolvedLabelColor == .secondaryLabelColor)
        if accent == .yellow {
          precondition(style.capsuleSelectionColor.brightnessComponent < accent.color.brightnessComponent)
        }
        checkAppearance(style)
      }
    }
  }

  // Inspect just the app's overlay. WindowServer supplies the underlying glass.
  private static func checkGlassSurface() {
    let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    let surface = CandidateGlassSurface(frame: NSRect(x: 0, y: 0, width: 240, height: 28))
    for scheme in [NSAppearance.Name.aqua, .darkAqua] {
      surface.appearance = NSAppearance(named: scheme)
      for radius: CGFloat in [8, 14] {
        func opacity(_ glass: CandidateAppearance.Glass) -> CGFloat {
          surface.apply(glass, radius: radius)
          let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 480, pixelsHigh: 56, bitsPerSample: 8,
                                        samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
          let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
          NSGraphicsContext.saveGraphicsState()
          defer { NSGraphicsContext.restoreGraphicsState() }
          NSGraphicsContext.current = graphics
          graphics.cgContext.scaleBy(x: 2, y: 2)
          graphics.cgContext.clear(surface.bounds)
          surface.draw(surface.bounds)
          let center = bitmap.colorAt(x: 240, y: 28)!.alphaComponent
          if !reduced && glass == .clear {
            for x in stride(from: 32, through: 448, by: 8) {
              for y in [4, 28, 51] { precondition(bitmap.colorAt(x: x, y: y)!.alphaComponent == 0) }
            }
            if #available(macOS 26.0, *) {
              let edge = [1, 54].map { bitmap.colorAt(x: 48, y: $0)!.alphaComponent }
              precondition(edge.max()! > 0 && edge.max()! > edge.min()!)
            }
          }
          return center
        }
        let regular = opacity(.regular), dense = opacity(.dense), clear = opacity(.clear)
        if reduced {
          precondition(clear == 1 && regular == 1 && dense == 1)
        } else {
          precondition(clear == 0 && regular > clear && dense > regular && dense < 1)
        }
      }
    }
    print("Glass: clear center, edge highlight and ordered material opacities passed")
  }

  private static func checkAppearance(_ theme: CapsuleStyle) {
    let view = SquirrelCapsuleView(frame: .zero)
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
            let expected: NSColor = theme.appearance.accentFill
            precondition(layer.backgroundColor == expected.cgColor)
          }
          if theme.appearance.shape == .capsule {
            precondition(layer.cornerRadius > 0 && layer.cornerRadius * 2 == layer.frame.height)
          } else {
            precondition(layer.cornerRadius > 0 && layer.cornerRadius * 2 < layer.frame.height)
          }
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

  private static func checkExpandedBounds() {
    let view = SquirrelCapsuleView(frame: .zero)
    for width in [240, 267, 397, 600] {
      for size in [12, 16, 21, 28] {
        let style = CapsuleStyle(appearance: .init(capsuleWidth: width, fontPoint: size))
        for word in ["需", "这是一个尾字必须可见的长候选词甲"] {
          let items = (0..<10).map { CapsuleCandidateItem(globalIndex: $0, text: word, label: String(($0 + 1) % 10)) }
          let rows = SquirrelCapsuleView.packRows(items: items, theme: style, expanded: true)
          let glyph = (word as NSString).size(withAttributes: [.font: style.font])
          let label = ("8" as NSString).size(withAttributes: [.font: style.capsuleLabelFont])
          let minimum = ceil(label.width) + style.capsuleLabelGap + glyph.width + 2 * style.capsuleItemPaddingX
          for (row, layout) in rows.enumerated() {
            var lastEdge: CGFloat = 0
            for col in layout.items.indices {
              view.configureDynamic(theme: style, rows: rows, expanded: true, activeRow: row, activeCol: col,
                                    scrollTopRow: 0, hasMoreCandidates: true, chevronPointsUp: false,
                                    expandedRowLimit: rows.count)
              guard let frame = view.selectionFrame else { preconditionFailure("Missing page selection") }
              precondition(frame.width >= minimum && frame.height >= glyph.height && frame.minX >= lastEdge)
              precondition(frame.maxX <= view.fittedSize.width && frame.maxY <= view.fittedSize.height)
              lastEdge = frame.maxX
            }
          }
        }
      }
    }
  }

  private static func checkLayouts() {
    let theme = CapsuleStyle()
    let view = SquirrelCapsuleView(frame: .zero)
    // Reference sizes exclude the outer window stroke. Keep the text anchor fixed
    // as the first word grows from one character to three.
    for (word, width) in [("小", 36), ("消费", 52), ("小飞鼠", 68)] {
      let rows = SquirrelCapsuleView.packRows(items: [.init(globalIndex: 0, text: word)], theme: theme, expanded: false)
      view.configureDynamic(theme: theme, rows: rows, expanded: false, activeRow: 0, activeCol: 0,
                            scrollTopRow: 0, hasMoreCandidates: true, chevronPointsUp: false)
      precondition(view.selectionFrame == NSRect(x: 2, y: 2, width: CGFloat(width), height: 24))
      guard let textX = view.selectedTextX else { preconditionFailure("Missing first candidate") }
      precondition(abs(textX - 16) <= 0.25)
    }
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
                if !expanded {
                  guard let textX = view.selectedTextX else { preconditionFailure("missing candidate text") }
                  precondition(abs(textX - frame.minX - 14) <= 0.5, "Inconsistent selection key margin")
                }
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
    let theme = CapsuleStyle()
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
