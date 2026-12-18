import AVFoundation
import AppKit
import SwiftUI

enum GuideStep: Int, CaseIterable {
  case welcome, inputMethod, pinyin, dictation, models, permissions, shortcuts, practice

  var title: String {
    switch self {
    case .welcome: L("欢迎", "Welcome")
    case .inputMethod: L("启用输入法", "Input Method")
    case .pinyin: L("拼音方案", "Pinyin")
    case .dictation: L("语音听写", "Dictation")
    case .models: L("听写模型", "Speech Model")
    case .permissions: L("麦克风", "Microphone")
    case .shortcuts: L("快捷键", "Shortcuts")
    case .practice: L("试一试", "Try It")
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
    step = skipDictation && step == .dictation ? .practice : next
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
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @State private var route: GuideRoute
  @State private var draft: SpeechGuideDraft
  @State private var imkState: RimeConfigManager.IMKInstallState = .notInstalled
  @State private var running = false
  @State private var installingIMK = false
  @State private var installError: String?
  @State private var schemePending = true
  @State private var requestingMic = false
  @State private var error: String?
  @State private var launchAtLogin = LaunchAgentHelper.isEnabled()
  @State private var tryItText = ""
  @FocusState private var tryItFocused: Bool

  init(coordinator: DictationCoordinator, nav: NavigationModel) {
    self.coordinator = coordinator
    self.nav = nav
    _route = State(initialValue: GuideRoute(start: nav.onboardingStep))
    _draft = State(initialValue: SpeechGuideDraft(settings: coordinator.settings))
  }

  private var settings: AppSettings { coordinator.settings }
  private var step: GuideStep { route.step }
  private var inSession: Bool { coordinator.isRecording || coordinator.isProcessing }
  private var locked: Bool { installingIMK || requestingMic || updater.switchingTo != nil }
  private var activeKey: HotKeySpec? {
    settings.hotKeys.first { !coordinator.hotKeyConflicts.contains($0) }
  }
  private var localModelAvailable: Bool {
    switch draft.provider {
    case .appleSpeech: appleSpeech.isOSSupported && appleSpeech.isInstalled(draft.localeID)
    case .qwenMLX: ASRProviderKind.supportsMLX && qwenModels.isInstalled(draft.modelID)
    default: true
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      navigation
      GeometryReader { proxy in
        ScrollView {
          page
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
    .interactiveDismissDisabled(locked)
    .onAppear {
      refreshStatuses()
      if !settings.dictationEnabled && !settings.hasCompletedOnboarding && settings.asrProvider == .doubao {
        if appleSpeech.isSupported(draft.localeID) {
          draft.provider = .appleSpeech
        } else if ASRProviderKind.supportsMLX {
          draft.provider = .qwenMLX
        }
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      refreshStatuses()
    }
    .onChange(of: nav.onboardingStep) { _, index in route = GuideRoute(start: index) }
    .onChange(of: updater.isBusy) { _, busy in if !busy { refreshStatuses() } }
    .onChange(of: draft) { _, _ in error = nil }
    .onChange(of: step) { _, _ in
      error = nil
      if step != .practice { tryItFocused = false }
      refreshStatuses()
    }
    .task(id: step) {
      guard step == .inputMethod || step == .pinyin else { return }
      // A TIS entry can become enabled before the input method process launches.
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
        if !installingIMK { refreshInputMethod() }
      }
    }
  }

  @ViewBuilder private var page: some View {
    switch step {
    case .welcome:
      VStack(spacing: 26) {
        GuideWelcomeArt()
        heading(L("欢迎使用小飞鼠", "Welcome to Momonga"),
                L("选一套顺手的拼音，再决定要不要用声音打字。", "Choose your Pinyin setup, then decide if you’d like to type by voice."))
        CandidatePreview(snap: .init(capsulePlacement: "inline_right")).frame(height: 112)
      }
    case .inputMethod: inputMethod
    case .pinyin: pinyin
    case .dictation:
      VStack(spacing: 36) {
        heading(L("也可以，直接说", "Or just say it"),
                L("把光标放在能打字的地方，用快捷键说话。说完，文字就会填进去。",
                  "Put the cursor in a text field, use your shortcut and speak. Your words appear there when you finish."))
        GuideSpeechDemo()
        hint("slider.horizontal.3", settings.dictationEnabled
             ? L("听写已开启。跳过会保留当前设置。", "Dictation is on. Skip to keep your current setup.")
             : L("只用拼音也可以。以后随时能在「语音识别」开启听写。", "Prefer typing? Turn on dictation later in Speech Recognition."))
      }
    case .models:
      VStack(spacing: 22) {
        heading(L("语音在哪里识别？", "Where should speech be recognized?"),
                L("想离线用，选苹果或本地模型。已有语音服务密钥，可以选云端。",
                  "Use Apple or a local model offline. Choose cloud if you have a service key."))
        SpeechModelGuide(settings: settings, draft: $draft)
      }
    case .permissions: permissions
    case .shortcuts: shortcuts
    case .practice: practice
    }
  }

  private func heading(_ title: String, _ detail: String) -> some View {
    VStack(spacing: 10) {
      Text(title)
        .font(.system(size: step == .welcome ? 34 : 28, weight: .bold, design: .rounded))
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
        if step != .practice {
          Button(settings.hasCompletedOnboarding ? L("关闭", "Close") : L("稍后设置", "Set Up Later")) {
            finishOnboarding()
          }
          .help(L("可从「通用」重新打开向导。", "Reopen this guide from General."))
        }
      }
      .buttonStyle(.plain).foregroundStyle(.secondary)
      .disabled(locked)
    }
    .padding(.horizontal, 26)
    .frame(height: 60)
  }

  private var footer: some View {
    VStack(spacing: 12) {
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
      if step == .pinyin && updater.activeScheme == nil && !locked && !updater.isBusy {
        Button(L("先跳过，稍后再下载", "Skip Download for Now")) {
          route.advance()
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
      } else if step == .dictation {
        Button(settings.dictationEnabled ? L("保留设置，直接试用", "Keep Settings and Try It") : L("只用拼音", "Just Pinyin")) {
          route.advance(skipDictation: true)
        }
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
    case .inputMethod:
      if installingIMK { return L("正在安装…", "Installing…") }
      switch imkState {
      case .notInstalled: return L("安装并启用", "Install and Enable")
      case .installedDisabled: return L("启用输入法", "Enable Input Method")
      case .ready: return running ? L("选择拼音方案", "Choose Pinyin") : L("切换到小飞鼠", "Select Momonga")
      }
    case .pinyin: return L("继续", "Continue")
    case .dictation: return L("选择听写模型", "Choose a Speech Model")
    case .models: return L("确认模型", "Confirm Model")
    case .permissions:
      switch coordinator.micAuthStatus {
      case .authorized: return settings.dictationEnabled ? L("应用并继续", "Apply and Continue") : L("开启听写", "Enable Dictation")
      case .notDetermined: return L("授权并开启听写", "Allow Mic and Enable Dictation")
      default: return L("打开系统设置", "Open System Settings")
      }
    case .shortcuts: return L("试一试", "Try It")
    case .practice: return L("开始使用小飞鼠", "Start Using Momonga")
    }
  }

  private var canProceed: Bool {
    guard !locked else { return false }
    switch step {
    case .inputMethod: return imkState != .notInstalled || RimeConfigManager.shared.hasEmbeddedIMKArchive()
    case .pinyin: return imkState == .ready && running && !schemePending && updater.activeScheme != nil && !updater.isBusy
    case .models, .permissions: return localModelAvailable && !inSession
    case .shortcuts: return activeKey != nil && !inSession
    case .practice: return !inSession
    default: return true
    }
  }

  private var inputMethod: some View {
    VStack(spacing: 26) {
      GuideInputMenuArt()
      heading(L("把小飞鼠加到键盘里", "Add Momonga to your keyboard"),
              L("启用后，点屏幕右上角的输入法菜单，选择「小飞鼠」。",
                "Once enabled, choose Momonga from the input menu in the menu bar."))
      Card {
        SettingRow(title: L("小飞鼠输入法", "Momonga Input Method"), detail: inputStatus, icon: "keyboard") {
          if installingIMK {
            ProgressView().controlSize(.small)
          } else if imkState == .ready && running {
            StatusPill(text: L("已启用", "Enabled"), color: .ok, symbol: "checkmark")
          } else if imkState != .notInstalled || installError != nil {
            Button(L("系统设置", "System Settings")) {
              RimeConfigManager.shared.openKeyboardInputSourcesSettings()
            }
          }
        }
      }
      .frame(maxWidth: 535)
      if let installError {
        ResultLine(ok: false, text: installError)
      } else {
        hint("checkmark.shield", L("拼音打字无需辅助功能、输入监控或麦克风权限。",
                                  "Typing needs no Accessibility, Input Monitoring or microphone access."))
      }
    }
  }

  private var inputStatus: String {
    switch imkState {
    case .notInstalled:
      return RimeConfigManager.shared.hasEmbeddedIMKArchive()
        ? L("安装到当前用户的输入法目录，并切换到小飞鼠。", "Install for this user and switch to Momonga.")
        : L("未找到输入法安装包，请使用完整版小飞鼠。", "The input method is missing. Install the full Momonga app.")
    case .installedDisabled:
      return L("已安装。若启用失败，请在系统设置的「键盘」中添加。", "Installed. If needed, add it in System Settings → Keyboard.")
    case .ready:
      return running
        ? L("输入法正在运行，可以选择拼音方案了。", "Running. You can now choose a Pinyin scheme.")
        : L("已启用，请切换到小飞鼠以启动输入法。", "Enabled. Switch to Momonga to start the input method.")
    }
  }

  private var pinyin: some View {
    VStack(spacing: 26) {
      heading(L("选择你的拼音方案", "Choose your Pinyin scheme"),
              L("万象带习惯学习与每日词库，还可选配长句语法模型；雾凇更轻更极简。",
                "Wanxiang adds context learning, daily updates, and an optional grammar model; Rime Ice stays compact and minimal."))
      PinyinSchemeGuide(canApply: imkState == .ready && running && !coordinator.isRimeDraftDirty && !inSession,
                        pending: $schemePending)
      if imkState != .ready || !running {
        hint("keyboard", L("请先从菜单栏切换到小飞鼠，或返回上一步检查安装。", "Switch to Momonga in the menu bar or go back to check installation."))
      } else if coordinator.isRimeDraftDirty {
        hint("exclamationmark.circle", L("请先关闭向导，应用或撤销未保存的输入法设置。", "Close the guide to apply or revert unsaved keyboard settings first."))
      } else if updater.isChecking {
        hint("arrow.triangle.2.circlepath", L("正在检查更新，请稍候。", "Checking for updates. Please wait."))
      }
    }
  }

  private var permissions: some View {
    let proposal = draft.applying(to: settings)
    return VStack(spacing: 20) {
      GuideMicArt(authorized: coordinator.micAuthStatus == .authorized)
      heading(L("说话前，先看一下隐私设置", "Before you speak"),
              L("听写需要麦克风权限。使用快捷键才开始录音，结束听写就停止。",
                "Dictation needs microphone access. Your shortcut starts recording and ending dictation stops it."))
      Card {
        SettingRow(title: proposal.activeASRDisplayName,
                   detail: proposal.asrProvider.isLocal ? L("在这台 Mac 上识别", "Recognized on this Mac")
                     : L("联网识别，服务商可能收费", "Online recognition may incur charges"),
                   icon: proposal.asrProvider.symbol) {
          if coordinator.micAuthStatus == .authorized {
            StatusPill(text: L("麦克风已授权", "Microphone allowed"), color: .ok, symbol: "checkmark")
          }
        }
        RowDivider(leading: 16)
        VStack(spacing: 10) {
          privacyRow(L("录音去向", "Audio"), proposal.audioDestination)
          privacyRow(L("转写后整理", "Text polish"), proposal.polishMode == .raw ? L("关闭", "Off") : proposal.transcriptDestination)
          privacyRow(L("个人词典", "Personal dictionary"), proposal.vocabularyDestination)
          privacyRow(L("听写记录", "History"), proposal.persistHistoryToDisk ? L("保存在本机", "Saved on this Mac") : L("仅本次运行", "This session only"))
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 14)
      }
      .frame(maxWidth: 520)
      if coordinator.micAuthStatus == .denied || coordinator.micAuthStatus == .restricted {
        hint("mic.slash", L("请在「隐私与安全性 → 麦克风」中允许小飞鼠访问。", "Allow Momonga in Privacy & Security → Microphone."))
      } else {
        hint("gearshape", L("稍后可在「语音识别」和「AI 整理」里调整。", "You can adjust these in Speech Recognition and AI Polish."))
      }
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
      heading(L("给听写选个顺手的按键", "Pick a shortcut that feels natural"),
              L("点按键更换，也可以添加多个。选一种你喜欢的说话方式。",
                "Click to change a shortcut or add more. Then choose how to start and stop."))
      HotKeyRecorderCard(coordinator: coordinator)
      HStack(spacing: 12) {
        ForEach(TriggerMode.allCases) { mode in
          ChoiceTile(symbol: mode.symbol, title: mode.shortTitle, caption: mode.caption,
                     selected: (settings.onlyHoldShortcuts ? .hold : settings.triggerMode) == mode) {
            coordinator.updateSettings { $0.triggerMode = mode }
          }
          .disabled(settings.onlyHoldShortcuts && mode != .hold)
          .opacity(settings.onlyHoldShortcuts && mode != .hold ? 0.45 : 1)
        }
      }
      if let holdHint = settings.hotKeys.first(where: \.requiresHold)?.holdHint { hint("keyboard", holdHint) }
      Toggle(L("登录后在后台运行，让听写快捷键随时可用", "Run in the background at login to keep shortcuts available"), isOn: $launchAtLogin)
        .toggleStyle(.checkbox)
        .onChange(of: launchAtLogin) { _, enabled in LaunchAgentHelper.setEnabled(enabled) }
    }
  }

  private var practice: some View {
    VStack(spacing: 24) {
      MomongaMark(size: 72)
        .overlay(alignment: .bottomTrailing) {
          if !tryItText.isEmpty {
            Image(systemName: "checkmark.circle.fill")
              .font(.system(size: 25)).foregroundStyle(.white, Color.ok)
              .offset(x: 6, y: 6)
              .transition(.scale.combined(with: .opacity))
          }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.38, bounce: 0.3), value: tryItText.isEmpty)
        .accessibilityHidden(true)
      heading(L("试着写下第一句", "Try your first sentence"),
              L("切换到小飞鼠，输入 xiaofeishu，再按空格选词。",
                "Switch to Momonga, type xiaofeishu, then press Space to select a word."))
      VStack(alignment: .leading, spacing: 12) {
        if settings.dictationEnabled {
          hint("waveform", shortcutHint)
        }
        TextField(L("在这里试一试…", "Try it here…"), text: $tryItText, axis: .vertical)
          .font(.system(size: 19))
          .textFieldStyle(.plain)
          .focused($tryItFocused)
          .lineLimit(3...5)
          .padding(20)
          .cardSurface()
          .overlay {
            RoundedRectangle(cornerRadius: Metrics.cardRadius)
              .strokeBorder(tryItFocused ? Color.accentColor.opacity(0.65) : .clear, lineWidth: 1.5)
              .allowsHitTesting(false)
          }
          .onAppear { tryItFocused = true }
        if !tryItText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          StatusPill(text: L("输入正常，可以开始使用了", "Looking good — you’re all set"), color: .ok, symbol: "checkmark")
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
        } else if settings.dictationEnabled {
          let history = settings.persistHistoryToDisk ? L("记录保存在本机", "History saved locally") : L("记录仅本次运行可见", "History for this session only")
          Text("\(settings.activeASRDisplayName) · \(settings.audioDestination) · \(history)")
            .font(.rowDetail).foregroundStyle(.secondary)
        }
      }
      .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: tryItText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      .frame(maxWidth: 556)
      hint("arrow.counterclockwise", L("想再走一遍？在「通用」里打开设置向导。", "Reopen the setup guide at any time in General."))
    }
  }

  private var shortcutHint: String {
    guard coordinator.micAuthStatus == .authorized else { return L("听写还需要麦克风权限。", "Dictation still needs microphone permission.") }
    guard let key = activeKey else { return L("快捷键已被占用，请更换后再试。", "Choose an available shortcut to try dictation.") }
    let name = key.displayString
    switch settings.effectiveTrigger(for: key) {
    case .hold:
      return L("也可以按住 \(name) 说话，松开结束。", "Or hold \(name) to speak and release to finish.")
    case .toggle:
      return L("也可以按 \(name) 开始说话，再按一次结束。", "Or press \(name) to speak and press again to finish.")
    case .smart:
      return L("也可以按住 \(name) 说话，或轻按一次开始、再按结束。", "Or hold \(name) to speak, or tap once to start and again to stop.")
    }
  }

  private func proceed() {
    guard canProceed else { return }
    error = nil
    switch step {
    case .inputMethod where imkState != .ready || !running:
      runIMKInstall()
    case .models:
      let accounts = draft.applying(to: settings).requiredSpeechAccounts
      if accounts.contains(.invalid) {
        error = L("服务地址无效，请先在「语音识别」中修改。", "Update the service address in Speech Recognition first.")
      } else if accounts.contains(where: { KeychainStore.get($0).isEmpty }) {
        error = L("未读取到密钥，请先填写或检查钥匙串权限。", "Enter your service key or check Keychain access.")
      } else {
        route.advance()
      }
    case .permissions:
      switch coordinator.micAuthStatus {
      case .authorized: enableDictation()
      case .notDetermined:
        requestingMic = true
        Task {
          await coordinator.requestMicrophonePermission()
          requestingMic = false
          if coordinator.micAuthStatus == .authorized { enableDictation() }
        }
      default: SystemLinks.openMicrophonePrivacy()
      }
    case .practice: finishOnboarding()
    default: route.advance()
    }
  }

  private func enableDictation() {
    guard nav.showOnboarding, step == .permissions, canProceed else { return }
    var proposal = draft.applying(to: settings)
    proposal.dictationEnabled = true
    coordinator.updateSettings { $0 = proposal }
    guard settings.dictationEnabled, SpeechGuideDraft(settings: settings) == SpeechGuideDraft(settings: proposal) else {
      error = coordinator.storageError
      return
    }
    route.advance()
  }

  private func refreshInputMethod() {
    imkState = RimeConfigManager.shared.imkInstallState()
    running = RimeConfigManager.shared.inputMethodPID() != nil
    if imkState == .ready && running { installError = nil }
  }

  private func refreshStatuses() {
    refreshInputMethod()
    updater.refreshLocalInfo()
    coordinator.refreshSystemStatus()
    if step == .models || step == .permissions {
      qwenModels.refresh()
      appleSpeech.refresh()
    }
  }

  private func runIMKInstall() {
    guard !installingIMK else { return }
    installingIMK = true
    installError = nil
    DispatchQueue.global(qos: .userInitiated).async {
      let res = RimeConfigManager.shared.installAndEnableEmbeddedIMK()
      DispatchQueue.main.async {
        installingIMK = false
        switch res {
        case .success(let state):
          imkState = state
          refreshInputMethod()
          if state != .ready {
            installError = L("请点击「系统设置」在输入法列表中勾选小飞鼠", "Click Settings to enable Momonga in macOS Input Sources")
          }
        case .failure(let err):
          installError = err.localizedDescription
        }
      }
    }
  }

  private func finishOnboarding() {
    if !settings.hasCompletedOnboarding {
      coordinator.updateSettings { $0.hasCompletedOnboarding = true }
      guard settings.hasCompletedOnboarding else {
        error = coordinator.storageError
        return
      }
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
