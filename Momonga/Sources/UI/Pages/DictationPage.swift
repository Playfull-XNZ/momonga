import AppKit
import AVFoundation
import SwiftUI

/// Places on the 听写 page that the status line can bring into view.
enum DictationAnchor: Hashable { case recognition, shortcuts, polish }

/// 听写: the switch, recognition, the start shortcut, the microphone, AI polish and the history,
/// with one 高级 at the bottom. The history opens as a detail inside the page.
struct DictationPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @State private var showingHistory: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(coordinator: DictationCoordinator, nav: NavigationModel) {
    _coordinator = ObservedObject(wrappedValue: coordinator)
    _nav = ObservedObject(wrappedValue: nav)
    // A request that selected this page shows the history in the first frame.
    _showingHistory = State(initialValue: nav.historyRequested)
  }

  var body: some View {
    Group {
      if showingHistory {
        DictationHistory(coordinator: coordinator) { show(history: false) }
          .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
      } else {
        DictationSettingsList(coordinator: coordinator, nav: nav) { show(history: true) }
          .transition(.opacity)
      }
    }
    .onChange(of: nav.historyRequested, initial: true) { _, requested in
      guard requested else { return }
      show(history: true)
      nav.historyRequested = false
    }
    .onChange(of: nav.dictationScrollTrigger) { _, _ in show(history: false) }
  }

  private func show(history: Bool) {
    guard history != showingHistory else { return }
    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { showingHistory = history }
  }
}

private struct DictationSettingsList: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  let openHistory: () -> Void
  // Recognition and polish each keep one pending address edit, shared with their 高级 rows.
  @State private var speechEndpoint = EndpointDraft()
  @State private var polishEndpoint = EndpointDraft()
  @State private var target: DictationAnchor?

  var body: some View {
    let enabled = coordinator.settings.dictationEnabled
    ScrollViewReader { proxy in
      Page(title: L("听写", "Dictation"), scrollToTopTrigger: nav.dictationScrollTrigger) {
        DictationSwitchCard(coordinator: coordinator) { target = $0 }
        Group {
          RecognitionSection(coordinator: coordinator, endpoint: speechEndpoint)
            .id(DictationAnchor.recognition)
          ShortcutSection(coordinator: coordinator)
            .id(DictationAnchor.shortcuts)
          MicrophoneSection(coordinator: coordinator)
          PolishSection(coordinator: coordinator, endpoint: polishEndpoint)
            .id(DictationAnchor.polish)
          CursorContextCard(coordinator: coordinator)
        }
        .dictationSetting(enabled)
        // Saved text stays reachable while dictation is off.
        HistoryLinkSection(coordinator: coordinator, open: openHistory)
        AdvancedSection {
          DictationAdvanced(coordinator: coordinator, speech: speechEndpoint, polish: polishEndpoint)
        }
      }
      .onChange(of: target) { _, anchor in
        guard let anchor else { return }
        target = nil
        withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(anchor, anchor: .top) }
      }
    }
  }
}

/// Consent to send the text before the cursor, below the services that would get it. AI 整理 on
/// this Mac gets it without asking, so the card shows only when a cloud service would.
private struct CursorContextCard: View {
  @ObservedObject var coordinator: DictationCoordinator

  var body: some View {
    let s = coordinator.settings
    if s.hasCursorContextConsumer {
      Card {
        ToggleRow(title: L("参考光标前的文字", "Use Text Before the Cursor"),
                  detail: s.cursorContextDestination,
                  isOn: coordinator.binding(\.allowCursorContext))
      }
    }
  }
}

/// Where audio or text goes, as a footer line. Chinese gets a space before a Latin name or host,
/// the way the rest of the app writes mixed text.
enum DestinationLine {
  static func audio(_ name: String) -> String {
    L("音频会发送到\(gap(name))\(name)。", "Audio is sent to \(name).")
  }

  static func text(_ name: String) -> String {
    L("文字会发送到\(gap(name))\(name)。", "Text is sent to \(name).")
  }

  private static func gap(_ name: String) -> String {
    name.unicodeScalars.first?.isASCII == true ? " " : ""
  }
}

extension View {
  /// Dictation settings stay visible while dictation is off, greyed and inert.
  func dictationSetting(_ enabled: Bool) -> some View {
    disabled(!enabled)
      .allowsHitTesting(enabled)
      .saturation(enabled ? 1 : 0)
      .opacity(enabled ? 1 : 0.78)
  }
}

extension DictationCoordinator {
  func binding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
    Binding(
      get: { self.settings[keyPath: keyPath] },
      set: { value in self.updateSettings { $0[keyPath: keyPath] = value } }
    )
  }
}

// MARK: - Switch and status

/// The line under the dictation switch: what is true now and at most one next step. Microphone
/// access comes first, then a start key another app holds, then what recognition or polish needs.
/// The line says what is missing and its button names the step, so the two never repeat a verb.
/// The sidebar, which has no button, names the step itself (`DictationReadiness.message`).
struct DictationStatus: Equatable {
  enum Step: Equatable { case allowMicrophone, microphoneSettings, show(DictationAnchor), download, signIn, loginItems }

  /// Set once the line has said that 小飞鼠 opens at login while dictation is on. It waits
  /// until nothing more urgent needs the line.
  static let residencyKey = "dictationResidencyNoted"

  var tone: StatusLine.Tone
  var text: String
  var step: Step? = nil
  var stepTitle: String? = nil
  /// This is the one-time note about opening at login.
  var residencyNote = false

  /// `download` is the total a local model still needs, shown when that is what is missing.
  /// `residency` asks for the one-time note about opening at login, with the login item state.
  static func evaluate(enabled: Bool, microphone: AVAuthorizationStatus, keyInUse: Bool,
                       readiness: DictationReadiness, key: String, trigger: TriggerMode,
                       download: String?, residency: Bool, loginItem: LoginItem.Status?) -> DictationStatus {
    guard enabled else {
      return DictationStatus(tone: .info, text: L("打开后按 \(key) 说话，文字填入光标处",
                                                  "Turn on to speak with \(key) and type where your cursor is"))
    }
    switch microphone {
    case .authorized: break
    case .notDetermined:
      return DictationStatus(tone: .attention, text: L("需要麦克风权限", "Microphone access needed"),
                             step: .allowMicrophone, stepTitle: L("允许", "Allow"))
    default:
      return DictationStatus(tone: .attention, text: L("麦克风权限已关闭", "Microphone access is off"),
                             step: .microphoneSettings, stepTitle: L("打开系统设置", "Open System Settings"))
    }
    if keyInUse {
      return DictationStatus(tone: .attention, text: L("\(key) 已被其他应用占用", "\(key) is used by another app"),
                             step: .show(.shortcuts), stepTitle: L("更换", "Change"))
    }
    switch readiness {
    case .ready: break
    case .downloading:
      return DictationStatus(tone: .working, text: readiness.message)
    case .needsKey(let area):
      return DictationStatus(tone: .attention, text: statement(readiness),
                             step: .show(area == .recognition ? .recognition : .polish), stepTitle: L("填写", "Enter Key"))
    case .needsSignIn:
      return DictationStatus(tone: .attention, text: statement(readiness), step: .signIn,
                             stepTitle: L("使用 ChatGPT 继续", "Continue with ChatGPT"))
    case .needsDownload:
      return DictationStatus(tone: .attention, text: statement(readiness, download: download), step: .download,
                             stepTitle: L("下载", "Download"))
    case .unsupported:
      return DictationStatus(tone: .attention, text: statement(readiness), step: .show(.recognition),
                             stepTitle: L("更换", "Change"))
    }
    if residency {
      switch loginItem {
      case .needsApproval:
        return DictationStatus(tone: .info, text: L("要随登录启动，请在“登录项”中允许小飞鼠",
                                                    "Allow Momonga in Login Items to open it at login."),
                               step: .loginItems, stepTitle: L("打开登录项", "Open Login Items"), residencyNote: true)
      case .on, nil:
        return DictationStatus(tone: .info, text: L("小飞鼠会随登录启动", "Momonga now opens at login."), residencyNote: true)
      case .off:
        // Not a login item: there is nothing to note.
        break
      }
    }
    return DictationStatus(tone: .ok, text: hint(key: key, trigger: trigger))
  }

  /// What recognition or polish is missing, said as a fact. `download` is what a local model
  /// still needs; without a size, Apple's language pack is missing, so no model size applies.
  static func statement(_ readiness: DictationReadiness, download: String? = nil) -> String {
    switch readiness {
    case .needsKey(.recognition): return L("需要语音识别密钥", "Speech key needed")
    case .needsKey(.polish): return L("需要 AI 整理密钥", "Polish key needed")
    case .needsSignIn: return L("需要登录 ChatGPT", "ChatGPT sign-in needed")
    case .needsDownload(let size?): return L("需要本机模型（\(download ?? size)）", "On-device model needed (\(download ?? size))")
    case .needsDownload(nil): return L("需要语言包", "Language pack needed")
    case .unsupported: return L("本机不支持所选引擎", "This Mac can't run the chosen engine")
    case .ready, .downloading: return readiness.message
    }
  }

  static func hint(key: String, trigger: TriggerMode) -> String {
    switch trigger {
    case .hold: return L("按住 \(key) 说话", "Hold \(key) to talk")
    case .smart: return L("按住 \(key) 说话，轻按可连续听写", "Hold \(key) to talk, or tap for hands-free")
    case .toggle: return L("按 \(key) 开始说话，再按一次结束", "Press \(key) to talk, and again to finish")
    }
  }
}

private struct DictationSwitchCard: View {
  @ObservedObject var coordinator: DictationCoordinator
  let show: (DictationAnchor) -> Void
  // Observed so the line follows downloads, sign-in, saved keys and the login item.
  @ObservedObject private var models = QwenLocalModelManager.shared
  @ObservedObject private var apple = AppleSpeechModelManager.shared
  @ObservedObject private var oauth = OpenAIOAuthManager.shared
  @ObservedObject private var lifecycle = AppLifecycle.shared
  @AppStorage(DictationStatus.residencyKey) private var residencyNoted = false
  @State private var noteVisible = false
  @State private var keyChanges = 0

  var body: some View {
    let _ = keyChanges
    let settings = coordinator.settings
    let key = coordinator.preferredHotKey
    let status = DictationStatus.evaluate(
      enabled: settings.dictationEnabled, microphone: coordinator.micAuthStatus,
      keyInUse: coordinator.hotKeyConflicts.contains(key), readiness: coordinator.readiness,
      key: key.displayString, trigger: settings.triggerMode,
      download: LocalModelDownload.bytes(for: settings.qwenModelID, state: models.state(of:)).map(LocalModelDownload.text),
      residency: noteVisible || (settings.dictationEnabled && !residencyNoted), loginItem: lifecycle.loginItem)
    Card {
      HStack(spacing: 14) {
        Image(systemName: settings.dictationEnabled ? "waveform" : "mic.slash.fill")
          .font(.system(size: 18, weight: .medium))
          .foregroundStyle(.white)
          .frame(width: 38, height: 38)
          .background((settings.dictationEnabled ? Color.accentColor : Color.gray).gradient,
                      in: RoundedRectangle(cornerRadius: 10, style: .continuous))
          .contentTransition(.symbolEffect(.replace))
          .accessibilityHidden(true)
        Text(L("语音听写", "Voice Dictation"))
          .font(.system(size: 16, weight: .semibold))
        Spacer(minLength: 12)
        Toggle(L("语音听写", "Voice Dictation"), isOn: Binding(
          get: { coordinator.settings.dictationEnabled },
          set: { turn(on: $0) }
        ))
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.large)
        .accessibilityValue(status.text)
      }
      .padding(.horizontal, Metrics.rowInset)
      .padding(.vertical, 14)
      RowDivider(leading: 0)
      StatusLine(tone: status.tone, text: status.text, actionTitle: status.stepTitle,
                 action: status.step.map { step -> () -> Void in { perform(step) } })
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 9)
        .frame(minHeight: 42)
    }
    .onReceive(NotificationCenter.default.publisher(for: KeychainStore.didChange).receive(on: RunLoop.main)) { _ in
      keyChanges &+= 1
    }
    // Once the note has been on screen it stays for this visit and doesn't come back.
    .onChange(of: status.residencyNote, initial: true) { _, shown in
      guard shown, !residencyNoted else { return }
      noteVisible = true
      residencyNoted = true
    }
  }

  private func turn(on: Bool) {
    coordinator.updateSettings { $0.dictationEnabled = on }
    if !on { noteVisible = false }
  }

  private func perform(_ step: DictationStatus.Step) {
    switch step {
    case .allowMicrophone: Task { await coordinator.requestMicrophonePermission() }
    case .microphoneSettings: SystemLinks.openMicrophonePrivacy()
    case .show(let anchor): show(anchor)
    case .signIn: oauth.startSignIn()
    case .loginItems: SystemLinks.openLoginItems()
    case .download:
      // The readiness line describes the engine that would run: the chosen local model, or
      // Apple's speech and its language.
      if coordinator.effectiveEngine == .qwenMLX {
        models.install(modelID: coordinator.settings.qwenModelID)
      } else {
        apple.install(localeID: coordinator.settings.appleSpeechLocale)
      }
    }
  }
}

// MARK: - History

private struct HistoryLinkSection: View {
  @ObservedObject var coordinator: DictationCoordinator
  let open: () -> Void
  @State private var confirmStop = false

  var body: some View {
    let settings = coordinator.settings
    let count = coordinator.history.count
    let saved = coordinator.savedHistoryCount
    Card {
      LinkRow(title: L("听写记录", "Dictation History"),
              value: L("\(count) 条", count == 1 ? "1 entry" : "\(count) entries"), action: open)
      RowDivider()
      ToggleRow(
        title: L("保存最近 \(settings.maxHistoryCount) 条", "Keep the Last \(settings.maxHistoryCount)"),
        detail: settings.persistHistoryToDisk
          ? L("已保存 \(saved) 条，只存在这台 Mac 上", saved == 1 ? "1 saved, on this Mac only" : "\(saved) saved, on this Mac only")
          : L("记录只保留到退出小飞鼠", "Entries are kept until you quit Momonga"),
        isOn: Binding(
          get: { coordinator.settings.persistHistoryToDisk },
          set: { keep in
            if keep || coordinator.savedHistoryCount == 0 {
              coordinator.updateSettings { $0.persistHistoryToDisk = keep }
            } else {
              confirmStop = true
            }
          }
        )
      )
    }
    .alert(L("不再保存听写记录？", "Stop Saving Dictation History?"), isPresented: $confirmStop) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("删除并停止保存", "Delete and Stop Saving"), role: .destructive) {
        coordinator.updateSettings { $0.persistHistoryToDisk = false }
        coordinator.deleteSavedHistory()
      }
    } message: {
      Text(L("已保存的 \(saved) 条记录会从这台 Mac 删除，列表保留到退出小飞鼠。",
             "The \(saved) saved entries will be deleted from this Mac. The list stays until you quit Momonga.")
        + (DeveloperArchive.shared.edition == .developer
          ? L("开发者版保存的录音和识别结果也一并删除。", " The recordings and text kept by the Developer edition are deleted too.") : ""))
    }
  }
}
