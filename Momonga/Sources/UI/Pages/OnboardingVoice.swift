import AVFoundation
import SwiftUI

/// What the guide's voice page says about each part of dictation. Readiness itself comes from
/// `DictationReadiness` and `DictationStatus`; this only words it for the guide's rows.
enum GuideVoice {
  enum Step: Equatable { case allowMicrophone, microphoneSettings, settings, keyboardSettings }

  struct Line: Equatable {
    var tone: StatusLine.Tone
    var text: String
    var step: Step? = nil
    var stepTitle: String? = nil
  }

  static func microphone(_ status: AVAuthorizationStatus) -> Line {
    switch status {
    case .authorized: return Line(tone: .ok, text: L("已允许", "Allowed"))
    case .notDetermined:
      return Line(tone: .attention, text: L("还没允许", "Not allowed yet"), step: .allowMicrophone, stepTitle: L("允许", "Allow"))
    default:
      return Line(tone: .attention, text: L("已关闭", "Turned off"), step: .microphoneSettings,
                  stepTitle: L("打开系统设置", "Open System Settings"))
    }
  }

  /// The line at the bottom: ready with the key to press, or the first thing still missing.
  /// Polish problems have no row of their own, so only they bring a button here.
  static func summary(_ status: DictationStatus, readiness: DictationReadiness, enabled: Bool) -> Line {
    guard enabled else { return Line(tone: .info, text: status.text) }
    if status.tone == .ok { return Line(tone: .ok, text: L("准备好了，", "All set. ") + status.text) }
    switch (readiness, status.step) {
    case (.needsKey(.polish), .show), (.needsSignIn, .signIn):
      return Line(tone: status.tone, text: status.text, step: .settings, stepTitle: L("去设置", "Open Settings"))
    default:
      return Line(tone: status.tone, text: status.text)
    }
  }

  /// All the page says once voice input is on: one line with the first thing missing and its
  /// button, or that it is ready. `extra` would improve it but isn't needed: the system's own
  /// use of the 🌐 key. What the engine needs is for the next step.
  static func lines(_ status: DictationStatus, microphone mic: AVAuthorizationStatus, readiness: DictationReadiness,
                    keyInUse: Bool, globeBusy: Bool) -> (main: Line, extra: Line?) {
    var main = summary(status, readiness: readiness, enabled: true)
    guard mic == .authorized else {
      let allow = microphone(mic)
      main.step = allow.step
      main.stepTitle = allow.stepTitle
      return (main, nil)
    }
    if status.tone == .ok {
      return (main, !globeBusy ? nil :
        Line(tone: .info, text: L("把系统 🌐 键设为“不执行任何操作”可避免冲突", "Set the 🌐 key to Do Nothing to avoid conflicts"),
             step: .keyboardSettings, stepTitle: L("键盘设置", "Keyboard Settings")))
    }
    if keyInUse || main.step != nil { return (main, nil) }
    return (Line(tone: .ok, text: L("麦克风好了，下一步选识别方式", "The microphone is ready. Next, choose how it listens.")), nil)
  }
}

/// The guide's voice step: the keys to hold, and one line with what is still missing. The guide's
/// main button turns voice input on. Nothing is asked or downloaded until a click.
struct GuideVoicePage: View {
  @ObservedObject var coordinator: DictationCoordinator
  /// Opens 设置 › 听写 for what the guide doesn't cover: keys, sign-in, another engine.
  let openSettings: () -> Void
  @ObservedObject private var models = QwenLocalModelManager.shared
  @ObservedObject private var apple = AppleSpeechModelManager.shared
  @ObservedObject private var oauth = OpenAIOAuthManager.shared
  @State private var editingShortcut = false
  @State private var keyChanges = 0
  @State private var globeUsage = 0
  #if MOMONGA_TESTS
  nonisolated(unsafe) static var testGlobeUsage: Int?
  #endif

  private var settings: AppSettings { coordinator.settings }

  var body: some View {
    let _ = keyChanges
    let enabled = settings.dictationEnabled
    let readiness = coordinator.readiness
    let key = coordinator.preferredHotKey
    let keyInUse = coordinator.hotKeyConflicts.contains(key)
    let status = DictationStatus.evaluate(
      enabled: enabled, microphone: coordinator.micAuthStatus, keyInUse: keyInUse, readiness: readiness,
      key: key.displayString, trigger: settings.triggerMode, download: nil, residency: false, loginItem: nil)
    VStack(spacing: 16) {
      Text(GuideStep.voice.title)
        .font(.system(size: 24, weight: .bold, design: .rounded))
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
        .accessibilityAddTraits(.isHeader)
      Text(L("不想打字时就说话，文字会填入光标处。", "Speak instead of typing. The words appear at the cursor."))
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      VStack(spacing: 10) {
        KeyCapsRow(parts: key.keyParts, size: .large).fixedSize()
        Button(L("更换快捷键", "Change Shortcut")) { editingShortcut = true }
          .buttonStyle(.link)
          .font(.rowDetail)
          .popover(isPresented: $editingShortcut, arrowEdge: .bottom) {
            HotKeyRecorderCard(coordinator: coordinator, showsTrigger: false)
              .frame(width: 420)
              .padding(14)
          }
      }
      .padding(.vertical, 22)
      if enabled {
        let lines = GuideVoice.lines(status, microphone: coordinator.micAuthStatus, readiness: readiness,
                                     keyInUse: keyInUse, globeBusy: key == .fnSpec && globeUsage != 0)
        VStack(spacing: 12) {
          summary(lines.main)
          if let extra = lines.extra { hint(extra) }
        }
      }
    }
    .frame(maxWidth: 500)
    .onAppear {
      // Reads what is on this Mac; nothing is asked or downloaded.
      models.refresh()
      apple.refresh()
      readGlobe()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in readGlobe() }
    .onReceive(NotificationCenter.default.publisher(for: KeychainStore.didChange).receive(on: RunLoop.main)) { _ in
      keyChanges &+= 1
    }
  }

  private func readGlobe() {
    #if MOMONGA_TESTS
    if let usage = Self.testGlobeUsage { globeUsage = usage; return }
    #endif
    globeUsage = DictationCoordinator.fnUsage()
  }

  private func summary(_ line: GuideVoice.Line) -> some View {
    HStack(spacing: 8) {
      Group {
        switch line.tone {
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.ok)
        case .working: ProgressView().controlSize(.small)
        case .attention: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.warn)
        case .info: Image(systemName: "info.circle").foregroundStyle(.secondary)
        }
      }
      .font(.system(size: 15))
      Text(line.text)
        .font(.system(size: 14, weight: .medium))
        .fixedSize(horizontal: false, vertical: true)
      if let step = line.step, let title = line.stepTitle {
        Button(title) { perform(step) }
          .controlSize(.small)
      }
    }
    .frame(maxWidth: .infinity, alignment: .center)
  }

  /// What would make it better, quietly: voice input already works.
  private func hint(_ line: GuideVoice.Line) -> some View {
    HStack(spacing: 8) {
      Text(line.text)
        .font(.rowDetail)
        .foregroundStyle(.secondary)
      if let step = line.step, let title = line.stepTitle {
        Button(title) { perform(step) }
          .buttonStyle(.link)
          .font(.rowDetail)
      }
    }
  }

  private func perform(_ step: GuideVoice.Step) {
    switch step {
    case .allowMicrophone: Task { await coordinator.requestMicrophonePermission() }
    case .microphoneSettings: SystemLinks.openMicrophonePrivacy()
    case .settings: openSettings()
    case .keyboardSettings: SystemLinks.openKeyboardSettings()
    }
  }
}

extension DictationCoordinator {
  /// The guide's choice isn't on this Mac yet and isn't on its way.
  var guideNeedsDownload: Bool {
    guard settings.asrProvider == .qwenMLX || settings.asrProvider == .appleSpeech else { return false }
    if settings.asrProvider == .qwenMLX {
      let models = QwenLocalModelManager.shared
      return !models.isInstalled(settings.qwenModelID) && models.activeInstallModelID != settings.qwenModelID
    }
    let apple = AppleSpeechModelManager.shared
    return apple.isOSSupported && !apple.isInstalled(settings.appleSpeechLocale) && apple.activeInstallLocaleID == nil
  }

  /// Unlike `downloadEngine`, this is for the chosen model even while Apple's speech stands in.
  func downloadGuideEngine() {
    if settings.asrProvider == .qwenMLX {
      QwenLocalModelManager.shared.install(modelID: settings.qwenModelID)
    } else {
      AppleSpeechModelManager.shared.lastError = nil
      downloadEngine()
    }
  }
}

/// Where speech is recognized: on this Mac, in two ways, or by a cloud service with the user's own
/// key. Choosing downloads nothing; the guide's main button says when it will.
struct GuideEnginePage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var models = QwenLocalModelManager.shared
  @ObservedObject private var apple = AppleSpeechModelManager.shared

  private var settings: AppSettings { coordinator.settings }

  static func qwenDetail(size: String?) -> String {
    L("自动识别中英文，说完后一次出字。", "Recognizes Chinese and English by itself. The text appears when you stop.")
      + (size.map { L("要下载\($0)。", " Needs a download (\($0)).") } ?? "")
  }

  static func appleDetail(supported: Bool, installed: Bool) -> String {
    guard supported else { return L("需要 macOS 26 或更高版本。", "Needs macOS 26 or later.") }
    return L("系统自带，边说边出字。", "Built into macOS. The text appears while you speak.")
      + (installed ? L("现在就能用。", " Ready now.") : L("要下载语言包。", " Needs a language download."))
  }

  /// The services in the cloud menu. A custom one needs an address, so it is only listed for
  /// whoever set it up already.
  static func services(current: String) -> [ServiceChoice] {
    ServiceChoice.engines.filter { $0.group == .cloud || $0.group == .custom && $0.id == current }
  }

  var body: some View {
    let choice = settings.engineChoice
    let cloud = choice.group != .local
    let id = settings.qwenModelID
    let installing = models.activeInstallModelID == id
    let installed = models.isInstalled(id)
    let size = LocalModelDownload.bytes(for: id, state: models.state(of:)).map(LocalModelDownload.text)
      ?? QwenModelOption.option(for: id)?.estimatedSize
    let qwen = settings.asrProvider == .qwenMLX
    let appleReady = apple.isOSSupported && apple.isInstalled(settings.appleSpeechLocale)
    VStack(spacing: 18) {
      Text(GuideStep.engine.title)
        .font(.system(size: 24, weight: .bold, design: .rounded))
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
        .accessibilityAddTraits(.isHeader)
      Card {
        if ASRProviderKind.supportsMLX, let model = ServiceChoice.engine(id) {
          row(model.name, detail: Self.qwenDetail(size: installed || installing ? nil : size), selected: qwen,
              recommended: model.isRecommended,
              status: installing ? L("正在下载 \(Int((models.installProgress ?? 0) * 100))%", "Downloading \(Int((models.installProgress ?? 0) * 100))%") : nil) {
            coordinator.updateSettings { $0.chooseEngine(id) }
          }
          RowDivider()
        }
        row(L("Apple 本机听写", "Apple On-Device"), detail: Self.appleDetail(supported: apple.isOSSupported, installed: appleReady),
            selected: settings.asrProvider == .appleSpeech, recommended: false, status: nil) {
          coordinator.updateSettings { $0.chooseEngine("apple") }
        }
        .disabled(!apple.isOSSupported)
        RowDivider()
        cloudRow(choice, selected: cloud)
        if cloud { keyRows }
      }
      Text(cloud ? DestinationLine.audio(settings.audioDestinationDisplay) + "\n"
             + L("密钥也可以以后在“听写”页填。", "You can also add the key later in Dictation.")
           : qwen && !installed && appleReady
           ? L("下载在后台进行，下载好之前先用 Apple 本机听写。", "The download runs in the background. Apple On-Device works until it’s done.")
           : L("音频只在这台 Mac 上处理。", "Audio stays on this Mac."))
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: 500)
    .onAppear {
      models.refresh()
      apple.refresh()
    }
  }

  /// One row for every cloud service. A click anywhere on it opens the list of services; nothing is
  /// chosen until the person picks one.
  private func cloudRow(_ choice: ServiceChoice, selected: Bool) -> some View {
    Menu {
      ForEach(Self.services(current: choice.id)) { service in
        Toggle(service.name, isOn: Binding(
          get: { selected && service.id == choice.id },
          set: { on in
            guard on, !(selected && service.id == choice.id) else { return }
            coordinator.updateSettings { $0.chooseEngine(service.id) }
          }
        ))
      }
    } label: {
      HStack(spacing: 12) {
        SelectionMark(selected: selected).frame(width: 16)
        VStack(alignment: .leading, spacing: 3) {
          Text(L("云端识别", "Cloud Service")).font(.rowTitle).foregroundStyle(.primary)
          Text(L("要联网，用你自己的密钥，由服务商计费。", "Needs internet and your own key. The service bills you."))
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        HStack(spacing: 4) {
          Text(selected ? choice.name : L("选择服务", "Choose"))
            .font(.rowDetail)
            .foregroundStyle(selected ? .primary : .secondary)
          Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.secondary)
        }
        .fixedSize()
      }
      .padding(.horizontal, Metrics.rowInset)
      .padding(.vertical, 11)
      .contentShape(Rectangle())
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .accessibilityLabel(L("云端识别", "Cloud Service"))
    .accessibilityValue(selected ? choice.name : L("未选择", "None"))
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  /// The key can also wait: 完成 works without it.
  @ViewBuilder private var keyRows: some View {
    ForEach(settings.requiredSpeechAccounts, id: \.self) { account in
      RowDivider()
      KeyRow(title: account == .doubaoAppKey ? "App Key" : account == .doubaoAccessKey ? "Access Key" : L("密钥", "API Key"),
             account: account, keyPage: settings.engineKeyPage)
    }
  }

  private func row(_ title: String, detail: String, selected: Bool, recommended: Bool, status: String?,
                   choose: @escaping () -> Void) -> some View {
    Button(action: choose) {
      HStack(spacing: 12) {
        SelectionMark(selected: selected).frame(width: 16)
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 6) {
            Text(title).font(.rowTitle).foregroundStyle(.primary)
            if recommended {
              Text(L("推荐", "Recommended")).font(.rowDetail).foregroundStyle(.secondary)
            }
          }
          Text(detail)
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        if let status { StatusLine(tone: .working, text: status).fixedSize() }
      }
      .padding(.horizontal, Metrics.rowInset)
      .padding(.vertical, 11)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? [.isSelected] : [])
  }
}
