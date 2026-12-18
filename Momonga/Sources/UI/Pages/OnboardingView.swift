import AVFoundation
import AppKit
import SwiftUI

enum GuideStep: Int, CaseIterable {
  case welcome, inputMethod, pinyin, dictation, microphone, models, shortcuts, practice

  var title: String {
    switch self {
    case .welcome: L("欢迎", "Welcome")
    case .inputMethod: L("输入法", "Input Method")
    case .pinyin: L("拼音方案", "Pinyin Scheme")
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
    if skipDictation && (step == .dictation || step == .microphone) {
      step = .practice
    } else {
      step = next
    }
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
  @State private var installNotice: String?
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
    _imkState = State(initialValue: RimeConfigManager.shared.imkInstallState())
    _running = State(initialValue: RimeConfigManager.shared.inputMethodPID() != nil)
  }

  private var settings: AppSettings { coordinator.settings }
  private var step: GuideStep { route.step }
  private var inSession: Bool { coordinator.isRecording || coordinator.isProcessing }
  private var downloadingModel: Bool {
    appleSpeech.activeInstallLocaleID != nil || qwenModels.activeInstallModelID != nil
  }
  private var locked: Bool { installingIMK || requestingMic || updater.isBusy || downloadingModel || inSession }
  private var hasTypedText: Bool { !tryItText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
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
    .interactiveDismissDisabled(true)
    .onAppear {
      refreshStatuses()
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
                L("完成输入法启用与拼音方案选择，并按需配置语音听写。",
                  "Enable the input method, choose a Pinyin scheme, and optionally set up voice dictation."))
        CandidatePreview(snap: .init(capsulePlacement: "inline_right"), loops: true).frame(height: 112)
      }
    case .inputMethod: inputMethod
    case .pinyin: pinyin
    case .dictation:
      VStack(spacing: 34) {
        heading(L("语音听写", "Voice Dictation"),
                L("在任意文本输入框中按下快捷键即可开始口述，识别结果将自动填入光标处。",
                  "Place the cursor in any text field, press your shortcut, and speak. Recognized text is inserted automatically."))
        GuideSpeechDemo()
        hint("slider.horizontal.3", settings.dictationEnabled
             ? L("语音听写已启用。跳过此步骤将保留当前设置。", "Dictation is enabled. Skip this step to keep your current settings.")
             : L("您也可以仅使用拼音输入，稍后可随时在“语音识别”中启用听写。", "You can use Pinyin only and enable dictation later in Speech Recognition."))
      }
    case .microphone: microphone
    case .models:
      VStack(spacing: 16) {
        heading(L("选择语音识别引擎", "Choose a Speech Recognition Engine"),
                L("离线识别可选择 Apple 本地听写或本地 MLX 模型；使用自有服务密钥可选择云端服务。",
                  "Choose Apple Dictation or a local MLX model for offline use, or Cloud with your own credentials."))
        SpeechModelGuide(settings: settings, draft: $draft) { error = nil }
      }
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
            dismissLater()
          }
          .help(L("稍后可在“通用”中重新打开设置向导。", "You can reopen the setup guide later in General."))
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
        Button((updater.wanxiangInstalled || updater.iceInstalled) ? L("暂不更改", "Skip for Now") : L("暂不下载", "Skip for Now")) {
          route.advance()
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
      } else if step == .dictation {
        Button(settings.dictationEnabled ? L("保留当前设置并跳过", "Keep Current Settings") : L("暂不启用，仅使用拼音", "Not Now, Use Pinyin Only")) {
          route.advance(skipDictation: true)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .disabled(locked)
      } else if step == .microphone && !requestingMic {
        if settings.dictationEnabled {
          if coordinator.micAuthStatus == .denied || coordinator.micAuthStatus == .restricted {
            Button(L("关闭听写并跳过", "Disable Dictation & Skip")) {
              coordinator.updateSettings { $0.dictationEnabled = false }
              route.advance(skipDictation: true)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .disabled(locked)
          } else {
            Button(L("保留当前设置并跳过", "Keep Current Settings")) {
              route.advance(skipDictation: true)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .disabled(locked)
          }
        } else {
          Button(L("暂不启用听写", "Skip Dictation")) {
            route.advance(skipDictation: true)
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .disabled(locked)
        }
      }
    }
    .padding(.horizontal, 36)
    .padding(.top, 10).padding(.bottom, 32)
  }

  private var actionTitle: String {
    switch step {
    case .welcome: return L("开始设置", "Get Started")
    case .inputMethod:
      if installingIMK {
        switch imkState {
        case .notInstalled: return L("正在安装…", "Installing…")
        case .installedDisabled: return L("正在启用…", "Enabling…")
        case .ready: return L("正在切换…", "Switching…")
        }
      }
      switch imkState {
      case .notInstalled: return L("安装并启用", "Install and Enable")
      case .installedDisabled: return L("启用输入法", "Enable Input Method")
      case .ready: return running ? L("继续", "Continue") : L("切换至小飞鼠", "Switch to Momonga")
      }
    case .pinyin: return L("继续", "Continue")
    case .dictation:
      return settings.dictationEnabled ? L("重新配置听写", "Reconfigure Dictation") : L("启用语音听写", "Enable Voice Dictation")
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
    case .practice: return L("开始使用小飞鼠", "Start Using Momonga")
    }
  }

  private var canProceed: Bool {
    guard !locked else { return false }
    switch step {
    case .inputMethod: return imkState != .notInstalled || RimeConfigManager.shared.hasEmbeddedIMKArchive()
    case .pinyin: return imkState == .ready && running && !schemePending && updater.activeScheme != nil && !updater.isBusy
    case .microphone: return !inSession && coordinator.micAuthStatus != .restricted
    case .models: return localModelAvailable && !inSession
    case .shortcuts: return activeKey != nil && !inSession
    case .practice: return !inSession
    default: return true
    }
  }

  private var inputMethod: some View {
    VStack(spacing: 26) {
      GuideInputMenuArt()
      heading(L("启用小飞鼠输入法", "Enable Momonga Input Method"),
              L("启用后，请点按屏幕右上角的输入法菜单并选择“小飞鼠”。",
                "Once enabled, select Momonga from the Input menu in the menu bar."))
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
      } else if let installNotice {
        hint("keyboard", installNotice)
      } else {
        hint("checkmark.shield", L("拼音输入无需辅助功能、输入监控或麦克风权限。",
                                  "Pinyin typing does not require Accessibility, Input Monitoring, or Microphone permissions."))
      }
    }
  }

  private var inputStatus: String {
    switch imkState {
    case .notInstalled:
      return RimeConfigManager.shared.hasEmbeddedIMKArchive()
        ? L("将输入法安装至当前用户目录并切换至小飞鼠。", "Installs Momonga for the current user and switches to it.")
        : L("未找到内置输入法组件，请重新安装完整版小飞鼠。", "The embedded input method package is missing. Reinstall the full Momonga app.")
    case .installedDisabled:
      return L("已安装但尚未启用。如无法自动启用，请在“系统设置” → “键盘”中手动添加。",
               "Installed but not enabled. If automatic setup fails, add it in System Settings → Keyboard.")
    case .ready:
      return running
        ? L("输入法运行正常，可继续选择拼音方案。", "Running. You can proceed to choose a Pinyin scheme.")
        : L("已启用。请切换至小飞鼠以启动输入法。", "Enabled. Switch to Momonga to start the input method.")
    }
  }

  private var pinyin: some View {
    VStack(spacing: 26) {
      heading(L("选择拼音方案", "Choose a Pinyin Scheme"),
              L("万象拼音支持上下文学习、每日词库更新及可选语法模型；雾凇拼音精简轻量，配置简洁。",
                "Wanxiang Pinyin offers contextual learning, daily dictionary updates, and an optional grammar model; Rime Ice is lightweight and minimal."))
      PinyinSchemeGuide(canApply: imkState == .ready && running && !coordinator.isRimeDraftDirty && !inSession,
                        pending: $schemePending)
      if imkState != .ready || !running {
        hint("keyboard", L("请先在菜单栏切换至小飞鼠，或返回上一步检查安装状态。",
                           "Switch to Momonga from the menu bar, or go back to verify installation."))
      } else if coordinator.isRimeDraftDirty {
        hint("exclamationmark.circle", L("您有未部署的输入法更改。请先关闭向导并重新部署或还原更改。",
                                         "You have undeployed input method changes. Close the guide to deploy or revert them first."))
      } else if updater.isChecking {
        hint("arrow.triangle.2.circlepath", L("正在检查更新，请稍候。", "Checking for updates. Please wait."))
      }
    }
  }

  private var microphone: some View {
    VStack(spacing: 15) {
      GuideMicArt(status: coordinator.micAuthStatus)
      heading(L("麦克风权限与隐私", "Microphone Access & Privacy"),
              L("语音听写需要访问麦克风。仅在触发快捷键时开始录音，结束听写后立即停止。",
                "Dictation requires microphone access. Recording starts only when you trigger your shortcut and stops immediately when dictation ends."))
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
          privacyRow(L("录音时机", "Recording"), L("仅听写时录音，不留存音频（本地模型临时文件用后即删）", "Only while dictating; recordings are not kept (local temp files are deleted immediately)"))
          privacyRow(L("辅助功能权限", "Accessibility"), L("无需授权", "Not Required"))
          privacyRow(L("输入监控与录屏", "Input Monitoring & Screen"), L("无需授权", "Not Required"))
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
        hint("checkmark.shield", L("授权后，下一步可自由选择本地离线或云端识别引擎。",
                                   "Next, you can choose between offline on-device models or a cloud provider."))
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
      heading(L("配置听写快捷键", "Configure Dictation Shortcuts"),
              L("点按快捷键可修改或添加多个组合，并选择适合您的触发方式。",
                "Click a shortcut to change it or add additional shortcuts, then select a trigger mode."))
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

  private var practice: some View {
    VStack(spacing: 24) {
      MomongaMark(size: 72)
        .overlay(alignment: .bottomTrailing) {
          if hasTypedText {
            Image(systemName: "checkmark.circle.fill")
              .font(.system(size: 25)).foregroundStyle(.white, Color.ok)
              .offset(x: 6, y: 6)
              .transition(.scale.combined(with: .opacity))
          }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.38, bounce: 0.3), value: hasTypedText)
        .accessibilityHidden(true)
      heading(L("输入测试", "Test Input"), practiceSubtitle)
      VStack(alignment: .leading, spacing: 12) {
        if settings.dictationEnabled {
          hint("waveform", shortcutHint)
        }
        TextField(L("在此输入测试内容…", "Enter test text here…"), text: $tryItText, axis: .vertical)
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
        if hasTypedText {
          StatusPill(text: L("输入正常，已准备就绪", "Input Working — Ready to Use"), color: .ok, symbol: "checkmark")
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
        }
        if settings.dictationEnabled {
          Text(practiceDictationSummary)
            .font(.rowDetail).foregroundStyle(.secondary)
            .lineLimit(2)
        }
      }
      .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: hasTypedText)
      .frame(maxWidth: 556)
      hint("arrow.counterclockwise", L("如需重新配置，可随时在“通用”中打开设置向导。", "You can reopen the setup guide at any time in General."))
    }
  }

  private var practiceDictationSummary: String {
    var parts = [settings.activeASRDisplayName, settings.audioDestination]
    if settings.polishMode != .raw && settings.canSendPolish {
      let polishText: String
      if settings.llmProvider == .asrBuiltIn {
        let isOfficial = settings.doubaoService?.origin == ServiceEndpoint(AppSettings.defaultDoubaoEndpoint, webSocket: true)?.origin
        polishText = isOfficial ? L("随豆包云端整理", "Doubao Cloud polish") : settings.transcriptDestination
      } else {
        polishText = L("整理：\(settings.transcriptDestination)", "Polish: \(settings.transcriptDestination)")
      }
      parts.append(polishText)
    }
    let history = settings.persistHistoryToDisk ? L("记录保存在本机", "History saved locally") : L("记录仅本次运行保留", "History kept for this session only")
    parts.append(history)
    return parts.joined(separator: " · ")
  }

  private var practiceSubtitle: String {
    if updater.activeScheme != nil {
      return L("切换至小飞鼠输入法，输入 xiaofeishu 并按空格键选词。",
               "Switch to Momonga, type “xiaofeishu”, and press Space to select a candidate.")
    }
    return L("可在下方输入框中测试打字；稍后可随时在“拼音与按键”中下载万象或雾凇拼音方案。",
             "Try typing below. You can download Wanxiang or Rime Ice at any time under Pinyin & Keys.")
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

  private func proceed() {
    guard canProceed else { return }
    error = nil
    switch step {
    case .inputMethod where imkState != .ready || !running:
      runIMKInstall()
    case .microphone:
      switch coordinator.micAuthStatus {
      case .authorized:
        route.advance()
      case .notDetermined:
        requestingMic = true
        Task {
          await coordinator.requestMicrophonePermission()
          requestingMic = false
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
    case .practice: finishOnboarding()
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

  private func refreshInputMethod() {
    imkState = RimeConfigManager.shared.imkInstallState()
    running = RimeConfigManager.shared.inputMethodPID() != nil
    if imkState == .ready && running {
      installError = nil
      installNotice = nil
    }
  }

  private func refreshStatuses() {
    refreshInputMethod()
    updater.refreshLocalInfo()
    coordinator.refreshSystemStatus()
    launchAtLogin = LaunchAgentHelper.isEnabled()
    if step == .models || step == .microphone {
      qwenModels.refresh()
      appleSpeech.refresh()
    }
  }

  private func runIMKInstall() {
    guard !installingIMK else { return }
    installingIMK = true
    installError = nil
    installNotice = nil
    Task {
      let res = await Task.detached(priority: .userInitiated) {
        RimeConfigManager.shared.installAndEnableEmbeddedIMK()
      }.value
      switch res {
      case .success(let state):
        imkState = state
        if state == .ready {
          for _ in 0..<8 {
            refreshInputMethod()
            if running { break }
            try? await Task.sleep(for: .milliseconds(200))
          }
        } else {
          refreshInputMethod()
        }
        installingIMK = false
        if state != .ready {
          installNotice = L("请点按“系统设置”，在“键盘”的输入法列表中添加小飞鼠。",
                            "Click System Settings to add Momonga under Keyboard Input Sources.")
        } else if !running {
          installNotice = L("已启用输入法。请点按屏幕右上角的输入法菜单，手动切换至“小飞鼠”。",
                            "Input method enabled. Select Momonga from the Input menu in the menu bar to start it.")
        }
      case .failure(let err):
        installingIMK = false
        installError = err.localizedDescription
      }
    }
  }

  private func dismissLater() {
    if !settings.hasCompletedOnboarding && imkState != .notInstalled {
      coordinator.updateSettings { $0.hasCompletedOnboarding = true }
    }
    nav.showOnboarding = false
  }

  private func finishOnboarding() {
    if !settings.hasCompletedOnboarding {
      coordinator.updateSettings { $0.hasCompletedOnboarding = true }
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
