import AVFoundation
import AppKit
import SwiftUI

struct OnboardingView: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @ObservedObject private var qwenModels = QwenLocalModelManager.shared
  @ObservedObject private var appleSpeech = AppleSpeechModelManager.shared

  @State private var step: Int = 0
  @State private var imkState: RimeConfigManager.IMKInstallState = .notInstalled
  @State private var wanxiangInstalled: Bool = false
  @State private var installingIMK = false
  @State private var installError: String?
  @State private var launchAtLogin = LaunchAgentHelper.isEnabled()
  @State private var tryItText = ""
  @FocusState private var tryItFocused: Bool

  private var settings: AppSettings { coordinator.settings }

  private enum QuickCloudProvider: String, Hashable {
    case doubao, dashscope, groq

    static func from(_ settings: AppSettings) -> QuickCloudProvider {
      switch settings.asrProvider {
      case .dashscopeRealtime: return .dashscope
      case .openAICompatible: return .groq
      default: return .doubao
      }
    }
  }

  private var stepTitles: [String] {
    [
      L("输入法", "Input Method"),
      L("语音听写", "Dictation"),
      L("快捷键", "Shortcuts"),
      L("识别与试用", "Engine & Test"),
    ]
  }

  var body: some View {
    VStack(spacing: 0) {
      headerBar
      RowDivider(leading: 0)

      ScrollView(.vertical, showsIndicators: false) {
        VStack(alignment: .leading, spacing: 18) {
          switch step {
          case 0: inputMethodStep
          case 1: voiceStep
          case 2: shortcutStep
          default: engineStep
          }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity, alignment: .leading)
      }

      RowDivider(leading: 0)
      footerBar
    }
    .frame(width: 620, height: 540)
    .background(Color.canvas)
    .buttonBorderShape(.capsule)
    .environment(\.locale, l10n.locale)
    .onAppear {
      step = min(max(nav.onboardingStep, 0), 3)
      refreshStatuses()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      refreshStatuses()
    }
    .onChange(of: nav.onboardingStep) { _, newValue in
      step = min(max(newValue, 0), 3)
    }
    .onChange(of: updater.isBusy) { _, busy in
      if !busy {
        refreshStatuses()
      }
    }
  }

  // MARK: - Top & Bottom Chrome

  private var headerBar: some View {
    HStack(spacing: 10) {
      HStack(spacing: 4) {
        ForEach(0..<4, id: \.self) { idx in
          let isCurrent = step == idx
          let isDone = idx < step
          let disabled = idx >= 2 && !settings.dictationEnabled
          Button {
            if !disabled {
              withAnimation(.snappy(duration: 0.2)) { step = idx }
            }
          } label: {
            HStack(spacing: 5) {
              ZStack {
                Circle()
                  .fill(isCurrent ? Color.accentColor : (isDone ? Color.ok.opacity(0.18) : Color.fillMedium))
                  .frame(width: 18, height: 18)
                if isDone {
                  Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.ok)
                } else {
                  Text("\(idx + 1)")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(isCurrent ? Color.white : Color.secondary)
                }
              }
              Text(stepTitles[idx])
                .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
                .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(
              Capsule(style: .circular)
                .fill(isCurrent ? Color.fillSubtle : Color.clear)
            )
            .opacity(disabled ? 0.35 : 1)
          }
          .buttonStyle(.plain)
          .disabled(disabled)
        }
      }

      Spacer(minLength: 8)

      Button(L("跳过", "Skip")) {
        finishOnboarding()
      }
      .buttonStyle(.plain)
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(.secondary)
    }
    .padding(.horizontal, 22)
    .frame(height: 50)
  }

  private var footerBar: some View {
    HStack(spacing: 10) {
      if step > 0 {
        Button(L("上一步", "Back")) {
          withAnimation(.snappy(duration: 0.2)) { step -= 1 }
        }
        .controlSize(.regular)
      }

      Spacer(minLength: 8)

      if step == 0 {
        Button(L("下一步", "Continue")) {
          withAnimation(.snappy(duration: 0.2)) { step = 1 }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
      } else if step == 1 {
        if settings.dictationEnabled {
          Button(L("下一步", "Continue")) {
            withAnimation(.snappy(duration: 0.2)) { step = 2 }
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.regular)
        } else {
          Button(L("完成", "Done")) {
            finishOnboarding()
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.regular)
        }
      } else if step == 2 {
        Button(L("下一步", "Continue")) {
          withAnimation(.snappy(duration: 0.2)) { step = 3 }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
      } else {
        Button(L("开始使用", "Get Started")) {
          finishOnboarding()
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
      }
    }
    .padding(.horizontal, 22)
    .frame(height: 56)
  }

  // MARK: - Step 1: Input Method

  private var inputMethodStep: some View {
    VStack(spacing: 20) {
      VStack(spacing: 10) {
        MomongaMark(size: 52)
        Text(L("欢迎使用小飞鼠", "Welcome to Momonga"))
          .font(.system(size: 21, weight: .semibold))
          .foregroundStyle(.primary)
        Text(L("原生中文输入法与免权限语音听写，快速完成初始配置", "Native Chinese input method & zero-permission voice dictation"))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .frame(maxWidth: .infinity)
      .padding(.top, 8)
      .padding(.bottom, 4)

      Card {
        SettingRow(
          title: L("小飞鼠输入法", "Momonga Input Method"),
          detail: imkDetailText,
          icon: "keyboard"
        ) {
          if installingIMK {
            ProgressView().controlSize(.small)
          } else {
            switch imkState {
            case .ready:
              StatusPill(text: L("已就绪", "Ready"), color: .ok, symbol: "checkmark")
            case .installedDisabled:
              HStack(spacing: 6) {
                Button(L("启用", "Enable")) {
                  runIMKInstall()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button(L("系统设置", "Settings")) {
                  RimeConfigManager.shared.openKeyboardInputSourcesSettings()
                }
                .controlSize(.small)
              }
            case .notInstalled:
              Button(L("一键安装", "Install")) {
                runIMKInstall()
              }
              .buttonStyle(.borderedProminent)
              .controlSize(.small)
              .disabled(!RimeConfigManager.shared.hasEmbeddedIMKArchive())
            }
          }
        }

        RowDivider(leading: 54)

        SettingRow(
          title: L("万象拼音与词库", "Wanxiang Pinyin & Dicts"),
          detail: wanxiangDetailText,
          icon: "character.book.closed"
        ) {
          if updater.isBusy {
            HStack(spacing: 8) {
              ProgressView(value: updater.activeProgress ?? 0)
                .progressViewStyle(.linear)
                .frame(width: 76)
              Button(L("取消", "Cancel")) {
                updater.cancelUpdate()
              }
              .disabled(updater.isCommitting)
              .controlSize(.small)
            }
          } else if wanxiangInstalled {
            StatusPill(text: L("已安装", "Installed"), color: .ok, symbol: "checkmark")
          } else {
            Button(L("一键下载", "Download")) {
              updater.startFreshWanxiangInstall()
            }
            .controlSize(.small)
          }
        }

        if let err = installError {
          RowDivider(leading: 0)
          HStack(spacing: 8) {
            ResultLine(ok: false, text: err)
            Spacer(minLength: 6)
            IconButton(symbol: "xmark", help: L("关闭提示", "Dismiss")) {
              installError = nil
            }
          }
          .padding(.horizontal, Metrics.rowInset)
          .padding(.vertical, 9)
        } else if let fb = updater.lastActionFeedback, !fb.ok {
          RowDivider(leading: 0)
          ResultLine(ok: false, text: fb.text)
            .padding(.horizontal, Metrics.rowInset)
            .padding(.vertical, 9)
        }
      }

      HStack(spacing: 6) {
        Image(systemName: "checkmark.shield")
          .font(.system(size: 11.5))
          .foregroundStyle(Color.ok)
        Text(L("全程无需辅助功能、输入监控或屏幕录制权限", "No Accessibility, Input Monitoring, or Screen Recording required"))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .center)
      .padding(.top, 4)
    }
  }

  private var imkDetailText: String {
    switch imkState {
    case .ready: return L("已安装并在系统输入源中启用", "Installed and enabled in macOS Input Sources")
    case .installedDisabled: return L("已安装，点击启用即可切换打字", "Installed; click Enable to activate")
    case .notInstalled: return L("安装到本机输入法目录并自动注册", "Installs to ~/Library/Input Methods and registers")
    }
  }

  private var wanxiangDetailText: String {
    if updater.isBusy {
      return updater.activePhase.isEmpty ? L("正在下载方案与词库…", "Downloading schema & dictionaries…") : updater.activePhase
    }
    if wanxiangInstalled {
      let ver = updater.localSchemaVersion
      if !ver.isEmpty {
        return L("已配置万象拼音（\(ver)）", "Wanxiang Pinyin ready (\(ver))")
      }
      return L("已配置万象拼音方案与词库", "Wanxiang schema and dictionaries installed")
    }
    return L("自动下载方案、词库与语言模型并部署", "Downloads schema, dictionaries, and grammar model")
  }

  // MARK: - Step 2: Voice Dictation

  private var voiceStep: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text(L("语音听写", "Voice Dictation"))
          .font(.system(size: 19, weight: .semibold))
          .foregroundStyle(.primary)
        Text(L("按住快捷键说话，松手自动将整理后的文字输入到光标处", "Hold a shortcut to speak; release to insert directly at your cursor"))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
      }

      Card {
        ToggleRow(
          title: L("启用语音听写", "Enable Voice Dictation"),
          detail: L("仅需麦克风权限，可随时在侧边栏开关", "Requires Microphone only; toggle anytime in sidebar"),
          icon: "waveform.and.mic",
          isOn: coordinator.binding(\.dictationEnabled)
        )
      }

      if settings.dictationEnabled {
        Card {
          SettingRow(
            title: L("麦克风权限", "Microphone"),
            detail: micDetailText,
            icon: "mic"
          ) {
            switch coordinator.micAuthStatus {
            case .authorized:
              StatusPill(text: L("已授权", "Allowed"), color: .ok, symbol: "checkmark")
            case .notDetermined:
              Button(L("授权", "Allow")) {
                Task { await coordinator.requestMicrophonePermission() }
              }
              .buttonStyle(.borderedProminent)
              .controlSize(.small)
            default:
              Button(L("打开系统设置", "System Settings")) {
                SystemLinks.openMicrophonePrivacy()
              }
              .controlSize(.small)
            }
          }

          RowDivider(leading: 54)

          SettingRow(
            title: L("开机启动听写", "Start Dictation at Login"),
            detail: L("登录时后台待命，随时响应听写快捷键", "Keep dictation shortcut active at login"),
            icon: "power"
          ) {
            Toggle("", isOn: $launchAtLogin)
              .toggleStyle(.switch)
              .controlSize(.small)
              .labelsHidden()
              .onChange(of: launchAtLogin) { _, on in
                LaunchAgentHelper.setEnabled(on)
              }
          }
        }
      } else {
        Text(L("仅使用拼音打字时，无需开启语音听写；点击「完成」即可直接开始使用。", "If you only need Pinyin typing, leave this off and click Done."))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 4)
      }
    }
  }

  private var micDetailText: String {
    switch coordinator.micAuthStatus {
    case .authorized: return L("已获得本机麦克风访问权限", "Microphone access granted")
    case .notDetermined: return L("用于录音进行语音识别", "Required to capture speech audio")
    default: return L("请在系统设置 › 隐私与安全性 › 麦克风中开启", "Enable in System Settings › Privacy › Microphone")
    }
  }

  // MARK: - Step 3: Dedicated Shortcut Recorder

  private var shortcutStep: some View {
    VStack(alignment: .leading, spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text(L("设置听写快捷键", "Set Dictation Shortcuts"))
          .font(.system(size: 19, weight: .semibold))
          .foregroundStyle(.primary)
        Text(L("可以添加多个快捷键，任意一个都能开始听写", "Add one or more shortcuts. Any of them can start dictation."))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
      }

      HotKeyRecorderCard(coordinator: coordinator)

      Card {
        FieldRow(
          title: L("触发方式", "Trigger Mode"),
          detail: settings.hotKeys.first(where: \.requiresHold)?.holdHint ?? L("智能模式支持长按说话、轻按锁麦", "Smart mode supports hold-to-talk and tap-to-lock"),
          controlWidth: 224
        ) {
          SegmentedControl(
            selection: settings.onlyHoldShortcuts ? .constant(.hold) : coordinator.binding(\.triggerMode),
            options: TriggerMode.allCases.map { SegmentOption($0, $0.shortTitle) },
            size: .compact,
            distribution: .fill
          )
          .disabled(settings.onlyHoldShortcuts)
        }
      }
    }
  }

  // MARK: - Step 4: Recognition Engine & Live Try It

  private var tryShortcutHint: String {
    guard let key = settings.hotKeys.first(where: { !coordinator.hotKeyConflicts.contains($0) }) else {
      return L("请返回上一步更换被占用的快捷键", "Go back and choose an available shortcut.")
    }
    if settings.effectiveTrigger(for: key) == .toggle {
      return L("按 \(key.displayString) 开始，再按一次结束", "Press \(key.displayString) to start and again to stop.")
    }
    return L("点击输入框后按住 \(key.displayString) 说话", "Click the field and hold \(key.displayString) to speak.")
  }

  private var engineStep: some View {
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 4) {
        Text(L("选择识别引擎", "Choose Speech Engine"))
          .font(.system(size: 19, weight: .semibold))
          .foregroundStyle(.primary)
        Text(L("选好后，在下方输入框用快捷键试说一句", "Use a dictation shortcut in the field below to try it out."))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
      }

      HStack(spacing: 12) {
        ChoiceTile(
          symbol: "cloud",
          title: L("云端识别", "Cloud"),
          caption: L("高准确率 · 豆包 / 百炼 / Groq", "High accuracy · Doubao / DashScope / Groq"),
          selected: !settings.asrProvider.isLocal
        ) {
          if settings.asrProvider.isLocal {
            coordinator.updateSettings { $0.asrProvider = .doubao }
          }
        }
        ChoiceTile(
          symbol: "cpu",
          title: L("本地离线", "On-Device"),
          caption: ASRProviderKind.onDeviceUnavailableReason ?? (appleSpeech.isOSSupported
            ? L("免费隐私 · 支持系统内置听写", "Free & private · Built-in Apple Speech")
            : L("免费隐私 · 音频不上传", "Free & private · Stays on Mac")),
          selected: settings.asrProvider.isLocal
        ) {
          if !settings.asrProvider.isLocal {
            let useApple = !ASRProviderKind.supportsMLX || appleSpeech.isInstalled(settings.appleSpeechLocale)
            coordinator.updateSettings {
              $0.allowCloudPolishForLocalASR = false
              $0.asrProvider = useApple ? .appleSpeech : .qwenMLX
            }
          }
        }
        .disabled(ASRProviderKind.onDeviceUnavailableReason != nil)
      }

      if settings.asrProvider.isLocal {
        if ASRProviderKind.onDeviceUnavailableReason == nil { localEngineCard }
      } else {
        cloudEngineCard
      }

      VStack(alignment: .leading, spacing: 4) {
        Text(L("音频 · ", "Audio · ") + settings.audioDestination)
        Text(L("转写文本 · ", "Transcript · ") + settings.transcriptDestination)
        Text(L("词典 · ", "Vocabulary · ") + settings.vocabularyDestination)
      }
      .font(.rowDetail)
      .foregroundStyle(.secondary)

      // Live interactive try-it box
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text(L("试一试", "Try It"))
            .font(.sectionTitle)
            .foregroundStyle(.secondary)
          Spacer(minLength: 8)
          Text(tryShortcutHint)
            .font(.rowDetail)
            .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 2)

        TextField(
          "",
          text: $tryItText,
          prompt: Text(L("在这里试试语音听写或小飞鼠打字…", "Test voice dictation or Momonga typing here…")).foregroundStyle(.tertiary)
        )
        .textFieldStyle(.plain)
        .font(.system(size: 13.5))
        .focused($tryItFocused)
        .padding(.horizontal, 14)
        .frame(height: 38)
        .fieldChrome(focused: tryItFocused)
      }
    }
  }

  private var localEngineCard: some View {
    Card {
      if appleSpeech.isOSSupported {
        let appleReady = appleSpeech.isInstalled(settings.appleSpeechLocale)
        let appleSelected = settings.asrProvider == .appleSpeech
        SettingRow(
          title: L("Apple 本地听写", "Apple Dictation"),
          detail: appleReady
            ? L("macOS 系统内置 · 实时流式 · 即开即用", "Built into macOS · Live streaming · Ready now")
            : L("macOS 系统内置 · 实时流式 · 需下载语言包", "Built into macOS · Live streaming · Language pack needed"),
          icon: "apple.logo"
        ) {
          if appleSpeech.activeInstallLocaleID != nil {
            ProgressView().controlSize(.small)
          } else if appleReady {
            if appleSelected {
              StatusPill(text: L("使用中", "Active"), color: .ok, symbol: "checkmark")
            } else {
              Button(L("选用", "Use")) {
                coordinator.updateSettings { $0.asrProvider = .appleSpeech }
              }
              .controlSize(.small)
            }
          } else {
            Button(L("下载", "Download")) {
              appleSpeech.install(localeID: settings.appleSpeechLocale) {
                coordinator.updateSettings { $0.asrProvider = .appleSpeech }
              }
            }
            .controlSize(.small)
          }
        }
      }

      if ASRProviderKind.supportsMLX {
        if appleSpeech.isOSSupported { RowDivider(leading: 54) }
        qwenEngineRow
      }

      if let err = appleSpeech.lastError {
        RowDivider(leading: 0)
        HStack(spacing: 8) {
          ResultLine(ok: false, text: err)
          Spacer(minLength: 6)
          IconButton(symbol: "xmark", help: L("关闭提示", "Dismiss")) {
            appleSpeech.lastError = nil
          }
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 9)
      }
    }
  }

  @ViewBuilder private var qwenEngineRow: some View {
    let qwenID = "mlx-community/Qwen3-ASR-1.7B-4bit"
    let qwenInstalled = qwenModels.isInstalled(qwenID)
    let qwenSelected = settings.asrProvider == .qwenMLX && settings.qwenModelID == qwenID
    SettingRow(
      title: "Qwen3-ASR 1.7B (4-bit)",
      detail: qwenModels.activeInstallModelID == qwenID
        ? (qwenModels.installPhase.isEmpty ? L("正在安装…", "Installing…") : qwenModels.installPhase)
        : L("中英混输高精度 · 约 1.6 GB", "High-accuracy bilingual ZH/EN · ~1.6 GB"),
      icon: "cpu"
    ) {
      if qwenModels.activeInstallModelID == qwenID {
        HStack(spacing: 8) {
          ProgressView(value: qwenModels.installProgress ?? 0)
            .progressViewStyle(.linear)
            .frame(width: 68)
          Button(L("取消", "Cancel")) { qwenModels.cancelInstall() }
            .controlSize(.small)
        }
      } else if qwenInstalled {
        if qwenSelected {
          StatusPill(text: L("使用中", "Active"), color: .ok, symbol: "checkmark")
        } else {
          Button(L("选用", "Use")) {
            coordinator.updateSettings {
              $0.asrProvider = .qwenMLX
              $0.qwenModelID = qwenID
            }
          }
          .controlSize(.small)
        }
      } else {
        Button(L("安装", "Install")) {
          qwenModels.install(modelID: qwenID) {
            coordinator.updateSettings {
              $0.asrProvider = .qwenMLX
              $0.qwenModelID = qwenID
            }
          }
        }
        .controlSize(.small)
      }
    }

    if let err = qwenModels.lastError {
      RowDivider(leading: 0)
      HStack(spacing: 8) {
        ResultLine(ok: false, text: err.message)
        Spacer(minLength: 6)
        IconButton(symbol: "xmark", help: L("关闭提示", "Dismiss")) {
          qwenModels.lastError = nil
        }
      }
      .padding(.horizontal, Metrics.rowInset)
      .padding(.vertical, 9)
    }
  }

  private var cloudEngineCard: some View {
    Card {
      FieldRow(title: L("服务商", "Provider"), controlWidth: 230) {
        SegmentedControl(
          selection: quickCloudBinding,
          options: [
            SegmentOption(QuickCloudProvider.doubao, L("豆包", "Doubao")),
            SegmentOption(QuickCloudProvider.dashscope, L("百炼", "DashScope")),
            SegmentOption(QuickCloudProvider.groq, "Groq"),
          ],
          size: .compact,
          distribution: .fill
        )
      }
      RowDivider()
      FieldRow(title: "API Key", controlWidth: 230) {
        SecretField(
          placeholder: L("粘贴 API Key（保存到钥匙串）", "Paste API Key (saved in Keychain)"),
          account: activeCloudKeychainAccount
        )
        .id(activeCloudKeychainAccount)
      }
      RowDivider()
      FieldRow(title: L("AI 整理", "AI Polish"), controlWidth: 230) {
        SegmentedControl(
          selection: polishModeBinding,
          options: [
            SegmentOption(PolishMode.raw, L("关闭", "Off")),
            SegmentOption(PolishMode.light, L("轻度", "Light")),
            SegmentOption(PolishMode.smart, L("智能", "Smart")),
          ],
          size: .compact,
          distribution: .fill
        )
      }
    }
  }

  private var quickCloudBinding: Binding<QuickCloudProvider> {
    Binding(
      get: { QuickCloudProvider.from(settings) },
      set: { picked in
        coordinator.updateSettings { s in
          switch picked {
          case .doubao:
            s.asrProvider = .doubao
          case .dashscope:
            s.asrProvider = .dashscopeRealtime
          case .groq:
            s.asrProvider = .openAICompatible
            s.openAIASRPreset = .groq
            s.openAIASRBaseURL = OpenAIASRPreset.groq.defaultBaseURL
            s.openAIASRModel = OpenAIASRPreset.groq.defaultModel
          }
        }
      }
    )
  }

  private var polishModeBinding: Binding<PolishMode> {
    Binding(
      get: { settings.polishMode },
      set: { mode in
        coordinator.updateSettings { $0.switchPolishMode(to: mode) }
      }
    )
  }

  private var activeCloudKeychainAccount: KeychainAccount {
    switch settings.asrProvider {
    case .doubao: return settings.doubaoAccount(.doubaoApiKey)
    case .dashscopeRealtime: return settings.dashscopeAccount
    case .openAICompatible: return settings.compatibleASRAccount
    case .qwenMLX, .appleSpeech: return .invalid
    }
  }

  // MARK: - Actions

  private func refreshStatuses() {
    imkState = RimeConfigManager.shared.imkInstallState()
    wanxiangInstalled = RimeConfigManager.shared.isWanxiangInstalled()
    coordinator.refreshSystemStatus()
    qwenModels.refresh()
    appleSpeech.refresh()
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
    coordinator.updateSettings { $0.hasCompletedOnboarding = true }
    nav.showOnboarding = false
  }
}
