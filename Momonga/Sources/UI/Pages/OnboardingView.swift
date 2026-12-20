import AVFoundation
import AppKit
import SwiftUI

enum GuideStep: Int, CaseIterable {
  case welcome, pinyin, typing, dictation, microphone, models, shortcuts, practice

  var title: String {
    switch self {
    case .welcome: L("欢迎", "Welcome")
    case .pinyin: L("拼音方案", "Pinyin Scheme")
    case .typing: L("输入习惯", "Typing Preferences")
    case .dictation: L("语音听写", "Voice Dictation")
    case .microphone: L("麦克风权限", "Microphone")
    case .models: L("语音识别", "Speech Recognition")
    case .shortcuts: L("快捷键", "Shortcuts")
    case .practice: L("输入测试", "Test Input")
    }
  }
}

struct GuideRoute: Equatable {
  private(set) var step: GuideStep
  private(set) var previous: [GuideStep]

  init(start: Int) {
    step = GuideStep(rawValue: start) ?? .welcome
    previous = Array(GuideStep.allCases.prefix(step.rawValue))
  }

  mutating func advance(skipDictation: Bool = false) {
    guard let next = GuideStep(rawValue: step.rawValue + 1) else { return }
    previous.append(step)
    if skipDictation && [.dictation, .microphone, .models].contains(step) {
      step = .practice
    } else {
      step = next
    }
  }

  var offersExit: Bool { step != .practice }

  func canContinue(dictating: Bool, requestingPermission: Bool) -> Bool {
    if step == .models { return !dictating }
    if step == .microphone { return !requestingPermission }
    return true
  }

  func recordExit(in settings: inout AppSettings, completed: Bool) {
    guard !settings.hasCompletedOnboarding else { return }
    settings.hasCompletedOnboarding = completed
    settings.onboardingStep = completed ? nil : step.rawValue
  }

  mutating func back() {
    if let last = previous.popLast() { step = last }
  }
}

struct OnboardingView: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @ObservedObject private var qwenModels = QwenLocalModelManager.shared
  @ObservedObject private var appleSpeech = AppleSpeechModelManager.shared
  @ObservedObject private var inputSetup = InputMethodSetup.shared
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @State private var route: GuideRoute
  @State private var draft: SpeechGuideDraft
  @State private var typing = TypingGuideDraft()
  @State private var showInstallNotice = false
  private let onStart: @MainActor () -> Void
  @State private var schemePlan = PinyinPlan()
  @State private var pendingAction: Task<Void, Never>?
  @State private var error: String?
  @State private var launchAtLogin = false
  @State private var tryItText = ""
  @State private var practiceEnabled = false
  @FocusState private var tryItFocused: Bool

  init(coordinator: DictationCoordinator, nav: NavigationModel, onStart: @escaping @MainActor () -> Void) {
    self.onStart = onStart
    self.coordinator = coordinator
    self.nav = nav
    _route = State(initialValue: GuideRoute(start: nav.onboardingStep))
    _draft = State(initialValue: SpeechGuideDraft(settings: coordinator.settings))
  }

  private var settings: AppSettings { coordinator.settings }
  private var step: GuideStep { route.step }
  private var inSession: Bool { coordinator.isRecording || coordinator.isProcessing }
  @State private var started = false
  private var activeKey: HotKeySpec? {
    settings.hotKeys.first { !coordinator.hotKeyConflicts.contains($0) }
  }

  var body: some View {
    VStack(spacing: 0) {
      navigation
      GeometryReader { proxy in
        ScrollView {
          page(availableHeight: proxy.size.height)
            .padding(.horizontal, 40).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            .modifier(GuideEntrance())
        }
        .scrollBounceBehavior(.basedOnSize)
        .id(step)
      }
      footer
    }
    .frame(width: 720, height: min(622, (NSScreen.main?.visibleFrame.height ?? 710) - 70))
    .background {
      RadialGradient(colors: [.accentColor.opacity(step == .welcome ? 0.14 : 0.07), .clear],
                     center: .init(x: 0.5, y: 0.24), startRadius: 0, endRadius: 335)
        .background(Color.canvas)
    }
    .buttonBorderShape(.capsule)
    .environment(\.locale, l10n.locale)
    .interactiveDismissDisabled(true)
    .onAppear {
      if step != .welcome { inputSetup.resumeGuide() }
      schemePlan = updater.setupPlan
      if !settings.dictationEnabled && settings.asrProvider == .doubao {
        if appleSpeech.isSupported(draft.localeID) {
          draft.provider = .appleSpeech
        } else if ASRProviderKind.supportsMLX {
          draft.provider = .qwenMLX
        }
      } else if (draft.provider == .appleSpeech && !appleSpeech.isOSSupported)
                  || (draft.provider == .qwenMLX && !ASRProviderKind.supportsMLX) {
        draft.provider = .doubao
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      refreshStatuses()
    }
    .onChange(of: nav.onboardingStep) { _, index in route = GuideRoute(start: index) }
    .onChange(of: updater.isBusy) { _, busy in if !busy { refreshStatuses() } }
    .onChange(of: draft) { _, _ in error = nil }
    .onChange(of: typing.settings) { _, _ in if step == .typing { error = nil } }
    .onChange(of: step, initial: true) { _, _ in
      cancelPendingAction()
      error = nil
      if step != .practice { tryItFocused = false }
      refreshStatuses()
      if step == .typing {
        typing = TypingGuideDraft(coordinator.rimeDraft, target: updater.pendingScheme, pending: updater.pendingTyping)
      }
    }
    .onDisappear(perform: cancelPendingAction)
  }

  private func cancelPendingAction() {
    pendingAction?.cancel()
    pendingAction = nil
  }

  @ViewBuilder private func page(availableHeight: CGFloat) -> some View {
    switch step {
    case .welcome:
      VStack(spacing: 26) {
        GuideWelcomeArt()
        heading(L("小飞鼠，一个有点洁癖的Mac原生输入法", "Welcome to Momonga"),
                L("选择拼音方案，设置输入习惯，还可以试试语音听写。",
                  "Choose a Pinyin scheme, set your typing preferences, and try voice dictation."))
        CandidatePreview(appearance: .init(capsulePlacement: "inline_right")).frame(height: 112)
        if showInstallNotice {
          hint("keyboard", L("继续将安装小飞鼠输入法。macOS 可能会请你确认启用，当前键盘保持不变。",
                             "Continuing installs Momonga. macOS may ask you to enable it. Your current keyboard stays selected."))
        }
      }
    case .pinyin: pinyin
    case .typing:
      VStack(spacing: 20) {
        heading(L("设置输入习惯", "Typing Preferences"),
                L("输入 nihao 后轻按 Shift，你希望发生什么？",
                  "What should happen when you tap Shift after typing nihao?"))
        TypingGuide(settings: $typing.settings)
          .disabled(coordinator.applyingConfiguration || coordinator.isRimeDraftDirty)
        if coordinator.isRimeDraftDirty && !coordinator.applyingConfiguration {
          hint("info.circle", L("“拼音与按键”里有待应用的更改。继续将保留这些更改。",
                                "Pinyin & Keys has pending edits. Continue to keep them for later."))
        }
      }
    case .dictation:
      VStack(spacing: 34) {
        heading(L("语音听写", "Voice Dictation"),
                L("点进输入框，按下快捷键，开始说话。",
                  "Click a text field, press your shortcut, and speak."))
        GuideSpeechDemo()
        hint("slider.horizontal.3", settings.dictationEnabled
             ? L("语音听写已启用。跳过此步骤将保留当前设置。", "Dictation is enabled. Skip this step to keep your current settings.")
             : L("您也可以仅使用拼音输入，稍后可随时在“语音识别”中启用听写。", "You can use Pinyin only and enable dictation later in Speech Recognition."))
      }
    case .microphone: microphone
    case .models:
      VStack(spacing: 16) {
        heading(L("选择语音识别引擎", "Choose a Dictation Engine"),
                L("可以在本机离线听写，也可以使用自己的云服务账号。",
                  "Use on-device speech recognition or your own cloud account."))
        SpeechModelGuide(settings: settings, draft: $draft) { error = nil }
      }
    case .shortcuts: shortcuts
    case .practice: practice(compact: availableHeight < 440)
    }
  }

  private func heading(_ title: String, _ detail: String) -> some View {
    VStack(spacing: 10) {
      Text(title)
        .font(.system(size: step == .welcome ? 30 : 28, weight: .bold, design: .rounded))
        .accessibilityAddTraits(.isHeader)
      Text(detail)
        .font(.system(size: 14))
        .foregroundStyle(.secondary)
        .lineSpacing(3)
        .frame(maxWidth: 550)
    }
    .fixedSize(horizontal: false, vertical: true)
    .multilineTextAlignment(.center)
    .frame(maxWidth: .infinity)
  }

  private func hint(_ symbol: String, _ text: String) -> some View {
    Label(text, systemImage: symbol)
      .font(.system(size: 12.5))
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private var navigation: some View {
    ZStack {
      if step != .welcome {
        HStack(spacing: 6) {
          ForEach(GuideStep.allCases.dropFirst(), id: \.self) { item in
            Capsule()
              .fill(item == step ? Color.accentColor : route.previous.contains(item) ? Color.accentColor.opacity(0.36) : Color.hairline)
              .frame(width: step == item ? 30 : 9, height: 6)
          }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: step)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(step.title)
        .accessibilityValue("\(step.rawValue) / \(GuideStep.practice.rawValue)")
      }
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
          .help(L("稍后可在“通用”中重新打开设置向导。", "You can reopen the setup guide later in General."))
        }
      }
      .buttonStyle(.plain).foregroundStyle(.secondary)
    }
    .padding(.horizontal, 26)
    .frame(height: 60)
  }

  private var footer: some View {
    VStack(spacing: 12) {
      if step != .welcome && inputSetup.phase != .idle && (inputSetup.phase != .ready || step == .pinyin) {
        InputMethodNotice(setup: inputSetup, canRetry: !updater.isCommitting)
      }
      if let error {
        ResultLine(ok: false, text: error)
      }
      Button(action: proceed) {
        HStack(spacing: 10) {
          Text(actionTitle)
          Image(systemName: step == .practice ? "checkmark" : "arrow.right")
            .font(.system(size: 13, weight: .semibold))
        }
        .font(.system(size: 15, weight: .semibold))
        .frame(minWidth: 154, minHeight: 30)
        .padding(.horizontal, 6)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .disabled(!canProceed)
      if step == .pinyin {
        if updater.activeScheme == nil {
          Button(coordinator.rimeDraft.target == .bundled
                 ? L("暂用内置简体拼音", "Keep Built-in Pinyin")
                 : L("跳过此步", "Skip This Step")) {
            keepCurrentScheme()
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
        } else if schemePlan.action(updater) != .proceed {
          Button(L("保持当前方案并继续", "Keep Current Scheme")) {
            keepCurrentScheme()
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
        }
      } else if step == .dictation {
        Button(settings.dictationEnabled ? L("保留当前设置并跳过", "Keep Current Settings") : L("暂不启用，仅使用拼音", "Not Now, Use Pinyin Only")) {
          route.advance(skipDictation: true)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
      } else if step == .microphone || step == .models {
        Button(settings.dictationEnabled ? L("保留当前设置并跳过", "Keep Current Settings") : L("暂不启用听写", "Skip Dictation")) {
          route.advance(skipDictation: true)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
      } else if (step == .typing && typing.hasChanges) || (step == .shortcuts && activeKey == nil) {
        Button(L("跳过此步", "Skip This Step")) { route.advance() }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
      }
    }
    .padding(.horizontal, 36)
    .padding(.top, 10).padding(.bottom, 32)
  }

  private var actionTitle: String {
    switch step {
    case .welcome: return L("开始设置", "Get Started")
    case .pinyin:
      switch schemePlan.action(updater) {
      case .download:
        let selected = schemePlan.selected(active: updater.activeScheme)
        switch updater.packageStates[selected] {
        case .failed: return L("重试并继续", "Retry and Continue")
        case .ready, .fetching: return L("使用并继续", "Use and Continue")
        default: return L("下载并继续", "Download and Continue")
        }
      case .activate: return L("切换并继续", "Switch and Continue")
      case .proceed: return L("继续", "Continue")
      }
    case .typing:
      return typing.hasChanges ? L("应用并继续", "Apply and Continue") : L("继续", "Continue")
    case .dictation:
      return settings.dictationEnabled ? L("重新配置听写", "Reconfigure Dictation") : L("配置语音听写", "Set Up Voice Dictation")
    case .microphone:
      switch coordinator.micAuthStatus {
      case .authorized: return L("继续", "Continue")
      case .notDetermined: return L("授权麦克风权限", "Allow Microphone Access")
      case .restricted: return L("权限受系统限制", "Restricted by System")
      default: return L("打开系统设置", "Open System Settings")
      }
    case .models:
      return settings.dictationEnabled ? L("应用并继续", "Apply and Continue") : L("确认并启用听写", "Confirm and Enable Dictation")
    case .shortcuts: return L("继续", "Continue")
    case .practice: return L("完成", "Done")
    }
  }

  private var canProceed: Bool {
    guard route.canContinue(dictating: inSession, requestingPermission: pendingAction != nil) else { return false }
    switch step {
    case .microphone: return coordinator.micAuthStatus != .restricted
    case .models:
      return draft.canConfirm(installingLocale: appleSpeech.activeInstallLocaleID,
                              installingModel: qwenModels.activeInstallModelID,
                              appleReady: { appleSpeech.isOSSupported && appleSpeech.isInstalled($0) },
                              modelReady: { ASRProviderKind.supportsMLX && qwenModels.isInstalled($0) })
    case .shortcuts: return activeKey != nil
    default: return true
    }
  }

  private var pinyin: some View {
    VStack(spacing: 26) {
      heading(L("选择拼音方案", "Choose a Pinyin Scheme"),
              L("未安装的方案会在后台下载，你可以继续设置。",
                "Missing files download in the background while you continue setup."))
      PinyinSchemeRow(guided: true, plan: $schemePlan)
    }
  }

  private var microphone: some View {
    VStack(spacing: 15) {
      GuideMicArt(status: coordinator.micAuthStatus)
      heading(L("麦克风权限与隐私", "Microphone Access & Privacy"),
              L("仅在听写时使用麦克风，结束听写就停止录音。",
                "Momonga uses the microphone only while you dictate."))
      Card {
        SettingRow(
          title: L("麦克风访问权限", "Microphone Access"),
          detail: micStatusDetail,
          icon: "mic"
        ) {
          if coordinator.micAuthStatus == .authorized {
            StatusPill(text: L("已授权", "Allowed"), color: .ok, symbol: "checkmark")
          }
        }
        RowDivider(leading: 16)
        VStack(spacing: 10) {
          privacyRow(L("录音存储", "Recordings"), L("不保留录音，临时文件用后即删", "Temporary audio files are deleted after use"))
          privacyRow(L("辅助功能权限", "Accessibility"), L("无需授权", "Not Required"))
          privacyRow(L("输入监控与录屏", "Input Monitoring & Screen Recording"), L("无需授权", "Not Required"))
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 14)
      }
      .frame(maxWidth: 520)
      if coordinator.micAuthStatus == .restricted {
        hint("mic.slash", L("当前设备的屏幕使用时间或管理策略限制了麦克风访问。",
                            "Microphone access is restricted by Screen Time or device management."))
      } else if coordinator.micAuthStatus == .denied {
        hint("mic.slash", L("请在“系统设置” → “隐私与安全性” → “麦克风”中允许小飞鼠访问（开启后如提示，请重新打开小飞鼠）。",
                            "Allow Momonga in System Settings → Privacy & Security → Microphone (reopen Momonga if prompted)."))
      } else {
        hint("checkmark.shield", L("下一步可以选择本地听写或云端服务。",
                                   "Next, choose on-device or cloud dictation."))
      }
    }
  }

  private var micStatusDetail: String {
    switch coordinator.micAuthStatus {
    case .authorized:
      return L("已获得麦克风权限，可继续选择语音识别引擎。", "Microphone access is granted. Proceed to choose a speech recognition engine.")
    case .notDetermined:
      return L("点按下方按钮请求系统麦克风授权。", "Click below to request macOS microphone permission.")
    case .restricted:
      return L("麦克风访问受系统策略限制，无法在应用内开启。", "Microphone access is restricted by system policy.")
    default:
      return L("麦克风权限已被拒绝，请在系统设置中重新允许。", "Microphone access is currently denied. Re-enable it in System Settings.")
    }
  }

  private func privacyRow(_ label: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 16) {
      Text(label)
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: true, vertical: false)
      Spacer(minLength: 12)
      Text(value)
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(.primary)
        .multilineTextAlignment(.trailing)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var shortcuts: some View {
    VStack(spacing: 18) {
      heading(L("配置听写快捷键", "Dictation Shortcuts"),
              L("修改或添加快捷键，再选择触发方式。",
                "Edit or add a shortcut, then choose how to start dictation."))
      HotKeyRecorderCard(coordinator: coordinator).disabled(inSession)
      ChoiceTileRow {
        ForEach(TriggerMode.allCases) { mode in
          ChoiceTile(symbol: mode.symbol, title: mode.shortTitle, caption: mode.caption,
                     selected: (settings.onlyHoldShortcuts ? .hold : settings.triggerMode) == mode) {
            coordinator.updateSettings { $0.triggerMode = mode }
          }
          .disabled(inSession || (settings.onlyHoldShortcuts && mode != .hold))
          .opacity(settings.onlyHoldShortcuts && mode != .hold ? 0.45 : 1)
        }
      }
      if let holdHint = settings.hotKeys.first(where: \.requiresHold)?.holdHint { hint("keyboard", holdHint) }
      Toggle(L("登录时在后台启动，保持听写快捷键可用", "Launch in the background at login so dictation shortcuts stay ready"), isOn: $launchAtLogin)
        .toggleStyle(.checkbox)
        .onChange(of: launchAtLogin) { _, enabled in
          guard enabled != LaunchAgentHelper.isEnabled() else { return }
          if !LaunchAgentHelper.setEnabled(enabled) {
            launchAtLogin = LaunchAgentHelper.isEnabled()
            error = L("无法更新登录启动项，请检查文件权限。", "Could not update login item. Check file permissions.")
          } else {
            error = nil
          }
        }
    }
  }

  private func practice(compact: Bool) -> some View {
    VStack(spacing: compact ? 12 : 16) {
      if !compact { MomongaMark(size: 60).accessibilityHidden(true) }
      heading(L("输入测试", "Test Input"),
              !practiceEnabled && inputSetup.phase != .idle
              ? L("可以先完成设置，启用输入法后再试打。", "You can finish setup now and try typing after activation.")
              : Self.practiceSubtitle(installing: inputSetup.busy, enabled: practiceEnabled))
      VStack(alignment: .leading, spacing: 12) {
        if settings.dictationEnabled {
          hint("waveform", shortcutHint)
        }
        TextField(L("在此输入测试内容…", "Enter test text here…"), text: $tryItText, axis: .vertical)
          .font(.system(size: 19))
          .textFieldStyle(.plain)
          .focused($tryItFocused)
          .lineLimit((compact ? 2 : 3)...5)
          .padding(20)
          .cardSurface()
          .overlay {
            RoundedRectangle(cornerRadius: Metrics.cardRadius)
              .strokeBorder(tryItFocused ? Color.accentColor.opacity(0.65) : .clear, lineWidth: 1.5)
              .allowsHitTesting(false)
          }
          .onAppear { tryItFocused = true }
        if settings.dictationEnabled {
          Text(Self.practiceDictationSummary(settings))
            .font(.rowDetail).foregroundStyle(.secondary)
            .lineLimit(2)
        }
      }
      .frame(maxWidth: 556)
      Card {
        VocabularySyncRow(coordinator: coordinator, onboarding: true)
      }
      .frame(maxWidth: 556)
      hint("arrow.counterclockwise", L("如需重新配置，可随时在“通用”中打开设置向导。", "You can reopen the setup guide at any time in General."))
    }
    .onChange(of: inputSetup.phase) { _, _ in
      practiceEnabled = RimeConfigManager.shared.imkInstallState() == .ready
    }
  }

  static func practiceDictationSummary(_ settings: AppSettings) -> String {
    let recognition = settings.usesLocalRecognition
      ? settings.activeASRDisplayName + " · " + L("本机离线识别", "On-device recognition")
      : L("音频将发送至 \(settings.audioDestinationDisplay)", "Audio is sent to \(settings.audioDestinationDisplay)")
    var parts = [recognition]
    if settings.polishMode != .raw {
      parts.append(L("整理：\(settings.transcriptDestinationDisplay)", "Polish: \(settings.transcriptDestinationDisplay)"))
    }
    return parts.joined(separator: " · ")
  }

  // Pasting text or typing via another input source cannot prove that Momonga works.
  static func practiceSubtitle(installing: Bool, enabled: Bool) -> String {
    if installing {
      return L("正在启用小飞鼠。可以先完成设置，稍后再试。", "Momonga is being enabled. You can finish setup and try it later.")
    }
    if !enabled {
      return L("小飞鼠尚未启用。完成后可在“拼音与按键”中启用。", "After setup, enable Momonga in Pinyin & Keys.")
    }
    return L("可以试着输入 nihao，也可以直接完成设置。", "Try typing nihao or finish setup now.")
  }

  private var shortcutHint: String {
    guard coordinator.micAuthStatus == .authorized else { return L("听写功能需要麦克风权限。", "Dictation requires microphone access.") }
    guard let key = activeKey else { return L("当前快捷键存在冲突，请更换后再试。", "Your shortcut is in use. Choose another shortcut to try dictation.") }
    let name = key.displayString
    switch settings.effectiveTrigger(for: key) {
    case .hold:
      return L("您也可以按住 \(name) 开始口述，松开结束。", "You can also hold \(name) to dictate and release to finish.")
    case .toggle:
      return L("您也可以按下 \(name) 开始口述，再次按下结束。", "You can also press \(name) to start dictating and press again to finish.")
    case .smart:
      return L("您也可以按住 \(name) 口述，或轻按一次开始、再次按下结束。", "You can also hold \(name) to dictate, or tap once to start and again to stop.")
    }
  }

  private func keepCurrentScheme() {
    if let pending = updater.pendingScheme { updater.cancelSetup(pending) }
    if let selected = schemePlan.choice { updater.cancelSetup(selected) }
    schemePlan = PinyinPlan()
    route.advance()
  }

  private func proceed() {
    SecretFieldFlusher.flushAll()
    guard canProceed else { return }
    error = nil
    switch step {
    case .welcome:
      if !started { started = true; onStart() }
      route.advance()
    case .pinyin:
      if schemePlan.action(updater) != .proceed {
        let target = schemePlan.selected(active: updater.activeScheme)
        if updater.useScheme(target, includeGrammar: schemePlan.includeGrammar) == nil { return }
      } else if let pending = updater.pendingScheme {
        updater.cancelSetup(pending)
      }
      route.advance()
    case .typing where typing.hasChanges:
      guard updater.saveTyping(typing.changes) != nil else {
        error = updater.setupStorageError
        return
      }
      route.advance()
    case .microphone:
      switch coordinator.micAuthStatus {
      case .authorized:
        route.advance()
      case .notDetermined:
        pendingAction = Task {
          guard !Task.isCancelled, nav.showOnboarding, step == .microphone else { return }
          await coordinator.requestMicrophonePermission()
          guard !Task.isCancelled, nav.showOnboarding, step == .microphone else { return }
          pendingAction = nil
          if coordinator.micAuthStatus == .authorized { route.advance() }
        }
      default:
        SystemLinks.openMicrophonePrivacy()
      }
    case .models:
      let proposal = draft.applying(to: settings)
      let accounts = proposal.requiredSpeechAccounts
      if proposal.asrProvider == .openAICompatible && proposal.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        error = L("尚未填写模型名称，请先在“语音识别”中填写。", "No model name configured. Enter a model under Speech Recognition first.")
      } else if accounts.contains(.invalid) {
        error = L("服务地址无效，请先在“语音识别”中修改。", "The service URL is invalid. Update it in Speech Recognition first.")
      } else if accounts.contains(where: { KeychainStore.get($0).isEmpty }) {
        error = L("未读取到服务密钥，请填写密钥或检查钥匙串访问权限。", "No service key found. Enter your key or check Keychain access.")
      } else {
        enableDictation(with: proposal)
      }
    case .practice: closeGuide(completed: true)
    default: route.advance()
    }
  }

  private func enableDictation(with baseProposal: AppSettings) {
    guard nav.showOnboarding, step == .models, canProceed else { return }
    if settings.asrProvider == .qwenMLX && (baseProposal.asrProvider != .qwenMLX || baseProposal.qwenModelID != settings.qwenModelID) {
      QwenMLXWorkerManager.shared.unloadNow()
    }
    var proposal = baseProposal
    proposal.dictationEnabled = true
    coordinator.updateSettings { $0 = proposal }
    guard settings.dictationEnabled, SpeechGuideDraft(settings: settings) == SpeechGuideDraft(settings: proposal) else {
      error = coordinator.storageError
      return
    }
    route.advance()
  }

  private func refreshStatuses() {
    if step == .practice { practiceEnabled = RimeConfigManager.shared.imkInstallState() == .ready }
    if step == .welcome { showInstallNotice = RimeConfigManager.shared.imkInstallState() != .ready }
    updater.refreshLocalInfo()
    coordinator.refreshSystemStatus()
    launchAtLogin = LaunchAgentHelper.isEnabled()
    if step == .models || step == .microphone {
      qwenModels.refresh()
      appleSpeech.refresh()
    }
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
