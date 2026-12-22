import AppKit
import SwiftUI

/// The raw values are saved while the guide is unfinished, so they never change: a guide left
/// at 2 by an older version, which ended with a typing test, resumes on 语音输入.
enum GuideStep: Int, CaseIterable {
  case enable, scheme, voice, engine

  var title: String {
    switch self {
    case .enable: L("启用", "Turn On")
    case .scheme: L("选择词库", "Choose a Dictionary")
    case .voice: L("语音输入", "Voice Input")
    case .engine: L("选择识别方式", "Choose How It Listens")
    }
  }
}

/// The steps in order; the last one only follows once voice input is on. The guide never waits for a download or a system prompt.
struct GuideRoute: Equatable {
  private(set) var step: GuideStep

  init(start: Int) {
    step = GuideStep(rawValue: start) ?? .enable
  }

  mutating func advance() { step = GuideStep(rawValue: step.rawValue + 1) ?? step }
  mutating func back() { step = GuideStep(rawValue: step.rawValue - 1) ?? step }

  /// The voice steps have their own ways out.
  var offersExit: Bool { step == .enable || step == .scheme }

  func recordExit(in settings: inout AppSettings, completed: Bool) {
    guard !settings.hasCompletedOnboarding else { return }
    settings.hasCompletedOnboarding = completed
    settings.onboardingStep = completed ? nil : step.rawValue
  }
}

/// What the first step says about enabling 小飞鼠. Every state but `.notStarted` lets the
/// user continue: a declined or failed system prompt never blocks the guide. `.notListed` means
/// macOS has 小飞鼠 on from an earlier copy, so it isn't in the input menu until the user removes it.
enum GuideEnableState: Equatable {
  case notStarted, working, opening, awaiting, noPrompt, later, notListed, ready

  /// `opening`: on macOS 27 the request launches System Settings, whose prompt only comes once it
  /// is up, so until then the guide says it is opening.
  static func current(_ phase: InputMethodSetup.Phase, enabled: Bool, settingsUp: Bool = true) -> GuideEnableState {
    switch phase {
    case .preparing, .registering, .reopening: return .working
    case .leftover: return .notListed
    case _ where enabled, .ready: return .ready
    case .idle: return .notStarted
    case .awaiting: return settingsUp ? .awaiting : .opening
    case .delayed: return .noPrompt
    case .deferred, .pending, .notRegistered, .rejected, .failed: return .later
    }
  }
}

/// The guide's one typing choice: Shift switches between Chinese and English (both keys type
/// the letters and switch) or does nothing.
enum GuideShift {
  static func isOn(_ settings: RimeSettingsSnapshot) -> Bool {
    settings.shiftLAction != .noop || settings.shiftRAction != .noop
  }

  static func applying(_ on: Bool, to settings: RimeSettingsSnapshot) -> RimeSettingsSnapshot {
    var result = settings
    result.shiftLAction = on ? .commitCode : .noop
    result.shiftRAction = on ? .commitCode : .noop
    return result
  }
}

/// Keep setup edits separate from the settings window until the user confirms.
/// `target` is the scheme being set up, which may still be downloading.
struct TypingGuideDraft {
  private let initial: RimeSettingsSnapshot
  var settings: RimeSettingsSnapshot

  init(_ snapshot: RimeSettingsSnapshot = .init(), target: PinyinScheme? = nil) {
    if let target, snapshot.target != .scheme(target) {
      initial = RimeConfigManager.shared.snapshot(for: .scheme(target))
    } else { initial = snapshot }
    settings = initial
  }

  var hasChanges: Bool { settings != initial }

  /// The choices made here on top of `current`. Anything else, even a setting
  /// another Mac changed meanwhile, stays as it is.
  func applying(to current: RimeSettingsSnapshot) -> RimeSettingsSnapshot {
    var result = current
    func keep<Value: Equatable>(_ field: WritableKeyPath<RimeSettingsSnapshot, Value>) {
      if settings[keyPath: field] != initial[keyPath: field] { result[keyPath: field] = settings[keyPath: field] }
    }
    keep(\.shiftLAction)
    keep(\.shiftRAction)
    keep(\.asciiPunctuation)
    keep(\.fullShape)
    keep(\.fuzzyPinyin)
    keep(\.enableCorrection)
    keep(\.emojiEnabled)
    return result
  }
}

struct OnboardingView: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @ObservedObject private var inputSetup = InputMethodSetup.shared
  @ObservedObject private var lifecycle = AppLifecycle.shared
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @State private var route: GuideRoute
  private let onStart: @MainActor () -> Void
  @State private var enabled = false
  /// Whether System Settings is running, for the line shown while macOS 27 asks.
  @State private var settingsUp = OnboardingView.settingsRunning()
  @State private var shiftOn = true
  /// Set once the user flips Shift here, so a later 词库 choice gets the same setting.
  @State private var shiftChoice: Bool?
  @State private var savingShift = false
  @State private var error: String?

  init(coordinator: DictationCoordinator, nav: NavigationModel, onStart: @escaping @MainActor () -> Void) {
    self.onStart = onStart
    self.coordinator = coordinator
    self.nav = nav
    _route = State(initialValue: GuideRoute(start: nav.onboardingStep))
  }

  static let size = CGSize(width: 640, height: 520)

  private var settings: AppSettings { coordinator.settings }
  private var step: GuideStep { route.step }
  #if MOMONGA_TESTS
  /// Renders show the first step in states only a real system prompt reaches.
  nonisolated(unsafe) static var testEnableState: GuideEnableState?
  #endif

  private var enableState: GuideEnableState {
    #if MOMONGA_TESTS
    if let state = Self.testEnableState { return state }
    #endif
    return .current(inputSetup.phase, enabled: enabled, settingsUp: !Self.asksInSettings || settingsUp)
  }

  /// macOS 27 asks in System Settings; earlier versions show the prompt by themselves.
  private static var asksInSettings: Bool {
    KeyboardApproval.usesSettings(on: ProcessInfo.processInfo.operatingSystemVersion)
  }

  private static func settingsRunning() -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").isEmpty
  }

  var body: some View {
    VStack(spacing: 0) {
      topBar
      ScrollView {
        page
          .padding(.horizontal, 48)
          .padding(.vertical, 8)
          .frame(maxWidth: .infinity)
          .modifier(GuideEntrance())
      }
      .scrollBounceBehavior(.basedOnSize)
      .id(step)
      footer
    }
    .frame(width: Self.size.width, height: Self.size.height)
    .background {
      RadialGradient(colors: [.accentColor.opacity(step == .enable ? 0.13 : 0.06), .clear],
                     center: .init(x: 0.5, y: 0.22), startRadius: 0, endRadius: 320)
        .background(Color.canvas)
    }
    .buttonBorderShape(.capsule)
    .environment(\.locale, l10n.locale)
    .interactiveDismissDisabled(true)
    .background(QuitsWithOpenSheet())
    .onAppear {
      if step != .enable { inputSetup.resumeGuide() }
      // The download runs while the user reads the guide. Continue never waits for it.
      updater.startDefaultScheme()
      refresh()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
      settingsUp = Self.settingsRunning()
    }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
      settingsUp = Self.settingsRunning()
    }
    .onChange(of: nav.onboardingStep) { _, index in route = GuideRoute(start: index) }
    .onChange(of: inputSetup.phase) { _, _ in refresh() }
    .onChange(of: updater.isBusy) { _, busy in if !busy { updater.refreshLocalInfo() } }
    .onChange(of: step) { _, next in
      error = nil
      if next == .scheme { loadShift() }
    }
  }

  // MARK: - Steps

  @ViewBuilder private var page: some View {
    switch step {
    case .enable: enableStep
    case .scheme: schemeStep
    case .voice:
      GuideVoicePage(coordinator: coordinator) {
        nav.open(.page(.dictation))
        closeGuide(completed: true)
      }
    case .engine: GuideEnginePage(coordinator: coordinator)
    }
  }

  private var enableStep: some View {
    VStack(spacing: 16) {
      let removing = enableState == .notListed
      heading(removing ? L("先移除旧的小飞鼠", "Remove the Old Momonga First") : L("欢迎使用小飞鼠", "Welcome to Momonga"))
      Text(removing
           ? L("这台 Mac 还留着上次安装的记录。打开系统设置，在列表里选中小飞鼠，点左下角的“−”，之后会自动继续。",
               "This Mac still has a record of an earlier copy. Open System Settings, select Momonga in the list and click − at the bottom left. Setup then continues by itself.")
           : L("启用后，小飞鼠会出现在屏幕右上角的输入法菜单里。",
               "Once it’s on, Momonga appears in the input menu at the top right of your screen."))
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 440)
      Group {
        if removing { GuideRemoveArt() } else { GuideInputMenuArt() }
      }
      .padding(.vertical, 6)
      enableStatus
        .frame(maxWidth: 440)
        .frame(minHeight: 22)
    }
  }

  @ViewBuilder private var enableStatus: some View {
    switch enableState {
    case .notStarted:
      EmptyView()
    case .working:
      StatusLine(tone: .working, text: L("正在启用…", "Turning on…"))
    case .opening:
      StatusLine(tone: .working, text: L("正在打开系统设置…", "Opening System Settings…"))
    case .awaiting where Self.asksInSettings:
      // True from the moment System Settings is up, before and after its prompt appears.
      StatusLine(tone: .info, text: L("系统设置会弹出提示，点“允许”后回到这里。",
                                      "System Settings will ask. Click Allow, then come back here."))
    case .awaiting:
      StatusLine(tone: .info, text: L("在系统提示中点“允许”或“添加”。", "Choose Allow or Add in the system prompt."))
    case .noPrompt:
      StatusLine(tone: .info, text: L("没看到系统提示？", "Don’t see the system prompt?"),
                 actionTitle: L("重试", "Try Again")) { onStart() }
    case .later:
      // A resumed guide never asked; any other way here means macOS didn't turn it on.
      StatusLine(tone: .attention, text: L("小飞鼠还没启用。", "Momonga isn’t on yet."),
                 actionTitle: inputSetup.phase == .deferred ? L("启用", "Turn On") : L("重试", "Try Again")) { onStart() }
    case .notListed:
      // The page itself says what to do.
      EmptyView()
    case .ready:
      StatusLine(tone: .ok, text: L("小飞鼠已在输入法菜单里。", "Momonga is in the input menu. ") + lifecycle.switchShortcut.description,
                 actionTitle: canStartOver ? L("菜单里没有？", "Not in the menu?") : nil) { inputSetup.startOver() }
    }
  }

  /// Only macOS 27 can have 小飞鼠 on and leave it out of the menu.
  private var canStartOver: Bool {
    KeyboardApproval.usesSettings(on: ProcessInfo.processInfo.operatingSystemVersion)
  }

  private var schemeStep: some View {
    VStack(spacing: 18) {
      heading(GuideStep.scheme.title)
      Card {
        schemeRow(.wanxiang, detail: L("词库更全，更新更勤", "Larger dictionary, updated more often"), recommended: true)
        RowDivider()
        schemeRow(.ice, detail: L("轻量，版本固定", "Lightweight, fixed version"), recommended: false)
      }
      .disabled(updater.isCommitting)
      Card {
        ToggleRow(title: L("Shift 切换中英文", "Shift Switches Chinese and English"), isOn: Binding(
          get: { shiftOn },
          set: { saveShift($0) }
        ))
        .disabled(savingShift || coordinator.applyingConfiguration)
      }
      if let error { ResultLine(ok: false, text: error) }
    }
    .frame(maxWidth: 480)
  }

  private func schemeRow(_ scheme: PinyinScheme, detail: String, recommended: Bool) -> some View {
    let selected = (updater.pendingScheme ?? updater.activeScheme) == scheme
    return HStack(spacing: 12) {
      Button { choose(scheme) } label: {
        HStack(spacing: 12) {
          SelectionMark(selected: selected).frame(width: 16)
          VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
              Text(scheme.title).font(.rowTitle).foregroundStyle(.primary)
              if recommended {
                Text(L("推荐", "Recommended")).font(.rowDetail).foregroundStyle(.secondary)
              }
            }
            Text(detail).font(.rowDetail).foregroundStyle(.secondary)
          }
          Spacer(minLength: 8)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityAddTraits(selected ? [.isSelected] : [])
      if let status = Self.schemeStatus(scheme, progress: updater.progress(of: scheme), pending: updater.pendingScheme == scheme) {
        StatusLine(tone: status.tone, text: status.text,
                   actionTitle: status.retry ? L("重试", "Try Again") : nil,
                   action: status.retry ? { updater.retrySetup() } : nil)
          .fixedSize()
      }
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 52)
  }

  /// Use, download and installation are reported separately and only when they are true. 万象
  /// comes with the app, so it is never shown as downloading: it is being set up or in use.
  static func schemeStatus(_ scheme: PinyinScheme, progress: WanxiangUpdateManager.SchemeProgress,
                           pending: Bool) -> (tone: StatusLine.Tone, text: String, retry: Bool)? {
    if progress.inUse { return (.ok, L("使用中", "In Use"), false) }
    guard pending else { return nil }
    let failed: Bool
    switch (progress.download, progress.install) {
    case (.failed, _), (_, .failed): failed = true
    default: failed = false
    }
    if scheme == .wanxiang {
      return failed ? (.attention, L("没有设置好", "Setup Didn’t Finish"), true) : (.working, L("正在设置", "Setting Up"), false)
    }
    switch progress.download {
    case .running(let fraction): return (.working, downloading(fraction), false)
    case .failed: return (.attention, L("下载失败", "Download Failed"), true)
    case .notStarted, .waiting: return (.working, L("准备下载", "Preparing"), false)
    case .done: break
    }
    switch progress.install {
    case .running: return (.working, L("正在安装", "Installing"), false)
    case .failed: return (.attention, L("安装失败", "Couldn’t Install"), true)
    default: return (.working, L("等待安装", "Waiting to Install"), false)
    }
  }

  static func downloading(_ fraction: Double?) -> String {
    guard let fraction else { return L("正在下载", "Downloading") }
    let percent = Int((min(max(fraction, 0), 1) * 100).rounded(.down))
    return L("正在下载 \(percent)%", "Downloading \(percent)%")
  }

  private func heading(_ title: String) -> some View {
    Text(title)
      .font(.system(size: 24, weight: .bold, design: .rounded))
      .multilineTextAlignment(.center)
      .frame(maxWidth: .infinity)
      .padding(.top, 6)
      .accessibilityAddTraits(.isHeader)
  }

  // MARK: - Chrome

  private var topBar: some View {
    ZStack {
      HStack(spacing: 6) {
        ForEach(GuideStep.allCases, id: \.self) { item in
          Capsule()
            .fill(item == step ? Color.accentColor : item.rawValue < step.rawValue ? Color.accentColor.opacity(0.36) : Color.hairline)
            .frame(width: item == step ? 26 : 8, height: 6)
        }
      }
      .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: step)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(step.title)
      .accessibilityValue("\(step.rawValue + 1) / \(GuideStep.allCases.count)")
      HStack {
        if step != .enable {
          Button { route.back() } label: {
            Label(L("上一步", "Back"), systemImage: "chevron.left")
          }
        }
        Spacer()
        if route.offersExit {
          Button(settings.hasCompletedOnboarding ? L("关闭", "Close") : L("稍后设置", "Set Up Later")) {
            closeGuide(completed: false)
          }
        } else if step == .voice && !settings.dictationEnabled {
          Button(L("不用语音", "Skip")) { closeGuide(completed: true) }
        }
      }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)
    }
    .padding(.horizontal, 24)
    .frame(height: 52)
  }

  private var footer: some View {
    Button(action: proceed) {
      HStack(spacing: 8) {
        Text(actionTitle)
        if step == .engine { Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)) }
      }
      .font(.system(size: 14, weight: .semibold))
      .frame(minWidth: 140, minHeight: 28)
      .padding(.horizontal, 6)
    }
    .buttonStyle(.borderedProminent)
    .controlSize(.large)
    .padding(.top, 8)
    .padding(.bottom, 28)
  }

  private var actionTitle: String {
    switch step {
    case .enable:
      switch enableState {
      case .notStarted: return L("启用小飞鼠", "Turn On Momonga")
      case .notListed: return L("打开系统设置", "Open System Settings")
      default: return L("继续", "Continue")
      }
    case .scheme: return L("继续", "Continue")
    case .voice:
      return settings.dictationEnabled ? L("继续", "Continue") : L("打开语音输入", "Turn On Voice Input")
    case .engine: return coordinator.guideNeedsDownload ? L("下载并完成", "Download and Finish") : L("完成", "Done")
    }
  }

  // MARK: - Actions

  private func proceed() {
    switch step {
    case .enable:
      // Enabling asks macOS once; the result shows here and the user continues when ready.
      switch enableState {
      case .notStarted: onStart()
      case .notListed: inputSetup.removeInSettings()
      case .ready:
        // Already on when the guide opened: make it the current input source all the same.
        if inputSetup.phase == .idle { onStart() }
        route.advance()
      default: route.advance()
      }
    case .scheme: route.advance()
    case .voice:
      guard !settings.dictationEnabled else { return route.advance() }
      coordinator.updateSettings { $0.dictationEnabled = true }
      // The user just asked to speak, so macOS's question makes sense now.
      if coordinator.micAuthStatus == .notDetermined { Task { await coordinator.requestMicrophonePermission() } }
    case .engine:
      if coordinator.guideNeedsDownload { coordinator.downloadGuideEngine() }
      closeGuide(completed: true)
    }
  }

  private func choose(_ scheme: PinyinScheme) {
    error = nil
    if scheme == updater.activeScheme && updater.installed(scheme) {
      if let pending = updater.pendingScheme, pending != scheme { updater.cancelSetup(pending) }
    } else if updater.pendingScheme != scheme {
      if updater.useScheme(scheme, includeGrammar: false) == nil, let feedback = updater.lastSchemeFeedback, !feedback.ok {
        error = feedback.text
      }
    }
    if let shiftChoice { saveShift(shiftChoice) } else { loadShift() }
  }

  /// The draft for the 词库 being set up, which may still be downloading.
  private var typingDraft: TypingGuideDraft {
    TypingGuideDraft(coordinator.rimeDraft, target: updater.pendingScheme)
  }

  private func loadShift() {
    shiftOn = shiftChoice ?? GuideShift.isOn(typingDraft.settings)
  }

  private func saveShift(_ on: Bool) {
    shiftChoice = on
    shiftOn = on
    var draft = typingDraft
    draft.settings = GuideShift.applying(on, to: draft.settings)
    guard draft.hasChanges else { return }
    savingShift = true
    error = nil
    Task {
      let saved = await coordinator.saveTyping(draft)
      savingShift = false
      guard !saved, nav.showOnboarding else { return }
      shiftChoice = nil
      loadShift()
      error = L("未能保存，请再试一次。", "Couldn’t save. Try again.")
    }
  }

  private func refresh() {
    inputSetup.refresh()
    enabled = RimeConfigManager.shared.imkInstallState() == .ready
    settingsUp = Self.settingsRunning()
    updater.refreshLocalInfo()
    coordinator.refreshSystemStatus()
    if step == .scheme { loadShift() }
  }

  private func closeGuide(completed: Bool) {
    if !settings.hasCompletedOnboarding {
      coordinator.updateSettings { route.recordExit(in: &$0, completed: completed) }
    }
    nav.showOnboarding = false
  }
}

private struct GuideEntrance: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var shown = false

  func body(content: Content) -> some View {
    content
      .opacity(shown || reduceMotion ? 1 : 0)
      .offset(y: shown || reduceMotion ? 0 : 13)
      .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: shown)
      .onAppear { shown = true }
  }
}

/// macOS doesn't quit an app with an open sheet unless the sheet's window allows it. The guide
/// keeps its place, so quitting from it is safe.
struct QuitsWithOpenSheet: NSViewRepresentable {
  final class Anchor: NSView {
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      window?.preventsApplicationTerminationWhenModal = false
    }
  }
  func makeNSView(context: Context) -> Anchor { Anchor() }
  func updateNSView(_ view: Anchor, context: Context) {}
}
