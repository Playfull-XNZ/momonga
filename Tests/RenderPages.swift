import AppKit
import AVFoundation
import Carbon
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Offscreen screenshots for reviewing the UI without running the app. `bash Tests/render-pages.sh`
/// compiles this with the app sources and runs it in a temporary HOME. It renders every settings
/// page, every step of the first-run guide, the dictation history, the dictation HUD and the
/// shortcut card's states, in Chinese and English, light and dark, at 2x, and writes an index.html
/// that shows them all.
///
/// Windows are borderless and never ordered in. Secrets come from an empty stand-in for the
/// Keychain, and system states that differ between Macs are pinned in `Fixture.pinSystemState`.
@main
enum RenderPages {
  @MainActor static func main() {
    setbuf(stdout, nil)
    let args = CommandLine.arguments
    let output = URL(fileURLWithPath: args.count > 1 ? args[1] : "dist/renders", isDirectory: true)
    // An optional second argument renders only the files whose name contains it, or any of its
    // comma-separated parts.
    let filter = args.count > 2 ? args[2] : nil
    guard Fixture.home.standardizedFileURL.path != Fixture.realHome.standardizedFileURL.path else {
      FileHandle.standardError.write(Data("Run this through Tests/render-pages.sh, which sets a temporary HOME.\n".utf8))
      exit(2)
    }
    NSApplication.shared.setActivationPolicy(.prohibited)
    // A bare executable has a generic icon; pages that show the app's icon expect the real one.
    if let url = Bundle.main.url(forResource: "Momonga", withExtension: "icns") {
      NSApplication.shared.applicationIconImage = NSImage(contentsOf: url)
    }
    Task { @MainActor in
      do {
        try await Renderer(output: output, filter: filter).run()
        exit(0)
      } catch {
        FileHandle.standardError.write(Data("Render failed: \(error)\n".utf8))
        exit(1)
      }
    }
    NSApplication.shared.run()
  }
}

// MARK: - Variants

enum Language: String, CaseIterable {
  case zh, en
  var preference: AppLanguage { self == .zh ? .zhHans : .en }
}

enum Scheme: String, CaseIterable {
  case light, dark
  var appearance: NSAppearance { NSAppearance(named: self == .light ? .aqua : .darkAqua)! }
  /// A flat stand-in for the sidebar's translucent material, which only the window server draws.
  var sidebar: NSColor {
    self == .light ? NSColor(srgbRed: 233 / 255, green: 233 / 255, blue: 235 / 255, alpha: 1)
      : NSColor(srgbRed: 50 / 255, green: 50 / 255, blue: 52 / 255, alpha: 1)
  }
}

// MARK: - Fake state

@MainActor
enum Fixture {
  static let home = FileManager.default.homeDirectoryForCurrentUser
  static let realHome: URL = {
    guard let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir else { return URL(fileURLWithPath: "/") }
    return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
  }()
  /// History times are fixed hours of today, so two runs on the same day match.
  static let today = Calendar.current.startOfDay(for: Date())

  /// One realistic state for everything that would otherwise depend on this Mac.
  static func pinSystemState() throws {
    // Everything below writes only inside the temporary HOME.
    guard SettingsStore.shared.appSupportDir.path.hasPrefix(home.path) else { throw CocoaError(.fileWriteNoPermission) }
    KeychainStore.testRead = { _ in .notFound }
    pinLanguages()
    RimeConfigManager.testInstallState = .ready
    try installWanxiang()
    try writeUpdateState()
    // Dictation is on, so the app opens at login. Only the display state is set; the system's
    // login items are never touched.
    AppLifecycle.shared.loginItemChanged(.on)
    // Usage is read from the temporary HOME, so write it before anything shows it.
    UsageStats.shared.recordSpeech(engine: "doubao", ms: 42 * 60_000 + 18_000)
  }

  /// Apple's speech has the Chinese language installed and offers four.
  static func pinLanguages() {
    AppleSpeechModelManager.testLocales = (installed: ["zh_cn"], supported: ["zh_cn", "en_us", "zh_tw", "zh_hk"])
    AppleSpeechModelManager.shared.refresh()
  }

  /// With `off`, Shift and Caps Lock are set not to switch 中/英, as the 输入 page saves it;
  /// otherwise the fixture's own keys apply. The coordinator reads this when it is made.
  static func switchKeys(off: Bool) throws {
    let file = home.appendingPathComponent("Library/Rime/default.custom.yaml")
    guard off else { try? FileManager.default.removeItem(at: file); return }
    let keys = ["Shift_L", "Shift_R", "Caps_Lock"].map { "  ascii_composer/switch_key/\($0): noop\n" }
    try Data(("patch:\n" + keys.joined()).utf8).write(to: file)
  }

  /// With `on`, 雾凇 is installed next to the 万象 in use, so 通用 › 管理组件 lists it; otherwise it
  /// is removed again. Only its files are written: 万象 stays the 词库 in use.
  static func unusedIce(_ on: Bool) throws {
    let rime = home.appendingPathComponent("Library/Rime", isDirectory: true)
    for path in IcePinyin.ownedPaths {
      let url = rime.appendingPathComponent(path)
      if on {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("# rime-ice stand-in\n".utf8).write(to: url)
      } else {
        try? FileManager.default.removeItem(at: url)
      }
    }
    if !on { try? FileManager.default.removeItem(at: rime.appendingPathComponent("momonga_ice", isDirectory: true)) }
    WanxiangUpdateManager.shared.refreshLocalInfo()
  }

  static let boostVariants = ["boost-off", "boost-downloading", "boost-on", "boost-new-model", "boost-damaged",
                              "boost-unsupported", "boost-intel"]

  /// 长句增强 on the 输入 page for a "boost-" variant: off; its model downloading; on with Core ML's
  /// form; on from an update that needs the model, which isn't here; its files damaged; Core ML's
  /// form unable to run on this Mac; an Intel Mac. The files are stand-ins of their sizes, which is
  /// what the app checks, and the status is the plugin's. nil puts back the fixture's state: off.
  static func boost(_ variant: String?) throws {
    let rime = home.appendingPathComponent("Library/Rime", isDirectory: true)
    try? FileManager.default.removeItem(at: rime.appendingPathComponent(LanguageModel.folder, isDirectory: true))
    LanguageModel.testAvailable = variant == "boost-intel" ? false : nil
    let status: String? = switch variant ?? "" {
    case "boost-on": "running neural-engine\n"
    case "boost-damaged": "failed neural-engine damaged\ngpt2_ane_aux.bin has another SHA-256.\n"
    case "boost-unsupported": "failed neural-engine unsupported\nCore ML can't load gpt2_ane.mlmodelc.\n"
    default: nil
    }
    if let status {
      for file in LanguageModel.neuralEngineFiles {
        let url = rime.appendingPathComponent(file.path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(file.size))
        try handle.close()
      }
      try Data(status.utf8).write(to: rime.appendingPathComponent(LanguageModel.statusPath))
    }
    WanxiangUpdateManager.shared.testShowBoost(wanted: variant == "boost-new-model",
                                               downloading: variant == "boost-downloading" ? 0.42 : nil)
  }

  /// The files that make the 万象 scheme count as installed and deployed.
  private static func installWanxiang() throws {
    let rime = home.appendingPathComponent("Library/Rime", isDirectory: true)
    var files = [
      "wanxiang.schema.yaml": "schema:\n  schema_id: wanxiang\n",
      "wanxiang.dict.yaml": "---\nname: wanxiang\nimport_tables:\n  - personal\n...\n",
      "custom_phrase.dict.yaml": "---\nname: custom_phrase\n...\n",
      "personal.dict.yaml": "---\nname: personal\nversion: \"1\"\nsort: by_weight\n...\n",
      ".momonga-wanxiang-version.txt": "v18.4.1\n",
      "build/default.yaml": "schema_list:\n  - schema: wanxiang\n",
      "build/wanxiang.schema.yaml": "schema:\n  schema_id: wanxiang\n",
    ]
    for table in WanxiangInstall.tables { files["dicts/" + table] = "---\nname: \(table)\n...\n" }
    // A first install writes 万象's new-install settings (emoji on, the backtick types 「·」).
    files["wanxiang.custom.yaml"] = try RimeDefaults.seeding(RimeDefaults.wanxiang(schema: files["wanxiang.schema.yaml"]!), into: "")
    for (path, text) in files {
      let url = rime.appendingPathComponent(path)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: url)
    }
  }

  /// This morning's daily check and dictionaries installed two weeks ago, as the 通用 page shows them.
  /// Written before the update manager first loads it.
  private static func writeUpdateState() throws {
    let state: [String: Any] = [
      "lastCheckedAt": today.addingTimeInterval(9 * 3600).timeIntervalSinceReferenceDate,
      "dictAssetUpdatedAt": today.addingTimeInterval(-13 * 86_400).timeIntervalSinceReferenceDate,
      "tableDigests": [String: String](),
    ]
    let url = SettingsStore.shared.appSupportDir.appendingPathComponent("update_state.json")
    try JSONSerialization.data(withJSONObject: state).write(to: url)
  }

  /// Dictation on with a cloud engine, a few personal words and the shortcut defaults.
  static func settings() -> AppSettings {
    var s = AppSettings()
    s.hasCompletedOnboarding = true
    s.dictationEnabled = true
    s.asrProvider = .doubao
    s.personalTerms = ["小飞鼠", "Momonga", "读书会", "SwiftUI", "Kubernetes", "王小波"]
    s.normalizeProviders()
    return s
  }

  /// Words learned from typing, most used first.
  static func learned() -> [LearnedEntry] {
    ["异轨征途", "星河长歌", "火花科技", "林晓棠", "云栖智能", "苏沐晴", "蓝鲸灵", "小鹿快跑", "极光互娱", "张雨萱", "北辰实验室",
     "青柠工作室", "陆星辞", "小满读书会"].enumerated().map {
      LearnedEntry(text: $1, shown: $1, code: "x", commits: 3, weight: -Double($0))
    }
  }

  /// 1,500 made-up names learned from typing, for the page with more than it shows at first.
  static func manyLearned() -> [LearnedEntry] {
    let first = Array("星云海山林青白赤金银晨暮风雪竹"), second = Array("河光川石岚松叶火月影湖岩桥峰谷")
    let third = ["科技", "工作室", "物语", "传媒", "笔记", "实验室", "互娱"]
    var words = [String]()
    for c in third { for a in first { for b in second { words.append("\(a)\(b)\(c)") } } }
    return words.prefix(1500).enumerated().map { LearnedEntry(text: $1, shown: $1, code: "x", commits: 3, weight: -Double($0)) }
  }

  /// Words corrected after a dictation, most recent first. 星河长歌 was learned from typing too.
  static func corrected(_ file: URL, on: Bool) throws {
    guard on else { return _ = unlink(file.path) }
    let words = [("Claude", 0), ("星河长歌", 1), ("周予安", 2)].map {
      CorrectedWord(word: $0.0, count: 1, lastUsed: today.addingTimeInterval(-3600 * Double($0.1)))
    }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(words).write(to: file)
  }

  /// The built-in microphone and a headset, named the way macOS names them in each language.
  static func microphones() -> [AudioInputDevice] {
    [AudioInputDevice(id: "BuiltInMicrophoneDevice", deviceID: 91, name: L("MacBook Pro麦克风", "MacBook Pro Microphone"),
                      isBuiltIn: true, isBluetooth: false, isVirtual: false),
     AudioInputDevice(id: "AirPods-Pro:input", deviceID: 104, name: "AirPods Pro",
                      isBuiltIn: false, isBluetooth: true, isVirtual: false)]
  }

  /// A first launch: nothing set up yet.
  static func firstRunSettings() -> AppSettings {
    var s = AppSettings()
    s.onboardingStep = 0
    s.normalizeProviders()
    return s
  }

  static func coordinator(_ settings: AppSettings, history: [DictationRecord]) -> DictationCoordinator {
    let rime = RimeConfigManager(home: home, request: { preconditionFailure("Renders never deploy") })
    let c = DictationCoordinator(testRimeConfig: rime)
    c.settings = settings
    c.history = history
    c.micAuthStatus = AudioRecorder.authorizationStatus()
    c.testShowInputIcon(.momonga)
    return c
  }

  /// Dictations that couldn't be recognized, at the top of the sample history.
  static func keptHistory() -> [DictationRecord] {
    let engine = settings().activeASRDisplayName
    let notes = (L("备忘录", "Notes"), "com.apple.Notes")
    func unrecognized(_ minute: Int, _ reason: String, seconds: Double) -> DictationRecord {
      DictationRecord(timestamp: Calendar.current.date(byAdding: DateComponents(hour: 11, minute: minute), to: today)!,
                      rawText: "", finalText: "", appName: notes.0, appBundleID: notes.1, delivered: false,
                      failReason: DictationRecord.unrecognized, failDetail: reason, providerName: engine,
                      polishMode: .raw, durationMs: 900, audioDurationMs: Int(seconds * 1000))
    }
    let draft = DictationRecord(timestamp: Calendar.current.date(byAdding: DateComponents(hour: 11, minute: 40), to: today)!,
                                rawText: L("周六读书会改到下午三点", "The book club moves to three on Saturday"),
                                finalText: L("周六读书会改到下午三点", "The book club moves to three on Saturday"),
                                appName: notes.0, appBundleID: notes.1, delivered: false, failReason: "incomplete",
                                failDetail: "stream_interrupted", providerName: engine, polishMode: .raw,
                                durationMs: 900, audioDurationMs: 48_000)
    return [
      unrecognized(55, L("网络连接已中断。", "The network connection was lost."), seconds: 182),
      unrecognized(50, L("识别服务返回错误（HTTP 503）：服务暂时不可用，请稍后再试。如果一直出现，请在“设置 › 听写 › 识别”中换一个识别服务。",
                         "The recognition service returned an error (HTTP 503): the service is temporarily unavailable. Try again later, or choose another engine in Settings › Dictation › Recognition."),
                   seconds: 64),
      unrecognized(45, L("请求超时。", "The request timed out."), seconds: 1500),
      draft,
      unrecognized(30, DictationCoordinator.nothingRecognized, seconds: 9),
    ] + history().prefix(6)
  }

  /// Sample history in the current language: today, yesterday and older, more than one page.
  static func history() -> [DictationRecord] {
    let engine = settings().activeASRDisplayName
    func at(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
      Calendar.current.date(byAdding: DateComponents(day: -day, hour: hour, minute: minute), to: today)!
    }
    func record(_ date: Date, _ text: String, raw: String? = nil, app: (String, String), polish: PolishMode = .raw,
                seconds: Double, delivered: Bool = true, failure: String? = nil) -> DictationRecord {
      DictationRecord(timestamp: date, rawText: raw ?? text, finalText: text, appName: app.0, appBundleID: app.1,
                      delivered: delivered, failReason: failure, providerName: engine, polishMode: polish,
                      durationMs: 900, audioDurationMs: Int(seconds * 1000))
    }
    let messages = (L("信息", "Messages"), "com.apple.MobileSMS")
    let notes = (L("备忘录", "Notes"), "com.apple.Notes")
    let reminders = (L("提醒事项", "Reminders"), "com.apple.reminders")
    let mail = (L("邮件", "Mail"), "com.apple.mail")
    let safari = ("Safari", "com.apple.Safari")
    var records = [
      record(at(0, 11, 32), "自从有了 time travel，大家就不太好意思管将来完成时叫 Future Perfect 了", app: messages, seconds: 6.1),
      record(at(0, 10, 5), "Let's move the design review to Thursday afternoon and invite the whole team.", app: mail, seconds: 4.8),
      record(at(0, 9, 16), "提醒我周五下班前把读书会的书单发给大家。", app: reminders, seconds: 5.4),
      record(at(1, 16, 45), "周六读书会\n\n• 下午两点在图书馆二楼集合。\n• 每人带一本最近读完的书，选一段喜欢的文字读给大家听。\n• 结束后一起去河边散步。",
             raw: "嗯，周六的读书会，咱们下午两点在图书馆二楼集合。然后每个人带一本最近读完的书，选一段自己喜欢的文字读给大家听。对了，结束以后一起去河边散个步。",
             app: notes, polish: .smart, seconds: 16.5),
      record(at(1, 14, 20), "下午三点的会改到四点，地点不变。", app: safari, seconds: 3.2, delivered: false, failure: "no_client"),
      record(at(2, 20, 12), "那我们就按这个方案，先做一个简单版本试试看。", app: messages, seconds: 3.9),
    ]
    let older = [
      "明天早上九点在公司楼下等你。", "这周的周报我已经发到群里了，大家有空看一下。", "帮我订一张周日下午去杭州的高铁票。",
      "Can you send me the slides from yesterday's meeting?", "晚饭我来做，你回来的路上买点水果。",
      "这个问题我们下周一再讨论吧。", "记得把发票拍照传给财务。", "The build is green again, thanks for the quick fix.",
    ]
    for index in 0..<20 {
      let app = [messages, notes, mail, safari][index % 4]
      records.append(record(at(3 + index / 3, 18 - index % 3 * 4, 10 + index % 5 * 9), older[index % older.count],
                            app: app, seconds: 2.5 + Double(index % 6)))
    }
    return records
  }
}

// MARK: - Rendering

@MainActor
final class Renderer {
  private let output: URL
  private let filter: String?
  private var shots: [(area: String, title: String, file: String, note: String?)] = []
  /// The title bar the real window draws over its content.
  private let titlebar: CGFloat = {
    let content = NSRect(x: 0, y: 0, width: 980, height: 680)
    let frame = NSWindow.frameRect(forContentRect: content, styleMask: [.titled, .closable, .miniaturizable, .resizable])
    return frame.height - content.height
  }()

  static let window = NSSize(width: 980, height: 680)
  static let narrowWidth: CGFloat = 780
  static let sidebarWidth = Metrics.sidebarWidth

  init(output: URL, filter: String?) {
    self.output = output
    self.filter = filter
  }

  func run() async throws {
    let start = Date()
    try prepareOutput()
    try Fixture.pinSystemState()
    for language in Language.allCases {
      L10n.shared.apply(preference: language.preference)
      AudioRecorder.testInputDevices = Fixture.microphones()
      // The macOS default, named in the current language, instead of this Mac's shortcut.
      AppLifecycle.shared.refreshSwitchShortcut { SwitchShortcut(keys: [L("⌃空格", "⌃Space")], globe: true) }
      for scheme in Scheme.allCases {
        try await renderPages(language, scheme)
        try await renderGold(language, scheme)
        try await renderNotices(language, scheme)
        try await renderGuide(language, scheme)
        try await renderHistory(language, scheme)
        try await renderHUD(language, scheme)
        try await renderShortcuts(language, scheme)
        try await renderDeveloper(language, scheme)
      }
    }
    try writeIndex()
    print("Rendered \(shots.count) images in \(Int(Date().timeIntervalSince(start))) s to \(output.path)")
  }

  // MARK: Areas

  private func renderPages(_ language: Language, _ scheme: Scheme) async throws {
    AudioRecorder.testAuthorization = .authorized
    defer { SidebarNotice.testPinned = nil }
    for page in StudioPage.allCases {
      // 外观 also with Shift and Caps Lock both set not to switch, so the 中/英 row is off and says
      // why, with the sidebar's longest bottom lines (a download at 100% is the longest in English,
      // the engine this Mac can't run the longest in Chinese), the logo's battle at a frame where
      // the characters reach furthest left, and the gold logo. 通用 also with 雾凇 installed but not
      // in use, so 管理组件 has a row. 听写 also at the smallest window: as first seen, with a local
      // model chosen that isn't downloaded, with Apple's speech missing its language, and scrolled
      // to the end of 高级, with 参考光标前的文字 naming both a cloud engine and a cloud AI 整理, and
      // on a macOS without the 小飞鼠听写 palette, and with it on (its switch on and off) and off.
      // 输入 also with 长句增强 in each of its states (`Fixture.boost`).
      for variant in ["", "full", "narrow"]
                     + (page == .input ? Fixture.boostVariants : [])
                     + (page == .appearance ? ["keys-off", "notice-download", "notice-unsupported", "battle", "gold"] : [])
                     + (page == .general ? ["manage-narrow"] : [])
                     + (page == .dictionary ? ["learned", "learned-one", "learned-search", "learned-narrow", "learned-many"] : [])
                     + (page == .dictation ? ["min", "min-qwen", "min-pack", "min-end", "context", "context-narrow", "palette-unsupported",
                                                  "palette-on", "palette-switch-off", "palette-macos-off"] : []) {
        let file = name("page", page.rawValue, language, scheme, variant)
        guard wanted(file) else { continue }
        let unusedIce = variant == "manage-narrow"
        if unusedIce { try Fixture.unusedIce(true) }
        defer { if unusedIce { try? Fixture.unusedIce(false) } }
        try Fixture.switchKeys(off: variant == "keys-off")
        let boost = variant.hasPrefix("boost-")
        if boost { try Fixture.boost(variant) }
        defer { if boost { try? Fixture.boost(nil) } }
        SidebarNotice.testPinned = Self.notice(variant)
        var settings = Fixture.settings()
        if variant == "min-qwen" { settings.chooseEngine(ServiceChoice.recommendedModelID) }
        // Cloud speech and cloud AI 整理 both named under 参考光标前的文字, switched on.
        if variant.hasPrefix("context") {
          settings.polishMode = .smart
          settings.llmProvider = .deepseek
          settings.llmBaseURL = LLMProviderPreset.deepseek.defaultBaseURL
          settings.allowCursorContext = true
        }
        if variant == "min-pack" {
          settings.chooseEngine("apple")
          AppleSpeechModelManager.testLocales = (installed: [], supported: ["zh_cn", "en_us", "zh_tw", "zh_hk"])
        }
        defer { if variant == "min-pack" { Fixture.pinLanguages() } }
        if variant.hasPrefix("learned") && variant != "learned-one" { settings.allowCloudVocabulary = true }
        // Corrected words stand first in the same list, one of them also learned from typing.
        let correctedFile = SettingsStore.shared.appSupportDir.appendingPathComponent("corrected-words.json")
        try Fixture.corrected(correctedFile, on: variant.hasPrefix("learned") && variant != "learned-one")
        defer { try? Fixture.corrected(correctedFile, on: false) }
        let coordinator = Fixture.coordinator(settings, history: Fixture.history())
        // V2.1-PAL-39: below macOS 27.2 the 小飞鼠听写 row is off, its button disabled, with the note.
        if variant == "palette-unsupported" {
          coordinator.paletteCatalog.supported = { false }
          await coordinator.refreshPalette()
        }
        // V2.1-PAL-43: while macOS has the palette on, the row is the person's switch.
        if variant == "palette-on" || variant == "palette-switch-off" {
          coordinator.paletteCatalog.enabled = { true }
          if variant == "palette-switch-off" { coordinator.settings.useDictationPalette = false }
          await coordinator.refreshPalette()
        }
        if variant == "palette-macos-off" { await coordinator.refreshPalette() }
        // 词典 with learned words: some (also searched, and narrow), one, or more than it shows at first.
        let learned = variant == "learned-one" ? Array(Fixture.learned().prefix(1))
          : variant == "learned-many" ? Fixture.manyLearned() : variant.hasPrefix("learned") ? Fixture.learned() : []
        coordinator.learnedTerms.fetch = { learned }
        coordinator.learnedTerms.listed = { _ in [] }
        await coordinator.learnedTerms.refresh(handMade: settings.personalTerms)
        DictionaryPage.testQuery = variant == "learned-search" ? L("小", "小") : ""
        defer { DictionaryPage.testQuery = "" }
        let nav = NavigationModel()
        nav.selection = page
        if variant == "battle", let battle = MomongaBattle() {
          nav.logoCinema.testShow(MomongaBrandFrame(at: 99, image: battle.image(at: 99, golden: false)))
        }
        if variant == "gold" { nav.logoCinema.testGild() }
        let smallest = variant.hasPrefix("min")
        let width = variant.hasSuffix("narrow") ? Self.narrowWidth : smallest ? Metrics.minWindowSize.width : Self.window.width
        let height = smallest ? Metrics.minWindowSize.height : Self.window.height
        // Sections open and the window grown to the whole page, except where the variant is a state
        // of the window as first seen. At the smallest size the window keeps its size, and so it does
        // for 长句增强's states, scrolled to its row at the end of 高级.
        let open = !["", "battle", "gold", "min", "min-qwen", "min-pack"].contains(variant)
          && !variant.hasPrefix("notice-")
        let root = StudioRootView(coordinator: coordinator, nav: nav)
          .safeAreaPadding(.top, titlebar)
        try await shoot(file, area: "page", title: page.label, scheme: scheme,
                        size: NSSize(width: width, height: height),
                        fit: open && !smallest && !boost ? .grow : .report, expand: open, sidebar: true, root: root,
                        scrollToEnd: variant == "min-end" || boost)
        try Fixture.switchKeys(off: false)
        SidebarNotice.testPinned = nil
      }
    }
  }

  /// The sidebar's bottom line for the "notice-" variants, which stand on any page.
  private static func notice(_ variant: String) -> SidebarNotice? {
    let state: DictationReadiness? = switch variant {
    case "notice-download": .downloading(percent: 100)
    case "notice-unsupported": .unsupported
    default: nil
    }
    return state.flatMap { SidebarNotice.dictation(conflicts: 0, of: 1, microphone: .authorized, readiness: $0) }
  }

  private func renderGuide(_ language: Language, _ scheme: Scheme) async throws {
    // Each step as a first launch reaches it. The first step before it starts, waiting for the
    // system prompt, turned on but not in the input menu yet, and ready. The voice step with
    // everything off, on without the microphone, on with Apple's speech missing its language (so
    // the local model is what's missing), and ready while Apple's speech stands in for the model.
    struct State {
      var step: GuideStep
      var variant = ""
      var install = RimeConfigManager.IMKInstallState.ready
      var enable: GuideEnableState? = nil
      var dictation = false
      var microphone = AVAuthorizationStatus.notDetermined
      var languagePack = true
      var globe = 0
      var engine: String? = nil
    }
    let states = [
      State(step: .enable, install: .installedDisabled),
      State(step: .enable, variant: "working", install: .installedDisabled, enable: .working),
      State(step: .enable, variant: "opening", install: .installedDisabled, enable: .opening),
      State(step: .enable, variant: "waiting", install: .installedDisabled, enable: .awaiting),
      State(step: .enable, variant: "not-listed", enable: .notListed),
      State(step: .enable, variant: "on"),
      State(step: .scheme),
      State(step: .voice, variant: "off"),
      State(step: .voice, variant: "partly", dictation: true),
      State(step: .voice, variant: "no-pack", dictation: true, microphone: .authorized, languagePack: false),
      State(step: .voice, variant: "ready", dictation: true, microphone: .authorized),
      State(step: .voice, variant: "globe", dictation: true, microphone: .authorized, globe: 2),
      State(step: .engine, dictation: true, microphone: .authorized),
      State(step: .engine, variant: "apple", dictation: true, microphone: .authorized, engine: "apple"),
      State(step: .engine, variant: "cloud", dictation: true, microphone: .authorized, engine: "doubao"),
      State(step: .engine, variant: "cloud-openai", dictation: true, microphone: .authorized, engine: "openai"),
    ]
    defer {
      RimeConfigManager.testInstallState = .ready
      OnboardingView.testEnableState = nil
      Fixture.pinLanguages()
    }
    for state in states {
      let file = name("guide", "\(state.step.rawValue)-\(state.step)", language, scheme, state.variant)
      guard wanted(file) else { continue }
      RimeConfigManager.testInstallState = state.install
      OnboardingView.testEnableState = state.enable
      GuideVoicePage.testGlobeUsage = state.globe
      AudioRecorder.testAuthorization = state.microphone
      AppleSpeechModelManager.testLocales = (installed: state.languagePack ? ["zh_cn"] : [],
                                             supported: ["zh_cn", "en_us", "zh_tw", "zh_hk"])
      AppleSpeechModelManager.shared.refresh()
      var settings = Fixture.firstRunSettings()
      settings.dictationEnabled = state.dictation
      if let engine = state.engine { settings.chooseEngine(engine) }
      let coordinator = Fixture.coordinator(settings, history: [])
      let nav = NavigationModel()
      nav.onboardingStep = state.step.rawValue
      nav.showOnboarding = true
      let root = OnboardingView(coordinator: coordinator, nav: nav, onStart: {})
      try await shoot(file, area: "guide", title: state.step.title, scheme: scheme,
                      size: OnboardingView.size, fit: .report, expand: false, sidebar: false, root: root)
    }
  }

  /// The history list on its own, at full length, and its empty state, in the detail column,
  /// opened the way a link to the history opens it.
  private func renderHistory(_ language: Language, _ scheme: Scheme) async throws {
    let width = Self.window.width - Self.sidebarWidth - 1
    AudioRecorder.testAuthorization = .authorized
    for (state, history) in [("list", Fixture.history()), ("empty", []), ("kept", Fixture.keptHistory())] {
      let file = name("history", state, language, scheme)
      guard wanted(file) else { continue }
      let coordinator = Fixture.coordinator(Fixture.settings(), history: history)
      if state == "kept" {
        // Kept recordings: a short and a long reason, one being tried again, a draft that stopped
        // early, and an entry of 2.0.2 without a recording.
        coordinator.testShowKept(Set(history.prefix(4).map(\.id)))
        coordinator.retrying[history[2].id] = .init(progress: 0.35)
      }
      let nav = NavigationModel()
      nav.open(.history)
      let root = DictationPage(coordinator: coordinator, nav: nav)
        .environment(\.locale, L10n.shared.locale)
        .safeAreaPadding(.top, titlebar)
      try await shoot(file, area: "history", title: state, scheme: scheme,
                          size: NSSize(width: width, height: Self.window.height),
                          fit: state == "list" ? .grow : .report, expand: true, sidebar: false, root: root)
    }
    // One entry that wasn't inserted, hovered, and the confirmation after a click copied it.
    let unsent = Fixture.history().first { !$0.delivered } ?? Fixture.history()[0]
    for (state, hovered, copied) in [("row-hover", true, false), ("row-copied", true, true)] {
      let file = name("history", state, language, scheme)
      guard wanted(file) else { continue }
      let root = RecordRow(record: unsent, repolishChoices: [], onCopy: { _ in true }, onDelete: {},
                           onRepolish: { _ in }, onRestoreOriginal: {}, onDismissPolishError: {}, onAddTerm: { _ in true },
                           testHovering: hovered, testCopied: copied)
        .frame(width: width - 48)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.canvas)
        .environment(\.locale, L10n.shared.locale)
      try await shoot(file, area: "history", title: state, scheme: scheme,
                      size: NSSize(width: width, height: 140), fit: .none, expand: false, sidebar: false, root: root)
    }
  }

  /// The shortcut card at the settings column's width: capturing, refusing, modifier keys alone,
  /// several shortcuts, each line it can show, and without the trigger row as the guide would show it.
  private func renderShortcuts(_ language: Language, _ scheme: Scheme) async throws {
    struct State {
      var name: String
      var keys: [HotKeySpec]
      var capture: (held: Set<ModifierKey>, hint: String?)? = nil
      var inUse: Set<HotKeySpec> = []
      var system: [HotKeySpec: String] = [:]
      var fnUsage = 0
      var showsTrigger = true
    }
    func key(_ code: Int, _ modifiers: Int = 0, fn: Bool = false) -> HotKeySpec {
      HotKeySpec(.key(UInt32(code)), carbonModifiers: UInt32(modifiers), fn: fn)
    }
    let space = key(kVK_Space, controlKey)
    let states = [
      State(name: "default", keys: [.defaultSpec]),
      State(name: "recording", keys: [.controlOptionD], capture: ([], nil)),
      State(name: "recording-modifiers", keys: [.controlOptionD], capture: ([.leftCommand, .leftOption], nil)),
      State(name: "recording-refused", keys: [.controlOptionD], capture: ([], key(kVK_Delete).refusalLine)),
      State(name: "recording-letter", keys: [.controlOptionD], capture: ([], key(kVK_ANSI_J).refusalLine)),
      State(name: "recording-too-many", keys: [.controlOptionD], capture: ([.fn, .leftControl, .leftOption, .leftCommand], nil)),
      State(name: "modifier-only", keys: [HotKeySpec(.modifiers([.leftCommand, .leftOption]))]),
      State(name: "right-option", keys: [.rightOptionSpec]),
      State(name: "several", keys: [.controlOptionD, .fnSpec, key(kVK_ANSI_J, fn: true), HotKeySpec(.mouse(3))], fnUsage: 0),
      State(name: "in-use", keys: [.controlOptionD, .fnSpec], inUse: [.controlOptionD], fnUsage: 2),
      State(name: "system", keys: [space], system: [space: L("系统切换输入法", "macOS Input Source Switching")]),
      State(name: "replaces", keys: [key(kVK_Home)]),
      State(name: "shift", keys: [HotKeySpec(.modifiers([.leftShift]))]),
      State(name: "globe", keys: [.fnSpec], fnUsage: 2),
      State(name: "mouse", keys: [HotKeySpec(.mouse(3))]),
      State(name: "guide", keys: [.defaultSpec], showsTrigger: false),
      State(name: "guide-two", keys: [.fnSpec, key(kVK_Home)], showsTrigger: false),
    ]
    AudioRecorder.testAuthorization = .authorized
    defer {
      HotKeyRecorderCard.testCapture = nil
      HotKeyRecorderCard.testSystemName = nil
      HotKeyRecorderCard.testFnUsage = nil
    }
    for state in states {
      let file = name("shortcut", state.name, language, scheme)
      guard wanted(file) else { continue }
      var settings = Fixture.settings()
      settings.hotKeys = state.keys
      let coordinator = Fixture.coordinator(settings, history: [])
      coordinator.testHotKeyConflicts(state.inUse)
      HotKeyRecorderCard.testCapture = state.capture
      HotKeyRecorderCard.testSystemName = { state.system[$0] }
      HotKeyRecorderCard.testFnUsage = state.fnUsage
      let root = HotKeyRecorderCard(coordinator: coordinator, showsTrigger: state.showsTrigger)
        .frame(width: Metrics.column)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.canvas)
        .environment(\.locale, L10n.shared.locale)
      try await shoot(file, area: "shortcut", title: state.name, scheme: scheme,
                      size: NSSize(width: Metrics.column + 48, height: 340), fit: .none, expand: false, sidebar: false, root: root)
    }
  }

  private func renderHUD(_ language: Language, _ scheme: Scheme) async throws {
    for (state, title, notice, window) in hudStates() {
      let file = name("hud", title, language, scheme)
      guard wanted(file) else { continue }
      let vm = HUDViewModel()
      vm.state = state()
      vm.retriesRecognition = Self.keptCard
      vm.notice = notice
      vm.recordingWindow = window?()
      vm.isPresented = true
      let root = ZStack {
        HUDBackdrop()
        DictationHUDView(vm: vm)
      }
      .environment(\.locale, L10n.shared.locale)
      try await shoot(file, area: "hud", title: title, scheme: scheme, size: HUDMetrics.canvas,
                          fit: .none, expand: false, sidebar: false, root: root)
      // The same card cut to the window that takes its clicks (V2.1-HUD-1): it must look the same.
      guard Self.windowed.contains(title), let area = vm.clickWindow(in: HUDMetrics.canvas) else { continue }
      let cut = ZStack {
        HUDBackdrop()
        DictationHUDView(vm: vm)
          .mask(alignment: .topLeading) {
            Rectangle()
              .frame(width: area.width, height: area.height)
              .offset(x: area.minX, y: HUDMetrics.canvas.height - area.maxY)
          }
      }
      .environment(\.locale, L10n.shared.locale)
      try await shoot(name("hud", title + "-window", language, scheme), area: "hud", title: title + " (window)",
                      scheme: scheme, size: HUDMetrics.canvas, fit: .none, expand: false, sidebar: false, root: cut)
    }
  }

  /// The largest and smallest things that take clicks, shot again cut to their window.
  private static let windowed: Set<String> = ["draft-long", "kept", "delivered-short"]

  /// The HUD states a dictation goes through, with the copy the app shows for them: the line
  /// above the pill, and when the recording reaches its limit.
  private static let keptCard = UUID()

  private func hudStates() -> [(() -> HUDVisualState, String, String?, (() -> DateInterval)?)] {
    let partial = L("今天下午三点开会，记得带上周的报告", "Meeting at three this afternoon, bring last week's report")
    // A hands-free recording on a streaming engine with 42 seconds left of its 30 minutes.
    let limit: TimeInterval = 30 * 60
    let began = { Date().addingTimeInterval(-(limit - 42)) }
    return [
      ({ .recording(partialText: partial, isHandsFreeLocked: false, startedAt: Date()) }, "recording", nil, nil),
      ({ .recording(partialText: partial, isHandsFreeLocked: true, startedAt: Date().addingTimeInterval(-75)) }, "handsfree", nil, nil),
      ({ .recording(partialText: partial, isHandsFreeLocked: true, startedAt: began()) }, "countdown", nil,
       { DateInterval(start: began(), duration: limit) }),
      ({ .polishing(label: nil) }, "processing", nil, nil),
      ({ .polishing(label: nil) }, "limit", RecordingLimit.reached(limit), nil),
      ({ .polishing(label: nil) }, "silence", RecordingLimit.silenced, nil),
      ({ .notice }, "limit-after", RecordingLimit.reached(10 * 60), nil),
      // Why 智能整理 failed, after the original text went in: the commonest causes and the longest line.
      ({ .notice }, "not-polished-key", PolishFailure.noKey.line(service: "DeepSeek"), nil),
      ({ .notice }, "not-polished-balance", PolishFailure.noBalance.line(service: "DeepSeek"), nil),
      ({ .notice }, "not-polished-timeout", PolishFailure.timeout.line(service: "DeepSeek"), nil),
      ({ .notice }, "not-polished-offline", PolishFailure.offline.line(service: "DeepSeek"), nil),
      ({ .notice }, "not-polished-longest", PolishFailure.longest, nil),
      ({ .delivered(id: UUID(), text: L("今天下午三点开会，记得带上周的报告。", "Meeting at three this afternoon. Bring last week's report.")) }, "delivered", nil, nil),
      ({ .fallback(id: UUID(),
                   text: L("请在“系统设置”›“隐私与安全性”›“麦克风”中允许小飞鼠访问。",
                           "Allow Momonga to access the microphone in System Settings › Privacy & Security › Microphone."),
                   title: L("需要麦克风权限", "Microphone Access Required"),
                   hint: L("点按打开系统设置", "Click to open System Settings"),
                   isError: true, canRetryInsert: false, alreadyCopied: false) }, "failure", nil, nil),
      ({ .fallback(id: UUID(), text: partial + L("。", "."),
                   title: L("未能填入，可复制下方文字", "Couldn't insert · Copy the text below"),
                   hint: nil, isError: false, canRetryInsert: true, alreadyCopied: false) }, "draft", nil, nil),
      // A recording that couldn't be recognized stays, with 「再试一次」; a failure a setting fixes
      // still names it.
      ({ .fallback(id: Self.keptCard, text: L("网络连接已中断。", "The network connection was lost."),
                   title: L("没能识别，录音已保留", "Couldn't Recognize · Recording Kept"),
                   hint: nil, isError: true, canRetryInsert: false, alreadyCopied: false) }, "kept", nil, nil),
      ({ .fallback(id: Self.keptCard, text: L("请先在“设置 › 听写 › 识别”中填写豆包 API Key。", "Enter your Doubao API Key in Settings › Dictation › Recognition first."),
                   title: L("没能识别，录音已保留", "Couldn't Recognize · Recording Kept"),
                   hint: L("点按打开“听写”", "Click to open Dictation"),
                   isError: true, canRetryInsert: false, alreadyCopied: false) }, "kept-fix", nil, nil),
      ({ .fallback(id: Self.keptCard, text: partial,
                   title: L("识别中断，可复制草稿", "Recognition stopped · Copy draft"),
                   hint: nil, isError: false, canRetryInsert: false, alreadyCopied: false) }, "kept-draft", nil, nil),
      ({ .polishing(label: DictationCoordinator.retryLabel(0.35)) }, "retrying", nil, nil),
      // macOS gave 小飞鼠 no usable field: the card points to the input menu and 重新填入.
      ({ .fallback(id: UUID(), text: partial + L("。", "."),
                   title: L("未能填入，可复制下方文字", "Couldn't insert · Copy the text below"),
                   hint: DictationCoordinator.noClientHint,
                   isError: false, canRetryInsert: true, alreadyCopied: false) }, "draft-no-client", nil, nil),
      // The largest card: five lines, the hint and both buttons. The smallest: a one-word result.
      ({ .fallback(id: UUID(), text: String(repeating: partial + L("，", ", "), count: 6),
                   title: L("未能填入，可复制下方文字", "Couldn't insert · Copy the text below"),
                   hint: DictationCoordinator.noClientHint,
                   isError: false, canRetryInsert: true, alreadyCopied: false) }, "draft-long", nil, nil),
      ({ .delivered(id: UUID(), text: L("好", "OK")) }, "delivered-short", nil, nil),
      // The card's title names the cause where it is certain: the three commonest.
      ({ .fallback(id: UUID(), text: partial + L("。", "."),
                   title: DictationCoordinator.draftTitle(reason: "focus_changed", detail: "app_switched", copied: false),
                   hint: nil, isError: false, canRetryInsert: true, alreadyCopied: false) }, "card-app-switched", nil, nil),
      // With 自动复制 on, the button says the text was copied; the title still names the cause.
      ({ .fallback(id: UUID(), text: partial + L("。", "."),
                   title: DictationCoordinator.draftTitle(reason: "focus_changed", detail: "app_switched", copied: true),
                   hint: nil, isError: false, canRetryInsert: true, alreadyCopied: true) }, "card-app-switched-copied", nil, nil),
      ({ .fallback(id: UUID(), text: partial + L("。", "."),
                   title: DictationCoordinator.draftTitle(reason: "no_client", detail: nil, copied: false),
                   hint: DictationCoordinator.noClientHint,
                   isError: false, canRetryInsert: true, alreadyCopied: false) }, "card-no-client", nil, nil),
      ({ .fallback(id: UUID(), text: partial + L("。", "."),
                   title: DictationCoordinator.draftTitle(reason: "insert_unconfirmed", detail: "focus_lost_inserting", copied: false),
                   hint: nil, isError: false, canRetryInsert: false, alreadyCopied: false) }, "card-unconfirmed", nil, nil),
      // Nothing recognized, as 2.1 shows it ("before") and as proposed ("after"). Proposal only.
      ({ .fallback(id: UUID(), text: L("未识别到文字，请重试。", "No speech recognized. Please try again."),
                   title: L("听写未完成", "Dictation Failed"), hint: nil,
                   isError: true, canRetryInsert: false, alreadyCopied: false) }, "nothing-before-failure", nil, nil),
      ({ .fallback(id: Self.keptCard, text: L("未识别到文字，请重试。", "No speech recognized. Please try again."),
                   title: L("没能识别，录音已保留", "Couldn't Recognize · Recording Kept"),
                   hint: nil, isError: true, canRetryInsert: false, alreadyCopied: false) }, "nothing-before-kept", nil, nil),
      ({ .fallback(id: UUID(), text: L("麦克风还没准备好，请重新开始听写。", "The microphone wasn't ready. Start dictation again."),
                   title: L("听写未完成", "Dictation Failed"), hint: nil,
                   isError: true, canRetryInsert: false, alreadyCopied: false) }, "nothing-before-mic", nil, nil),
      ({ .notice }, "nothing-after-notice", DictationCoordinator.nothingHeard, nil),
      ({ .fallback(id: Self.keptCard, text: DictationCoordinator.nothingRecognized,
                   title: L("没能识别，录音已保留", "Couldn't Recognize · Recording Kept"),
                   hint: nil, isError: true, canRetryInsert: false, alreadyCopied: false) }, "nothing-after-kept", nil, nil),
      ({ .fallback(id: UUID(), text: DictationCoordinator.microphoneNotReady,
                   title: L("听写未完成", "Dictation Failed"), hint: nil,
                   isError: true, canRetryInsert: false, alreadyCopied: false) }, "nothing-after-mic", nil, nil),
    ]
  }

  // MARK: Shooting

  enum Fit {
    /// Keep the size and record how much of the page lies below it.
    case report
    /// Grow the height until the scrolling content fits.
    case grow
    case none
  }

  /// Mounts `root` in a borderless window that is never ordered in, waits for it to settle and
  /// writes a 2x PNG, noting any content left below the visible area.
  private func shoot<Root: View>(_ file: String, area: String, title: String, scheme: Scheme, size: NSSize, fit: Fit,
                                 expand: Bool, sidebar: Bool, root: Root, scrollToEnd: Bool = false) async throws {
    let (window, host) = mount(root, scheme: scheme, size: size, expand: expand)
    defer {
      window.contentView = nil
      window.close()
    }
    await settle(host, for: .milliseconds(450))
    if scrollToEnd {
      self.scrollToEnd(in: host, minX: sidebar ? Self.sidebarWidth : 0)
      await settle(host, for: .milliseconds(250))
    }

    var note: String?
    let minX = sidebar ? Self.sidebarWidth : 0
    switch fit {
    case .none: break
    case .report:
      let hidden = overflow(in: host, minX: minX)
      if hidden > 1 { note = "\(Int(hidden.rounded())) pt more below the fold" }
    case .grow:
      var height = size.height
      for _ in 0..<6 {
        let hidden = overflow(in: host, minX: minX)
        guard hidden > 0.5 else { break }
        height = ceil(height + hidden)
        window.setContentSize(NSSize(width: size.width, height: height))
        host.frame = NSRect(origin: .zero, size: NSSize(width: size.width, height: height))
        await settle(host, for: .milliseconds(250))
      }
      let left = overflow(in: host, minX: minX)
      if left > 1 { note = "still \(Int(left.rounded())) pt clipped after growing" }
    }
    let png = capture(host, background: sidebar ? scheme.sidebar : nil)
    try png.write(to: output.appendingPathComponent(file))
    shots.append((area, title, file, note))
    print(file + (note.map { "  (\($0))" } ?? ""))
  }

  /// A borderless window that is never ordered in, holding `root` the way the settings window does.
  private func mount<Root: View>(_ root: Root, scheme: Scheme, size: NSSize, expand: Bool) -> (NSWindow, NSView) {
    let view = root
      .environment(\._accessibilityReduceMotion, true)
      .environment(\.expandAllSections, expand)
      .defaultAppStorage(TestDefaults.standard)
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = scheme.appearance
    window.colorSpace = .sRGB
    // The window is never ordered in, so it can't become key, and controls would draw as in a
    // background window: grey switches, segments and default buttons. AppKit's own (private)
    // appearance calls make them draw the way the focused settings window does.
    for name in ["acquireKeyAppearance", "acquireMainAppearance"] {
      let selector = NSSelectorFromString(name)
      if window.responds(to: selector) { window.perform(selector) }
    }
    let host = NSHostingView(rootView: view)
    host.sizingOptions = []
    host.frame = NSRect(origin: .zero, size: size)
    window.contentView = host
    return (window, host)
  }

  private func settle(_ host: NSView, for duration: Duration) async {
    host.layoutSubtreeIfNeeded()
    try? await Task.sleep(for: duration)
    host.layoutSubtreeIfNeeded()
    try? await Task.sleep(for: .milliseconds(50))
    host.layoutSubtreeIfNeeded()
  }

  /// Scrolls the page right of `minX` to its end, as a person would to reach the last section.
  private func scrollToEnd(in host: NSView, minX: CGFloat) {
    func visit(_ view: NSView) {
      if let scroll = view as? NSScrollView, let document = scroll.documentView,
         scroll.convert(scroll.bounds, to: host).minX >= minX - 1 {
        let clip = scroll.contentView
        let end = document.isFlipped
          ? document.frame.height - clip.bounds.height + scroll.contentInsets.bottom
          : -scroll.contentInsets.bottom
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: max(clip.bounds.origin.y, end)))
        scroll.reflectScrolledClipView(clip)
      }
      view.subviews.forEach(visit)
    }
    visit(host)
  }

  /// How far the tallest scrolling content in the area right of `minX` extends past its view.
  private func overflow(in host: NSView, minX: CGFloat) -> CGFloat {
    var hidden: CGFloat = 0
    func visit(_ view: NSView) {
      if let scroll = view as? NSScrollView, let document = scroll.documentView,
         scroll.convert(scroll.bounds, to: host).minX >= minX - 1 {
        // The title bar's safe area arrives as a content inset above the document.
        let insets = scroll.contentInsets.top + scroll.contentInsets.bottom
        hidden = max(hidden, document.frame.height + insets - scroll.contentView.bounds.height)
      }
      view.subviews.forEach(visit)
    }
    visit(host)
    return hidden
  }

  /// Draws the view at 2x over `background`, which fills in for the sidebar's material.
  private func capture(_ view: NSView, background: NSColor?) -> Data {
    let size = view.bounds.size
    func bitmap() -> NSBitmapImageRep {
      let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
      rep.size = size
      return rep
    }
    let content = bitmap()
    view.cacheDisplay(in: view.bounds, to: content)
    let image = bitmap()
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
    if let background {
      background.setFill()
      NSRect(origin: .zero, size: size).fill()
    }
    content.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .sourceOver, fraction: 1,
                 respectFlipped: false, hints: nil)
    NSGraphicsContext.restoreGraphicsState()
    return image.representation(using: .png, properties: [:])!
  }

  // MARK: Developer edition

  /// The developer edition: 通用 with its section, the sidebar tag and the version label, the notice
  /// before anything is kept, and the question before clearing the history.
  private func renderDeveloper(_ language: Language, _ scheme: Scheme) async throws {
    let saved = DeveloperArchive.shared
    defer {
      DeveloperArchive.shared = saved
      DeveloperModel.shared.observe()
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("developer-render", isDirectory: true)
    DeveloperArchive.shared = DeveloperArchive(edition: .developer, root: root, defaults: TestDefaults.make().defaults)
    DeveloperArchive.shared.set(.init(dictations: true, typing: true))
    DeveloperArchive.shared.queue.sync {}
    // 1,200 characters: 188 of 200 words were the first candidate, 6 were changed right away.
    let typing = DeveloperArchive.shared.typing
    try FileManager.default.createDirectory(at: typing, withIntermediateDirectories: true)
    let lines = (0..<200).map { n in
      #"{"k":"commit","input":"jintianxiawukaihui","text":"今天下午开会","how":"space","ms":1800,"slowest":9,"picks":[{"input":"jintianxiawukaihui","text":"今天下午开会","rank":\#(n < 12 ? 1 : 0),"seen":["今天下午开会"]}]}"#
    } + Array(repeating: #"{"k":"edit","deleted":"会","input":"jintianxiawukaihui","source":"typing"}"#, count: 6)
    try Data(lines.joined(separator: "\n").utf8)
      .write(to: typing.appendingPathComponent(DeveloperArchive.day.string(from: Date()) + ".jsonl"))
    DeveloperModel.shared.observe()
    AudioRecorder.testAuthorization = .authorized

    for variant in ["", "narrow"] {
      let file = name("developer", "general", language, scheme, variant)
      guard wanted(file) else { continue }
      let coordinator = Fixture.coordinator(Fixture.settings(), history: Fixture.history())
      let nav = NavigationModel()
      nav.selection = .general
      let width = variant == "narrow" ? Self.narrowWidth : Self.window.width
      try await shoot(file, area: "developer", title: L("通用", "General"), scheme: scheme,
                      size: NSSize(width: width, height: Self.window.height), fit: .grow, expand: true, sidebar: true,
                      root: StudioRootView(coordinator: coordinator, nav: nav).safeAreaPadding(.top, titlebar))
    }
    let notice = name("developer", "notice", language, scheme)
    if wanted(notice) {
      try await shoot(notice, area: "developer", title: L("说明", "Notice"), scheme: scheme,
                      size: NSSize(width: 440, height: 400), fit: .report, expand: false, sidebar: false,
                      root: DeveloperNoticeView { _ in }.background(Color(nsColor: .windowBackgroundColor)))
    }
    let confirm = name("developer", "history-confirm", language, scheme)
    if wanted(confirm) {
      // The history's question, as macOS draws it.
      let alert = NSAlert()
      alert.icon = NSImage(named: "Momonga")
      alert.messageText = L("清空全部听写记录？", "Clear All Dictation History?")
      alert.informativeText = DictationHistory.clearMessage(correctedWords: true)
      alert.addButton(withTitle: L("清空", "Clear")).hasDestructiveAction = true
      alert.addButton(withTitle: L("取消", "Cancel"))
      alert.window.appearance = scheme.appearance
      alert.layout()
      let view = alert.window.contentView!
      let png = capture(view, background: scheme == .dark ? NSColor(white: 0.19, alpha: 1) : NSColor(white: 0.95, alpha: 1))
      try png.write(to: output.appendingPathComponent(confirm))
      shots.append(("developer", L("清空记录", "Clear history"), confirm, nil))
      print(confirm)
    }
  }

  // MARK: Gold logo

  /// The sidebar's top left as everyone has it and once the golden Momonga is beaten, and the
  /// gold's highlight sweeping across, frame by frame, as a GIF and a contact sheet.
  private func renderGold(_ language: Language, _ scheme: Scheme) async throws {
    let topLeft = name("gold", "topleft", language, scheme)
    if wanted(topLeft) {
      var crops: [CGImage] = []
      for gold in [false, true] {
        let nav = NavigationModel()
        nav.selection = .appearance
        if gold { nav.logoCinema.testGild() }
        let root = StudioRootView(coordinator: Fixture.coordinator(Fixture.settings(), history: Fixture.history()), nav: nav)
          .safeAreaPadding(.top, titlebar)
        let (window, host) = mount(root, scheme: scheme, size: Self.window, expand: false)
        await settle(host, for: .milliseconds(450))
        let page = Self.image(capture(host, background: scheme.sidebar))
        window.contentView = nil
        window.close()
        crops.append(page.cropping(to: CGRect(x: 0, y: 0, width: 2 * Self.sidebarWidth, height: 2 * 116))!)
      }
      try write(Self.sideBySide(crops), topLeft, title: "Top left, plain and gold")
    }

    // One sweep at 30 fps from the app's own timing, held on the gold before and after.
    let gif = "gold-shine-\(scheme.rawValue).gif"
    guard language == .zh, wanted(gif) else { return }
    let fps = 30.0
    let steps = Int((MomongaCinemaController.shineDuration * fps).rounded())
    func still(_ shine: CGFloat?) -> CGImage {
      let view = MomongaBrandHeader(frame: MomongaBrandFrame(), gold: true, shine: shine) {}
        .frame(width: 128, height: 50, alignment: .topLeading)
        .clipped()
        .padding(.vertical, 6)
        .background(Color(nsColor: scheme.sidebar))
        .environment(\.colorScheme, scheme == .dark ? .dark : .light)
      let renderer = ImageRenderer(content: view)
      renderer.scale = 2
      return renderer.cgImage!
    }
    let sweep = (0...steps).map { still(MomongaCinemaController.shineProgress(elapsed: Double($0) / fps)) }
    let rest = still(nil)
    // GIF delays are whole hundredths, so step through them at 30 fps on average: 3, 3, 4, ...
    func hundredths(_ frame: Int) -> Double { (Double(frame) / fps * 100).rounded() / 100 }
    let frames = [(rest, 0.6)] + sweep.indices.map { (sweep[$0], hundredths($0 + 1) - hundredths($0)) } + [(rest, 0.9)]
    try Self.writeGIF(frames.map { (Self.upscale($0.0, by: 3), $0.1) }, to: output.appendingPathComponent(gif))
    shots.append(("gold", "Shine", gif, "\(sweep.count) frames at 30 fps, held 0.6 s before and 0.9 s after"))
    print(gif)

    // Eight frames from across the sweep, with their time from its start.
    let tiles = (1...8).map { index -> (image: CGImage, ms: Int) in
      let step = index * steps / 9
      return (Self.upscale(sweep[step], by: 2), Int((Double(step) / fps * 1000).rounded()))
    }
    let sheet = VStack(alignment: .leading, spacing: 16) {
      ForEach(0..<2, id: \.self) { row in
        HStack(spacing: 16) {
          ForEach(0..<4, id: \.self) { column in
            VStack(alignment: .leading, spacing: 6) {
              Image(decorative: tiles[row * 4 + column].image, scale: 1).interpolation(.none)
              Text("\(tiles[row * 4 + column].ms) ms").font(.system(size: 20, design: .monospaced))
            }
          }
        }
      }
    }
    .padding(16)
    .background(Color(nsColor: scheme.sidebar))
    .environment(\.colorScheme, scheme == .dark ? .dark : .light)
    let renderer = ImageRenderer(content: sheet)
    renderer.scale = 1
    try write(renderer.cgImage!, "gold-shine-\(scheme.rawValue)-sheet.png", title: "Shine, eight frames")
  }

  // MARK: Sidebar notices

  /// Every line the sidebar's bottom can show, cropped from the window as first seen with the
  /// sidebar's right edge, and the width each needs to stay on one line.
  private func renderNotices(_ language: Language, _ scheme: Scheme) async throws {
    let file = name("notices", "all", language, scheme)
    guard wanted(file) else { return }
    defer { SidebarNotice.testPinned = nil }
    let band = CGSize(width: Self.sidebarWidth + 14, height: 60)
    var tiles: [(image: CGImage, state: String, width: CGFloat)] = []
    for (state, notice) in SidebarNotice.testEveryLine() {
      SidebarNotice.testPinned = notice
      let nav = NavigationModel()
      nav.selection = .appearance
      let root = StudioRootView(coordinator: Fixture.coordinator(Fixture.settings(), history: Fixture.history()), nav: nav)
        .safeAreaPadding(.top, titlebar)
      let (window, host) = mount(root, scheme: scheme, size: Self.window, expand: false)
      await settle(host, for: .milliseconds(300))
      let page = Self.image(capture(host, background: scheme.sidebar))
      window.contentView = nil
      window.close()
      let crop = CGRect(x: 0, y: CGFloat(page.height) - 2 * band.height, width: 2 * band.width, height: 2 * band.height)
      tiles.append((page.cropping(to: crop)!, state, Self.neededWidth(notice)))
      if tiles.last!.width > Self.sidebarWidth { print("  \(state) needs \(tiles.last!.width) pt: “\(notice.text)” wraps") }
    }
    let sheet = VStack(alignment: .leading, spacing: 10) {
      Text("Sidebar \(Int(Self.sidebarWidth)) pt · \(language.rawValue) · \(scheme.rawValue)")
        .font(.system(size: 13, weight: .semibold))
        .padding(.bottom, 4)
      ForEach(tiles.indices, id: \.self) { index in
        let tile = tiles[index]
        HStack(spacing: 16) {
          Image(decorative: tile.image, scale: 2)
            .overlay(Rectangle().stroke(Color.gray.opacity(0.45), lineWidth: 0.5))
          VStack(alignment: .leading, spacing: 2) {
            Text(tile.state).font(.system(size: 12, weight: .medium, design: .monospaced))
            Text(String(format: "needs %.1f of %.0f pt", tile.width, Self.sidebarWidth))
              .font(.system(size: 11).monospacedDigit())
              .foregroundStyle(tile.width > Self.sidebarWidth ? Color.red : Color.secondary)
          }
        }
      }
    }
    .padding(20)
    .background(scheme == .dark ? Color(white: 0.13) : Color.white)
    .environment(\.colorScheme, scheme == .dark ? .dark : .light)
    let renderer = ImageRenderer(content: sheet)
    renderer.scale = 2
    try write(renderer.cgImage!, file, area: "notices", title: "Every bottom line")
  }

  /// The sidebar width a bottom line needs to stay on one line, measured as the checks measure it.
  private static func neededWidth(_ notice: SidebarNotice) -> CGFloat {
    NSHostingView(rootView: SidebarNoticeRow(notice: notice) {}.environment(\.locale, L10n.shared.locale).fixedSize())
      .fittingSize.width
  }

  private func write(_ image: CGImage, _ file: String, area: String = "gold", title: String) throws {
    try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
      .write(to: output.appendingPathComponent(file))
    shots.append((area, title, file, nil))
    print(file)
  }

  private static func image(_ png: Data) -> CGImage {
    CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(png as CFData, nil)!, 0, nil)!
  }

  /// A context for redrawing `image` as it is, in its own colours.
  private static func canvas(like image: CGImage, width: Int, height: Int) -> CGContext {
    let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
    return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      ?? CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                   space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  }

  /// Images left to right, top aligned, with a grey bar between them.
  private static func sideBySide(_ images: [CGImage], gap: Int = 16) -> CGImage {
    let width = images.map(\.width).reduce(0, +) + gap * (images.count - 1)
    let height = images.map(\.height).max()!
    let context = canvas(like: images[0], width: width, height: height)
    context.setFillColor(gray: 0.5, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    var x = 0
    for image in images {
      context.draw(image, in: CGRect(x: x, y: height - image.height, width: image.width, height: image.height))
      x += image.width + gap
    }
    return context.makeImage()!
  }

  /// Each pixel as a square of `factor` pixels.
  private static func upscale(_ image: CGImage, by factor: Int) -> CGImage {
    let context = canvas(like: image, width: image.width * factor, height: image.height * factor)
    context.interpolationQuality = .none
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width * factor, height: image.height * factor))
    return context.makeImage()!
  }

  private static func writeGIF(_ frames: [(CGImage, Double)], to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames.count, nil)
    else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
    for (image, delay) in frames {
      CGImageDestinationAddImage(destination, image, [kCGImagePropertyGIFDictionary: [
        kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay,
      ]] as CFDictionary)
    }
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
  }

  // MARK: Files

  private func name(_ area: String, _ name: String, _ language: Language, _ scheme: Scheme, _ variant: String = "") -> String {
    "\(area)-\(name)-\(language.rawValue)-\(scheme.rawValue)" + (variant.isEmpty ? "" : "-" + variant) + ".png"
  }

  /// The filter may list several parts, separated by commas: a file is rendered if its name contains any.
  private func wanted(_ file: String) -> Bool {
    filter.map { $0.split(separator: ",").contains { file.contains($0) } } ?? true
  }

  /// Removes only what an earlier run wrote, so the folder always matches the latest run.
  private func prepareOutput() throws {
    let fm = FileManager.default
    try fm.createDirectory(at: output, withIntermediateDirectories: true)
    guard filter == nil else { return }
    for item in try fm.contentsOfDirectory(atPath: output.path)
    where item == "index.html" || ((item.hasSuffix(".png") || item.hasSuffix(".gif"))
                                   && ["page-", "guide-", "history-", "hud-", "shortcut-", "gold-", "notices-"].contains { item.hasPrefix($0) }) {
      try fm.removeItem(at: output.appendingPathComponent(item))
    }
  }

  private func writeIndex() throws {
    guard filter == nil else { return }
    func escape(_ text: String) -> String {
      text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
    }
    let areas = [("page", "Settings pages"), ("guide", "First-run guide"), ("history", "Dictation history"), ("hud", "Dictation HUD"),
                 ("shortcut", "Shortcut card"), ("gold", "Gold logo"), ("notices", "Sidebar notices")]
    var html = """
    <!doctype html><html><head><meta charset="utf-8"><title>Momonga renders</title>
    <style>
    body{font:13px -apple-system,sans-serif;margin:24px;background:#f2f2f4;color:#222}
    h2{margin:32px 0 8px}h3{margin:20px 0 6px;font-size:13px;color:#555}
    .row{display:flex;flex-wrap:wrap;gap:12px;align-items:flex-start}
    figure{margin:0;width:calc(25% - 9px);min-width:260px}
    img{width:100%;border:1px solid #ccc;background:repeating-conic-gradient(#ddd 0 25%,#fff 0 50%) 0 0/16px 16px}
    figcaption{font:11px ui-monospace,monospace;color:#444;word-break:break-all;margin-top:2px}
    .note{color:#a60}
    </style></head><body><h1>Momonga renders</h1>
    <p>\(shots.count) images. Click an image for full size. Plain = default window 980×680 as first seen;
    -full = whole page at 980 pt with every collapsed section open; -narrow = whole page at the 780 pt minimum width,
    sections open; -manage-narrow = 通用 as -narrow, with 雾凇 installed but not in use, so 管理组件 lists it;
    -keys-off = 外观 in full with Shift and Caps Lock set not to switch 中/英;
    -notice-download / -notice-unsupported = 外观 as first seen, with the sidebar's longest bottom line in English / Chinese;
    -battle = 外观 as first seen, during the logo's battle; -gold = 外观 as first seen, once the golden Momonga is beaten.
    Gold logo: the sidebar's top left as everyone has it and in gold, and the gold's highlight sweeping across
    at 30 fps (3× nearest-neighbour), with eight of its frames. Sidebar notices: every line the sidebar's bottom
    can show, each cropped from the window with the width it needs to stay on one line.</p>

    """
    for (area, heading) in areas {
      let items = shots.filter { $0.area == area }
      guard !items.isEmpty else { continue }
      html += "<h2>\(heading)</h2>\n"
      // One row per subject and variant, holding its language and appearance variants.
      var groups: [(key: String, items: [(area: String, title: String, file: String, note: String?)])] = []
      for item in items {
        let key = item.file.replacingOccurrences(of: #"-(zh|en)-(light|dark)"#, with: "", options: .regularExpression)
        if let index = groups.firstIndex(where: { $0.key == key }) { groups[index].items.append(item) }
        else { groups.append((key, [item])) }
      }
      // Render order: pages as the sidebar lists them, then zh light, zh dark, en light, en dark.
      for group in groups {
        html += "<h3>\(escape(group.key.replacingOccurrences(of: ".png", with: "")))</h3><div class=\"row\">\n"
        for item in group.items {
          html += "<figure><a href=\"\(item.file)\"><img loading=\"lazy\" src=\"\(item.file)\"></a>"
          html += "<figcaption>\(escape(item.file))"
          if let note = item.note { html += "<br><span class=\"note\">\(escape(note))</span>" }
          html += "</figcaption></figure>\n"
        }
        html += "</div>\n"
      }
    }
    html += "</body></html>\n"
    try Data(html.utf8).write(to: output.appendingPathComponent("index.html"))
  }
}

/// Stands in for whatever app the HUD floats over.
private struct HUDBackdrop: View {
  @Environment(\.colorScheme) private var scheme
  var body: some View {
    LinearGradient(colors: scheme == .dark ? [Color(white: 0.16), Color(white: 0.24)] : [Color(white: 0.93), Color(white: 0.84)],
                   startPoint: .top, endPoint: .bottom)
  }
}
