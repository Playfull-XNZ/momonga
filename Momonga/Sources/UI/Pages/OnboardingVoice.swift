import AVFoundation
import SwiftUI

/// What the guide's voice page says about each part of dictation. Readiness itself comes from
/// `DictationReadiness` and `DictationStatus`; this only words it for the guide's rows.
enum GuideVoice {
  enum Step: Equatable { case allowMicrophone, microphoneSettings, download, retry, settings }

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

  /// `standIn` is true while Apple's speech covers a chosen local model that isn't on this Mac
  /// yet, and `modelProgress` is that model's download. `failed` is a download that stopped.
  /// `size` is what the local model still needs, `destination` where a cloud engine sends audio.
  static func engine(readiness: DictationReadiness, standIn: Bool, modelProgress: Double?, failed: Bool,
                     size: String?, destination: String?) -> Line {
    if failed && modelProgress == nil {
      return Line(tone: .attention, text: L("下载没有完成", "The download didn’t finish"), step: .retry,
                  stepTitle: L("重试", "Try Again"))
    }
    if standIn {
      if let modelProgress {
        let percent = Int(min(max(modelProgress, 0), 1) * 100)
        return Line(tone: .working, text: L("正在下载 \(percent)%，下载好之前先用 Apple 本机听写",
                                            "Downloading \(percent)%. Apple On-Device works until it’s done."))
      }
      return Line(tone: .info, text: L("下载好之前，先用 Apple 本机听写", "Apple On-Device works until it’s downloaded"), step: .download,
                  stepTitle: size.map { L("下载（\($0)）", "Download (\($0))") } ?? L("下载", "Download"))
    }
    switch readiness {
    case .downloading:
      return Line(tone: .working, text: readiness.message)
    case .needsDownload:
      return Line(tone: .attention, text: DictationStatus.statement(readiness, download: size), step: .download,
                  stepTitle: L("下载", "Download"))
    case .needsKey(.recognition):
      return Line(tone: .attention, text: DictationStatus.statement(readiness), step: .settings,
                  stepTitle: L("去设置", "Open Settings"))
    case .unsupported:
      return Line(tone: .attention, text: L("这台 Mac 用不了这个引擎", "This Mac can’t run it"), step: .settings,
                  stepTitle: L("更换", "Change"))
    case .ready, .needsKey(.polish), .needsSignIn:
      guard let destination else { return Line(tone: .ok, text: L("声音只在这台 Mac 上处理", "Audio stays on this Mac")) }
      return Line(tone: .ok, text: DestinationLine.audio(destination))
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
}

/// The guide's last step: turn on voice input, allow the microphone, see the engine and its
/// download, and learn or change the shortcut. Nothing is asked or downloaded until a click.
struct GuideVoicePage: View {
  @ObservedObject var coordinator: DictationCoordinator
  /// Opens 设置 › 听写 for what the guide doesn't cover: keys, sign-in, another engine.
  let openSettings: () -> Void
  @ObservedObject private var models = QwenLocalModelManager.shared
  @ObservedObject private var apple = AppleSpeechModelManager.shared
  @ObservedObject private var oauth = OpenAIOAuthManager.shared
  @State private var editingShortcut = false
  @State private var keyChanges = 0

  private var settings: AppSettings { coordinator.settings }

  var body: some View {
    let _ = keyChanges
    let enabled = settings.dictationEnabled
    let readiness = coordinator.readiness
    let key = coordinator.preferredHotKey
    let keyInUse = coordinator.hotKeyConflicts.contains(key)
    // What the model still needs, or its approximate size when the exact one isn't known.
    let size = LocalModelDownload.bytes(for: settings.qwenModelID, state: models.state(of:)).map(LocalModelDownload.text)
      ?? (models.isInstalled(settings.qwenModelID) ? nil : QwenModelOption.option(for: settings.qwenModelID)?.estimatedSize)
    let status = DictationStatus.evaluate(
      enabled: enabled, microphone: coordinator.micAuthStatus, keyInUse: keyInUse, readiness: readiness,
      key: key.displayString, trigger: settings.triggerMode, download: size, residency: false, loginItem: nil)
    VStack(spacing: 16) {
      Text(GuideStep.voice.title)
        .font(.system(size: 24, weight: .bold, design: .rounded))
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
        .accessibilityAddTraits(.isHeader)
      Card {
        ToggleRow(title: L("用语音打字", "Type with Your Voice"), detail: L("说话，文字填入光标处", "Speak, and the words appear where you type"),
                  icon: "waveform", isOn: Binding(
          get: { coordinator.settings.dictationEnabled },
          set: { on in coordinator.updateSettings { $0.dictationEnabled = on } }
        ))
        RowDivider()
        Group {
          row(icon: "mic", title: L("麦克风", "Microphone"), GuideVoice.microphone(coordinator.micAuthStatus))
          RowDivider()
          row(icon: "cpu", title: settings.engineChoice.name, engineLine(readiness, size: size))
          RowDivider()
          shortcutRow(key, inUse: keyInUse)
        }
        .dictationSetting(enabled)
      }
      VStack(spacing: 6) {
        summary(GuideVoice.summary(status, readiness: readiness, enabled: enabled))
        if !enabled {
          Text(L("不用语音？直接点“完成”。", "Don’t need it? Just click Done."))
            .font(.rowDetail)
            .foregroundStyle(.secondary)
        }
      }
    }
    .frame(maxWidth: 500)
    .onAppear {
      // Reads what is on this Mac; nothing is asked or downloaded.
      models.refresh()
      apple.refresh()
    }
    .onReceive(NotificationCenter.default.publisher(for: KeychainStore.didChange).receive(on: RunLoop.main)) { _ in
      keyChanges &+= 1
    }
  }

  private func engineLine(_ readiness: DictationReadiness, size: String?) -> GuideVoice.Line {
    let id = settings.qwenModelID
    let qwen = settings.asrProvider == .qwenMLX
    let installing = qwen && models.activeInstallModelID == id
    let failed = qwen ? models.lastError?.modelID == id : apple.lastError != nil && apple.activeInstallLocaleID == nil
    return GuideVoice.engine(
      readiness: readiness, standIn: qwen && coordinator.effectiveEngine == .appleSpeech,
      modelProgress: installing ? models.installProgress ?? 0 : nil, failed: failed, size: size,
      destination: settings.usesLocalRecognition ? nil : settings.audioDestinationDisplay)
  }

  private func row(icon: String, title: String, _ line: GuideVoice.Line) -> some View {
    GuideVoiceRow(icon: icon, title: title, tone: line.tone, text: line.text) {
      if let step = line.step, let title = line.stepTitle {
        Button(title) { perform(step) }
          .controlSize(.small)
      }
    }
  }

  private func shortcutRow(_ key: HotKeySpec, inUse: Bool) -> some View {
    // The keys are drawn; how to press them is in the line at the bottom.
    GuideVoiceRow(icon: "keyboard", title: L("快捷键", "Shortcut"),
                  tone: .attention, text: inUse ? L("已被其他应用占用", "Used by another app") : nil) {
      HStack(spacing: 8) {
        KeyCapsRow(parts: key.keyParts).fixedSize()
        Button(L("更换", "Change")) { editingShortcut = true }
          .controlSize(.small)
          .popover(isPresented: $editingShortcut, arrowEdge: .bottom) {
            HotKeyRecorderCard(coordinator: coordinator, showsTrigger: false)
              .frame(width: 420)
              .padding(14)
          }
      }
    }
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

  private func perform(_ step: GuideVoice.Step) {
    switch step {
    case .allowMicrophone: Task { await coordinator.requestMicrophonePermission() }
    case .microphoneSettings: SystemLinks.openMicrophonePrivacy()
    case .settings: openSettings()
    case .download:
      // While Apple's speech stands in, the button is for the chosen local model.
      if settings.asrProvider == .qwenMLX {
        models.install(modelID: settings.qwenModelID)
      } else {
        coordinator.downloadEngine()
      }
    case .retry:
      if settings.asrProvider == .qwenMLX {
        models.install(modelID: settings.qwenModelID)
      } else {
        apple.lastError = nil
        coordinator.downloadEngine()
      }
    }
  }
}

/// One row of the voice page: an icon, what it is, its state now, and at most one control.
private struct GuideVoiceRow<Trailing: View>: View {
  let icon: String
  let title: String
  let tone: StatusLine.Tone
  let text: String?
  @ViewBuilder var trailing: () -> Trailing

  var body: some View {
    HStack(spacing: 12) {
      RowIcon(symbol: icon)
      VStack(alignment: .leading, spacing: 3) {
        Text(title).font(.rowTitle)
        if let text { StatusLine(tone: tone, text: text) }
      }
      Spacer(minLength: 8)
      trailing()
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 9)
    .frame(minHeight: 54)
  }
}
