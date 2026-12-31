import AppKit
import Carbon
import SwiftUI
import Combine
import AVFoundation
import Observation

enum UIProperties {
  @MainActor static func run() async {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let row = RowFeedback()
    for text in ["已保存", "Saved", "已保存 Momonga"] {
      let stale = row.show(true, text, duration: .seconds(60))
      let current = row.show(false, text, duration: .seconds(60))
      await stale.value
      precondition(row.result?.ok == false && row.result?.text == text)
      let last = row.show(true, text, duration: .zero)
      await current.value
      await last.value
      precondition(row.result == nil)
    }
    await silentUpdates()
    await endpointEvents()
    await secretWrites()
    await settingsEvents()
    await microphoneNotifications()
    await diagnosticFeedback()
    await languageSwitch()
    await iceBoostSection()
    await keyLinks()
    renderedControls()
    sidebarLabels()
    glassSlider()
    appearanceIcon()
    modeItem()
    brandMark()
    dictionaryLines()
    updateList()
    pinyinAvailability()
    guideAllowsQuit()
    updateGates()
    windowEvents()
    deferredCloseSequences()
    print("UI: dictation panel")
    hudEvents()
    hudClickWindow()
    routes()
    secretEdits()
    endpoints()
    await localModels()
    history()
    dictationStatus()
    if ProcessInfo.processInfo.environment["MOMONGA_BENCHMARK_UI"] == "1" { benchmarkHistory() }
    print("UI properties passed: window lifecycle, layout, notifications, update gates, endpoint and secret timers, models and history")
  }

  @MainActor
  private final class Settings: EndpointSettings {
    var settings = AppSettings()
    var writes = 0
    func updateSettings(_ mutate: (inout AppSettings) -> Void) {
      mutate(&settings)
      settings.normalizeProviders()
      settings.saveCurrentPolishModeProfile()
      writes += 1
    }
  }

  @MainActor private static func endpointEvents() async {
    let base = "https://example.test/v1"
    let next = "https://example.test/v2"
    for target in [ProviderEndpoint.doubao, .dashscope, .speech(.custom), .polish(.custom, .smart)] {
      let store = Settings()
      store.settings.dictationEnabled = true
      store.settings.openAIASRPreset = .custom
      store.settings.asrProvider = target == .doubao ? .doubao : (target == .dashscope ? .dashscopeRealtime : .openAICompatible)
      store.settings.llmProvider = .custom
      store.settings.polishMode = .smart
      let polish = target.path == \AppSettings.llmBaseURL
      let draft = EndpointDraft()
      let probe = EndpointProbe()

      // Only the speech service has a test.
      for changed in [true, false] where !polish {
        store.settings[keyPath: target.path] = base
        let field = draft.binding(target, store)
        field.wrappedValue = next
        precondition(store.settings[keyPath: target.path] == base)
        let pending = draft.task
        var resumed: CheckedContinuation<Void, Never>?
        var results: [String] = []
        // Start before the draft timer fires. The post-flush onChange must not
        // cancel this probe. The service deliberately ignores cancellation.
        await withCheckedContinuation { started in
          probe.run(draft: draft, store: store) { snapshot in
            await withCheckedContinuation { parked in
              resumed = parked
              started.resume()
            }
            return snapshot[keyPath: target.path]
          } completion: { results.append($0) }
        }
        precondition(probe.running && probe.url == next && !probe.changed(to: next))
        await pending?.value
        precondition(store.settings[keyPath: target.path] == next)
        let active = probe.task!
        if changed {
          // Same origin, different URL path.
          precondition(probe.changed(to: base) && active.isCancelled && !probe.running)
        }
        resumed?.resume()
        await active.value
        precondition(!probe.running && results == (changed ? [] : [next]))
        field.wrappedValue = base + "stale"
        precondition(store.settings[keyPath: target.path] == next)
      }
      // Interleave a second edit with an external change and with expiry.
      for event in 0...3 {
        store.settings[keyPath: target.path] = base
        draft.binding(target, store).wrappedValue = base + "a"
        let first = draft.task!
        draft.binding(target, store).wrappedValue = base + "ab"
        let last = draft.task!
        precondition(first.isCancelled)
        switch event {
        case 0: draft.cancel()
        case 1: draft.flush(store)
        case 2:
          store.settings[keyPath: target.path] = next
          draft.cancelIfStale(store.settings)
        default: break
        }
        await first.value
        await last.value
        precondition(store.settings[keyPath: target.path] == [base, base + "ab", next, base + "ab"][event])
      }
      if target == .speech(.custom) || polish {
        func account() -> KeychainAccount { polish ? store.settings.polishAccount : store.settings.compatibleASRAccount }
        store.settings[keyPath: target.path] = "invalid url"
        precondition(account() == .invalid)
        draft.binding(target, store).wrappedValue = next
        await draft.task?.value
        // A committed URL unlocks the secret field without needing blur.
        precondition(account() != .invalid)
        var written: [KeychainAccount] = []
        let key = SecretDraft { _, id in written.append(id); return true }
        key.load(account()) { _ in .notFound }
        key.edit("typed", for: account())
        precondition(written == [account()])
      }
    }
    // Changing the mode or the service keeps the address being typed for the one it leaves.
    do {
      let draft = EndpointDraft()
      for mode in [PolishMode.smart, .custom] {
        let s = Settings()
        s.settings.asrProvider = .doubao
        s.settings.dictationEnabled = true
        s.settings.polishMode = mode
        s.settings.llmProvider = .custom
        s.settings.llmBaseURL = base
        let old = draft.binding(.polish(.custom, mode), s)
        old.wrappedValue = next
        let timer = draft.task!
        draft.choose(in: s) { $0.switchPolishMode(to: .light) }
        old.wrappedValue = base
        await timer.value
        precondition(timer.isCancelled && s.settings.polishMode == .light)
        s.settings.switchPolishMode(to: mode)
        precondition(s.settings.llmBaseURL == next && s.settings.llmProvider == .custom)
      }
    }
    for id in ["groq", "openai", "siliconflow"] {
      let store = Settings()
      store.settings.dictationEnabled = true
      store.settings.asrProvider = .openAICompatible
      store.settings.openAIASRPreset = .custom
      store.settings.openAIASRBaseURL = base
      let draft = EndpointDraft()
      let original = draft.binding(.speech(.custom), store)
      original.wrappedValue = next
      let timer = draft.task!
      draft.choose(in: store) { $0.chooseEngine(id) }
      original.wrappedValue = base + "/stale"
      await timer.value
      precondition(timer.isCancelled && store.writes == 2 && store.settings.engineChoice.id == id)
      precondition(store.settings.openAIASRBaseURL.isEmpty && store.settings.openAIASRProviderBaseURLs["custom"] == next)
      store.settings.chooseEngine("custom")
      precondition(store.settings.openAIASRBaseURL == next)
    }
  }

  @MainActor private static func secretWrites() async {
    for action in 0...5 {
      var writes: [String] = []
      let draft = SecretDraft { text, key in
        precondition(key == .doubaoApiKey)
        writes.append(text)
        return true
      }
      draft.load(.doubaoApiKey) { _ in .notFound }
      let id = UUID()
      SecretFieldFlusher.register(id: id) { draft.flush() }
      defer { SecretFieldFlusher.unregister(id: id) }
      for n in 1...164 {
        draft.edit(String(repeating: "a", count: n), for: .doubaoApiKey)
      }
      precondition(writes.isEmpty)
      let timer = draft.timer!
      let original = draft.value
      switch action {
      case 0: SecretFieldFlusher.flushAll()
      case 1: draft.flush()
      case 2: draft.edit("pasted", for: .doubaoApiKey)
      case 3:
        draft.load(.dashscopeApiKey) { _ in .value("untouched") }
        draft.edit("stale", for: .doubaoApiKey)
        precondition(draft.value == "untouched")
      case 4: draft.edit("", for: .doubaoApiKey)
      default: break
      }
      if action != 5 { precondition(timer.isCancelled && writes.count == (action == 4 ? 0 : 1)) }
      await timer.value
      SecretFieldFlusher.flushAll()
      precondition(writes == (action == 4 ? [] : [action == 2 ? "pasted" : original]))
    }
    var attempts = 0
    let retry = SecretDraft { _, _ in attempts += 1; return attempts > 1 }
    retry.load(.doubaoAppKey) { _ in .value("old") }
    retry.edit("", for: .doubaoAppKey)
    precondition(retry.saveFailed)
    retry.flush()
    precondition(!retry.saveFailed && attempts == 2)
    retry.flush()
    precondition(attempts == 2)
  }

  @MainActor private static func microphoneNotifications() async {
    let center = NotificationCenter()
    let names = (0..<32).map { $0.isMultiple(of: 3) ? AVCaptureDevice.wasConnectedNotification : AVCaptureDevice.wasDisconnectedNotification }
    var delivered: [Notification.Name] = []
    let sub = MicrophoneEvents.changes(in: center).sink { note in
      MainActor.preconditionIsolated()
      delivered.append(note.name)
    }
    await Task.detached {
      for name in names {
        center.post(name: name, object: nil)
        center.post(name: Notification.Name("unrelated"), object: nil)
      }
    }.value
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    sub.cancel()
    let resumed = MicrophoneEvents.changes(in: center).sink { note in
      MainActor.preconditionIsolated()
      delivered.append(note.name)
    }
    await Task.detached {
      for name in names.reversed() { center.post(name: name, object: nil) }
    }.value
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    resumed.cancel()
    precondition(delivered == names + names.reversed())
  }

  // The 外观 page's input source icon: one row at both page widths, and both template
  // icons visible against their own segment in light and dark mode.
  @MainActor private static func appearanceIcon() {
    for scheme in [ColorScheme.light, .dark] {
      for choice in InputIconChoice.allCases {
        for width in [415, 680] {
          for pending in [false, true] {
            let row = AppearancePage.iconRow(choice, needsRestart: pending)
              .frame(width: CGFloat(width)).background(Color.canvas).environment(\.colorScheme, scheme)
            let size = NSHostingView(rootView: row).fittingSize
            precondition(size.width == CGFloat(width) && (48...82).contains(size.height), "Show only one icon row")
          }
        }
        let picker = AppearancePage.iconPicker(choice).background(Color.card).environment(\.colorScheme, scheme)
        let bitmap = NSBitmapImageRep(cgImage: ImageRenderer(content: picker).cgImage!)
        for center in [bitmap.pixelsWide / 4, bitmap.pixelsWide * 3 / 4] {
          let mid = bitmap.pixelsHigh / 2
          let base = bitmap.colorAt(x: center - 12, y: mid)!.usingColorSpace(.sRGB)!.redComponent
          var ink = 0
          for x in center-9...center+9 {
            for y in mid-8..<mid+8 {
              let level = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!.redComponent
              if (scheme == .dark ? level - base : base - level) > 0.2 { ink += 1 }
            }
          }
          precondition(ink > 40, "Both input icons must remain visible in light and dark mode")
        }
      }
    }
  }

  // V2-W13-2: the input method's 中/英 item in the menu bar and the floating 中/英 hint start on.
  // The item shows only while Shift or Caps Lock switches 中/英, by one rule the 输入 page and the
  // input method share. Without a switch key the 外观 row is off, disabled and says why in one line.
  @MainActor private static func modeItem() {
    let defaults = CandidateAppearance()
    precondition(!defaults.hideMenuStatusIcon && !defaults.hideStatusPopup, "The 中/英 item and the hint start on")
    let actions = AsciiSwitchAction.allCases
    for left in actions {
      for right in actions {
        for caps in actions {
          var snap = RimeSettingsSnapshot()
          (snap.shiftLAction, snap.shiftRAction, snap.capsLockAction) = (left, right, caps)
          precondition(snap.switchKeysWork == (snap.shiftSwitches || snap.capsLockSwitches), "\(left) \(right) \(caps)")
        }
      }
    }
    // Like librime: a style that is missing or unknown binds nothing; the mode-setting styles switch.
    precondition(!CandidateAppearance.switchesLanguage([]) && !CandidateAppearance.switchesLanguage([nil, "noop", "bogus"]))
    precondition(CandidateAppearance.switchesLanguage([nil, nil, "set_ascii_mode"]))
    precondition(CandidateAppearance.switchesLanguage(["unset_ascii_mode"]))
    for hide in [false, true] {
      for keys in [false, true] {
        let appearance = CandidateAppearance(hideMenuStatusIcon: hide)
        precondition(appearance.showsModeItem(switchKeys: keys) == (!hide && keys))
        let row = AppearanceControls.modeItemRow(appearance, switchKeysWork: keys)
        precondition(row.isOn == (!hide && keys) && row.enabled == keys && (row.detail == nil) == keys)
      }
    }
    let english = L10n.shared.isEnglish
    defer { L10n.shared.apply(preference: english ? .en : .zhHans) }
    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      let detail = AppearanceControls.modeItemRow(defaults, switchKeysWork: false).detail ?? ""
      precondition(detail.contains("Shift") && detail.contains("Caps Lock")
                   && detail.contains(language == .en ? "Chinese/English" : "中英文"), detail)
    }
  }

  // The sidebar, onboarding and 通用 draw the mark in code. At rest it must be Momonga/brand-mark.svg, the
  // drawing the app icon and the input source badge come from, and the wink must move only the right eye.
  @MainActor private static func brandMark() {
    func alpha(_ width: Int, _ height: Int, _ draw: (CGContext) -> Void) -> [UInt8] {
      var bytes = [UInt8](repeating: 0, count: width * height * 4)
      bytes.withUnsafeMutableBytes { raw in
        draw(CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!)
      }
      return stride(from: 3, to: bytes.count, by: 4).map { bytes[$0] }
    }
    let bounds = MomongaLogoShape.bounds
    let width = 306, height = Int((CGFloat(width) / MomongaLogoShape.aspect).rounded())
    func mark(_ shape: MomongaLogoShape) -> [UInt8] {
      let renderer = ImageRenderer(content: shape.fill(Color.black, style: FillStyle(eoFill: true))
        .frame(width: CGFloat(width), height: CGFloat(height)))
      renderer.scale = 1
      let image = renderer.cgImage!
      return alpha(width, height) { $0.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height)) }
    }
    // The SVG's viewBox is 220 x 160 units; bounds are in those units, y down.
    let svg = NSImage(contentsOf: Bundle.main.url(forResource: "brand-mark", withExtension: "svg")!)!
    let scale = CGFloat(width) / bounds.width
    let expected = alpha(width, height) { context in
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
      svg.draw(in: CGRect(x: -bounds.minX * scale, y: CGFloat(height) - (160 - bounds.minY) * scale,
                          width: 220 * scale, height: 160 * scale))
      NSGraphicsContext.restoreGraphicsState()
    }
    let rest = mark(MomongaLogoShape())
    let ink = expected.filter { $0 > 128 }.count
    func differing(_ other: [UInt8]) -> [Int] { rest.indices.filter { abs(Int(rest[$0]) - Int(other[$0])) > 128 } }
    // A one-pixel shift differs in about 1.5% of the ink.
    precondition(ink > width * height / 2 && differing(expected).count <= ink / 200, "The app's mark must match brand-mark.svg")
    let wink = differing(mark(MomongaLogoShape(rightEyeWink: 1)))
    precondition(wink.count > 500 && wink.allSatisfy { $0 % width > width / 2 }, "Winking must close only the right eye")
  }

  // 词典: the header counts words, or the matches while searching, and the page says
  // nothing about syncing unless the words didn't reach the input method.
  @MainActor private static func dictionaryLines() {
    precondition(DictionaryPage.count(shown: nil, of: 6) == L("6 个词", "6 words"))
    precondition(DictionaryPage.count(shown: nil, of: 1) == L("1 个词", "1 word"))
    precondition(DictionaryPage.count(shown: 2, of: 6) == L("2 / 6 个词", "2 of 6 words"))
    let quiet: [RimeConfigManager.TermSync?] = [nil, .saved(included: 3, skipped: 0, hasScheme: true),
                                                .saved(included: 3, skipped: 2, hasScheme: true),
                                                .saved(included: 3, skipped: 0, hasScheme: false),
                                                .deferred(included: 3), .invalidReading]
    for sync in quiet { precondition(DictionaryPage.failure(sync) == nil) }
    for sync: RimeConfigManager.TermSync in [.failure, .missingValidator] {
      precondition(DictionaryPage.failure(sync)?.isEmpty == false)
    }
  }

  // The sidebar is as narrow as its longest label allows. Each page's row, selected (the heavier
  // weight) and with the update dot, must fit in either language, measured at the row's own font.
  // So must every line its bottom can show, on one line: each readiness message, the download at
  // every percentage and every other notice, as the sidebar draws them.
  @MainActor private static func sidebarLabels() {
    struct Row: View {
      let page: StudioPage
      @Namespace private var namespace
      var body: some View {
        SidebarItemRow(page: page, label: page.label, selected: true, showBadgeDot: true, namespace: namespace) {}
      }
    }
    // Bottom lines allowed a second line, by state. None needs one; one that fits again leaves the list.
    let twoLines: Set<String> = []
    func lineWidth(_ notice: SidebarNotice) -> CGFloat {
      NSHostingView(rootView: SidebarNoticeRow(notice: notice) {}.environment(\.locale, L10n.shared.locale).fixedSize())
        .fittingSize.width
    }
    let saved = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
    defer { L10n.shared.apply(preference: saved) }
    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      for page in StudioPage.allCases {
        let row = NSHostingView(rootView: Row(page: page).fixedSize()).fittingSize.width
        let needed = row + 2 * SidebarItemRow.inset
        precondition(row > 0 && needed <= Metrics.sidebarWidth, "“\(page.label)” needs a \(needed) pt sidebar")
      }
      let lines = SidebarNotice.testEveryLine()
      precondition(twoLines.isSubset(of: lines.map(\.state)))
      let readiness: [DictationReadiness] = [.needsKey(.recognition), .needsKey(.polish), .needsSignIn,
                                             .needsDownload(size: "~1.6 GB"), .needsDownload(size: nil), .unsupported]
      precondition(readiness.allSatisfy { state in lines.contains { $0.notice.text == state.message } })
      for (state, notice) in lines {
        let width = lineWidth(notice)
        precondition(width > 0)
        if twoLines.contains(state) {
          precondition(width > Metrics.sidebarWidth, "“\(notice.text)” fits now: take \(state) off the two-line list")
        } else {
          precondition(width <= Metrics.sidebarWidth, "“\(notice.text)” needs a \(width) pt sidebar")
        }
      }
      guard !twoLines.contains("downloading") else { continue }
      for percent in 0...100 {
        let notice = SidebarNotice.dictation(conflicts: 0, of: 1, microphone: .authorized, readiness: .downloading(percent: percent))!
        precondition(notice.tone == .working && lineWidth(notice) <= Metrics.sidebarWidth, "“\(notice.text)” wraps")
      }
    }
  }

  @MainActor private static func glassSlider() {
    var glass = CandidateAppearance().glass
    let slider = GlassSlider(selection: Binding(get: { glass }, set: { glass = $0 }))
    precondition(slider.position.wrappedValue == 1)
    let stops: [(Double, CandidateAppearance.Glass, Double)] = [
      (0, .clear, 0), (0.49, .clear, 0), (0.5, .regular, 1), (1, .regular, 1),
      (1.49, .regular, 1), (1.5, .dense, 2), (2, .dense, 2)
    ]
    for (input, expected, position) in stops + stops.reversed() {
      slider.position.wrappedValue = input
      precondition(glass == expected && slider.position.wrappedValue == position)
    }
  }

  /// V2.1-PAL-40: after the uninstall the closing alert stood on the confirmation sheet, which still
  /// said 「正在卸载…」 (VM, 27.3.1, builds 52 and 53). Here with the real SwiftUI sheet from 通用 in a
  /// window: when the report reaches the app delegate no sheet may be attached any more.
  @MainActor private static func uninstallConfirmation() async {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("uninstall-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let system = Uninstaller.System(
      leaveInputSources: { true }, listedInputSources: { (ime: false, palette: false) }, stopProcesses: { true },
      loginItem: LoginItem.System(status: { .off }, register: {}, unregister: {}, applied: { nil }, remember: { _ in }),
      deleteKeychainItems: { true }, removeDefaults: { _ in },
      trash: { _ in Thread.sleep(forTimeInterval: 0.3) })
    func window(_ lifecycle: AppLifecycle) -> NSWindow {
      struct Host: View {
        @ObservedObject var lifecycle: AppLifecycle
        @State var presented = true
        var body: some View {
          Color.clear.frame(width: 600, height: 500)
            .modifier(UninstallConfirmation(isPresented: $presented, lifecycle: lifecycle))
        }
      }
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.titled],
                            backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = NSHostingView(rootView: Host(lifecycle: lifecycle))
      window.orderFrontRegardless()
      return window
    }
    func spin(until done: () -> Bool, _ what: String) async {
      for _ in 0..<300 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
      precondition(done(), what)
    }
    let lifecycle = AppLifecycle()
    lifecycle.uninstaller = Uninstaller(home: root, app: root.appendingPathComponent("小飞鼠.app"), temporary: root, system: system)
    lifecycle.prepareUninstall = { nil }
    let host = window(lifecycle)
    defer { host.orderOut(nil) }
    await spin(until: { host.attachedSheet != nil }, "The confirmation must be attached for this check")
    var sheetAtAlert: NSWindow?? = .none
    lifecycle.finishUninstall = { _ in sheetAtAlert = .some(host.attachedSheet) }
    precondition(lifecycle.uninstall(rime: .keep) == nil && lifecycle.uninstalling)
    await spin(until: { sheetAtAlert != nil }, "No report")
    precondition(sheetAtAlert! == nil, "The closing alert came while the confirmation was attached")
    try? await Task.sleep(for: .milliseconds(300))
    precondition(host.attachedSheet == nil, "The confirmation came back")

    // What builds 52 and 53 did: end the attached sheet from AppKit while SwiftUI still presents it.
    let probe = AppLifecycle()
    let other = window(probe)
    defer { other.orderOut(nil) }
    await spin(until: { other.attachedSheet != nil }, "The probe's confirmation must be attached")
    if let sheet = other.attachedSheet { other.endSheet(sheet) }
    let rightAfter = other.attachedSheet
    try? await Task.sleep(for: .milliseconds(300))
    print("Uninstall confirmation: right after endSheet the sheet is \(rightAfter == nil ? "gone" : "still attached"), "
          + "300 ms later \(other.attachedSheet == nil ? "gone" : "still attached")")
    print("Uninstall confirmation: closes before the closing alert")
  }

  // Run the SwiftUI settings hierarchy under AppKit's normal event loop.
  @MainActor static func runPreview() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in
      editorAfterClose()
      candidatePreview()
      await logoBattle()
      await goldMark()
      await historyCopy()
      await deliveredPill()
      await hudWindows()
      await uninstallConfirmation()
      precondition(!app.isActive)
      exit(0)
    }
    app.run()
    preconditionFailure("Preview stopped before completing the layout checks")
  }

  @MainActor private static func candidatePreview() {
    // Give AppKit glass a window and a fixed layout proposal without ordering it onscreen.
    func mount<Content: View>(_ host: NSHostingView<Content>, size: NSSize) -> NSWindow {
      let bounds = NSRect(origin: .zero, size: size)
      let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      host.sizingOptions = []
      host.frame = bounds
      window.contentView = host
      return window
    }
    func findBar(_ view: NSView) -> SquirrelCapsuleView? {
      if let bar = view as? SquirrelCapsuleView { return bar }
      for child in view.subviews {
        if let bar = findBar(child) { return bar }
      }
      return nil
    }
    print("Candidate preview: native layouts")
    let words = ["得到的", "多大的", "大大大", "淡淡的", "大大的", "到达的"]
    for (width, height, point, chevron) in [(397, 28, 16, true), (240, 22, 28, false), (600, 48, 12, true)] {
      let appearance = CandidateAppearance(capsuleWidth: width, capsuleHeight: height, fontPoint: point, capsuleShowChevron: chevron)
      let style = CapsuleStyle(appearance: appearance)
      let size = NSSize(width: style.capsuleWidth, height: SquirrelCapsuleView.barHeight(for: style))
      let preview = NativeCandidatePreview(style: style, words: words, inline: false)
      let host = NSHostingView(rootView: preview.frame(width: size.width, height: size.height))
      let window = mount(host, size: size)
      defer { window.close() }
      host.layoutSubtreeIfNeeded()
      guard let bar = findBar(host), let selected = bar.selectionFrame else { preconditionFailure("missing preview") }
      precondition(bar.fittedSize == size && bar.bounds.size == size)
      precondition(selected.minX == 2 && selected.minY == 2 && selected.maxY == size.height - 2)
      let target = bar.hitTestElement(at: NSPoint(x: size.width - 14, y: size.height / 2))
      precondition((target == .chevron) == chevron)
      if point == 16 { precondition(size == NSSize(width: 397, height: 28)) }
    }

    // Exercise the settings page at both compact and full preview widths.
    for available in [CGFloat(490), 680] {
      print("Candidate preview: settings at \(Int(available)) pt")
      let size = NSSize(width: available + 2 * Metrics.pageHorizontal, height: 750)
      func controls(_ appearance: CandidateAppearance) -> some View {
        Page(title: "Appearance") {
          AppearanceControls(appearance: .constant(appearance))
        }
      }
      let host = NSHostingView(rootView: controls(.init()))
      print("Candidate preview: mount settings page")
      let window = mount(host, size: size)
      defer { window.close() }
      host.layoutSubtreeIfNeeded()
      if available == 680 {
        guard let bar = findBar(host), let textX = bar.selectedTextX else {
          preconditionFailure("Missing first candidate")
        }
        let bounds = bar.convert(bar.bounds, to: host)
        let prefix = ("就决定是你了，" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 15)])
        let pinyinX = Metrics.pageHorizontal + 28 + ceil(prefix.width)
        precondition(abs(bounds.minX + textX - pinyinX) <= 1, "First candidate should align to the pinyin")
      }
      for placement in ["auto", "below", "inline_right"] {
        let appearance = CandidateAppearance(capsulePlacement: placement, capsuleWidth: 600, capsuleShowChevron: false)
        print("Candidate preview: placement \(placement)")
        host.rootView = controls(appearance)
        host.layoutSubtreeIfNeeded()
        guard let bar = findBar(host) else { preconditionFailure("missing settings preview") }
        let box = bar.convert(bar.bounds, to: host).offsetBy(dx: -Metrics.pageHorizontal, dy: 0)
        precondition(bar.fittedSize == box.size && box.minX >= 0 && box.maxX <= available)
        precondition((240...600).contains(box.width) && box.height == 28)
        precondition(bar.hitTestElement(at: NSPoint(x: box.width - 14, y: box.height / 2)) != .chevron)
        if available == 680 && placement != "inline_right" { precondition(box.width == 600) }
      }
    }
    print("Candidate preview: layouts passed")
  }

  /// V2-W6-2: switching the language rebuilt only the views that observed it, so rows drawn by
  /// other views, such as 同步 and 导出诊断日志 on 通用, kept the old language. Each page switches
  /// while it is shown and must then show no string that only the other language has.
  @MainActor private static func languageSwitch() async {
    print("UI: live language switch")
    let saved = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
    // Every L() is a tracked read, like a property of an @Observable model.
    final class Count: @unchecked Sendable { var value = 0 }
    let redraws = Count()
    L10n.shared.apply(preference: .zhHans)
    withObservationTracking { _ = L("中文", "English") } onChange: { redraws.value += 1 }
    L10n.shared.apply(preference: .en)
    precondition(redraws.value == 1, "L() is not observed")
    let keychain = KeychainStore.testRead, install = RimeConfigManager.testInstallState
    let microphone = AudioRecorder.testAuthorization, microphones = AudioRecorder.testInputDevices
    let locales = AppleSpeechModelManager.testLocales
    // The pages read stand-ins instead of this Mac's secrets, input method and microphones.
    KeychainStore.testRead = { _ in .notFound }
    RimeConfigManager.testInstallState = .ready
    AudioRecorder.testAuthorization = .authorized
    AudioRecorder.testInputDevices = []
    AppleSpeechModelManager.testLocales = (installed: ["zh_cn"], supported: ["zh_cn", "en_us"])
    // SwiftUI builds the accessibility tree, which carries every string on screen, only for a
    // client such as VoiceOver. This asks for it inside this process.
    let enhanced = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    _ = NSApp.perform(enhanced, with: NSNumber(value: true), with: "AXEnhancedUserInterface" as NSString)
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      _ = NSApp.perform(enhanced, with: NSNumber(value: false), with: "AXEnhancedUserInterface" as NSString)
      KeychainStore.testRead = keychain
      RimeConfigManager.testInstallState = install
      AudioRecorder.testAuthorization = microphone
      AudioRecorder.testInputDevices = microphones
      AppleSpeechModelManager.testLocales = locales
      L10n.shared.apply(preference: saved)
      try? FileManager.default.removeItem(at: home)
    }
    let coordinator = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: {
      preconditionFailure("A language switch never deploys")
    }))
    coordinator.settings.hasCompletedOnboarding = true
    coordinator.settings.dictationEnabled = true
    coordinator.settings.asrProvider = .doubao
    coordinator.settings.normalizeProviders()
    coordinator.micAuthStatus = .authorized

    func strings(_ element: Any, depth: Int = 0) -> Set<String> {
      guard depth < 80, let node = element as? NSObject else { return [] }
      func call(_ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
      }
      var found = Set(["accessibilityLabel", "accessibilityTitle", "accessibilityValue"]
        .compactMap { call($0) as? String }.filter { !$0.isEmpty })
      for child in call("accessibilityChildren") as? [Any] ?? [] { found.formUnion(strings(child, depth: depth + 1)) }
      return found
    }
    func settle(_ host: NSView) async {
      host.layoutSubtreeIfNeeded()
      try? await Task.sleep(for: .milliseconds(250))
      host.layoutSubtreeIfNeeded()
    }
    // Tall enough that every section, opened, is laid out without scrolling.
    func show(_ page: StudioPage) async -> (NSWindow, NSView) {
      let nav = NavigationModel()
      nav.selection = page
      let root = StudioRootView(coordinator: coordinator, nav: nav)
        .environment(\.expandAllSections, true)
        .environment(\._accessibilityReduceMotion, true)
        .defaultAppStorage(TestDefaults.standard)
      let size = NSSize(width: 980, height: 4000)
      let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                            backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      let host = NSHostingView(rootView: root)
      host.sizingOptions = []
      host.frame = NSRect(origin: .zero, size: size)
      window.contentView = host
      await settle(host)
      return (window, host)
    }

    for page in StudioPage.allCases {
      var shown: [AppLanguage: Set<String>] = [:], switched: [AppLanguage: Set<String>] = [:]
      for (first, second) in [(AppLanguage.zhHans, AppLanguage.en), (.en, .zhHans)] {
        L10n.shared.apply(preference: first)
        let (window, host) = await show(page)
        shown[first] = strings(host)
        L10n.shared.apply(preference: second)
        await settle(host)
        switched[second] = strings(host)
        window.contentView = nil
        window.close()
      }
      // V2-W16-2: 通用 had a 后台运行 row that only explained and looked clickable.
      if page == .general {
        for texts in shown.values {
          precondition(!texts.contains { ["后台运行", "Background"].contains($0) || $0.contains("等待快捷键")
                         || $0.contains("for the shortcut") }, "通用 still has the 后台运行 row")
        }
      }
      for (language, other) in [(AppLanguage.en, AppLanguage.zhHans), (.zhHans, .en)] {
        let old = shown[other]!.subtracting(shown[language]!)
        precondition(old.count > 5, "\(page): too little text to compare")
        let stale = switched[language]!.intersection(old)
        precondition(stale.isEmpty, "\(page) kept \(stale.sorted()) after switching to \(language.rawValue)")
      }
    }
  }

  /// V2.1-ICE-4: 长句增强 is one setting for both 词库. With 雾凇 in use, 输入 › 高级 has 雾凇's section
  /// with 长句增强's row, off (with what it downloads) and on, in Chinese and English, light and dark,
  /// with the texts 万象's row has and none of 万象's own rows. With 万象 its row is where it was,
  /// and the built-in pinyin has none.
  @MainActor private static func iceBoostSection() async {
    print("UI: 长句增强 with 雾凇")
    let saved = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
    let keychain = KeychainStore.testRead, install = RimeConfigManager.testInstallState
    let microphone = AudioRecorder.testAuthorization, microphones = AudioRecorder.testInputDevices
    let locales = AppleSpeechModelManager.testLocales
    KeychainStore.testRead = { _ in .notFound }
    RimeConfigManager.testInstallState = .ready
    AudioRecorder.testAuthorization = .authorized
    AudioRecorder.testInputDevices = []
    AppleSpeechModelManager.testLocales = (installed: ["zh_cn"], supported: ["zh_cn", "en_us"])
    let enhanced = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    _ = NSApp.perform(enhanced, with: NSNumber(value: true), with: "AXEnhancedUserInterface" as NSString)
    let fm = FileManager.default
    // The shared manager's Rime folder, in this test's home: the 词库 in use as the input method
    // deployed it, its files as stand-ins, the model's files of their sizes.
    let rime = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Rime", isDirectory: true)
    let wanxiangFiles = ["wanxiang.schema.yaml", "wanxiang.dict.yaml"] + WanxiangInstall.tables.map { "dicts/" + $0 }
    var written: [String] = []
    func write(_ path: String, _ text: String) {
      let url = rime.appendingPathComponent(path)
      try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      precondition(fm.createFile(atPath: url.path, contents: Data(text.utf8)))
      if !written.contains(path) { written.append(path) }
    }
    func deploy(_ scheme: PinyinScheme?) {
      for id in ["wanxiang", "momonga_ice"] { try? fm.removeItem(at: rime.appendingPathComponent("build/\(id).schema.yaml")) }
      if let scheme {
        write("build/default.yaml", "schema_list:\n  - schema: \(scheme.id)\n")
        write("build/\(scheme.id).schema.yaml", "schema:\n  schema_id: \(scheme.id)\n")
      } else {
        write("build/default.yaml", "schema_list:\n  - schema: luna_pinyin_simp\n")
      }
      WanxiangUpdateManager.shared.refreshLocalInfo()
      precondition(WanxiangUpdateManager.shared.activeScheme == scheme)
    }
    func model(_ on: Bool) throws {
      try? fm.removeItem(at: rime.appendingPathComponent(LanguageModel.folder, isDirectory: true))
      if on {
        for file in LanguageModel.neuralEngineFiles {
          let url = rime.appendingPathComponent(file.path)
          try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
          precondition(fm.createFile(atPath: url.path, contents: nil))
          let handle = try FileHandle(forWritingTo: url)
          try handle.truncate(atOffset: UInt64(file.size))
          try handle.close()
        }
        try Data("running neural-engine\n".utf8).write(to: rime.appendingPathComponent(LanguageModel.statusPath))
      }
      WanxiangUpdateManager.shared.refreshLanguageModel()
    }
    defer {
      for path in written { try? fm.removeItem(at: rime.appendingPathComponent(path)) }
      for dir in ["build", "dicts", "momonga_ice/cn_dicts", "momonga_ice/en_dicts", "momonga_ice", "opencc", LanguageModel.folder] {
        _ = rmdir(rime.appendingPathComponent(dir).path)
      }
      try? fm.removeItem(at: rime.appendingPathComponent(LanguageModel.folder, isDirectory: true))
      WanxiangUpdateManager.shared.refreshLocalInfo()
      WanxiangUpdateManager.shared.refreshLanguageModel()
      _ = NSApp.perform(enhanced, with: NSNumber(value: false), with: "AXEnhancedUserInterface" as NSString)
      KeychainStore.testRead = keychain
      RimeConfigManager.testInstallState = install
      AudioRecorder.testAuthorization = microphone
      AudioRecorder.testInputDevices = microphones
      AppleSpeechModelManager.testLocales = locales
      L10n.shared.apply(preference: saved)
    }
    for path in IcePinyin.ownedPaths + ["personal.dict.yaml"] { write(path, "# stand-in\n") }
    for path in wanxiangFiles { write(path, "---\nname: stand-in\n...\n") }
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let coordinator = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: {
      preconditionFailure("Showing 输入 never deploys")
    }))
    coordinator.settings.hasCompletedOnboarding = true
    coordinator.micAuthStatus = .authorized

    func strings(_ element: Any, depth: Int = 0) -> Set<String> {
      guard depth < 80, let node = element as? NSObject else { return [] }
      func call(_ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
      }
      var found = Set(["accessibilityLabel", "accessibilityTitle", "accessibilityValue"]
        .compactMap { call($0) as? String }.filter { !$0.isEmpty })
      for child in call("accessibilityChildren") as? [Any] ?? [] { found.formUnion(strings(child, depth: depth + 1)) }
      return found
    }
    // 输入 with every section open, in a window tall enough for all of it.
    func shown(dark: Bool) async -> Set<String> {
      let nav = NavigationModel()
      nav.selection = .input
      let root = StudioRootView(coordinator: coordinator, nav: nav)
        .environment(\.expandAllSections, true)
        .environment(\._accessibilityReduceMotion, true)
        .defaultAppStorage(TestDefaults.standard)
      let size = NSSize(width: 980, height: 4000)
      let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                            backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      let host = NSHostingView(rootView: root)
      host.sizingOptions = []
      host.frame = NSRect(origin: .zero, size: size)
      window.contentView = host
      host.layoutSubtreeIfNeeded()
      try? await Task.sleep(for: .milliseconds(250))
      host.layoutSubtreeIfNeeded()
      let texts = strings(host)
      window.contentView = nil
      window.close()
      return texts
    }
    do {
      for scheme: PinyinScheme? in [.ice, .wanxiang, nil] {
        deploy(scheme)
        for on in [false, true] {
          try model(on)
          for language in [AppLanguage.zhHans, .en] {
            L10n.shared.apply(preference: language)
            let updater = WanxiangUpdateManager.shared
            let title = InputMethodPage.boostTitle(available: LanguageModel.available, wanted: updater.wantedForm, on: updater.boostOn)
            let rows = [L("长句增强", "Long Sentence Boost"), title]
            let wanxiangRows = [L("上下文调序", "Context-Aware Order"), L("` 输入间隔号", "` Types a Middle Dot (·)")]
            for dark in [false, true] {
              let texts = await shown(dark: dark)
              let label = "\(scheme?.id ?? "built-in") \(on ? "on" : "off") \(language.rawValue) \(dark ? "dark" : "light")"
              precondition(rows.allSatisfy(texts.contains) == (scheme != nil), "\(label): \(texts.sorted())")
              precondition(wanxiangRows.allSatisfy(texts.contains) == (scheme == .wanxiang), "\(label): \(texts.sorted())")
              if !on && LanguageModel.available { precondition(title.contains("MB"), title) }
            }
          }
        }
      }
    } catch {
      preconditionFailure("Model stand-ins: \(error)")
    }
  }

  /// 获取密钥: the key row of every cloud service that takes a key links to the page where that
  /// service hands out keys, and no other key row links anywhere. The sections are read the way
  /// VoiceOver reads them. The link sits under the title in the accent colour, on one line and clear
  /// of the field, from the narrowest card the window allows to the widest.
  @MainActor private static func keyLinks() async {
    print("UI: key links")
    let saved = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
    let keychain = KeychainStore.testRead, locales = AppleSpeechModelManager.testLocales
    // The sections read stand-ins instead of this Mac's secrets and language packs. Dictation stays
    // off, so nothing asks a server for models.
    KeychainStore.testRead = { _ in .notFound }
    AppleSpeechModelManager.testLocales = (installed: ["zh_cn"], supported: ["zh_cn", "en_us"])
    let enhanced = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    _ = NSApp.perform(enhanced, with: NSNumber(value: true), with: "AXEnhancedUserInterface" as NSString)
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      _ = NSApp.perform(enhanced, with: NSNumber(value: false), with: "AXEnhancedUserInterface" as NSString)
      KeychainStore.testRead = keychain
      AppleSpeechModelManager.testLocales = locales
      L10n.shared.apply(preference: saved)
      try? FileManager.default.removeItem(at: home)
    }
    let coordinator = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: {
      preconditionFailure("Key rows never deploy")
    }))

    // A borderless window that is never ordered in, sized to the view.
    func mount(_ view: some View, width: CGFloat, dark: Bool = false) async -> (NSWindow, NSView) {
      let host = NSHostingView(rootView: view.frame(width: width).defaultAppStorage(TestDefaults.standard))
      let size = host.fittingSize
      let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                            backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      host.frame = NSRect(origin: .zero, size: size)
      window.contentView = host
      host.layoutSubtreeIfNeeded()
      try? await Task.sleep(for: .milliseconds(100))
      host.layoutSubtreeIfNeeded()
      return (window, host)
    }
    func links(in view: some View) async -> [RowLink] {
      let (window, host) = await mount(view, width: Metrics.column)
      defer {
        window.contentView = nil
        window.close()
      }
      var found: [RowLink] = []
      func visit(_ element: Any, depth: Int) {
        guard depth < 80, let node = element as? NSObject else { return }
        func call(_ name: String) -> Any? {
          let selector = NSSelectorFromString(name)
          return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
        }
        if call("accessibilityRole") as? String == NSAccessibility.Role.link.rawValue,
           let title = call("accessibilityLabel") as? String, let url = call("accessibilityURL") as? URL {
          found.append(RowLink(title: title, url: url))
        }
        for child in call("accessibilityChildren") as? [Any] ?? [] { visit(child, depth: depth + 1) }
      }
      visit(host, depth: 0)
      return found
    }
    // Every text VoiceOver can read in the view.
    func texts(in view: some View) async -> Set<String> {
      let (window, host) = await mount(view, width: Metrics.column)
      defer {
        window.contentView = nil
        window.close()
      }
      var found = Set<String>()
      func visit(_ element: Any, depth: Int) {
        guard depth < 80, let node = element as? NSObject else { return }
        func call(_ name: String) -> Any? {
          let selector = NSSelectorFromString(name)
          return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
        }
        for name in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"] {
          if let text = call(name) as? String, !text.isEmpty { found.insert(text) }
        }
        for child in call("accessibilityChildren") as? [Any] ?? [] { visit(child, depth: depth + 1) }
      }
      visit(host, depth: 0)
      return found
    }
    // Where the accent colour is drawn left of `columnEnd`, in points from the top left.
    func accentInk(_ host: NSView, columnEnd: CGFloat) -> CGRect? {
      let size = host.bounds.size
      let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
      bitmap.size = size
      host.cacheDisplay(in: host.bounds, to: bitmap)
      let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB)!.hueComponent
      var ink: CGRect?
      for y in 0..<bitmap.pixelsHigh {
        for x in 0..<Int(columnEnd * 2) {
          guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.5,
                color.saturationComponent > 0.5, color.brightnessComponent > 0.35,
                abs(color.hueComponent - accent) < 0.05 else { continue }
          let pixel = CGRect(x: CGFloat(x) / 2, y: CGFloat(y) / 2, width: 0.5, height: 0.5)
          ink = ink?.union(pixel) ?? pixel
        }
      }
      return ink
    }

    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      let getKey = L("获取密钥", "Get API Key")
      func keyRowLinks(_ shown: [RowLink]) -> [RowLink] { shown.filter { $0.title == getKey } }
      for choice in ServiceChoice.engines {
        for mode in DoubaoAuthMode.allCases where mode == .apiKey || choice.id == "doubao" {
          var s = AppSettings()
          s.chooseEngine(choice.id)
          s.doubaoAuthMode = mode
          coordinator.settings = s
          // Doubao's App Key and Access Key (高级 › 认证方式) come from another page.
          let linked = choice.group == .cloud && choice.fields.contains(.apiKey) && mode == .apiKey
          let shown = await links(in: RecognitionSection(coordinator: coordinator, endpoint: EndpointDraft()))
          precondition(keyRowLinks(shown) == (linked ? [RowLink(title: getKey, url: choice.keyPageURL!)] : []),
                       "\(choice.id) \(mode.rawValue): \(shown)")
        }
      }
      // V2-W19-1: 阿里云百炼 is one engine. With each of its models the 识别 card shows the model, how
      // it works, that model's price, one 获取密钥 and the same footnote; 高级 shows the one 服务地址.
      let bailian = ServiceChoice.engine("dashscope")!
      for model in DashScopeModel.all {
        var s = AppSettings()
        s.chooseDashScopeModel(model)
        coordinator.settings = s
        let card = RecognitionSection(coordinator: coordinator, endpoint: EndpointDraft())
        let linked = keyRowLinks(await links(in: card))
        precondition(linked == [RowLink(title: getKey, url: bailian.keyPageURL!)], "\(model): \(linked)")
        let shown = await texts(in: card)
        let how = DashScopeModel.streams(model) ? L("边说边出字", "Text appears as you speak")
                                                : L("说完再出字", "Text appears when you finish")
        let footer = L("音频会发送到阿里云百炼（dashscope.aliyuncs.com）。", "Audio is sent to Alibaba DashScope (dashscope.aliyuncs.com).")
        for text in [model, how, footer] {
          precondition(shown.contains(text), "\(model): no “\(text)” in \(shown.sorted())")
        }
        let price = bailian.price(model: model)!.label
        precondition(shown.contains { $0.hasSuffix(price) }, "\(model): no \(price) in \(shown.sorted())")
        let advanced = await texts(in: DictationAdvanced(coordinator: coordinator, speech: EndpointDraft(), polish: EndpointDraft()))
        // The model is chosen on the card only; 高级 no longer has a picker for it.
        precondition(advanced.contains(L("服务地址", "Server URL")) && !advanced.contains(L("接口地址", "Base URL"))
                     && DashScopeModel.all.allSatisfy { !advanced.contains($0) }, "\(model): \(advanced.sorted())")
      }
      for choice in ServiceChoice.polishServices {
        var s = AppSettings()
        s.polishMode = .smart
        s.choosePolishService(choice.id)
        coordinator.settings = s
        let linked = choice.group == .cloud && choice.fields.contains(.apiKey)
        let shown = await links(in: PolishSection(coordinator: coordinator, endpoint: EndpointDraft()))
        precondition(keyRowLinks(shown) == (linked ? [RowLink(title: getKey, url: choice.keyPageURL!)] : []),
                     "\(choice.id): \(shown)")
      }

      // The narrowest card is the 780 pt minimum window beside 2.0's 204 pt sidebar.
      let page = URL(string: "https://example.test/keys")!
      let narrowest = 780 - 204 - 1 - 2 * Metrics.pageHorizontal
      for dark in [false, true] {
        var linkedHeights: Set<CGFloat> = []
        for width in [narrowest, Metrics.column] {
          let field = width - Metrics.rowInset - Metrics.fieldWidth
          for keyPage in [page, nil] {
            let row = KeyRow(title: L("密钥", "API Key"), account: .dashscopeApiKey, keyPage: keyPage)
            precondition(row.link == keyPage.map { RowLink(title: getKey, url: $0) })
            let (window, host) = await mount(row, width: width, dark: dark)
            let ink = accentInk(host, columnEnd: field)
            let height = host.bounds.height
            window.contentView = nil
            window.close()
            guard keyPage != nil else {
              precondition(ink == nil, "A key row without a page draws no link")
              continue
            }
            linkedHeights.insert(height)
            guard let ink else { preconditionFailure("\(language.rawValue) \(dark) \(width): no link in the accent colour") }
            // Under the title, one line high, starting at the title's edge and ending before the field.
            precondition(ink.minY > height / 2 && ink.height < 15 && ink.minX < Metrics.rowInset + 4
                         && ink.maxX < field - 16, "\(language.rawValue) \(dark) \(width): \(ink) in \(host.bounds)")
          }
        }
        precondition(linkedHeights.count == 1, "The key row grows at the minimum width: \(linkedHeights)")
      }
    }
  }

  @MainActor private static func renderedControls() {
    // The Go menu assigns ⌘1–⌘5 from declaration order: the sidebar's five pages, General last.
    precondition(StudioPage.allCases == [.input, .appearance, .dictionary, .dictation, .general])
    for page in StudioPage.allCases {
      precondition(StudioLink(page.rawValue) == .page(page))
      precondition(NSImage(systemSymbolName: page.symbol, accessibilityDescription: nil) != nil)
    }
    // A 1.x input method can still ask for its page names while an update is under way.
    for (raw, link) in [("home", StudioLink.history), ("inputMethod", .page(.input)), ("recognition", .page(.dictation)),
                        ("voice", .page(.dictation)), ("polish", .page(.dictation)), ("experiments", .page(.general))] {
      precondition(StudioLink(raw) == link)
    }
    precondition(StudioLink("unknown") == nil)
    let nav = NavigationModel()
    precondition(nav.selection == .input && !nav.historyRequested)
    nav.open(.history)
    precondition(nav.selection == .dictation && nav.historyRequested)
    diagnosticControls()

    for language in [AppLanguage.zhHans, .en] {
      let saved = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
      L10n.shared.apply(preference: language)
      defer { L10n.shared.apply(preference: saved) }
      let offline = PinyinPackageDownloads.failureMessage(URLError(.notConnectedToInternet))
      precondition(offline.contains(language == .en ? "offline" : "断开"))
      // V2-W18-2: messages use the names the settings show, and a failed download says the
      // network may be the cause and to try again later.
      for kind in CloudUpdateKind.allCases {
        precondition(!kind.title.contains("方案") && !kind.title.contains("模型") && !kind.title.localizedCaseInsensitiveContains("scheme"))
      }
      let cut = WanxiangUpdateManager.failureMessage(DownloadFailure(underlying: URLError(.networkConnectionLost)), kind: .wanxiangGrammar)
      precondition(cut.contains(L("长句增强", "Long Sentence Boost")) && cut.contains(language == .en ? "offline" : "断开"))
      let causes: [Error] = [
        URLError(.timedOut), DownloadFailure(underlying: URLError(.cannotFindHost)),
        DownloadFailure(underlying: NSError(domain: "MomongaUpdater", code: 403, userInfo: [NSLocalizedDescriptionKey: "403"])),
        DownloadFailure(underlying: UpdateArchive.error("incomplete")),
      ]
      for cause in causes {
        let text = WanxiangUpdateManager.failureMessage(cause, kind: .wanxiangSchema)
        precondition(text.contains(PinyinScheme.wanxiang.title) && !text.contains("403") && !text.contains("incomplete"))
        precondition(text.contains(language == .en ? "network" : "网络") && text.contains(language == .en ? "later" : "稍后"))
      }
      precondition(WanxiangUpdateManager.failureMessage(UpdateArchive.error("whole sentence"), kind: .wanxiangSchema) == "whole sentence")
      precondition(WanxiangUpdateManager.failureMessage(POSIXError(.ENOSPC), kind: nil).hasPrefix(L("操作失败", "Operation failed")))
      precondition(PinyinPackageDownloads.failureMessage(UpdateArchive.error("x")).contains(language == .en ? "network" : "网络"))
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: home) }
      let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }))
      owner.micAuthStatus = .authorized
      owner.settings.preferredMicUID = "desk"
      for scheme in [ColorScheme.light, .dark] {
        func fitting(_ view: some View) -> NSSize {
          NSHostingView(rootView: view.environment(\.locale, L10n.shared.locale)
            .environment(\.colorScheme, scheme)).fittingSize
        }
        for preference in [AudioInputPreference.specific, .preferBuiltIn, .systemDefault] {
          owner.settings.audioInputPreference = preference
          let row = MicrophonePickerRow(coordinator: owner, inputDevices: [])
          if preference == .specific {
            precondition(row.micDetail.contains(language == .en ? "Reconnect" : "重新连接"))
          }
          let size = fitting(row.frame(width: 540))
          precondition(size.width == 540 && (42...110).contains(size.height))
        }
        for active in [false, true] {
          let copy = LocalModelPolicy.removalMessage(active: active)
          precondition(copy.contains(language == .en ? "another" : "其他模型") == active)
          let message = fitting(Text(copy).fixedSize(horizontal: false, vertical: true).frame(width: 260))
          precondition(message.width == 260 && (12...138).contains(message.height))
        }
      }
      for state in LocalModelState.allCases {
        for option in QwenModelOption.catalog {
          for operation in 0...4 {
            let inProgress = operation == 1 || operation == 2
            let row = QwenModelRow(option: option, isSelected: operation == 0, availability: state,
                                   installedSize: state == .downloaded ? "1.61 GB" : nil,
                                   isInstallingThis: inProgress, isUninstallingThis: operation == 3,
                                   isBusyElsewhere: operation == 4,
                                   installProgress: operation == 1 ? 0.5 : nil,
                                   onSelect: {}, onInstall: {}, onCancel: {}, onUninstall: {})
            for width: CGFloat in [415, 680] {
              let host = NSHostingView(rootView: row.frame(width: width))
              let size = host.fittingSize
              precondition(size.width == width && (58...132).contains(size.height))
            }
          }
        }
      }
    }
    precondition(AccentPicker.colors == [.purple, .pink, .red, .orange, .yellow, .green, .graphite])
    for accent in CandidateAppearance.Accent.allCases {
      let picker = AccentPicker(selection: .constant(accent))
      for width in [415, 680] {
        let row = ImageRenderer(content: picker.frame(width: CGFloat(width))).cgImage!
        precondition(row.width == width && row.height == 48, "Accent controls must match adjacent rows")
      }
    }
    let marker = Color(.sRGB, red: 1, green: 0, blue: 0)
    for width in [415, 450, 520, 600] {
      let row = FieldRow(title: String(repeating: "语音识别与整理", count: 4),
                         detail: String(repeating: "Long description ", count: 10), controlWidth: 230) {
        marker.frame(height: 24)
      }.frame(width: CGFloat(width))
      let bitmap = NSBitmapImageRep(cgImage: ImageRenderer(content: row).cgImage!)
      let span = (0..<bitmap.pixelsWide).filter { x in
        guard let color = bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { return false }
        return color.redComponent > 0.9 && color.greenComponent < 0.4 && color.alphaComponent > 0.9
      }
      precondition(bitmap.pixelsWide == width && (229...231).contains(span.count))
    }
    for width in [180, 305, 306, 307, 485, 486, 640] {
      for count in 1...5 {
        let shortcuts = ShortcutRows {
          ForEach(0..<count, id: \.self) { _ in
            Color.clear
            marker.frame(width: 126, height: 54)
          }
        }.frame(width: CGFloat(width))
        let image = ImageRenderer(content: shortcuts).cgImage!
        let perRow = (width + 54) / 180
        let rows = (count + perRow - 1) / perRow
        precondition(image.width == width && image.height == rows * 72 - 18)
      }
    }
  }

  @MainActor private static func diagnosticControls() {
    let destination = URL(string: "https://reports.example.test/private")!
    let request = DiagnosticPermission(endpoint: destination)
    precondition(request.feedbackMessage.contains("reports.example.test") && !request.feedbackMessage.contains("/private"))
    precondition(request.feedbackMessage.contains("14"))
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    precondition(DiagnosticExport.copy(Data("{}".utf8), to: board))
    precondition(board.string(forType: .string) == "{}")

    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    do {
      try files.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? files.removeItem(at: folder) }
      let output = folder.appendingPathComponent("report.json")
      let original = folder.appendingPathComponent("other.json")
      let bytes = Data("{}".utf8)
      // Replacing a user-selected link must not change its target or inherit its permissions.
      try Data("[]".utf8).write(to: original)
      try files.createSymbolicLink(at: output, withDestinationURL: original)
      try DiagnosticExport.save(bytes, to: output)
      let attributes = try files.attributesOfItem(atPath: output.path)
      precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
      precondition(files.contents(atPath: output.path) == bytes && files.contents(atPath: original.path) == Data("[]".utf8))
      let entries = try files.contentsOfDirectory(atPath: folder.path)
      precondition(entries.count == 2)
    } catch {
      preconditionFailure("Diagnostic export failed: \(error)")
    }
  }

  @MainActor static func diagnosticFeedback() async {
    let (defaults, domain) = TestDefaults.make()
    let destination = URL(string: "https://reports.example.test/v1/reports")!
    let request = DiagnosticPermission(endpoint: destination)
    var secure = true
    var now = 0.0
    var rejection: DiagnosticUpload.Rejection?
    var uploads: [(UUID, Data)] = []
    let receipt = UUID()
    let diagnostics = ProductDiagnostics(defaults: defaults, domain: domain, destination: destination.absoluteString,
      upload: { json, _, id in
        uploads.append((id, json))
        if let rejection { throw rejection }
        if uploads.count == 1 { throw URLError(.timedOut) }
        return receipt
      }, notify: { preconditionFailure("Manual reports must not change consent") },
      now: { now }, secure: { secure })
    typealias Feedback = DiagnosticReport.Feedback
    for language in [AppLanguage.zhHans, .en] {
      let saved = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
      L10n.shared.apply(preference: language)
      defer { L10n.shared.apply(preference: saved) }
      precondition(Set(Feedback.Issue.allCases.map(\.label)).count == Feedback.Issue.allCases.count)
      precondition(Set(Feedback.Frequency.allCases.map(\.label)).count == Feedback.Frequency.allCases.count)
      let message = request.feedbackMessage
      precondition(message.contains("reports.example.test") && message.contains("14") && !message.contains("/v1/"))
      precondition(message.contains(L("脱敏", "redacted")) && !message.contains(L("匿名", "anonymous")))
      precondition(!message.contains(L("自动", "utomatic")))
      let sheet = DiagnosticFeedbackSheet(diagnostics: diagnostics, request: request)
      let size = NSHostingView(rootView: sheet).fittingSize
      precondition(size.width == 510 && (190...470).contains(size.height))
    }
    let draft = DiagnosticFeedbackDraft()
    draft.prepare(using: diagnostics)
    precondition(draft.work == nil && uploads.isEmpty)
    draft.issue = .missingText
    draft.frequency = .sometimes
    func prepare() async {
      draft.prepare(using: diagnostics)
      await draft.work?.value
    }
    await prepare()
    precondition(draft.errorMessage != nil && draft.preview == nil)
    secure = false
    await prepare()
    let expired = draft.preview!.id
    now += 121
    draft.submit(using: diagnostics)
    await draft.work?.value
    precondition(draft.errorMessage != nil && draft.preview == nil && uploads.isEmpty)
    draft.prepare(using: diagnostics)
    let dismissed = draft.work
    draft.clearPreview()
    await dismissed?.value
    precondition(draft.work == nil && draft.preview == nil && uploads.isEmpty)
    await prepare()
    let snapshot = draft.preview!
    precondition(snapshot.id != expired && draft.issue == .missingText && draft.frequency == .sometimes)
    for attempt in 1...2 {
      draft.submit(using: diagnostics)
      draft.submit(using: diagnostics)
      await draft.work?.value
      precondition(uploads.count == attempt && uploads.last?.0 == snapshot.id && uploads.last?.1 == snapshot.json)
      if attempt == 1 { precondition(draft.preview?.id == snapshot.id && draft.errorMessage != nil) }
    }
    draft.submit(using: diagnostics)
    precondition(draft.work == nil && draft.receipt == receipt && draft.preview == nil)

    let files = FileManager.default
    for reason in [DiagnosticUpload.Rejection.busy, .invalid] {
      rejection = reason
      let failed = DiagnosticFeedbackDraft()
      failed.issue = .voiceShortcut
      failed.prepare(using: diagnostics)
      await failed.work?.value
      let report = failed.preview!
      failed.submit(using: diagnostics)
      await failed.work?.value
      let explanation = reason == .busy ? L("稍后重试", "Try again later") : L("联系开发者", "contact the developers")
      precondition(failed.errorMessage?.contains(explanation) == true && failed.preview?.id == report.id)
      let count = uploads.count
      failed.submit(using: diagnostics)
      await failed.work?.value
      precondition(uploads.count == count + (reason == .busy ? 1 : 0))
      let output = files.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
      defer { try? files.removeItem(at: output) }
      failed.saveFailedReport(using: diagnostics) { nil }
      precondition(!failed.saved)
      diagnostics.record(.settingsOpen)
      failed.saveFailedReport(using: diagnostics) { output }
      precondition(failed.saved && files.contents(atPath: output.path) == report.json)
      let attrs = try! files.attributesOfItem(atPath: output.path)
      precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
      // Reopen a report and change privacy conditions while the save panel is open.
      failed.clearPreview()
      failed.prepare(using: diagnostics)
      await failed.work?.value
      failed.submit(using: diagnostics)
      await failed.work?.value
      precondition(!failed.saved && failed.preview != nil)
      failed.saveFailedReport(using: diagnostics) {
        if reason == .busy { now += 121 } else { secure = true }
        return output
      }
      precondition(failed.preview == nil && !failed.saved && files.contents(atPath: output.path) == report.json)
      secure = false
    }

    // The sheet's window follows its contents. At a fixed size, a longer report cut off the title and the buttons.
    let growing = DiagnosticFeedbackDraft()
    growing.issue = .other
    let host = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 700, height: 640), styleMask: .titled,
                        backing: .buffered, defer: false)
    host.isReleasedWhenClosed = false
    host.contentView = NSHostingView(rootView: Color.clear.sheet(isPresented: .constant(true)) {
      DiagnosticFeedbackSheet(diagnostics: diagnostics, request: request, draft: growing)
    })
    host.orderBack(nil)
    func sheetFits(_ step: String) async {
      let wanted = NSHostingView(rootView: DiagnosticFeedbackSheet(diagnostics: diagnostics, request: request, draft: growing)).fittingSize.height
      let timeout = ContinuousClock.now + .seconds(10)
      while abs((host.attachedSheet?.frame.height ?? 0) - wanted) > 2 {
        precondition(ContinuousClock.now < timeout, "\(step): the sheet is \(host.attachedSheet?.frame.height ?? 0) high, its contents \(wanted)")
        try? await Task.sleep(for: .milliseconds(20))
      }
    }
    await sheetFits("Writing")
    growing.prepare(using: diagnostics)
    await growing.work?.value
    await sheetFits("Reviewing")
    growing.errorMessage = String(repeating: "未收到回执。请检查网络后重试。", count: 8)
    await sheetFits("Failed")
    host.orderOut(nil)
  }

  @MainActor private final class Suspension {
    private var parked: CheckedContinuation<Void, Never>?

    func suspend() async {
      await withCheckedContinuation { parked = $0 }
    }

    func waitUntilEntered() async {
      let timeout = ContinuousClock.now + .seconds(5)
      while parked == nil {
        precondition(ContinuousClock.now < timeout, "Update failed to reach the requested phase")
        try? await Task.sleep(for: .milliseconds(1))
      }
    }

    func resume() {
      let continuation = parked!
      parked = nil
      continuation.resume()
    }
  }

  @MainActor private static func silentUpdates() async {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    // A manual update of the same asset must win regardless of which callback arrives first.
    for mask in 0..<8 {
      let offline = WanxiangUpdateManager.OfflineUpdates()
      offline.settings.autoUpdateWanxiangDicts = true
      let updates = WanxiangUpdateManager(root: root, offline: offline)
      var stages: [WanxiangUpdateManager.UpdateStage] = []
      updates.onUpdateStage = { stages.append($0) }
      let old = Suspension(), manual = Suspension(), committing = Suspension()
      var transfers: [@MainActor (Int64, Int64) -> Void] = []
      var prepared = 0
      offline.download = { report in
        transfers.append(report)
        if transfers.count == 1 {
          await old.suspend()
          if mask & 2 != 0 { throw URLError(.timedOut) }
        } else {
          await manual.suspend()
        }
      }
      offline.prepare = { prepared += 1 }
      offline.deploy = { await committing.suspend() }
      updates.testSchedule()
      let schedule = updates.testScheduled!
      await schedule.value
      await old.waitUntilEntered()
      let stale = updates.testDownload!
      precondition(updates.isBusy && updates.isSilentBackgroundRun && updates.controls.canStartUpdate)
      transfers[0](25, 100)
      precondition(updates.activeProgress == 0.25)
      if mask & 4 == 0 { updates.startUpdate(.wanxiangDicts) } else { updates.startUpdateAll() }
      precondition(stale.isCancelled && !updates.isSilentBackgroundRun && !updates.controls.canStartUpdate)
      let fresh = updates.testDownload!
      await manual.waitUntilEntered()
      transfers[1](60, 100)
      let phase = updates.activePhase
      precondition(phase.contains(WanxiangUpdateManager.formatBytes(60)) && phase.contains(WanxiangUpdateManager.formatBytes(100)))
      transfers[0](99, 100)
      precondition(updates.activeProgress == 0.60 && updates.activePhase == phase)
      if mask & 1 == 0 {
        old.resume()
        await stale.value
        precondition(updates.activePhase == phase && updates.activeProgress == 0.60 && prepared == 0)
      }
      manual.resume()
      await committing.waitUntilEntered()
      precondition(updates.isCommitting && updates.isBlockingBusy && prepared == 1)
      let commitPhase = updates.activePhase
      updates.cancelUpdate()
      updates.startUpdate(.wanxiangDicts)
      transfers[1](98, 100)
      precondition(!fresh.isCancelled && updates.activePhase == commitPhase && transfers.count == 2)
      committing.resume()
      await fresh.value
      if mask & 1 != 0 {
        old.resume()
        await stale.value
      }
      precondition(updates.lastActionFeedback?.ok == true && !updates.isBusy && updates.activePhase.isEmpty)
      precondition(updates.testDownload == nil && updates.activeProgress == nil && prepared == 1)
      precondition(stages == [.started, .started, .completed], "A superseded update must not report its outcome")
    }

    // A transport may complete after cancellation with any error. Neither
    // the activity log nor the UI may report a failed manual download.
    for code in [URLError.Code.cancelled, .timedOut, .networkConnectionLost] {
      let offline = WanxiangUpdateManager.OfflineUpdates()
      let updates = WanxiangUpdateManager(root: root, offline: offline)
      var stages: [WanxiangUpdateManager.UpdateStage] = []
      updates.onUpdateStage = { stages.append($0) }
      offline.download = { [weak updates] _ in
        updates?.cancelUpdate()
        throw URLError(code)
      }
      updates.startUpdate(.wanxiangDicts)
      await updates.testDownload!.value
      precondition(stages == [.started] && !updates.isBusy, "User cancellation must not be reported as a failure")
      precondition(updates.lastActionFeedback == nil, "A stopped update cannot display a late transport error")
      precondition(updates.activeUpdateKind == nil && updates.activePhase.isEmpty && updates.activeProgress == nil)
      precondition(!updates.isUpdatingAll && updates.batchTotal == 0 && updates.batchIndex == 0)
      precondition(!updates.isCommitting && !updates.isSilentBackgroundRun && updates.switchingTo == nil)
    }

    // Different assets share a run ID. The first must no longer report progress.
    do {
      let offline = WanxiangUpdateManager.OfflineUpdates()
      let updates = WanxiangUpdateManager(root: root, offline: offline)
      var previous: (@MainActor (Int64, Int64) -> Void)?
      offline.download = { report in
        if let previous {
          report(40, 100)
          previous(90, 100)
          precondition(updates.activeProgress == 0.40 && updates.batchIndex == 2)
        } else { previous = report }
      }
      updates.testBatch()
      await updates.testDownload!.value
      precondition(updates.lastActionFeedback?.ok == true)
      offline.download = { _ in }
    }

    // Exercise the scheduler and re-check settings after waiting for a concurrent Rime writer.
    for event in 0...7 {
      let offline = WanxiangUpdateManager.OfflineUpdates()
      offline.settings.autoUpdateWanxiangDicts = true
      let updates = WanxiangUpdateManager(root: root, offline: offline)
      var idle = false, busy = false, pauses = 0, deployments = 0
      updates.isUserIdle = { idle }
      updates.restartBlocked = { busy }
      let downloaded = Suspension(), lock = Suspension(), prepared = Suspension()
      offline.pause = {
        pauses += 1
        precondition(pauses == 1 && !updates.isBusy)
        idle = true
      }
      offline.download = { _ in await downloaded.suspend() }
      offline.prepare = { await prepared.suspend() }
      offline.deploy = { deployments += 1 }
      updates.testSchedule()
      let scheduled = updates.testScheduled!
      await scheduled.value
      await downloaded.waitUntilEntered()
      precondition(pauses == 1 && updates.isSilentBackgroundRun)
      let active = updates.testDownload!
      let writer = Task { await RimeMutations.shared.run { await lock.suspend() } }
      await lock.waitUntilEntered()
      downloaded.resume()
      await prepared.waitUntilEntered()
      prepared.resume()
      await Task.yield()
      switch event {
      case 0: idle = false
      case 1: busy = true
      case 2: offline.running = false
      case 3: offline.settings.autoCheckUpdates = false
      case 4: offline.settings.autoUpdateWanxiangDicts = false
      case 6: updates.inputMethodReady = { false }
      case 7: updates.inputMethodReady = { idle = false; return true }
      default: break
      }
      precondition(deployments == 0)
      lock.resume()
      await writer.value
      await active.value
      precondition(!updates.isBusy && updates.testDownload == nil && updates.lastActionFeedback == nil)
      precondition(deployments == (event == 5 ? 1 : 0))
      let retry = updates.testScheduled
      precondition((retry != nil) == (event < 3 || event > 5))
      retry?.cancel()
      await retry?.value
      offline.pause = {}
    }

    // During an icon reload the exclusive writer must not block its own idle
    // check, and a failed activation must release both gates.
    let reload = WanxiangUpdateManager(root: root, offline: .init())
    reload.keyboardQuiet = { true }
    reload.inputMethodReady = { true }
    do {
      try await reload.withInputMethodReload {
        precondition(reload.isBusy && RimeMutations.hasActiveMutation)
        let ready = await reload.idleDuringReload()
        precondition(ready)
        reload.keyboardQuiet = { false }
        let busy = await reload.idleDuringReload()
        precondition(!busy)
        do {
          try await reload.withInputMethodReload { preconditionFailure("Nested reload") }
          preconditionFailure("Acquired the reload gate twice")
        } catch {}
        throw CocoaError(.fileReadCorruptFile)
      }
      preconditionFailure("Lost activation error")
    } catch {
      precondition((error as? CocoaError)?.code == .fileReadCorruptFile)
    }
    let stillReady = await reload.idleDuringReload()
    precondition(!stillReady && !reload.isBusy && !RimeMutations.hasActiveMutation)

    // State can change while the companion waits for the authenticated IME reply.
    for change in 0...6 {
      let offline = WanxiangUpdateManager.OfflineUpdates()
      let updates = WanxiangUpdateManager(root: root, offline: offline)
      if change == 0 { offline.running = false }
      updates.keyboardQuiet = { change != 1 }
      updates.inputMethodReady = {
        precondition(change > 1)
        if change == 2 { updates.restartBlocked = { true } }
        if change == 3 { updates.keyboardQuiet = { false } }
        if change == 4 { offline.running = false }
        return change != 5
      }
      let ready = await updates.mayRestartNow()
      precondition(ready == (change == 0 || change == 6))
      updates.inputMethodReady = { false }
    }

    // V2-W12-1: a copy older than 2.0.0 never answers the bridge, so the launch repair doesn't
    // ask it. Restart blockers, writers and the keyboard still decide, and the keyboard is read again.
    for change in 0...4 {
      let updates = WanxiangUpdateManager(root: root, offline: .init())
      updates.inputMethodReady = { preconditionFailure("Asked a copy older than 2.0.0 over the bridge") }
      var reads = 0
      updates.keyboardQuiet = {
        reads += 1
        return change != 1 && (change != 2 || reads == 1)
      }
      if change == 3 { updates.restartBlocked = { true } }
      let lock = Suspension()
      var writer: Task<Void, Never>?
      if change == 4 {
        writer = Task { await RimeMutations.shared.run { await lock.suspend() } }
        await lock.waitUntilEntered()
      }
      let ready = await updates.mayRestartNow(bridge: false)
      precondition(ready == (change == 0), "\(change)")
      if let writer {
        lock.resume()
        await writer.value
      }
    }
  }

  @MainActor private static func logoBattle() async {
    let wins = (0..<10).filter { roll in
      MomongaBattle.drawGolden { range in
        precondition(range == 0..<10)
        return roll
      }
    }
    precondition(wins.count == 1)

    let battle = MomongaBattle()!
    // The battle keeps two points a pixel and the sidebar shows part of it. It must cover the
    // sidebar and show every character whole once the opponent has arrived, until the close-up.
    // Characters are outlined in near black; the field has no such pixels.
    let scene = MomongaBrandFrame.scene
    precondition(scene.minX <= 0 && scene.maxX >= Metrics.sidebarWidth && scene.width == 2 * 102)
    let shown = Int(-scene.minX / 2)..<Int((Metrics.sidebarWidth - scene.minX) / 2)
    var pixels = [UInt8](repeating: 0, count: 102 * 93 * 4)
    for golden in [false, true] {
      for i in 48...171 {
        let image = battle.image(at: i, golden: golden)!
        pixels.withUnsafeMutableBytes { raw in
          let context = CGContext(data: raw.baseAddress, width: 102, height: 93, bitsPerComponent: 8, bytesPerRow: 102 * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
          context.clear(CGRect(x: 0, y: 0, width: 102, height: 93))
          context.draw(image, in: CGRect(x: 0, y: 0, width: 102, height: 93))
        }
        for p in stride(from: 0, to: pixels.count, by: 4)
        where pixels[p + 3] == 255 && Int(pixels[p]) + Int(pixels[p + 1]) + Int(pixels[p + 2]) < 150 {
          let x = p / 4 % 102
          precondition(shown.contains(x), "Frame \(i) draws a character at sprite pixel \(x), outside the sidebar")
        }
      }
    }
    for golden in [false, true] {
      for i in 0...206 {
        let image = battle.image(at: i, golden: golden)
        precondition((image != nil) == (13...179).contains(i))
        if let image { precondition(image.width == 102 && image.height == 93) }
        let frame = MomongaBrandFrame(at: i, image: image)
        precondition((50...186).contains(frame.height))
        if (25...185).contains(i) { precondition(frame.height == 186) }
        if i == 0 || i == 206 {
          precondition(frame.height == 50 && frame.titleOpacity == 1 && frame.logo == MomongaBrandFrame().logo)
        }
      }
      // The opponent's gray ear is yellow in the rare encounter. Sample the actual SwiftUI output.
      let frame = MomongaBrandFrame(at: 95, image: battle.image(at: 95, golden: golden))
      let renderer = ImageRenderer(content: MomongaBrandHeader(frame: frame) {})
      renderer.scale = 1
      let bitmap = NSBitmapImageRep(cgImage: renderer.cgImage!)
      precondition(bitmap.pixelsWide == Int(Metrics.sidebarWidth) && bitmap.pixelsHigh == 186)
      // Read the renderer's bytes directly. colorAt returns calibrated RGB even for an sRGB bitmap.
      var ear = [Int](repeating: 0, count: bitmap.samplesPerPixel)
      bitmap.getPixel(&ear, atX: 140 + Int(scene.minX), y: 34)
      precondition(ear.prefix(3) == (golden ? [255, 219, 64] : [170, 170, 170]))
    }

    let cinema = MomongaCinemaController(defaults: TestDefaults.make().defaults)
    let window = NSPanel(contentRect: NSRect(x: 50, y: 50, width: Metrics.sidebarWidth, height: 540),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    let host = NSHostingView(rootView: VStack(spacing: 0) {
      SidebarBrandLockup(cinema: cinema)
      Spacer()
    })
    window.contentView = host
    window.orderBack(nil)
    defer { window.orderOut(nil) }
    try? await Task.sleep(for: .milliseconds(80))
    host.layoutSubtreeIfNeeded()
    let original = window.frame
    cinema.trigger(reduceMotion: false)
    cinema.finish()  // closing during image loading must not start a stale session
    cinema.trigger(reduceMotion: true)
    cinema.trigger(reduceMotion: false)
    for _ in 0..<20 where cinema.frame.wink == 0 { try? await Task.sleep(for: .milliseconds(5)) }
    precondition(cinema.frame.wink == 1 && cinema.frame.image == nil)
    cinema.finish()
    func click(_ type: NSEvent.EventType) -> NSEvent {
      NSEvent.mouseEvent(with: type, location: NSPoint(x: 27, y: host.bounds.height - 23),
                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                        clickCount: 1, pressure: 1)!
    }
    NSApp.postEvent(click(.leftMouseUp), atStart: true)
    window.sendEvent(click(.leftMouseDown))
    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      for _ in 0..<20 where cinema.frame.wink == 0 { try? await Task.sleep(for: .milliseconds(5)) }
      precondition(cinema.frame.wink == 1 && cinema.frame.image == nil)
      cinema.finish()
      cinema.trigger(reduceMotion: false)
    }
    for _ in 0..<150 where cinema.frame.height < 186 { try? await Task.sleep(for: .milliseconds(10)) }
    precondition(cinema.frame.height == 186 && !window.isKeyWindow && window.frame == original)
    precondition(cinema.frame.image != nil && cinema.frame.wink == 0)
    cinema.finish()
    precondition(window.frame == original && cinema.frame.image == nil && cinema.frame.height == 50)
  }

  // Beating the golden Momonga gilds the sidebar's mark for good, on this Mac only.
  @MainActor private static func goldMark() async {
    let key = MomongaGoldMark.defaultsKey
    precondition(MomongaGoldMark.unlocks(golden: true, reached: MomongaGoldMark.hitFrame))
    precondition(MomongaGoldMark.unlocks(golden: true, reached: MomongaBattle.end - 1))
    precondition(!MomongaGoldMark.unlocks(golden: true, reached: MomongaGoldMark.hitFrame - 1))
    precondition(!MomongaGoldMark.unlocks(golden: false, reached: MomongaBattle.end))

    // Battles with the draw fixed (0 is the golden one in ten) and a fast clock.
    func cinema(roll: Int, _ defaults: UserDefaults, frame: Duration = .milliseconds(1),
                reduced: Bool = false) -> MomongaCinemaController {
      MomongaCinemaController(defaults: defaults, drawGolden: { MomongaBattle.drawGolden { _ in roll } },
                              frameDuration: frame, reduceMotion: { reduced })
    }
    func until(_ done: () -> Bool) async {
      for _ in 0..<600 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
      precondition(done(), "The battle or shine did not get there in time")
    }

    // Golden and played through the hit: gold at once, kept, and shone once as the battle ends.
    let won = TestDefaults.make().defaults
    let winner = cinema(roll: 0, won)
    precondition(!winner.gold && winner.shineStart == nil)
    winner.trigger(reduceMotion: false)
    await until { !winner.isPlaying }
    precondition(winner.gold && won.bool(forKey: key) && winner.frame.image == nil && winner.shineStart != nil)
    precondition(MomongaCinemaController(defaults: won).gold)
    await until { winner.shineStart == nil }
    try? await Task.sleep(for: .seconds(MomongaCinemaController.shineDuration))
    precondition(winner.gold && winner.shineStart == nil, "The shine must not come back by itself")

    // Golden, but closed before the hit: nothing.
    let early = TestDefaults.make().defaults
    let quitter = cinema(roll: 0, early, frame: MomongaBattle.frameDuration)
    quitter.trigger(reduceMotion: false)
    await until { quitter.frame.image != nil }
    quitter.finish()
    precondition(!quitter.gold && early.object(forKey: key) == nil && quitter.shineStart == nil)

    // Golden, closed after the hit (Esc): still won, and the gold shines.
    let late = TestDefaults.make().defaults
    let escaper = cinema(roll: 0, late, frame: .milliseconds(10))
    escaper.trigger(reduceMotion: false)
    await until { escaper.gold }
    precondition(escaper.isPlaying && late.bool(forKey: key))
    escaper.finish()
    precondition(escaper.gold && escaper.frame.image == nil && escaper.shineStart != nil)
    escaper.stop()
    precondition(escaper.gold && escaper.shineStart == nil)

    // An ordinary battle never does.
    let plain = TestDefaults.make().defaults
    let ordinary = cinema(roll: 3, plain)
    ordinary.trigger(reduceMotion: false)
    await until { !ordinary.isPlaying }
    precondition(!ordinary.gold && plain.object(forKey: key) == nil && ordinary.shineStart == nil)
    ordinary.shine()
    precondition(ordinary.shineStart == nil, "Only a gold mark shines")

    // Already won: gold through any battle, and winning again reveals nothing new.
    let kept = TestDefaults.make().defaults
    kept.set(true, forKey: key)
    for roll in [3, 0] {
      let veteran = cinema(roll: roll, kept)
      precondition(veteran.gold)
      veteran.trigger(reduceMotion: false)
      await until { !veteran.isPlaying }
      precondition(veteran.gold && kept.bool(forKey: key) && veteran.shineStart == nil)
    }

    // The shine: not with Reduce Motion, not during a battle, and over by itself.
    let still = cinema(roll: 3, kept, reduced: true)
    still.shine()
    precondition(still.shineStart == nil)
    let shiny = cinema(roll: 3, kept, frame: MomongaBattle.frameDuration)
    shiny.shine(after: 0.4)
    precondition(shiny.shineStart != nil && shiny.shineProgress(at: Date()) == nil)
    shiny.trigger(reduceMotion: false)
    precondition(shiny.shineStart == nil, "Playing the battle drops a waiting shine")
    shiny.shine()
    precondition(shiny.shineStart == nil)
    shiny.stop()
    shiny.shine()
    precondition(shiny.shineStart != nil)
    await until { shiny.shineStart == nil }
    let progress: [(TimeInterval, CGFloat?)] = [(-0.01, nil), (0, 0), (0.3, 0.5), (0.6, 1), (0.61, nil)]
    for (elapsed, expected) in progress {
      precondition(MomongaCinemaController.shineProgress(elapsed: elapsed) == expected)
    }

    // The way back: five clicks on the title in a row, each within the gap of the last. Four
    // are not enough, and clicks further apart than the gap never add up.
    let reverted = TestDefaults.make().defaults
    reverted.set(true, forKey: key)
    let clicker = cinema(roll: 0, reverted)
    for time in [0, 0.4, 0.8, 1.2] { clicker.clickTitle(at: time) }
    precondition(clicker.gold, "Four clicks change nothing")
    for time in [2.8, 4.4, 6.0, 7.6, 9.2, 10.8] { clicker.clickTitle(at: time) }
    precondition(clicker.gold, "Clicks further apart than the gap never add up")
    for time in [12.4, 12.8, 13.2, 13.6] { clicker.clickTitle(at: time) }
    clicker.shine()
    clicker.clickTitle(at: 14.0)
    precondition(!clicker.gold && clicker.shineStart == nil, "The fifth click turns the gold plain, with no glint")
    precondition(reverted.object(forKey: key) as? Bool == false && !MomongaCinemaController(defaults: reverted).gold)
    for time in stride(from: 20.0, to: 24, by: 0.2) { clicker.clickTitle(at: time) }
    clicker.shine()
    precondition(!clicker.gold && clicker.shineStart == nil, "Clicking a plain title does nothing")
    // Only winning the golden battle again brings the gold back, with the same reveal.
    clicker.trigger(reduceMotion: false)
    await until { !clicker.isPlaying }
    precondition(clicker.gold && reverted.bool(forKey: key) && clicker.shineStart != nil, "Winning again regilds the mark")
    clicker.stop()

    // Real clicks reach the title, which shows nothing, and leave the logo's battle alone.
    let wired = TestDefaults.make().defaults
    wired.set(true, forKey: key)
    let titled = MomongaCinemaController(defaults: wired)
    let panel = NSPanel(contentRect: NSRect(x: 50, y: 50, width: Metrics.sidebarWidth, height: 120),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.alphaValue = 0
    panel.ignoresMouseEvents = true
    let host = NSHostingView(rootView: VStack(spacing: 0) {
      SidebarBrandLockup(cinema: titled)
      Spacer()
    })
    panel.contentView = host
    panel.orderBack(nil)
    defer { panel.orderOut(nil) }
    try? await Task.sleep(for: .milliseconds(80))
    host.layoutSubtreeIfNeeded()
    for click in 1...5 {
      precondition(titled.gold, "Gold until the fifth click")
      func event(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: 60, y: host.bounds.height - 23), modifierFlags: [],
                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                           eventNumber: click, clickCount: click, pressure: 1)!
      }
      NSApp.postEvent(event(.leftMouseUp), atStart: true)
      panel.sendEvent(event(.leftMouseDown))
      try? await Task.sleep(for: .milliseconds(60))
    }
    precondition(!titled.gold && !titled.isPlaying, "Five clicks on the title turn the gold back")

    // Sample the actual SwiftUI output at 4x, away from edges, where the mark's own paths say.
    // Paths answer `contains` from curves flattened to a fixed tolerance, which is up to half a
    // point off on a 24-point mark, so ask paths built 16 times as large.
    let scale: CGFloat = 4, zoom: CGFloat = 16
    func bitmap(_ view: some View, _ scheme: ColorScheme) -> NSBitmapImageRep {
      let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme))
      renderer.scale = scale
      return NSBitmapImageRep(cgImage: renderer.cgImage!)
    }
    func pixels(in frame: CGRect, margin: CGFloat, _ test: (CGPoint) -> Bool) -> [(x: Int, y: Int)] {
      var found: [(x: Int, y: Int)] = []
      for y in Int(frame.minY * scale)..<Int(frame.maxY * scale) {
        for x in Int(frame.minX * scale)..<Int(frame.maxX * scale) {
          let center = CGPoint(x: (CGFloat(x) + 0.5) / scale - frame.minX, y: (CGFloat(y) + 0.5) / scale - frame.minY)
          let around = [-margin, 0, margin].flatMap { dx in
            [-margin, 0, margin].map { CGPoint(x: (center.x + dx) * zoom, y: (center.y + $0) * zoom) }
          }
          if around.allSatisfy(test) { found.append((x, y)) }
        }
      }
      precondition(!found.isEmpty)
      return found
    }
    func rgba(_ image: NSBitmapImageRep, _ spots: [(x: Int, y: Int)]) -> [[Int]] {
      spots.map { spot in
        var sample = [Int](repeating: 0, count: image.samplesPerPixel)
        image.getPixel(&sample, atX: spot.x, y: spot.y)
        return sample
      }
    }
    func gilded(_ p: [Int]) -> Bool { p[3] == 255 && p[0] >= 230 && p[2] <= 90 && p[1] - p[2] >= 100 }
    func glinting(_ p: [Int]) -> Bool { p[3] == 255 && p[0] >= 240 && p[1] >= 225 && p[2] >= 150 }

    let rest = MomongaBrandFrame.restingLogo
    let local = CGRect(origin: .zero, size: rest.size)
    let large = CGRect(x: 0, y: 0, width: local.width * zoom, height: local.height * zoom)
    let mark = MomongaLogoShape().path(in: large)
    let outline = MomongaLogoShape(includeFeatures: false).path(in: large)
    let cover = MomongaRimCover().path(in: large)
    // Within this of an edge, the light sidebar's outline and antialiasing mix the colours.
    let edges = mark.strokedPath(StrokeStyle(lineWidth: 0.9 * zoom))
    let face = pixels(in: rest, margin: 0.2) { mark.contains($0, eoFill: true) && cover.contains($0) && !edges.contains($0) }
    let glint = pixels(in: rest, margin: 0.18) { outline.contains($0) && !cover.contains($0) && !edges.contains($0) }
    let eyes = pixels(in: rest, margin: 0.2) { outline.contains($0) && !mark.contains($0, eoFill: true) && !edges.contains($0) }
    for (unlocked, scheme) in [(false, ColorScheme.light), (false, .dark), (true, .light), (true, .dark)] {
      let defaults = TestDefaults.make().defaults
      if unlocked { defaults.set(true, forKey: key) }
      let image = bitmap(SidebarBrandLockup(cinema: MomongaCinemaController(defaults: defaults)), scheme)
      precondition(image.pixelsWide == Int(Metrics.sidebarWidth * scale))
      let ink = rgba(image, face + glint)
      if unlocked {
        precondition(rgba(image, face).allSatisfy(gilded), "The won mark must be gold")
        precondition(rgba(image, glint).allSatisfy(glinting), "The gold must catch the light on its edges")
      } else {
        // The label colour, which is a little translucent: compare it unpremultiplied.
        let tone = scheme == .light ? 0 : 255
        let premultiplied = !image.bitmapFormat.contains(.alphaNonpremultiplied)
        precondition(ink.allSatisfy { p in
          p[3] >= 200 && p.prefix(3).allSatisfy { abs((premultiplied ? $0 * 255 / p[3] : $0) - tone) <= 10 }
        }, "Unwon, the mark keeps the label colour")
      }
      precondition(rgba(image, eyes).allSatisfy { $0[3] == 0 }, "The eyes and nose stay cut out")
    }

    // Mid-shine the thick band lies across the star eye: the highlight fills the gold under it
    // with hard edges, and stays out of the eye and off the sidebar around the mark.
    let band = MomongaShine(progress: 0.35).path(in: large)
    for scheme in [ColorScheme.light, .dark] {
      let image = bitmap(MomongaBrandMark(gold: true, shine: 0.35).frame(width: local.width, height: local.height), scheme)
      precondition(rgba(image, pixels(in: local, margin: 0.3) { band.contains($0) && mark.contains($0, eoFill: true) && !edges.contains($0) })
        .allSatisfy { $0[3] == 255 && $0.prefix(3).allSatisfy { $0 >= 235 } }, "The shine is solid near-white")
      precondition(rgba(image, pixels(in: local, margin: 0.3) { band.contains($0) && outline.contains($0) && !mark.contains($0, eoFill: true) && !edges.contains($0) })
        .allSatisfy { $0[3] == 0 }, "The shine keeps out of the eye")
      precondition(rgba(image, pixels(in: local, margin: 0.3) { band.contains($0) && !outline.contains($0) && !edges.contains($0) })
        .allSatisfy { $0[3] == 0 }, "The shine keeps to the mark")
    }
    precondition(MomongaShine(progress: 0).path(in: local).boundingRect.maxX <= local.minX + 0.001)
    precondition(MomongaShine(progress: 1).path(in: local).boundingRect.minX >= local.maxX - 0.001)
  }

  @MainActor private static func settingsEvents() async {
    let previous = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      let chinese = language == .zhHans
      syncSummaries(chinese: chinese)
      precondition(VocabularySyncRow.message(RimeSyncSafety.Issue.symbolicLink).contains(chinese ? "符号链接" : "symbolic links"))
      precondition(VocabularySyncRow.message(POSIXError(.EAGAIN)).contains(chinese ? "重试" : "Try again"))
      precondition(VocabularySyncRow.message(RimeConfigManager.SyncFailure.noCloud).contains(chinese ? "云盘" : "iCloud Drive"))
    }
    L10n.shared.apply(preference: previous)
    for mask in 0..<4 {
      let sync = await VocabularySyncRow.background {
        precondition(!Thread.isMainThread)
        return (ok: mask & 1 == 1, enabled: mask & 2 == 2, path: "offline")
      }
      precondition(sync.ok == (mask & 1 == 1) && sync.enabled == (mask & 2 == 2) && sync.path == "offline")
      for provider in ASRProviderKind.allCases {
        var s = AppSettings()
        s.dictationEnabled = mask & 1 == 1
        s.allowCloudVocabulary = mask & 2 == 2
        s.asrProvider = provider
        s.polishMode = .raw
        for preset in OpenAIASRPreset.allCases {
          s.openAIASRPreset = preset
          let usage = DictionaryPage.vocabularyUsage(s)
          if !s.dictationEnabled { precondition(usage == .disabled) }
          else if s.allowCloudVocabulary || s.cloudASRSupportsVocabulary { precondition(usage == .cloudControl) }
          else { precondition(usage == (provider.isLocal ? .local : .pinyinOnly)) }
        }
      }
    }

    shortcutWarnings()

    let disabled = Settings()
    disabled.settings.dictationEnabled = false
    disabled.settings.openAIASRPreset = .custom
    disabled.settings.asrProvider = .openAICompatible
    let draft = EndpointDraft()
    let secret = SecretDraft { _, _ in preconditionFailure("Unexpected disabled write") }
    secret.load(nil) { _ in preconditionFailure("Unexpected disabled read") }
    for target in [ProviderEndpoint.speech(.custom), .polish(.custom, .smart), .doubao, .dashscope] {
      let binding = draft.binding(target, disabled)
      let value = binding.wrappedValue
      binding.wrappedValue = "https://example.test/ignored"
      draft.flush(disabled)
      precondition(binding.wrappedValue == value && disabled.writes == 0)
    }

    let center = NotificationCenter()
    var observations: [AVAuthorizationStatus] = []
    var state: AVAuthorizationStatus = .notDetermined
    let sub = StudioRootView.microphoneRefresh(in: center, status: { state }).sink { observations.append($0) }
    for i in 0..<16 {
      center.post(name: NSApplication.didResignActiveNotification, object: nil)
      precondition(observations.count == i)
      state = [.authorized, .denied, .restricted, .notDetermined][i % 4]
      center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
      precondition(observations.count == i + 1 && observations.last == state)
    }
    sub.cancel()
  }

  // 更新 lists only what needs attention: an update to install or one under way.
  private static func updateList() {
    let kinds: [CloudUpdateKind] = [.wanxiangSchema, .wanxiangDicts, .wanxiangGrammar, .momongaApp]
    for mask in 0..<(1 << kinds.count) {
      let pending = kinds.enumerated().compactMap { mask & (1 << $0.offset) == 0 ? nil : $0.element }
      // Only a new app shows the sidebar dot; 万象's nightly word lists don't.
      precondition(UpdateListState.showsSidebarDot(pending) == pending.contains(.momongaApp))
      for active in [nil] + CloudUpdateKind.allCases.map(Optional.some) {
        let list = UpdateListState(available: pending, active: active)
        let rows = list.rows
        precondition(Set(rows).count == rows.count && rows.allSatisfy { $0 == active || pending.contains($0) })
        precondition(Set(rows) == Set(pending + [active].compactMap { $0 }))
        precondition(!rows.contains(.momongaApp) || rows.first == .momongaApp)
        precondition(list.showUpdateAll == (pending.count > 1))
        // V2-RM9-1: 检查更新 stays within reach while anything is listed, unless work is under way.
        for busy in [false, true] {
          let actions = list.appActions(busy: busy, blocking: busy)
          precondition(actions.contains(.check) == !busy)
          precondition(actions.contains(.updateAll) == (!busy && pending.count > 1 && active == nil))
        }
      }
    }
    precondition(UpdateListState(available: [], active: nil).rows.isEmpty)
    for language in [AppLanguage.zhHans, .en] {
      let saved = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
      L10n.shared.apply(preference: language)
      defer { L10n.shared.apply(preference: saved) }
      for mask in 0..<32 {
        let checking = mask & 1 != 0, updating = mask & 2 != 0, failed = mask & 4 != 0, checked = mask & 8 != 0
        let available = mask & 16 != 0 ? 2 : 0
        let status = UpdateListState.appStatus(checking: checking, updating: updating ? (1, 3) : nil,
                                               available: available, failed: failed, checked: checked)
        if checking { precondition(status == L("正在检查…", "Checking…")) }
        else if updating { precondition(status?.contains("1") == true && status?.contains("3") == true) }
        else if available > 0 { precondition(status?.contains("2") == true) }
        // “Up to date” only after a check that reached every server.
        else { precondition(status == (checked && !failed ? L("已是最新", "Up to date") : nil)) }
      }
    }
    // Only the 词库 not in use can go, and nothing at all when there is nothing extra. 长句增强
    // is removed only in 输入 › 高级, where it is turned on (V2-W18-4).
    for active: PinyinScheme? in [nil, .wanxiang, .ice] {
      for mask in 0..<4 {
        let wanxiang = mask & 1 != 0, ice = mask & 2 != 0
        let list = GeneralPage.unusedSchemes(active: active, wanxiang: wanxiang, ice: ice)
        if let active { precondition(!list.contains(active)) }
        precondition(list.contains(.wanxiang) == (wanxiang && active == .ice))
        precondition(list.contains(.ice) == (ice && active == .wanxiang))
        precondition(Set(list).count == list.count)
      }
    }
    // 长句增强's row: while it is off, what turning it on downloads on this Mac, and when it can't work
    // as it is, the cause first, with what to do (V2-W18-5 had 联想建议 here, which ranked with 2.0's
    // grammar).
    let ane = LanguageModel.downloadSize(.neuralEngine), gguf = LanguageModel.downloadSize(.cpu)
    precondition(InputMethodPage.boostTitle(available: false, wanted: nil, on: false) == L("长句增强", "Long Sentence Boost"))
    precondition(InputMethodPage.boostTitle(available: true, wanted: .neuralEngine, on: false).contains("132 MB"))
    precondition(InputMethodPage.boostTitle(available: true, wanted: .cpu, on: false).contains("116 MB"))
    for wanted: LanguageModel.Form in [.neuralEngine, .cpu] {
      precondition(InputMethodPage.boostTitle(available: true, wanted: wanted, on: true) == L("长句增强", "Long Sentence Boost"))
    }
    precondition(InputMethodPage.removeBoostMessage(installed: [.neuralEngine]).contains("132 MB"))
    precondition(InputMethodPage.removeBoostMessage(installed: [.cpu]).contains("116 MB"))
    let notices: [([LanguageModel.Form], LanguageModel.Form?, Bool, InputMethodPage.BoostNotice?)] = [
      ([], nil, false, nil), ([.neuralEngine], nil, false, nil), ([.cpu], nil, false, nil),
      ([], .neuralEngine, false, .newModel(bytes: ane)), ([], .cpu, false, .newModel(bytes: gguf)),
      ([.cpu], .neuralEngine, false, .newModel(bytes: ane)),
      ([.neuralEngine], .neuralEngine, false, .damaged(bytes: ane)), ([.cpu], .cpu, false, .damaged(bytes: gguf)),
      ([.neuralEngine], nil, true, .cpuInstead(bytes: gguf)), ([.neuralEngine], .cpu, false, .cpuInstead(bytes: gguf)),
    ]
    for (installed, update, unsupported, expected) in notices {
      let notice = InputMethodPage.boostNotice(available: true, installed: installed, update: update, unsupported: unsupported)
      precondition(notice == expected, "\(installed) \(String(describing: update)) \(unsupported)")
      precondition(InputMethodPage.boostNotice(available: false, installed: installed, update: update, unsupported: unsupported) == .intel)
    }
    let causes: [(InputMethodPage.BoostNotice, String)] = [
      (.intel, L("Intel", "Intel")), (.newModel(bytes: ane), L("新的语言模型", "new language model")),
      (.damaged(bytes: ane), L("已损坏", "damaged")), (.cpuInstead(bytes: gguf), L("神经网络引擎", "Neural Engine")),
    ]
    for (notice, cause) in causes {
      // The cause comes first, then what to do with its size; only Intel has nothing to do.
      precondition(notice.text.range(of: cause) != nil, notice.text)
      precondition(notice.text.range(of: cause)!.lowerBound < (notice.text.range(of: "MB")?.lowerBound ?? notice.text.endIndex))
      precondition((notice.button == nil) == (notice == .intel))
      if case .intel = notice {} else { precondition(notice.text.contains(notice == .cpuInstead(bytes: gguf) ? "116 MB" : "132 MB")) }
    }
    // V2.1-ICE-2: removing a 词库 leaves 长句增强, the other 词库's too, so the alert says what it said
    // without it, word for word, in either language.
    let english = L10n.shared.isEnglish
    defer { L10n.shared.apply(preference: english ? .en : .zhHans) }
    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      for scheme in PinyinScheme.allCases {
        let message = GeneralPage.uninstallMessage(scheme)
        let expected = language == .en
          ? "Removes \(scheme.title) and its dictionaries. The dictionary you use, your personal dictionary and word rankings stay."
          : "将移除\(scheme.title)和它的词库。正在使用的词库、个人词典和选词习惯会保留。"
        precondition(message == expected, message)
        precondition(!message.contains(language == .en ? "Long Sentence Boost" : "长句增强"), message)
      }
    }
  }

  // The 同步 row and sheet say how sync is doing in words.
  @MainActor private static func syncSummaries(chinese: Bool) {
    func state(path: String? = "/Users/test/Sync", device: String? = "mac", paused: Bool = false,
               accessible: Bool = true, confirmed: Date? = Date(timeIntervalSince1970: 1)) -> RimeConfigManager.SyncState {
      RimeConfigManager.SyncState(path: path, device: device, paused: paused, accessible: accessible, confirmed: confirmed)
    }
    var status = ProfileSyncStatus()
    precondition(VocabularySyncRow.summary(nil, status: status, conflicts: 0) == nil, "Say nothing while loading")
    precondition(VocabularySyncRow.summary(state(path: nil, device: nil), status: status, conflicts: 3) == L("未开启", "Off"))
    precondition(VocabularySyncRow.summary(state(paused: true), status: status, conflicts: 3) == L("已暂停", "Paused"))
    precondition(VocabularySyncRow.summary(state(accessible: false), status: status, conflicts: 0) == L("需要处理", "Needs Attention"))
    precondition(VocabularySyncRow.summary(state(), status: status, conflicts: 2) == (chinese ? "2 项待选择" : "2 to Review"))
    precondition(VocabularySyncRow.summary(state(confirmed: nil), status: status, conflicts: 0) == L("仅常用词顺序", "Word Order Only"))
    precondition(VocabularySyncRow.summary(state(), status: status, conflicts: 0) == L("已开启", "On"))
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    precondition(SyncSheet.health(state(), status, running: true) == .syncing)
    precondition(SyncSheet.health(state(), status, running: false) == .waiting)
    status.lastSuccess = now
    precondition(SyncSheet.health(state(), status, running: false) == .synced(now))
    precondition(SyncSheet.health(state(accessible: false), status, running: true) == .unreachable)
    precondition(SyncSheet.health(state(paused: true), status, running: true) == .paused)
    status.problem = .init(message: "folder", nextStep: "next", retry: nil)
    precondition(VocabularySyncRow.summary(state(), status: status, conflicts: 2) == L("需要处理", "Needs Attention"))
    precondition(SyncSheet.health(state(), status, running: true) == .problem("folder"))
    precondition(SyncSheet.when(now.addingTimeInterval(-20), now: now) == L("刚刚", "just now"))
    precondition(SyncSheet.contents([]) == L("无", "Nothing"))
    precondition(SyncSheet.contents(ProfileSyncStatus.Content.allCases) == (chinese ? "个人词典、常用词顺序和词频、输入和外观设置"
      : "Personal dictionary, word order and frequency, typing and appearance settings"))
    let earlier = SyncSheet.when(now.addingTimeInterval(-180), now: now)
    precondition(earlier.contains("3") && earlier.contains(chinese ? "分钟" : "minute"), earlier)
  }

  /// V2-203-4: with the guide open, ⌘Q did nothing, because macOS keeps an app with an open sheet.
  @MainActor private static func guideAllowsQuit() {
    let sheet = NSWindow(contentRect: .init(x: 0, y: 0, width: 100, height: 100), styleMask: .titled, backing: .buffered, defer: true)
    sheet.isReleasedWhenClosed = false
    precondition(sheet.preventsApplicationTerminationWhenModal)
    let host = NSHostingView(rootView: Color.clear.background(QuitsWithOpenSheet()))
    sheet.contentView = host
    host.layoutSubtreeIfNeeded()
    precondition(!sheet.preventsApplicationTerminationWhenModal, "The guide must not keep the app from quitting")
  }

  @MainActor private static func pinyinAvailability() {
    // Enabled is enabled in every setup phase, whether or not 小飞鼠 is running. Otherwise the
    // card offers exactly one way forward, and nothing while macOS is still working on it.
    let phases: [InputMethodSetup.Phase] = [.idle, .deferred, .preparing, .leftover, .registering, .awaiting, .delayed, .reopening, .pending,
                                            .notRegistered, .rejected, .failed(.storage), .failed(.package),
                                            .failed(.installed), .ready]
    for phase in phases {
      let ready = InputMethodPage.Status(install: .ready, phase: phase)
      if phase == .leftover {
        precondition(ready.tone == .attention && !ready.showsShortcut && ready.actionTitle == L("打开系统设置", "Open System Settings"))
      } else {
        precondition(ready.tone == .ok && ready.showsShortcut && ready.actionTitle == nil)
      }
      for install: RimeConfigManager.IMKInstallState in [.notInstalled, .installedDisabled] {
        let status = InputMethodPage.Status(install: install, phase: phase)
        precondition(!status.showsShortcut && !status.title.isEmpty)
        switch phase {
        case .preparing, .registering, .awaiting, .reopening:
          precondition(status.tone == .working && status.actionTitle == nil && status.detail?.isEmpty == false)
        case .leftover:
          precondition(status.tone == .attention && status.actionTitle == L("打开系统设置", "Open System Settings"))
        case .delayed:
          precondition(status.tone == .attention && status.actionTitle == L("重试", "Retry"))
        case .notRegistered, .rejected, .failed:
          precondition(status.tone == .attention && status.actionTitle == L("修复", "Repair")
                       && status.detail?.isEmpty == false)
        case .idle, .deferred, .pending, .ready:
          precondition(status.tone == .attention && status.actionTitle == L("启用", "Enable") && status.detail == nil)
        }
      }
    }

    // The line under the 词库 choice says where the choice stands, with at most one next step.
    typealias Progress = WanxiangUpdateManager.SchemeProgress
    func line(_ progress: Progress, pending: Bool = false, failed: Bool = false, storage: String? = nil,
              builtIn: Bool = false, enabled: Bool = true) -> InputMethodPage.SchemeLine {
      InputMethodPage.SchemeLine(progress, pending: pending, failed: failed, storageError: storage, builtIn: builtIn, enabled: enabled)
    }
    let done = Progress(download: .done, install: .done, inUse: true)
    precondition(line(done, storage: "x") == InputMethodPage.SchemeLine(tone: .ok, text: L("使用中", "In use")))
    precondition(line(Progress(), pending: true, storage: "disk") == InputMethodPage.SchemeLine(tone: .attention, text: "disk", next: .retry))
    precondition(line(Progress(download: .failed("offline")), pending: true).next == .retry)
    let downloading = line(Progress(download: .running(0.42)), pending: true, builtIn: true)
    precondition(downloading.tone == .working && downloading.next == .none && downloading.text.contains("42%"))
    precondition(downloading.text.count > line(Progress(download: .running(0.42)), pending: true).text.count)
    precondition(line(Progress(download: .running(nil)), pending: true).text.hasSuffix("…"))
    precondition(line(Progress(download: .done, install: .running(nil)), pending: true).tone == .working)
    precondition(line(Progress(download: .done, install: .failed("x")), pending: true).next == .retry)
    precondition(line(Progress(download: .done, install: .waiting), pending: true, failed: true).next == .retry)
    precondition(line(Progress(), pending: true) == InputMethodPage.SchemeLine(tone: .working, text: L("正在下载…", "Downloading…")))
    precondition(line(Progress(download: .done, install: .waiting), pending: true).tone == .working)
    let later = line(Progress(download: .done, install: .waiting), pending: true, enabled: false)
    precondition(later.tone == .info && later.next == .none)
    precondition(line(Progress(download: .done, install: .done)).next == .use)
    precondition(line(Progress(download: .done)).next == .use)
    precondition(line(Progress()).next == .download && line(Progress(), builtIn: true).next == .download)
    for next in [InputMethodPage.SchemeLine.Next.retry, .download, .use] {
      precondition(InputMethodPage.SchemeLine(tone: .info, text: "", next: next).actionTitle?.isEmpty == false)
    }
    precondition(InputMethodPage.SchemeLine(tone: .info, text: "").actionTitle == nil)

    // One switch over both Shift keys keeps how each key switches, and Caps Lock has its own.
    var keys = RimeSettingsSnapshot()
    keys.shiftLAction = .inlineAscii
    keys.shiftRAction = .noop
    precondition(keys.shiftSwitches)
    keys.shiftSwitches = true
    precondition(keys.shiftLAction == .inlineAscii && keys.shiftRAction == .commitCode)
    keys.shiftSwitches = false
    precondition(keys.shiftLAction == .noop && keys.shiftRAction == .noop && !keys.shiftSwitches)
    keys.shiftSwitches = true
    precondition(keys.shiftLAction == .commitCode && keys.shiftRAction == .commitCode)
    precondition(keys.capsLockSwitches && keys.capsLockAction == .commitCode)
    keys.capsLockAction = .clear
    keys.capsLockSwitches = true
    precondition(keys.capsLockAction == .clear)
    keys.capsLockSwitches = false
    precondition(keys.capsLockAction == .noop && !keys.capsLockSwitches && keys.shiftSwitches)

    // 拼音容错 says what it accepts in the 词库 in use. 雾凇's rules are for full pinyin and share
    // the list with 模糊拼音, so 双拼 or a list the user wrote by hand hides the switch. 万象's takes
    // nearby keys in every layout, and swapped letters too in full pinyin.
    var spelling = RimeSettingsSnapshot(target: .scheme(.wanxiang))
    let wanxiang = InputMethodPage.correctionDetail(spelling)
    spelling.canEditFuzzyPinyin = false
    precondition(wanxiang?.contains("hoa") == true && InputMethodPage.correctionDetail(spelling) == wanxiang)
    for layout in PinyinLayout.shuangpin.map(Optional.some) + [nil] {
      spelling.pinyinLayout = layout
      let nearby = InputMethodPage.correctionDetail(spelling)
      precondition(nearby != nil && nearby != wanxiang && nearby?.contains("hoa") == false)
    }
    spelling.pinyinLayout = .full
    spelling.target = .scheme(.ice)
    precondition(InputMethodPage.correctionDetail(spelling) == nil)
    spelling.canEditFuzzyPinyin = true
    let ice = InputMethodPage.correctionDetail(spelling)
    precondition(ice?.contains("hoa") == true && ice != wanxiang)
    for layout in PinyinLayout.shuangpin.map(Optional.some) + [nil] {
      spelling.pinyinLayout = layout
      precondition(InputMethodPage.correctionDetail(spelling) == nil)
    }
    spelling.pinyinLayout = .full
    for target in [RimeSettingsSnapshot.Target.bundled, nil] {
      spelling.target = target
      precondition(InputMethodPage.correctionDetail(spelling) == nil)
    }

    // 拼音方式 notes only that a layout picked with the built-in pinyin waits for 万象 or 雾凇.
    for target in [RimeSettingsSnapshot.Target.scheme(.wanxiang), .scheme(.ice), .bundled, nil] {
      for layout in PinyinLayout.allCases.map(Optional.some) + [nil] {
        let draft = RimeSettingsSnapshot(target: target, pinyinLayout: layout)
        let note = InputMethodPage.layoutDetail(draft)
        precondition((note != nil) == (target == .bundled && layout != .full))
        precondition(note == nil || (note!.contains("万象") && note!.contains("雾凇")) || note!.contains("Wanxiang"))
      }
    }
    // Every layout has its own name, and 全拼 comes first.
    let titles = PinyinLayout.allCases.map(\.title)
    precondition(Set(titles).count == titles.count && PinyinLayout.allCases.first == .full)
    precondition(Set(PinyinLayout.allCases.map(\.wanxiangName)).count == PinyinLayout.allCases.count)
  }

  @MainActor private static func updateGates() {
    let nav = NavigationModel()
    for mask in 0..<64 {
      let busy = mask & 1 != 0, checking = mask & 2 != 0, silent = mask & 4 != 0
      let download = mask & 8 != 0, installing = mask & 16 != 0, installed = mask & 32 != 0
      let gate = UpdateControls(busy: busy, checking: checking, blocking: busy && !silent)
      precondition(gate.canEditConfiguration == (mask & 3 == 0))
      precondition(gate.canStartUpdate == (!checking && (!busy || silent)))
      // Neither an active update nor a download owns the guide's navigation.
      nav.showOnboarding = false
      nav.onboardingStep = download ? GuideStep.scheme.rawValue : GuideStep.voice.rawValue
      nav.openGuide()
      precondition(nav.showOnboarding && GuideRoute(start: nav.onboardingStep).step == .enable)
      let state = LocalModelPolicy.row(installed: installed, installing: installing, uninstalling: busy)
      precondition(state == (busy ? .uninstalling : installing ? .installing : installed ? .installed : .available))
      let icon = ControlFeedback(enabled: installed, hovering: installing)
      precondition(icon.highlighted == (mask & 48 == 48) && icon.opacity(disabled: 0.4) == (installed ? 1 : 0.4))
      precondition(icon.opacity(disabled: 0.45) == (installed ? 1 : 0.45))
    }
    guideLines()

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let manager = QwenLocalModelManager(testRoot: root)
    var notifications = 0
    let sub = manager.objectWillChange.sink { notifications += 1 }
    let ids = QwenModelOption.catalog.map(\.id)
    for mask in 0..<(1 << ids.count) {
      let deleting = Set(ids.enumerated().compactMap { mask & (1 << $0.offset) == 0 ? nil : $0.element })
      let before = notifications
      manager.testSetUninstalling(deleting)
      precondition(notifications > before)
      for id in ids {
        let state = LocalModelPolicy.row(installed: false, installing: false, uninstalling: manager.isUninstalling(id))
        precondition(state == (deleting.contains(id) ? .uninstalling : .available))
      }
    }
    sub.cancel()
  }

  /// The SwiftUI canvas of a bubble window, directly its content or inside it.
  @MainActor private static func canvasView(_ window: NSWindow) -> NSView {
    let content = window.contentView!
    return content is NSHostingView<DictationHUDView> ? content : content.subviews[0]
  }

  /// V2.1-HUD-1: a window that takes clicks takes them on its transparent pixels too, so a view
  /// that declines them (hitTest nil) doesn't let them through. For every state and card size,
  /// the bubble's window either ignores the mouse or covers no more than the visible card or
  /// pill, the notice above a pill, and their shadows; the canvas stays where it was.
  @MainActor private static func hudClickWindow() {
    let panel = DictationHUDPanel()
    panel.testOffscreen = true
    let vm = panel.viewModel
    // How far the shadows reach: the card's (radius 10, 4 down), the pill's (radius 14, 6 down).
    let card = (top: 6.0, side: 10.0, bottom: 14.0), pill = (top: 8.0, side: 14.0, bottom: 20.0)
    var checked = 0
    func check(_ label: String, visible: CGRect?, pillShadow: Bool) {
      guard let window = panel.window else { preconditionFailure("\(label): no window") }
      let host = canvasView(window)
      // Where the canvas is on screen: the window's origin plus the canvas's offset in it.
      let canvas = NSPoint(x: window.frame.minX + host.frame.minX, y: window.frame.minY + host.frame.minY)
      precondition(host.frame.size == HUDMetrics.canvas, label)
      guard !window.ignoresMouseEvents else { checked += 1; return }
      guard let visible else { preconditionFailure("\(label): takes clicks with nothing to click") }
      let m = pillShadow ? pill : card
      let allowed = CGRect(x: canvas.x + visible.minX - m.side, y: canvas.y + visible.minY - m.bottom,
                           width: visible.width + 2 * m.side, height: visible.height + m.top + m.bottom).integral
      precondition(allowed.contains(window.frame),
                   "\(label): the window \(window.frame) takes clicks beyond the card \(allowed)")
      checked += 1
    }
    let canvasW = HUDMetrics.canvas.width
    func centred(_ size: CGSize, y: CGFloat = HUDMetrics.bottomInset) -> CGRect {
      CGRect(x: (canvasW - size.width) / 2, y: y, width: size.width, height: size.height)
    }
    for height in [84.0, 120, 168, 246] {
      let size = CGSize(width: HUDMetrics.cardWidth, height: height)
      let cards: [(String, () -> Void)] = [
        ("draft", { panel.showFallback(text: "草稿", canRetryInsert: true) }),
        ("clickable failure", { panel.showFallback(text: "失败", isError: true, clickable: true) }),
        ("kept", { panel.showFallback(text: "没能识别", isError: true, retriesRecognition: true) }),
        ("failure", { panel.showFallback(text: "失败", isError: true) }),
      ]
      for (name, show) in cards {
        show()
        // As shown: the card's own size if SwiftUI measured it, else the size taken before that.
        let shown = vm.fallbackCardSize.width > 0 ? vm.fallbackCardSize : CGSize(width: HUDMetrics.cardWidth, height: 120)
        check("\(name) as shown", visible: centred(shown), pillShadow: false)
        vm.fallbackCardSize = size
        check("\(name) \(Int(height))", visible: centred(size), pillShadow: false)
      }
    }
    for width in [HUDMetrics.idleWidth, 200, HUDMetrics.maxPillWidth] {
      for notice in [nil, "已录满 30 分钟"] as [String?] {
        panel.hide()  // Clears the last notice.
        panel.showDelivered("结果", placement: .mainScreen)
        if let notice { panel.showNotice(notice, seconds: 60) }
        let size = CGSize(width: width, height: HUDMetrics.pillHeight)
        vm.fallbackCardSize = size
        var visible = centred(size)
        if notice != nil {
          let line = CGSize(width: 150, height: 22)
          vm.noticeSize = line
          visible = visible.union(centred(line, y: visible.maxY + 8))
        }
        check("pill \(Int(width)) notice \(notice != nil)", visible: visible, pillShadow: true)
      }
    }
    panel.showRecording(partialText: "说到一半")
    check("recording", visible: nil, pillShadow: true)
    panel.showPolishing()
    check("polishing", visible: nil, pillShadow: true)
    panel.showDelivered("结果", placement: .mainScreen)
    panel.showNotice("已录满 30 分钟", seconds: 60, outlasting: true)
    panel.hide(keepingNotice: true)
    check("notice", visible: nil, pillShadow: true)
    panel.hide()
    print("Bubble window: \(checked) states and sizes take clicks only on the card, the pill and their shadows")
  }

  @MainActor private static func hudEvents() {
    let panel = DictationHUDPanel()
    panel.testOffscreen = true
    let vm = panel.viewModel
    precondition(panel.window == nil)
    // Each bubble gets a new window, closed once the bubble is hidden.
    var host: NSView { canvasView(panel.window!) }
    // Points in the canvas, whatever part of it the window covers.
    func hit(_ p: NSPoint) -> NSView? { host.hitTest(NSPoint(x: p.x + host.frame.minX, y: p.y + host.frame.minY)) }
    let points = stride(from: 0, through: 520, by: 26).flatMap { x in
      stride(from: 0, through: 270, by: 15).map { y in NSPoint(x: x, y: y) }
    }
    func checkTransparent() {
      precondition(panel.ignoresMouseEvents && !panel.isVisible)
      precondition(panel.window == nil || points.allSatisfy { hit($0) == nil })
    }
    func checkAppearanceChanges() {
      let state = vm.state, level = vm.wave.inputLevel
      let ignoresMouse = panel.ignoresMouseEvents
      let cardSize = vm.fallbackCardSize
      for style in [
        CandidateAppearance(mode: .dark, accent: .yellow, shape: .rounded, glass: .clear),
        CandidateAppearance(mode: .dark, accent: .yellow, shape: .rounded, glass: .dense),
        CandidateAppearance(mode: .light, accent: .system),
        CandidateAppearance()
      ] {
        panel.applyAppearance(style)
        precondition(vm.appearance == style)
        if let window = panel.window {
          precondition(window.appearance?.name == style.nsAppearance?.name && !window.isKeyWindow)
          precondition(window.ignoresMouseEvents == ignoresMouse)
        }
        precondition(vm.state == state && vm.isPresented == (state != .hidden))
        precondition(vm.wave.inputLevel == level && vm.fallbackCardSize == cardSize)
        precondition(panel.ignoresMouseEvents == ignoresMouse && !panel.isVisible)
      }
    }
    checkTransparent()
    for mask in 0..<16 {
      let copied = mask & 1 == 1
      let retry = mask & 2 == 2
      var calls: [UUID] = []
      vm.onCopyFallback = { text, id in
        precondition(text == "sample")
        calls.append(id)
        return true
      }
      let id = panel.showFallback(text: "sample", canRetryInsert: retry, alreadyCopied: copied)
      precondition(!panel.ignoresMouseEvents && !panel.isVisible && host.acceptsFirstMouse(for: nil))
      vm.fallbackCardSize = CGSize(width: HUDMetrics.cardWidth, height: 120)
      checkAppearanceChanges()
      for point in points where point.x < 68 || point.x >= 452 || point.y < 24 || point.y >= 144 {
        precondition(hit(point) == nil)
      }
      precondition(hit(NSPoint(x: 69, y: 25)) == nil)
      var copy = FallbackCopyAction(alreadyCopied: copied)
      precondition(copy.copied == copied)
      copy.trigger { false }
      precondition(copy == .failed && !copy.copied)
      for _ in 0...mask { copy.trigger { vm.copyFallback(id: id) } }
      precondition(copy == .dismissing && copy.copied && calls == [id])
      switch mask >> 2 {
      case 0:
        panel.showRecording(partialText: "sample", isHandsFreeLocked: retry)
        var changes = 0
        let listener = vm.objectWillChange.sink { _ in changes += 1 }
        for _ in 0..<100 { panel.updateRecording(partialText: "sample") }
        precondition(changes == 0)
        panel.updateRecording(partialText: "", isHandsFreeLocked: !retry)
        precondition(changes == 1)
        listener.cancel()
        panel.updateAudioLevel(0.7)
      case 1: panel.showPolishing(label: "sample")
      case 2:
        let error = panel.showFallback(text: "failure", isError: true)
        vm.copyFallback(id: error)
      default: panel.hideIfFallback(id: id)
      }
      checkAppearanceChanges()
      let state = vm.state
      vm.copyFallback(id: id)
      panel.hideIfFallback(id: id)
      precondition(vm.state == state && calls == [id])
      checkTransparent()
    }
    panel.hide()
    precondition(vm.state == .hidden && !vm.isPresented && panel.window == nil)
  }

  // Exercise the actual AppKit close notifications without ordering any windows
  // onscreen. The editor belongs to this process, never the foreground app.
  @MainActor private static func editorAfterClose() {
    func makeWindow() -> NSWindow {
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 140),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      return window
    }
    let document = makeWindow()
    defer { document.close() }
    let editor = NSTextView(frame: document.contentView!.bounds)
    document.contentView = editor
    precondition(document.makeFirstResponder(editor))
    for mainFirst in [false, true] {
      for canReturn in [false, true] {
        let windows = [makeWindow(), makeWindow()]
        var open = Set(windows.map(ObjectIdentifier.init))
        var transition = AccessoryTransition()
        var actions: [AccessoryTransition.Action] = []
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                              object: nil, queue: nil) { note in
          MainActor.assumeIsolated {
            guard let window = note.object as? NSWindow, open.remove(ObjectIdentifier(window)) != nil else { return }
            actions.append(transition.close(ready: open.isEmpty, active: true, canReturn: canReturn))
          }
        }
        windows[mainFirst ? 0 : 1].close()
        windows[mainFirst ? 1 : 0].close()
        NotificationCenter.default.removeObserver(observer)
        precondition(open.isEmpty && actions == [.ignore, canReturn ? .returnFocus : .hide])
        precondition(transition.finish(ready: true) && !transition.finish(ready: true))
        precondition(document.firstResponder === editor && !NSApp.isActive)
        let before = editor.string
        precondition(NSApp.sendAction(#selector(NSResponder.insertNewline(_:)), to: document.firstResponder, from: nil))
        precondition(editor.string == before + "\n")
      }
    }
  }

  private static func deferredCloseSequences() {
    // The timer and resignActive may arrive in either order. Reopening the
    // settings window cancels the old timer, including after a second close.
    enum Event: CaseIterable { case closeMain, closeOther, reopen, showOther, resign, fallback, loseTarget, modal }
    let events = Event.allCases
    for sequence in 0..<(1 << 15) {
      var state = AccessoryTransition()
      var regular = true, main = true, other = true, active = true, previous = true, modal = false
      var pending = false
      for shift in stride(from: 0, to: 15, by: 3) {
        let event = events[sequence >> shift & 7]
        switch event {
        case .reopen:
          state = AccessoryTransition()
          pending = false
          regular = true
          main = true
          active = true
        case .showOther: other = true
        case .loseTarget: previous = false
        case .modal: modal.toggle()
        case .closeMain, .closeOther:
          if event == .closeMain { main = false } else { other = false }
          let ready = AccessoryTransition.canClose(regular: regular, modal: modal, mainVisible: main,
                                                   minimized: false, otherVisible: other)
          let action = state.close(ready: ready, active: active, canReturn: previous)
          if !regular || modal || main || other || pending {
            precondition(action == .ignore)
          } else if !active {
            precondition(action == .accessory)
            regular = false
          } else {
            precondition(action == (previous ? .returnFocus : .hide))
            pending = true
          }
        case .resign, .fallback:
          if event == .resign { active = false }
          let ready = regular && !modal && !main && !other
          let finish = state.finish(ready: ready)
          precondition(finish == (pending && ready))
          if finish { regular = false }
          pending = false
        }
        precondition(state.waiting == pending)
      }
    }
  }

  @MainActor private static func windowEvents() {
    for mask in 0..<32 {
      let ready = AccessoryTransition.canClose(regular: mask & 1 != 0, modal: mask & 2 != 0,
                                               mainVisible: mask & 4 != 0, minimized: mask & 8 != 0,
                                               otherVisible: mask & 16 != 0)
      precondition(ready == (mask == 1))
    }
    for sequence in [[1, 2], [2, 1], [1, 1, 2], [2, 2, 1]] {
      for active in [false, true] {
        for previous in [false, true] {
          var open = 3, transition = AccessoryTransition()
          for closed in sequence {
            open &= ~closed
            let ready = AccessoryTransition.canClose(regular: true, modal: false, mainVisible: open & 1 != 0,
                                                     minimized: false, otherVisible: open & 2 != 0)
            let action = transition.close(ready: ready, active: active, canReturn: previous)
            precondition(action == (open != 0 ? .ignore : !active ? .accessory : previous ? .returnFocus : .hide))
          }
          if active {
            precondition(transition.close(ready: true, active: true, canReturn: false) == .ignore)
            var reopened = transition
            precondition(!reopened.finish(ready: false) && !reopened.finish(ready: true))
          }
          precondition(transition.finish(ready: true) == active && !transition.finish(ready: true))
        }
      }
    }
    let hud = DictationHUDPanel()
    precondition(hud.window == nil && !hud.isVisible)
    hud.testOffscreen = true
    hud.showRecording()
    guard let panel = hud.window else { preconditionFailure("The bubble has no window") }
    precondition(!panel.isVisible && !panel.canHide && !panel.hidesOnDeactivate)
    precondition(!panel.canBecomeMain && !panel.canBecomeKey && panel.styleMask.contains(.nonactivatingPanel))
    hud.hide()
    precondition(hud.window == nil)
  }

  // A download or an unanswered system prompt never adds a step or holds one back.
  @MainActor private static func routes() {
    var route = GuideRoute(start: 0)
    precondition(route.step == .enable && route.offersExit)
    for expected in [GuideStep.scheme, .voice, .engine, .engine] {
      route.advance()
      precondition(route.step == expected && route.offersExit == (expected == .scheme))
    }
    for expected in [GuideStep.voice, .scheme, .enable, .enable] {
      route.back()
      precondition(route.step == expected)
    }
    for step in GuideStep.allCases {
      precondition(GuideRoute(start: step.rawValue).step == step)
    }
    // A guide left on its old typing step (2) resumes on 语音输入; a step that has no
    // counterpart starts over.
    precondition(GuideRoute(start: 2).step == .voice)
    for start in [Int.min, -1, GuideStep.allCases.count, 7, Int.max] {
      precondition(GuideRoute(start: start).step == .enable)
    }
    for step in GuideStep.allCases {
      for completed in [false, true] {
        var settings = AppSettings()
        settings.hasCompletedOnboarding = false
        GuideRoute(start: step.rawValue).recordExit(in: &settings, completed: completed)
        precondition(settings.hasCompletedOnboarding == completed)
        precondition(settings.onboardingStep == (completed ? nil : step.rawValue))
        // Reopening a finished guide and closing it early leaves it finished.
        var done = AppSettings()
        done.hasCompletedOnboarding = true
        GuideRoute(start: step.rawValue).recordExit(in: &done, completed: completed)
        precondition(done.hasCompletedOnboarding && done.onboardingStep == nil)
      }
    }
    let phases: [InputMethodSetup.Phase] = [.idle, .deferred, .preparing, .leftover, .registering, .awaiting, .delayed, .reopening, .pending,
                                            .notRegistered, .rejected, .failed(.storage), .failed(.package),
                                            .failed(.installed), .ready]
    for phase in phases {
      let working = phase == .preparing || phase == .registering || phase == .reopening
      for enabled in [false, true] {
        let state = GuideEnableState.current(phase, enabled: enabled)
        // Only an untouched setup offers the button; every other state continues.
        precondition((state == .notStarted) == (phase == .idle && !enabled))
        precondition((state == .working) == working)
        // An earlier copy's record is never called ready: 小飞鼠 isn't in the input menu yet.
        precondition((state == .notListed) == (phase == .leftover))
        precondition((state == .ready) == (!working && phase != .leftover && (enabled || phase == .ready)))
        if !enabled && (phase.waitingForApproval || phase.needsVerification) { precondition(state == .later) }
        // Waiting for macOS 27's prompt: "opening" until System Settings is up, then what to do.
        let opening = GuideEnableState.current(phase, enabled: enabled, settingsUp: false)
        precondition(phase == .awaiting && !enabled ? opening == .opening && state == .awaiting : opening == state)
      }
    }
    for left in AsciiSwitchAction.allCases {
      for right in AsciiSwitchAction.allCases {
        var settings = RimeSettingsSnapshot()
        settings.shiftLAction = left
        settings.shiftRAction = right
        settings.fuzzyPinyin = FuzzyPinyinPair.recommended
        precondition(GuideShift.isOn(settings) == (left != .noop || right != .noop))
        for on in [false, true] {
          var changed = GuideShift.applying(on, to: settings)
          precondition(GuideShift.isOn(changed) == on)
          precondition(changed.shiftLAction == (on ? .commitCode : .noop) && changed.shiftRAction == changed.shiftLAction)
          changed.shiftLAction = left
          changed.shiftRAction = right
          precondition(changed == settings, "Only the Shift keys change")
        }
      }
    }
    sidebarNotices()
  }

  // The 词库 rows and the voice page say what is true now, with one step for what is missing.
  @MainActor private static func guideLines() {
    typealias Progress = WanxiangUpdateManager.SchemeProgress
    for language in [AppLanguage.zhHans, .en] {
      let saved = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
      L10n.shared.apply(preference: language)
      defer { L10n.shared.apply(preference: saved) }
      let downloading = L("正在下载", "Downloading")
      let steps: [(Progress, StatusLine.Tone, Bool)] = [
        (Progress(download: .running(0.42)), .working, false),
        (Progress(download: .running(nil)), .working, false),
        (Progress(download: .waiting), .working, false),
        (Progress(download: .failed("offline")), .attention, true),
        (Progress(download: .done, install: .failed("disk")), .attention, true),
        (Progress(download: .done, install: .waiting), .working, false),
      ]
      for scheme in PinyinScheme.allCases {
        precondition(OnboardingView.schemeStatus(scheme, progress: Progress(inUse: true), pending: false)?.tone == .ok)
        precondition(OnboardingView.schemeStatus(scheme, progress: Progress(download: .running(0.5)), pending: false) == nil)
        for (progress, tone, retry) in steps {
          guard let line = OnboardingView.schemeStatus(scheme, progress: progress, pending: true) else {
            preconditionFailure("A 词库 being set up always says so")
          }
          precondition(line.tone == tone && line.retry == retry)
          precondition(!line.text.contains("offline") && !line.text.contains("disk"), "Say what happened, not the error")
          // 万象 comes with the app: never shown as downloading.
          if scheme == .wanxiang { precondition(!line.text.contains(downloading), line.text) }
        }
      }
      precondition(OnboardingView.schemeStatus(.ice, progress: Progress(download: .running(0.42)), pending: true)?.text.contains("42") == true)

      // One row each for the microphone: allowed, or the one button that fixes it.
      precondition(GuideVoice.microphone(.authorized) == GuideVoice.Line(tone: .ok, text: L("已允许", "Allowed")))
      precondition(GuideVoice.microphone(.notDetermined).step == .allowMicrophone)
      for status in [AVAuthorizationStatus.denied, .restricted] {
        precondition(GuideVoice.microphone(status).step == .microphoneSettings)
      }

      // The bottom line: off, the first thing missing, or ready with the key to press.
      func status(_ enabled: Bool, _ mic: AVAuthorizationStatus, _ readiness: DictationReadiness) -> DictationStatus {
        DictationStatus.evaluate(enabled: enabled, microphone: mic, keyInUse: false, readiness: readiness, key: "⌃⌥D",
                                 trigger: .hold, download: nil, residency: false, loginItem: nil)
      }
      let off = GuideVoice.summary(status(false, .authorized, .ready), readiness: .ready, enabled: false)
      precondition(off.tone == .info && off.step == nil)
      let ready = GuideVoice.summary(status(true, .authorized, .ready), readiness: .ready, enabled: true)
      precondition(ready.tone == .ok && ready.text.contains("⌃⌥D") && ready.step == nil)
      let mic = GuideVoice.summary(status(true, .notDetermined, .ready), readiness: .ready, enabled: true)
      precondition(mic.tone == .attention && mic.step == nil, "The microphone row has the button")
      for polish in [DictationReadiness.needsKey(.polish), .needsSignIn] {
        precondition(GuideVoice.summary(status(true, .authorized, polish), readiness: polish, enabled: true).step == .settings)
      }
      precondition(GuideVoice.summary(status(true, .authorized, .unsupported), readiness: .unsupported, enabled: true).step == nil)

      // The page shows one thing at a time: what is missing, with its button, before anything else.
      // What the engine needs is the next step's business.
      func lines(_ mic: AVAuthorizationStatus, _ readiness: DictationReadiness, inUse: Bool = false,
                 globe: Bool = false) -> (main: GuideVoice.Line, extra: GuideVoice.Line?) {
        let status = DictationStatus.evaluate(enabled: true, microphone: mic, keyInUse: inUse, readiness: readiness, key: "⌃⌥D",
                                              trigger: .hold, download: nil, residency: false, loginItem: nil)
        return GuideVoice.lines(status, microphone: mic, readiness: readiness, keyInUse: inUse, globeBusy: globe)
      }
      let missing: [DictationReadiness] = [.needsDownload(size: "x"), .needsKey(.recognition), .unsupported, .downloading(percent: 7)]
      for (mic, step) in [(AVAuthorizationStatus.notDetermined, GuideVoice.Step.allowMicrophone), (.denied, .microphoneSettings)] {
        for readiness in missing + [.ready] {
          let page = lines(mic, readiness, globe: true)
          precondition(page.main.step == step && page.extra == nil)
        }
      }
      precondition(lines(.authorized, .ready) == (ready, nil))
      // Fn is the default, so the guide says when macOS also uses that key, but only once all works.
      let globe = lines(.authorized, .ready, globe: true)
      precondition(globe.main == ready && globe.extra?.step == .keyboardSettings)
      for readiness in missing {
        let page = lines(.authorized, readiness, globe: true)
        precondition(page.main.tone == .ok && page.main.step == nil && page.main != ready && page.extra == nil)
      }
      let taken = lines(.authorized, .ready, inUse: true)
      precondition(taken.main.tone == .attention && taken.extra == nil)
      for polish in [DictationReadiness.needsKey(.polish), .needsSignIn] {
        precondition(lines(.authorized, polish).main.step == .settings)
      }
      // The choice says what sets the engines apart, and the size before anything is downloaded.
      precondition(GuideEnginePage.qwenDetail(size: "1.7 GB").contains("1.7 GB") && !GuideEnginePage.qwenDetail(size: nil).contains("GB"))
      let apple = [(true, true), (true, false), (false, false)].map { GuideEnginePage.appleDetail(supported: $0.0, installed: $0.1) }
      precondition(Set(apple).count == 3 && apple[2].contains("26"))
      // The cloud menu has every service with a key page; a custom one only when already chosen.
      let menu = GuideEnginePage.services(current: "apple")
      precondition(menu.map(\.id) == ServiceChoice.engines.filter { $0.group == .cloud }.map(\.id) && menu.count >= 5)
      precondition(menu.allSatisfy { $0.keyPageURL != nil })
      precondition(GuideEnginePage.services(current: "custom").last?.id == "custom")
      for service in menu {
        var settings = AppSettings()
        settings.chooseEngine(service.id)
        precondition(settings.engineChoice.id == service.id && settings.requiredSpeechAccounts.count == 1 && settings.engineKeyPage != nil)
      }
    }
  }

  // The sidebar names one problem at a time, most urgent first, and nothing when all is well.
  @MainActor private static func sidebarNotices() {
    let dictation = SidebarNotice(text: "mic", tone: .attention, page: .dictation)
    let outcomes: [AppUpdate.Outcome?] = [nil, .updated(version: "2.0.1"), .restored(version: "2.0.0", reason: "disk")]
    for state in [RimeConfigManager.IMKInstallState.notInstalled, .installedDisabled, .ready] {
      for mask in 0..<8 {
        let repair = mask & 1 != 0, dictating = mask & 2 != 0, sync = mask & 4 != 0
        for outcome in outcomes {
          let notice = SidebarNotice.current(inputMethod: state, needsRepair: repair, dictation: dictating ? dictation : nil,
                                             syncFailing: sync, update: outcome)
          if repair || state != .ready { precondition(notice?.page == .input && notice?.tone == .attention) }
          else if dictating { precondition(notice == dictation) }
          else if sync { precondition(notice?.page == .general && notice?.tone == .attention) }
          else if let outcome { precondition(notice?.page == .general && (notice?.tone == .ok) == outcome.succeeded) }
          else { precondition(notice == nil) }
          if let notice { precondition(!notice.text.isEmpty) }
        }
      }
    }
    precondition(SidebarNotice.needsRepair(.failed(.storage), repair: nil))
    precondition(SidebarNotice.needsRepair(.ready, repair: .failed("copy")))
    for repair: InputMethodInstaller.Repair? in [nil, .notInstalled, .current, .skipped, .busy, .replaced(previous: nil)] {
      for phase in [InputMethodSetup.Phase.idle, .awaiting, .ready] {
        precondition(!SidebarNotice.needsRepair(phase, repair: repair))
      }
    }
  }

  @MainActor private static func secretEdits() {
    for n in 0...164 {
      let prefix = String(repeating: "x", count: n)
      precondition(SecretField.shouldDebounce(old: prefix, new: prefix + "x"))
      for change in ["", " ", prefix + "xy"] {
        precondition(!SecretField.shouldDebounce(old: prefix, new: change))
      }
    }
    let ids = (0..<8).map { _ in UUID() }
    for mask in 0..<256 {
      var calls: [UUID: Int] = [:]
      for (index, id) in ids.enumerated() {
        SecretFieldFlusher.register(id: id) {
          calls[id, default: 0] += 1
          SecretFieldFlusher.unregister(id: id)
        }
        if mask & (1 << index) == 0 { SecretFieldFlusher.unregister(id: id) }
      }
      SecretFieldFlusher.flushAll()
      SecretFieldFlusher.flushAll()
      precondition(calls.count == mask.nonzeroBitCount && calls.values.allSatisfy { $0 == 1 })
    }
  }

  private static func endpoints() {
    var settings = AppSettings()
    let original = "https://example.test/v1"
    settings.openAIASRBaseURL = original
    settings.llmBaseURL = original
    for enabled in [false, true] {
      settings.dictationEnabled = enabled
      for provider in ASRProviderKind.allCases {
        settings.asrProvider = provider
        precondition(ProviderEndpoint.doubao.accepts(settings, original: settings.doubaoEndpoint) == (enabled && provider == .doubao))
        for old in OpenAIASRPreset.allCases {
          let target = ProviderEndpoint.speech(old)
          for new in OpenAIASRPreset.allCases {
            settings.openAIASRPreset = new
            let expected = enabled && provider == .openAICompatible && old == new
            precondition(target.accepts(settings, original: original) == expected)
            precondition(!target.accepts(settings, original: original + "/changed"))
            // 百炼's one address serves its realtime models and qwen3-asr-flash alike.
            let bailian = provider == .dashscopeRealtime || (provider == .openAICompatible && new == .dashscope)
            precondition(settings.usesDashScope == bailian)
            precondition(ProviderEndpoint.dashscope.accepts(settings, original: settings.dashscopeASREndpoint) == (enabled && bailian))
          }
        }
      }
      for auth in OpenAIAuthMode.allCases {
        settings.openAIAuthMode = auth
        for provider in LLMProviderPreset.allCases {
          settings.llmProvider = provider
          for mode in PolishMode.allCases {
            settings.polishMode = mode
            let editable = enabled && mode != .raw && ![.asrBuiltIn, .appleIntelligence].contains(provider) &&
              !(provider == .openai && auth == .chatGPTOAuth)
            for old in LLMProviderPreset.allCases {
              for previous in PolishMode.allCases {
                let target = ProviderEndpoint.polish(old, previous)
                precondition(target.accepts(settings, original: original) == (editable && provider == old && mode == previous))
                precondition(!target.accepts(settings, original: original + "/changed"))
              }
            }
          }
        }
      }
    }
  }

  @MainActor private static func localModels() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = QwenLocalModelManager(testRoot: home)
    let ids = QwenModelOption.catalog.map(\.id)
    var settings = AppSettings()
    for provider in ASRProviderKind.allCases {
      settings.asrProvider = provider
      // File changes may change availability but never choose a different provider or model.
      for selected in ids + ["unavailable"] {
        settings.qwenModelID = selected
        for mask in 0..<(1 << ids.count) {
          let installed = ids.enumerated().compactMap { mask & (1 << $0.offset) != 0 ? $0.element : nil }
          manager.testSetModels(Dictionary(uniqueKeysWithValues: installed.map { ($0, .ready) }))
          for deleting in [nil] + ids.map(Optional.some) {
            manager.testSetUninstalling(Set([deleting].compactMap { $0 }))
            let usable = installed.contains(selected) && deleting != selected
            precondition(manager.requiresSelection(settings) == (provider == .qwenMLX && !usable))
          }
        }
      }
    }
    manager.testSetUninstalling([])
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }))
    owner.settings.asrProvider = .qwenMLX
    owner.settings.qwenModelID = ids[0]
    let model = manager.modelDir(for: ids[0])
    try! FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
    let foreign = model.appendingPathComponent("unrelated")
    try! Data([42]).write(to: foreign)
    // A late alert action must not unload the worker while recording. A failed
    // removal must not elect the next installed model, even while pending.
    for recording in [true, false] {
      owner.isRecording = recording
      manager.testSetModels([ids[0]: .ready, ids[1]: .ready])
      LocalModelPolicy.remove(ids[0], coordinator: owner, manager: manager)
      precondition(manager.isUninstalling(ids[0]) == !recording)
      precondition(owner.settings.asrProvider == .qwenMLX && owner.settings.qwenModelID == ids[0])
      for _ in 0..<200 where manager.isUninstalling(ids[0]) { try? await Task.sleep(for: .milliseconds(5)) }
      precondition(!manager.isUninstalling(ids[0]) && (manager.lastError?.modelID == ids[0]) == !recording)
      precondition(owner.settings.asrProvider == .qwenMLX && owner.settings.qwenModelID == ids[0])
      precondition((try? Data(contentsOf: foreign)) == Data([42]))
    }
    print("Local model deletion preserved selection while busy, pending and failed")
  }

  private static func samples(_ count: Int, at date: Date) -> [DictationRecord] {
    (0..<count).map { i in
      DictationRecord(timestamp: date.addingTimeInterval(-Double(i * 1800)),
                      rawText: "语音 \(i)", finalText: "第 \(i) 条 👨‍👩‍👧‍👦 • café", appName: "Test", appBundleID: "example.test",
                      delivered: true, providerName: "Test", polishMode: .raw, durationMs: 0)
    }
  }

  // Only enqueue events in the non-activating test process. Text selection can
  // consume the mouse-up in a nested tracking loop during mouse-down.
  @MainActor private static func clickPanel(_ panel: NSPanel, at point: NSPoint, drag: CGFloat = 0) {
    func event(_ type: NSEvent.EventType, offset: CGFloat = 0) -> NSEvent {
      NSEvent.mouseEvent(with: type, location: NSPoint(x: point.x + offset, y: point.y), modifierFlags: [],
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                         context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    NSApp.postEvent(event(.leftMouseUp, offset: drag), atStart: true)
    if drag != 0 { NSApp.postEvent(event(.leftMouseDragged, offset: drag), atStart: true) }
    panel.sendEvent(event(.leftMouseDown))
  }

  @MainActor private static func deliveredPill() async {
    precondition(HUDVisualState.delivered(id: UUID(), text: "上一轮").reusesScreen)
    precondition(!HUDVisualState.recording(partialText: "", isHandsFreeLocked: false, startedAt: Date()).reusesScreen)
    let panel = DictationHUDPanel()
    panel.testOffscreen = true
    let vm = panel.viewModel
    // The bubble's window comes with its first state. Ordered in, it serves every later state.
    panel.showFallback(text: "未填入的草稿")
    guard let window = panel.window else { preconditionFailure("The bubble has no window") }
    window.alphaValue = 0
    window.orderBack(nil)
    defer { window.orderOut(nil) }
    let host = canvasView(window)
    precondition(!window.canBecomeKey && !window.canBecomeMain && host.acceptsFirstMouse(for: nil))
    // Canvas points to window points: the window can cover only part of the canvas.
    func inWindow(_ p: NSPoint) -> NSPoint { NSPoint(x: p.x + host.frame.minX, y: p.y + host.frame.minY) }
    var copies: [String] = []
    var reject = false
    vm.onCopyDelivered = { copies.append($0); return !reject }
    let long = String(repeating: "中文 👨‍👩‍👧‍👦 café ", count: 60) + "\n最后一行  "
    let middle = NSPoint(x: host.bounds.midX, y: HUDMetrics.bottomInset + HUDMetrics.pillHeight / 2)
    // Consecutive results can have identical geometry. Replacing the result
    // must invalidate the old action without losing the new hit area.
    for _ in 0..<2 {
      panel.showFallback(text: "未填入的草稿")
      try? await Task.sleep(for: .milliseconds(100))
      host.layoutSubtreeIfNeeded()
      precondition(vm.fallbackCardSize.width == HUDMetrics.cardWidth && vm.fallbackCardSize.height > 0)
    }
    var previous: UUID?
    for text in ["好", long] {
      let width = text == long ? HUDMetrics.maxPillWidth : HUDMetrics.idleWidth
      for offset in [16 - width / 2, 0, width / 2 - 16] {
        panel.showDelivered(text, placement: .mainScreen)
        guard case .delivered(let id, _) = vm.state else { preconditionFailure() }
        if let previous { precondition(!vm.copyDelivered(id: previous)) }
        previous = id
        try? await Task.sleep(for: .milliseconds(400))
        host.layoutSubtreeIfNeeded()
        let expected = CGSize(width: width, height: HUDMetrics.pillHeight)
        precondition(vm.fallbackCardSize == expected, "Missing hit area for a repeated result")
        let target = NSPoint(x: middle.x + offset, y: middle.y)
        precondition(!panel.ignoresMouseEvents && !window.ignoresMouseEvents, "The pill takes no clicks")
        precondition(host.hitTest(inWindow(target)) != nil, "The pill's hit area is missing")
        precondition(host.hitTest(inWindow(NSPoint(x: middle.x - width / 2 - 1, y: middle.y))) == nil)
        precondition(host.hitTest(inWindow(NSPoint(x: middle.x, y: HUDMetrics.bottomInset - 1))) == nil)
        precondition(copies.isEmpty)
        // In the middle, reject the first write, retry it, then copy again.
        for fail in offset == 0 ? [true, false, false] : [false] {
          reject = fail
          clickPanel(window, at: inWindow(target))
          try? await Task.sleep(for: .milliseconds(60))
          precondition(copies == [text], "The click didn't copy within 60 ms (copies: \(copies.count))")
          precondition(!window.isKeyWindow, "The click made the result window key")
          precondition(!NSApp.isActive, "The click activated the app")
          precondition(vm.fallbackCardSize == expected && vm.isPresented && panel.window === window)
          copies.removeAll()
        }
      }
    }

    // A timer from any of the earlier results must leave the next recording alone.
    let timeout = DictationHUDPanel()
    timeout.testOffscreen = true
    timeout.viewModel.onCopyDelivered = { _ in preconditionFailure("Expired transcript copied") }
    let start = ContinuousClock.now
    timeout.showDelivered("untouched", placement: .mainScreen)
    guard let expiring = timeout.window else { preconditionFailure("The result has no window") }
    expiring.alphaValue = 0
    expiring.orderBack(nil)
    defer { expiring.orderOut(nil) }
    guard case .delivered(let id, _) = timeout.viewModel.state else { preconditionFailure() }
    panel.showRecording(partialText: "next")
    let recording = vm.state
    guard let previous else { preconditionFailure() }
    precondition(!vm.copyDelivered(id: previous) && host.hitTest(inWindow(middle)) == nil)
    try? await Task.sleep(until: start + .seconds(4), clock: .continuous)
    // macOS may run this check, or the five-second expiry, late. Only a check that runs before the expiry can see the result.
    if ContinuousClock.now - start < .milliseconds(4900) {
      precondition(timeout.viewModel.isPresented && !timeout.ignoresMouseEvents)
    }
    while timeout.viewModel.state != .hidden, ContinuousClock.now - start < .seconds(15) {
      try? await Task.sleep(for: .milliseconds(50))
    }
    precondition(timeout.viewModel.state == .hidden && !timeout.viewModel.isPresented)
    precondition(timeout.ignoresMouseEvents && !timeout.viewModel.copyDelivered(id: id))
    // The expired result's window has closed; the recording kept its window.
    precondition(timeout.window == nil && !expiring.isVisible && panel.window === window && window.isVisible)
    precondition(vm.isPresented && vm.state == recording && panel.ignoresMouseEvents && copies.isEmpty)
    print("Dictation result: one-line copy, stale clicks, five-second expiry and recording handoff passed")
  }

  // Each bubble gets a window of its own, kept through every state while the bubble shows and
  // closed once it has gone. A window kept between bubbles can lose its place over a full-screen
  // app after the displays change. Real WindowServer ordering, with transparent windows.
  @MainActor private static func hudWindows() async {
    precondition(!NSScreen.screens.isEmpty, "The bubble window checks need a display")
    let standard = DictationHUDPanel.makeWindow()
    precondition(standard.styleMask == [.borderless, .nonactivatingPanel] && standard.level == .statusBar)
    precondition(standard.collectionBehavior == [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary])
    precondition(standard.isFloatingPanel && standard.becomesKeyOnlyIfNeeded && !standard.canHide)
    precondition(!standard.hidesOnDeactivate && !standard.isOpaque && standard.backgroundColor == .clear)
    precondition(!standard.hasShadow && standard.ignoresMouseEvents && !standard.isReleasedWhenClosed)
    precondition(standard.animationBehavior == .none && !standard.canBecomeKey && !standard.canBecomeMain)
    precondition(standard.frame.size == HUDMetrics.canvas && !standard.isVisible)
    standard.close()

    var made: [NSPanel] = []
    let hud = DictationHUDPanel(newWindow: {
      let window = DictationHUDPanel.makeWindow()
      window.alphaValue = 0  // Real WindowServer ordering without drawing over the desktop.
      made.append(window)
      return window
    })
    var closed: [NSWindow] = []
    let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                          object: nil, queue: nil) { note in
      MainActor.assumeIsolated {
        guard let window = note.object as? NSWindow, made.contains(where: { $0 === window }) else { return }
        closed.append(window)
      }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    let vm = hud.viewModel
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    func wait(_ milliseconds: Int) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }
    func waitClosed(_ owner: DictationHUDPanel) async {
      let start = ContinuousClock.now
      while owner.window != nil, ContinuousClock.now - start < .seconds(3) { await wait(20) }
      precondition(owner.window == nil && !owner.isVisible && owner.viewModel.state == .hidden)
      precondition(!owner.viewModel.isPresented && owner.ignoresMouseEvents)
    }
    precondition(hud.window == nil && !hud.isVisible)

    // One bubble keeps its window through recording, thinking, a result and a failure card.
    hud.showRecording(placement: .mainScreen)
    guard made.count == 1, let first = hud.window, first === made[0] else { preconditionFailure() }
    precondition(first.isVisible && first.ignoresMouseEvents && first.appearance == nil)
    await wait(60)
    precondition(vm.isPresented)
    hud.updateRecording(partialText: "sample")
    hud.showPolishing(placement: .mainScreen)
    hud.showDelivered("sample", placement: .mainScreen)
    // The window takes clicks only once it fits the measured pill.
    precondition(!hud.ignoresMouseEvents)
    await wait(500)
    precondition(!first.ignoresMouseEvents && first.frame.width < HUDMetrics.canvas.width)
    hud.showFallback(text: "sample", isError: true, placement: .mainScreen)
    precondition(first.ignoresMouseEvents && made.count == 1 && hud.window === first)
    // A recording that starts while a result shows takes over its window.
    hud.showDelivered("sample", placement: .mainScreen)
    await wait(60)
    hud.showRecording(placement: .mainScreen)
    precondition(made.count == 1 && hud.window === first && first.isVisible && first.ignoresMouseEvents)
    // The timer of a failure card that the recording replaced leaves the recording alone.
    hud.showFallback(text: "sample", isError: true, placement: .mainScreen, autoDismissSeconds: 0.2)
    await wait(60)
    hud.showRecording(placement: .mainScreen)
    await wait(400)
    guard case .recording = vm.state, vm.isPresented else { preconditionFailure("A card's timer hid the next recording") }
    precondition(made.count == 1 && hud.window === first && first.isVisible && closed.isEmpty)

    // Hiding closes the window once the bubble has faded.
    hud.hide()
    if !reduceMotion { precondition(hud.window === first && first.isVisible && closed.isEmpty) }
    await waitClosed(hud)
    precondition(closed.count == 1 && closed[0] === first && !first.isVisible)

    // The next bubble gets a new window with the current look and mouse handling.
    hud.applyAppearance(CandidateAppearance(mode: .dark, accent: .yellow, shape: .rounded, glass: .clear))
    hud.showDelivered("sample", placement: .mainScreen)
    guard made.count == 2, let second = hud.window, second === made[1], second !== first else { preconditionFailure() }
    // A new window starts as the whole canvas and lets clicks through until it fits the pill.
    precondition(second.isVisible && !hud.ignoresMouseEvents && second.appearance?.name == .darkAqua)
    precondition(second.frame.size == HUDMetrics.canvas && second.ignoresMouseEvents && second.contentView != nil)
    hud.applyAppearance(CandidateAppearance(mode: .light, accent: .system))
    precondition(second.appearance?.name == .aqua)

    // Shown again while it fades, the bubble keeps its window and the fade's timer leaves it open.
    await wait(60)
    hud.hide()
    hud.showRecording(placement: .mainScreen)
    await wait(400)
    if reduceMotion {
      precondition(made.count == 3 && closed.last === second && hud.window === made[2])
    } else {
      precondition(made.count == 2 && hud.window === second && second.isVisible && closed.count == 1)
    }
    guard case .recording = vm.state, vm.isPresented else { preconditionFailure("The fade hid the new recording") }

    // A failure card's own timer hides the bubble and closes its window.
    hud.showFallback(text: "sample", isError: true, placement: .mainScreen, autoDismissSeconds: 0.2)
    guard let current = hud.window else { preconditionFailure() }
    await wait(300)
    await waitClosed(hud)
    precondition(closed.last === current && !current.isVisible)
    hud.showRecording(placement: .mainScreen)
    guard let next = hud.window, next !== current else { preconditionFailure("The bubble reused a closed window") }
    precondition(next.isVisible && next.ignoresMouseEvents && next.appearance?.name == .aqua)
    hud.hide()
    await waitClosed(hud)
    // Every window the bubble made was closed once, in order.
    precondition(closed.count == made.count && zip(closed, made).allSatisfy { $0 === $1 })

    // A closed window is released, so nothing stays behind between bubbles.
    func transparent() -> NSPanel {
      let window = DictationHUDPanel.makeWindow()
      window.alphaValue = 0
      return window
    }
    weak var released: NSWindow?
    do {
      let solo = DictationHUDPanel(newWindow: transparent)
      solo.showRecording(placement: .mainScreen)
      released = solo.window
      precondition(released?.isVisible == true)
      solo.hide()
      await waitClosed(solo)
    }
    let start = ContinuousClock.now
    while released != nil, ContinuousClock.now - start < .seconds(3) { await wait(20) }
    precondition(released == nil, "A closed bubble window stayed in memory")

    // Why a recording stopped stays for its seconds once the text has gone in, then the bubble
    // hides. Any other notice goes with the pill, and a new recording drops the reason.
    do {
      let notes = DictationHUDPanel(newWindow: transparent)
      notes.showRecording(placement: .mainScreen)
      notes.showNotice("mic", seconds: 5)
      notes.showPolishing(placement: .mainScreen)
      await wait(60)
      notes.hide(keepingNotice: true)
      await waitClosed(notes)
      precondition(notes.viewModel.notice == nil)
      notes.showRecording(placement: .mainScreen)
      notes.showRecordingWindow(DateInterval(start: Date(), duration: 600))
      notes.showPolishing(placement: .mainScreen)
      notes.showNotice("limit", seconds: 0.4, outlasting: true)
      await wait(60)
      notes.hide(keepingNotice: true)
      precondition(notes.viewModel.state == .notice && notes.viewModel.notice == "limit" && notes.isVisible)
      precondition(notes.viewModel.isPresented && notes.ignoresMouseEvents)
      await waitClosed(notes)
      precondition(notes.viewModel.notice == nil && notes.viewModel.recordingWindow == nil)
      notes.showPolishing(placement: .mainScreen)
      notes.showNotice("limit", seconds: 5, outlasting: true)
      notes.showRecording(placement: .mainScreen)
      precondition(notes.viewModel.notice == nil, "The last recording's reason stayed on the next one")
      notes.hide()
      await waitClosed(notes)
    }

    // What a new window adds to a show, against a show into the window of a bubble already on
    // screen. Both include the first layout and drawing. Printed for comparison, never gated.
    let timing = DictationHUDPanel(newWindow: transparent)
    func milliseconds(_ body: () -> Void) -> Double {
      let start = DispatchTime.now().uptimeNanoseconds
      body()
      return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
    func show() {
      timing.showRecording(placement: .mainScreen)
      timing.window?.contentView?.layoutSubtreeIfNeeded()
      timing.window?.displayIfNeeded()
    }
    var alone: [Double] = [], fresh: [Double] = [], reused: [Double] = []
    for round in 0..<12 {
      var panel: NSPanel?
      let built = milliseconds { panel = DictationHUDPanel.makeWindow() }
      panel?.close()
      let opened = milliseconds(show)
      await wait(60)
      let kept = milliseconds(show)
      timing.hide()
      await waitClosed(timing)
      guard round >= 2 else { continue }
      alone.append(built)
      fresh.append(opened)
      reused.append(kept)
    }
    func median(_ samples: [Double]) -> Double { samples.sorted()[samples.count / 2] }
    print(String(format: "Dictation bubble: a show with a new window %.2f ms (the panel alone %.2f ms), "
                 + "into a window already showing %.2f ms; median of %d, not gated",
                 median(fresh), median(alone), median(reused), fresh.count))
    print("Dictation bubble: a new window per bubble, kept through its states, closed and released after it hides")
  }

  /// The settings window can become key. There a selectable text view tracks the mouse itself
  /// and swallows the mouse-up, which a panel that can't become key never shows (2.0.3 passed
  /// this test that way while a click on a history entry copied nothing). This test process never
  /// becomes active, so it hands each mouse-down to the view under the pointer as a key window
  /// does: a text view directly, everything else through the window, which accepts the first
  /// click. The view then reads the queued drag and mouse-up itself.
  private final class KeyWindowPanel: NSPanel {
    override var canBecomeKey: Bool { true }
  }
  private final class FirstClickHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  }

  @MainActor private static func historyCopy() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let coordinator = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }))
    let board = coordinator.testPasteboard
    defer { board.releaseGlobally() }
    board.clearContents()
    precondition(board.setString("sentinel", forType: .string))
    let record = DictationRecord(timestamp: Date(), rawText: "语音 0", finalText: "第 0 条 👨‍👩‍👧‍👦 • café\n第二行  ",
                                 appName: "Test", appBundleID: "example.test", delivered: false, providerName: "Test",
                                 polishMode: .raw, durationMs: 1200)
    var copied: [String] = []
    var rejectWrite = false
    let row = RecordRow(record: record, repolishChoices: [], onCopy: { text in
      copied.append(text)
      return !rejectWrite && coordinator.copyText(text)
    }, onDelete: { preconditionFailure() }, onRepolish: { _ in preconditionFailure() },
       onRestoreOriginal: { preconditionFailure() }, onDismissPolishError: { preconditionFailure() },
       onAddTerm: { _ in preconditionFailure() })
    let host = FirstClickHost(rootView: row.frame(width: 500))
    let panel = KeyWindowPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.alphaValue = 0
    panel.contentView = host
    panel.orderBack(nil)
    defer { panel.orderOut(nil) }
    func settle(_ delay: Duration) async {
      try? await Task.sleep(for: delay)
      host.layoutSubtreeIfNeeded()
      precondition(!NSApp.isActive)
    }
    await settle(.milliseconds(80))
    panel.setContentSize(host.fittingSize)
    await settle(.milliseconds(80))
    let box = host.bounds
    func textView(_ view: NSView) -> NSTextView? {
      (view as? NSTextView) ?? view.subviews.lazy.compactMap(textView).first
    }
    // The sample text leaves the middle of the transcript blank.
    func badge() -> Data {
      let rect = NSRect(x: box.midX - 50, y: 15, width: 100, height: 28)
      let bitmap = host.bitmapImageRepForCachingDisplay(in: rect)!
      host.cacheDisplay(in: rect, to: bitmap)
      return bitmap.representation(using: .png, properties: [:])!
    }
    func click(_ x: CGFloat, fromTop y: CGFloat, drag: CGFloat = 0) async {
      let point = NSPoint(x: x, y: box.height - y)
      func event(_ type: NSEvent.EventType, offset: CGFloat = 0) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: point.x + offset, y: point.y), modifierFlags: [],
                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
      }
      NSApp.postEvent(event(.leftMouseUp, offset: drag), atStart: true)
      if drag != 0 { NSApp.postEvent(event(.leftMouseDragged, offset: drag), atStart: true) }
      if let text = host.hitTest(point) as? NSTextView { text.mouseDown(with: event(.leftMouseDown)) }
      else { panel.sendEvent(event(.leftMouseDown)) }
      await settle(.milliseconds(50))
    }
    let size = host.fittingSize
    let initial = badge()
    // A click on the metadata line, beside 未填入, copies the whole entry. (Here a click routed
    // through the window right after one handed to the text view is lost once; untested on a
    // real Mac, where the window routes both, so the window-routed click comes first.)
    await click(120, fromTop: box.height - 14)
    precondition(copied == [record.finalText] && board.string(forType: .string) == record.finalText,
                 "A click on the metadata line copied \(copied.count)")
    await settle(.milliseconds(700))
    let success = badge()
    precondition(success != initial)
    // Dragging selects part of the text and copies nothing.
    await click(24, fromTop: 18, drag: 65)
    precondition(copied.count == 1 && (textView(host)?.selectedRange().length ?? 0) > 0, "A drag copied or selected nothing")
    // A click on the text copies the whole entry, also while the last confirmation still shows.
    await click(24, fromTop: 18)
    precondition(copied == [record.finalText, record.finalText], "A click on the text copied \(copied.count)")
    await settle(.milliseconds(700))
    precondition(badge() != initial, "The first timeout must not clear a newer confirmation")
    precondition(host.fittingSize == size)
    await settle(.milliseconds(850))
    precondition(badge() == initial)
    rejectWrite = true
    let previous = board.changeCount
    await click(box.width - 40, fromTop: 18)
    await settle(.milliseconds(250))
    let failure = badge()
    precondition(copied.count == 3 && board.changeCount == previous && failure != initial && failure != success)

    // An entry without text: no click copies anything or shows 已复制.
    let empty = DictationRecord(timestamp: Date(), rawText: "", finalText: "", appName: "Test", appBundleID: "example.test",
                                delivered: false, failReason: DictationRecord.unrecognized, failDetail: "超时",
                                providerName: "Test", polishMode: .raw, durationMs: 1200, audioDurationMs: 1200)
    var emptyCopies = 0
    let emptyRow = RecordRow(record: empty, repolishChoices: [], onCopy: { text in
      emptyCopies += 1
      return coordinator.copyText(text)
    }, onDelete: { preconditionFailure() }, onRepolish: { _ in preconditionFailure() },
       onRestoreOriginal: { preconditionFailure() }, onDismissPolishError: { preconditionFailure() },
       onAddTerm: { _ in preconditionFailure() }, recording: RecordRow.Recording(kept: false, retrying: nil, note: nil))
    let emptyHost = FirstClickHost(rootView: emptyRow.frame(width: 500))
    let emptyPanel = KeyWindowPanel(contentRect: NSRect(origin: .zero, size: emptyHost.fittingSize),
                                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    emptyPanel.alphaValue = 0
    emptyPanel.contentView = emptyHost
    emptyPanel.orderBack(nil)
    defer { emptyPanel.orderOut(nil) }
    try? await Task.sleep(for: .milliseconds(80))
    emptyPanel.setContentSize(emptyHost.fittingSize)
    try? await Task.sleep(for: .milliseconds(80))
    emptyHost.layoutSubtreeIfNeeded()
    let emptyBox = emptyHost.bounds
    func snapshot() -> Data {
      let bitmap = emptyHost.bitmapImageRepForCachingDisplay(in: emptyBox)!
      emptyHost.cacheDisplay(in: emptyBox, to: bitmap)
      return bitmap.representation(using: .png, properties: [:])!
    }
    let before = snapshot(), changes = board.changeCount
    for (x, y) in [(24, 18), (emptyBox.midX, 18), (120, emptyBox.height - 14)] as [(CGFloat, CGFloat)] {
      let point = NSPoint(x: x, y: emptyBox.height - y)
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        emptyPanel.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: emptyPanel.windowNumber, context: nil, eventNumber: 0,
                                                clickCount: 1, pressure: 1)!)
      }
      try? await Task.sleep(for: .milliseconds(120))
      emptyHost.layoutSubtreeIfNeeded()
    }
    precondition(emptyCopies == 0 && board.changeCount == changes, "A click on an entry without text copied \(emptyCopies)")
    precondition(snapshot() == before, "A click on an entry without text changed the row")
    print("History: a click on the text or the metadata line copies, a drag selects, repeated clicks and failure feedback passed; an entry without text copies nothing")
  }

  private static func history() {
    let index = HistoryIndex()
    var records = samples(100, at: Date(timeIntervalSince1970: 1_741_514_400))
    for text in ["", "语音 3", " TeSt ", "café", "none"] {
      for final in ["café", "none", "é", "é"] {
        records[0].finalText = final
        let needle = text.trimmingCharacters(in: .whitespaces)
        let expected = records.filter { item in
          needle.isEmpty || [item.finalText, item.rawText, item.appName].contains { $0.localizedCaseInsensitiveContains(needle) }
        }
        precondition(index.read(records, query: text) == expected)
      }
    }
    precondition(index.read([], query: "").isEmpty)
    // English times once dropped AM/PM and showed 16:45 as "04:45".
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    let afternoon = calendar.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 16, minute: 45))!
    let english = RecordRow.timeText(afternoon, locale: Locale(identifier: "en_US"))
    precondition(english.contains("4:45") && english.contains("PM") && !english.contains("04"), english)
    precondition(RecordRow.timeText(afternoon, locale: Locale(identifier: "zh_Hans_CN")) == "16:45")
    // Pages of 20, each grouped by day without splitting a day's run.
    let page = DictationHistory.groups(records, page: 2)
    precondition(page.flatMap(\.records) == Array(records[20..<40]) && DictationHistory.groups(records, page: 6).isEmpty)
    precondition(DictationHistory.menuPages(current: 1, total: 5) == [1, 2, 3, 4, 5])
    let many = DictationHistory.menuPages(current: 40, total: 100)
    precondition(many.first == 1 && many.last == 100 && many.contains(35) && many.contains(45) && many.count < 30)
  }

  private static func benchmarkHistory() {
    for count in [100, 1_000] {
      let records = samples(count, at: Date())
      for query in ["", "语音 3"] {
        let index = HistoryIndex()
        func measure(_ iterations: Int, _ work: () -> Int) -> (Int, UInt64) {
          let value = work()
          let runs = (0..<7).map { _ in
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<iterations { precondition(work() == value) }
            return (DispatchTime.now().uptimeNanoseconds - start) / UInt64(iterations)
          }
          return (value, runs.sorted()[3])
        }
        let reference = measure(5_000 / count) {
          let q = query.trimmingCharacters(in: .whitespaces)
          return records.filter {
            q.isEmpty || $0.finalText.localizedCaseInsensitiveContains(q) || $0.rawText.localizedCaseInsensitiveContains(q) ||
              $0.appName.localizedCaseInsensitiveContains(q)
          }.count
        }
        let cold = measure(5_000 / count) { HistoryIndex().read(records, query: query).count }
        let cached = measure(5_000) { index.read(records, query: query).count }
        precondition(reference.0 == cached.0 && cold.0 == cached.0)
        print("history \(count), search \(query != ""): baseline \(reference.1) ns, cold \(cold.1) ns, unchanged \(cached.1) ns")
      }
    }
  }

  /// At most one line under the shortcut card, the first that applies: a key in use (said by the
  /// guidance instead), a macOS shortcut, a key that stops doing its job, ⇧ switching 中/英, the 🌐 key
  /// and a mouse button that keeps its job. F13–F20 and modifier keys say nothing on their own.
  private static func shortcutWarnings() {
    func key(_ code: Int, _ modifiers: Int = 0, fn: Bool = false) -> HotKeySpec {
      HotKeySpec(.key(UInt32(code)), carbonModifiers: UInt32(modifiers), fn: fn)
    }
    let home = key(kVK_Home), shiftA = key(kVK_ANSI_A, shiftKey), leftShift = HotKeySpec(.modifiers([.leftShift]))
    let rightShift = HotKeySpec(.modifiers([.rightShift])), back = HotKeySpec(.mouse(3)), space = key(kVK_Space, controlKey)
    func first(_ keys: [HotKeySpec], inUse: Set<HotKeySpec> = [], system: [HotKeySpec: String] = [:], fnUsage: Int = 0,
               shift: Set<ModifierKey> = [.leftShift, .rightShift]) -> ShortcutWarning? {
      ShortcutWarning.first(keys, inUse: inUse, systemName: { system[$0] }, fnUsage: fnUsage) { shift.contains($0) }
    }
    let all = [space, home, leftShift, .fnSpec, back]
    precondition(first(all, inUse: [back], system: [space: "x"], fnUsage: 2) == .inUse)
    precondition(first(all, system: [space: "x"], fnUsage: 2) == .system(space, "x"))
    precondition(first(all, fnUsage: 2) == .replacesKey(home))
    precondition(first(Array(all.dropFirst(2)), fnUsage: 2) == .shiftSwitches(leftShift))
    precondition(first(Array(all.dropFirst(2)), fnUsage: 2, shift: [.rightShift]) == .globe)
    precondition(first([.fnSpec, back], fnUsage: 0) == .mouse)
    precondition(first([rightShift], shift: [.leftShift]) == nil && first([rightShift]) == .shiftSwitches(rightShift))
    // Quiet ones: F13–F20, modifier keys, combinations with ⌃ ⌥ ⌘, Fn + key, Fn when 🌐 does nothing.
    let quiet = [key(kVK_F13), key(kVK_F20), .rightOptionSpec, HotKeySpec(.modifiers([.leftCommand, .leftOption])),
                 HotKeySpec(.modifiers([.leftShift, .rightShift])), .controlOptionD, key(kVK_ANSI_J, fn: true), .fnSpec,
                 key(kVK_Home, cmdKey), key(kVK_F5)]
    for keys in quiet.map({ [$0] }) + [quiet] { precondition(first(keys) == nil, "\(keys)") }
    // What each kind of key does on its own.
    for typing in [home, shiftA, key(kVK_ANSI_KeypadPlus), key(kVK_ForwardDelete), key(kVK_UpArrow), key(kVK_ANSI_Slash),
                   key(kVK_PageDown), key(kVK_Space, shiftKey)] {
      precondition(first([typing]) == .replacesKey(typing), typing.displayString)
    }
    precondition(ShortcutWarning.inUse.text == nil)
    precondition(ShortcutWarning.system(space, "x").opensKeyboardSettings && ShortcutWarning.globe.opensKeyboardSettings)
    precondition(!ShortcutWarning.mouse.opensKeyboardSettings && !ShortcutWarning.replacesKey(home).opensKeyboardSettings)
    let english = L10n.shared.isEnglish
    defer { L10n.shared.apply(preference: english ? .en : .zhHans) }
    let lines: [(ShortcutWarning, String, String)] = [
      (.system(space, L("系统切换输入法", "macOS Input Source Switching")), "⌃空格 与系统切换输入法冲突", "⌃Space is also macOS Input Source Switching"),
      (.replacesKey(home), "按 Home 会开始听写，不再执行原来的功能", "Pressing Home starts dictation instead of its usual action."),
      (.shiftSwitches(leftShift), "用小飞鼠打字时，单按 左⇧ 也会切换中/英", "When typing with Momonga, tapping L⇧ also switches Chinese/English."),
      (.globe, "把系统 🌐 键设为“不执行任何操作”可避免冲突", "Set the 🌐 key to Do Nothing to avoid conflicts"),
      (.mouse, "这个鼠标键原来的功能也会照常触发", "This mouse button still does its usual action, too."),
    ]
    for (preference, chinese) in [(AppLanguage.zhHans, true), (.en, false)] {
      L10n.shared.apply(preference: preference)
      for (warning, zh, en) in lines {
        // The system name is looked up in the current language too.
        let current: ShortcutWarning
        if case .system(let spec, _) = warning { current = .system(spec, L("系统切换输入法", "macOS Input Source Switching")) } else { current = warning }
        precondition(current.text == (chinese ? zh : en), current.text ?? "")
      }
    }
  }

  /// The line under the dictation switch, the usage line and what a local model still downloads.
  @MainActor private static func dictationStatus() {
    let key = HotKeySpec.controlOptionD.displayString
    func status(enabled: Bool = true, mic: AVAuthorizationStatus = .authorized, inUse: Bool = false,
                readiness: DictationReadiness = .ready, residency: Bool = false,
                login: LoginItem.Status? = .on) -> DictationStatus {
      DictationStatus.evaluate(enabled: enabled, microphone: mic, keyInUse: inUse, readiness: readiness, key: key,
                               trigger: .smart, download: "约 1.7 GB", residency: residency, loginItem: login)
    }
    // Off says how to start, whatever else is missing.
    precondition(status(enabled: false, mic: .denied, readiness: .needsSignIn).step == nil)
    // The microphone comes first, then a key another app holds, then what the engine needs.
    precondition(status(mic: .notDetermined, inUse: true, readiness: .needsSignIn).step == .allowMicrophone)
    precondition(status(mic: .denied, inUse: true).step == .microphoneSettings)
    precondition(status(inUse: true, readiness: .needsSignIn).step == .show(.shortcuts))
    precondition(status(readiness: .needsKey(.recognition)).step == .show(.recognition))
    precondition(status(readiness: .needsKey(.polish)).step == .show(.polish))
    precondition(status(readiness: .needsSignIn).step == .signIn)
    let download = status(readiness: .needsDownload(size: "约 1.6 GB"))
    precondition(download.step == .download && download.text.contains("1.7"), download.text)
    // Apple's engine misses its language pack, not the local model.
    let pack = status(readiness: .needsDownload(size: nil))
    precondition(pack.step == .download && pack.text == L("需要语言包", "Language pack needed"), pack.text)
    // The page says what is missing and the button names the step, without repeating its verb.
    // The sidebar has no button, so it names the step itself and reads differently.
    let wanting: [(mic: AVAuthorizationStatus, inUse: Bool, readiness: DictationReadiness)] = [
      (.notDetermined, false, .ready), (.denied, false, .ready), (.authorized, true, .ready),
      (.authorized, false, .needsKey(.recognition)), (.authorized, false, .needsKey(.polish)),
      (.authorized, false, .needsSignIn), (.authorized, false, .needsDownload(size: "约 1.6 GB")),
      (.authorized, false, .needsDownload(size: nil)), (.authorized, false, .unsupported),
    ]
    let saved = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      for (mic, inUse, readiness) in wanting {
        let line = status(mic: mic, inUse: inUse, readiness: readiness)
        let button = line.stepTitle!
        let verb = language == .en ? String(button.split(separator: " ")[0]) : String(button.prefix(2))
        precondition(!line.text.localizedCaseInsensitiveContains(verb), "“\(line.text)” repeats [\(button)]")
        // Where the sidebar names a step, the page states the fact instead. An engine this Mac
        // can't run has no step to name, so both may state the same fact.
        if readiness != .ready, readiness != .unsupported { precondition(line.text != readiness.message, line.text) }
      }
      for mic in [AVAuthorizationStatus.notDetermined, .denied] {
        precondition(status(mic: mic).text != SidebarNotice.dictation(conflicts: 0, of: 1, microphone: mic, readiness: .ready)!.text)
      }
    }
    L10n.shared.apply(preference: saved)
    precondition(status(readiness: .downloading(percent: 40)).tone == .working)
    precondition(status(readiness: .unsupported).step == .show(.recognition))
    // The note about opening at login shows once, after what still needs doing. It no longer
    // mentions the menu bar, which has no dictation icon, and says nothing if 小飞鼠 can't open at login.
    precondition(status(readiness: .needsSignIn, residency: true).step == .signIn)
    precondition(status(residency: true, login: .needsApproval).step == .loginItems)
    precondition(!status(readiness: .needsSignIn, residency: true).residencyNote)
    precondition(status(residency: true, login: .needsApproval).residencyNote)
    for login: LoginItem.Status? in [.on, nil] {
      let note = status(residency: true, login: login)
      precondition(note.tone == .info && note.step == nil && note.text.contains(L("登录", "login")) && note.residencyNote)
    }
    for login: LoginItem.Status? in [.on, .off, .needsApproval, nil] {
      let text = status(residency: true, login: login).text
      precondition(!text.contains(L("菜单栏", "menu bar")), text)
    }
    precondition(status(residency: true, login: .off) == status(), "Nothing to note without a login item")
    let ready = status()
    precondition(ready.tone == .ok && ready.text.contains(key) && ready.step == nil && !ready.residencyNote)
    for trigger in TriggerMode.allCases {
      precondition(DictationStatus.hint(key: key, trigger: trigger).contains(key))
    }

    // Cloud usage names the cost, local usage only the minutes.
    let doubao = ServiceChoice.engine("doubao")!
    let used = DictationUsage.speech(doubao, model: "", ms: 42 * 60_000 + 18_000)
    precondition(used.contains(L("42 分钟", "42 min")) && used.contains("¥0.70"), used)
    precondition(DictationUsage.speech(doubao, model: "", ms: 0).contains(doubao.priceLabel))
    let apple = DictationUsage.speech(ServiceChoice.engine("apple")!, model: "", ms: 120_000)
    precondition(apple.contains(L("2.0 分钟", "2.0 min")) && !apple.contains("·"), apple)
    precondition(DictationUsage.speech(ServiceChoice.engine("siliconflow")!, model: "x", ms: 60_000).contains(L("免费", "Free")))
    // Groq and OpenAI cost what the model costs. A model without a known price shows minutes only.
    let groq = ServiceChoice.engine("groq")!
    let hour = DictationUsage.speech(groq, model: "whisper-large-v3", ms: 60 * 60_000)
    precondition(hour.contains("$0.11") && DictationUsage.speech(groq, model: "whisper-large-v3-turbo", ms: 60 * 60_000)
      .contains("$0.04"), hour)
    precondition(DictationUsage.speech(groq, model: "whisper-large-v3", ms: 0).contains(L("/分钟", "/min")))
    let unknown = DictationUsage.speech(ServiceChoice.engine("openai")!, model: "whisper-1", ms: 60_000)
    precondition(!unknown.contains("·") && !unknown.contains(L("免费", "Free")), unknown)
    precondition(DictationUsage.polish(calls: 120).contains("120"))
    // Chinese puts a space before a Latin name and none before a Chinese one.
    precondition(DestinationLine.text("OpenAI (api.openai.com)")
      == L("文字会发送到 OpenAI (api.openai.com)。", "Text is sent to OpenAI (api.openai.com)."))
    precondition(DestinationLine.audio("豆包语音（x）") == L("音频会发送到豆包语音（x）。", "Audio is sent to 豆包语音（x）."))

    // The download line names model plus runtime, and only what is still missing. The manifest
    // isn't bundled with the test, so the sizes are the pinned ones.
    let ids = QwenModelOption.catalog.map(\.id)
    let large = ids[0], small = ids[1]
    let whisper = ids.first { QwenModelOption.family(for: $0) == .mlxWhisper }!
    let pinned: [String: Int64] = [large: 1_608_000_000, small: 713_000_000, whisper: 1_614_000_000]
    let sizes: LocalModelDownload.Sizes = { pinned[$0] }
    let runtime = LocalMLXFamily.qwen3ASR.runtimeDownloadBytes
    func states(_ ready: Set<String>, _ partial: [String: LocalModelState] = [:]) -> (String) -> LocalModelState {
      { id in partial[id] ?? (ready.contains(id) ? .ready : .missing) }
    }
    func bytes(_ id: String, _ state: @escaping (String) -> LocalModelState) -> Int64? {
      LocalModelDownload.bytes(for: id, state: state, modelSize: sizes)
    }
    precondition(bytes(large, states([])) == pinned[large]! + runtime)
    precondition(LocalModelDownload.text(pinned[large]! + runtime) == L("约 1.7 GB", "~1.7 GB"))
    let consent = LocalModelDownload.consent(for: large, state: states([]), modelSize: sizes)!
    precondition(consent.contains(L("约 1.7 GB", "~1.7 GB")) && consent.contains(L("运行组件", "runtime")), consent)
    // Another ready model of the family already brought the runtime.
    precondition(bytes(large, states([small])) == pinned[large]!)
    precondition(!LocalModelDownload.consent(for: large, state: states([small]), modelSize: sizes)!.contains(L("运行组件", "runtime")))
    // A Whisper model shares nothing with Qwen.
    precondition(bytes(whisper, states([large])) == pinned[whisper]! + LocalMLXFamily.mlxWhisper.runtimeDownloadBytes)
    precondition(bytes(large, states([], [large: .downloaded])) == runtime)
    precondition(bytes(large, states([large])) == nil && bytes(large, { _ in .missing }) != nil)
    // Without the manifest no byte count is guessed; the line falls back to the rough model size.
    precondition(LocalModelDownload.bytes(for: large, state: states([]), modelSize: { _ in nil }) == nil)
    precondition(LocalModelDownload.consent(for: large, state: states([]), modelSize: { _ in nil })
      == QwenModelOption.option(for: large)!.estimatedSize)
    precondition(LocalModelDownload.consent(for: large, state: states([large]), modelSize: { _ in nil }) == nil)
    precondition(LocalModelDownload.text(90_000_000) == L("约 90 MB", "~90 MB"))
    // The models keep their real names, whose size tells how strong each is, and the main page
    // names the one in use with its size.
    precondition(QwenModelOption.catalog.map(\.title)
      == ["Qwen3-ASR 1.7B (4-bit)", "Qwen3-ASR 0.6B (4-bit)", "Qwen3-ASR 1.7B (8-bit)", "Whisper Large v3 Turbo"])
    precondition(large == ServiceChoice.recommendedModelID)
    let missing = LocalModelDownload.summary(for: large, state: states([]), modelSize: sizes)
    precondition(missing == "Qwen3-ASR 1.7B (4-bit) · " + consent, missing)
    let here = LocalModelDownload.summary(for: large, state: states([large]), modelSize: sizes)
    precondition(here == "Qwen3-ASR 1.7B (4-bit) · " + QwenLocalModelManager.formatBytes(pinned[large]!), here)
    precondition(LocalModelDownload.summary(for: small, state: states([], [small: .incomplete]), modelSize: sizes)
      == "Qwen3-ASR 0.6B (4-bit) · " + L("文件不完整", "Some files are missing"))
    precondition(LocalModelDownload.summary(for: large, state: states([large]), modelSize: { _ in nil })
      == "Qwen3-ASR 1.7B (4-bit) · " + QwenModelOption.option(for: large)!.estimatedSize)
  }
}
