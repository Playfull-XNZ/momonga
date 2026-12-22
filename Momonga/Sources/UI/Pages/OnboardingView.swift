import AppKit
import SwiftUI

enum GuideStep: Int, CaseIterable {
  case welcome, scheme, practice

  var title: String {
    switch self {
    case .welcome: L("欢迎", "Welcome")
    case .scheme: L("选择词库", "Choose a Dictionary")
    case .practice: L("试一试", "Try It")
    }
  }
}

/// Three steps in order. The guide never waits for a download or a system prompt.
struct GuideRoute: Equatable {
  private(set) var step: GuideStep

  init(start: Int) {
    step = GuideStep(rawValue: start) ?? .welcome
  }

  mutating func advance() { step = GuideStep(rawValue: step.rawValue + 1) ?? step }
  mutating func back() { step = GuideStep(rawValue: step.rawValue - 1) ?? step }

  /// The last step ends with 完成 instead.
  var offersExit: Bool { step != .practice }

  func recordExit(in settings: inout AppSettings, completed: Bool) {
    guard !settings.hasCompletedOnboarding else { return }
    settings.hasCompletedOnboarding = completed
    settings.onboardingStep = completed ? nil : step.rawValue
  }
}

/// What the welcome step says about enabling 小飞鼠. Every state but `.notStarted` lets the
/// user continue: a declined or failed system prompt never blocks the guide.
enum GuideEnableState: Equatable {
  case notStarted, working, awaiting, noPrompt, later, ready

  static func current(_ phase: InputMethodSetup.Phase, enabled: Bool) -> GuideEnableState {
    switch phase {
    case .preparing, .registering, .reopening: return .working
    case _ where enabled: return .ready
    case .idle: return .notStarted
    case .awaiting: return .awaiting
    case .delayed: return .noPrompt
    case .ready: return .ready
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
  @State private var shiftOn = true
  /// Set once the user flips Shift here, so a later 词库 choice gets the same setting.
  @State private var shiftChoice: Bool?
  @State private var savingShift = false
  @State private var error: String?
  @State private var tryItText = ""
  @FocusState private var tryItFocused: Bool

  init(coordinator: DictationCoordinator, nav: NavigationModel, onStart: @escaping @MainActor () -> Void) {
    self.onStart = onStart
    self.coordinator = coordinator
    self.nav = nav
    _route = State(initialValue: GuideRoute(start: nav.onboardingStep))
  }

  static let size = CGSize(width: 640, height: 520)

  private var settings: AppSettings { coordinator.settings }
  private var step: GuideStep { route.step }
  private var enableState: GuideEnableState { .current(inputSetup.phase, enabled: enabled) }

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
      RadialGradient(colors: [.accentColor.opacity(step == .welcome ? 0.13 : 0.06), .clear],
                     center: .init(x: 0.5, y: 0.22), startRadius: 0, endRadius: 320)
        .background(Color.canvas)
    }
    .buttonBorderShape(.capsule)
    .environment(\.locale, l10n.locale)
    .interactiveDismissDisabled(true)
    .onAppear {
      if step != .welcome { inputSetup.resumeGuide() }
      // The download runs while the user reads the guide. Continue never waits for it.
      updater.startDefaultScheme()
      refresh()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    .onChange(of: nav.onboardingStep) { _, index in route = GuideRoute(start: index) }
    .onChange(of: inputSetup.phase) { _, _ in refresh() }
    .onChange(of: updater.isBusy) { _, busy in if !busy { updater.refreshLocalInfo() } }
    .onChange(of: step) { _, next in
      error = nil
      if next == .scheme { loadShift() }
      if next != .practice { tryItFocused = false }
    }
  }

  // MARK: - Steps

  @ViewBuilder private var page: some View {
    switch step {
    case .welcome: welcomeStep
    case .scheme: schemeStep
    case .practice: practiceStep
    }
  }

  private var welcomeStep: some View {
    VStack(spacing: 22) {
      GuideWelcomeArt()
      Text(L("小飞鼠，一个有点洁癖的 Mac 原生输入法", "Momonga, a tidy native input method for Mac"))
        .font(.system(size: 26, weight: .bold, design: .rounded))
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
      enableStatus
        .frame(maxWidth: 440)
    }
  }

  @ViewBuilder private var enableStatus: some View {
    switch enableState {
    case .notStarted:
      EmptyView()
    case .working:
      StatusLine(tone: .working, text: (inputSetup.phase == .reopening ? inputSetup.phase.message : nil) ?? L("正在启用…", "Enabling…"))
    case .awaiting:
      StatusLine(tone: .info, text: L("在系统提示中点“允许”或“添加”。", "Choose Allow or Add in the system prompt."))
    case .noPrompt:
      StatusLine(tone: .info, text: L("在系统提示中点“允许”或“添加”。没看到提示？", "Choose Allow or Add in the system prompt. No prompt?"),
                 actionTitle: L("重试", "Retry")) { onStart() }
    case .later:
      // A resumed guide never asked; any other way here means macOS didn't turn it on.
      StatusLine(tone: .info, text: L("小飞鼠还没启用，可以稍后在设置里启用。", "Momonga isn’t on yet. You can enable it later in Settings."),
                 actionTitle: inputSetup.phase == .deferred ? L("启用", "Enable") : L("重试", "Retry")) { onStart() }
    case .ready:
      StatusLine(tone: .ok, text: L("小飞鼠已启用。", "Momonga is on. ") + lifecycle.switchShortcut.description)
    }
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
      if let status = schemeStatus(scheme) {
        StatusLine(tone: status.tone, text: status.text,
                   actionTitle: status.retry ? L("重试", "Retry") : nil,
                   action: status.retry ? { updater.retrySetup() } : nil)
          .fixedSize()
      }
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 52)
  }

  /// Download, installation and use are reported separately and only when they are true.
  private func schemeStatus(_ scheme: PinyinScheme) -> (tone: StatusLine.Tone, text: String, retry: Bool)? {
    let progress = updater.progress(of: scheme)
    if progress.inUse { return (.ok, L("使用中", "In Use"), false) }
    guard updater.pendingScheme == scheme else { return nil }
    switch progress.download {
    case .running(let fraction): return (.working, Self.downloading(fraction), false)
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

  private var practiceStep: some View {
    VStack(spacing: 16) {
      heading(GuideStep.practice.title)
      TextField(L("在这里打字试试", "Type something here"), text: $tryItText, axis: .vertical)
        .font(.system(size: 18))
        .textFieldStyle(.plain)
        .focused($tryItFocused)
        .lineLimit(3...4)
        .padding(18)
        .cardSurface()
        .overlay {
          RoundedRectangle(cornerRadius: Metrics.cardRadius)
            .strokeBorder(tryItFocused ? Color.accentColor.opacity(0.6) : .clear, lineWidth: 1.5)
            .allowsHitTesting(false)
        }
        .onAppear { tryItFocused = true }
      if let line = Self.practiceStatus(enabled: enabled, pending: pendingDownload, active: updater.activeScheme) {
        StatusLine(tone: line.tone, text: line.text,
                   actionTitle: line.retry ? L("重试", "Retry") : nil,
                   action: line.retry ? { updater.retrySetup() } : nil)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      if !settings.dictationEnabled {
        Text(L("想用语音输入？在设置 › 听写里打开。", "Want to type by voice? Turn it on in Settings › Dictation."))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .frame(maxWidth: 480)
  }

  /// The scheme still on its way, if any, with how far it got.
  private var pendingDownload: (scheme: PinyinScheme, progress: WanxiangUpdateManager.SchemeProgress)? {
    guard let scheme = updater.pendingScheme, updater.activeScheme != scheme || !updater.installed(scheme) else { return nil }
    return (scheme, updater.progress(of: scheme))
  }

  /// One line under the text field: why typing may not use 小飞鼠 or the chosen 词库 yet.
  static func practiceStatus(enabled: Bool, pending: (scheme: PinyinScheme, progress: WanxiangUpdateManager.SchemeProgress)?,
                             active: PinyinScheme?) -> (tone: StatusLine.Tone, text: String, retry: Bool)? {
    guard enabled else {
      return (.info, L("小飞鼠还没启用，可以稍后在设置里启用。", "Momonga isn’t on yet. You can enable it later in Settings."), false)
    }
    guard let pending else { return nil }
    let meanwhile = active?.title ?? L("内置拼音", "built-in Pinyin")
    switch pending.progress.download {
    case .failed:
      return (.attention, L("\(pending.scheme.title)下载失败，先用\(meanwhile)。", "\(pending.scheme.title) didn’t download. Using \(meanwhile) for now."), true)
    case .running(let fraction):
      return (.working, L("\(pending.scheme.title)\(downloading(fraction))，下载完成前先用\(meanwhile)。",
                          "\(pending.scheme.title): \(downloading(fraction)). Using \(meanwhile) until it’s ready."), false)
    default:
      if case .failed = pending.progress.install {
        return (.attention, L("\(pending.scheme.title)没有装好，先用\(meanwhile)。", "\(pending.scheme.title) didn’t install. Using \(meanwhile) for now."), true)
      }
      return (.working, L("\(pending.scheme.title)即将可用，先用\(meanwhile)。", "\(pending.scheme.title) is almost ready. Using \(meanwhile) for now."), false)
    }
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
        if step != .welcome {
          Button { route.back() } label: {
            Label(L("上一步", "Back"), systemImage: "chevron.left")
          }
        }
        Spacer()
        if route.offersExit {
          Button(settings.hasCompletedOnboarding ? L("关闭", "Close") : L("稍后设置", "Set Up Later")) {
            closeGuide(completed: false)
          }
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
        if step == .practice { Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)) }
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
    case .welcome: return enableState == .notStarted ? L("启用小飞鼠", "Enable Momonga") : L("继续", "Continue")
    case .scheme: return L("继续", "Continue")
    case .practice: return L("完成", "Done")
    }
  }

  // MARK: - Actions

  private func proceed() {
    switch step {
    case .welcome:
      // Enabling asks macOS once; the result shows here and the user continues when ready.
      if enableState == .notStarted { onStart() } else { route.advance() }
    case .scheme: route.advance()
    case .practice: closeGuide(completed: true)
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
    enabled = RimeConfigManager.shared.imkInstallState() == .ready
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
