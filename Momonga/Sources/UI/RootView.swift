import AppKit
import Carbon
import AVFoundation
import Combine
import SwiftUI

struct StudioRootView: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var developer = DeveloperModel.shared
  @Environment(\.displayScale) private var displayScale

  static func microphoneRefresh(in center: NotificationCenter, status: @escaping () -> AVAuthorizationStatus)
    -> some Publisher<AVAuthorizationStatus, Never> {
    center.publisher(for: NSApplication.didBecomeActiveNotification).map { _ in status() }
  }

  var body: some View {
    let px = 1 / max(displayScale, 1)
    HStack(spacing: 0) {
      Sidebar(coordinator: coordinator, nav: nav)
        .frame(width: Metrics.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(SidebarVibrancy().ignoresSafeArea(.all, edges: .top))

      Rectangle()
        .fill(Color.hairline)
        .frame(width: px)
        .ignoresSafeArea(.all, edges: .top)

      detail
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .clipped()
        .background(Color.canvas.ignoresSafeArea())
    }
    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .leading)
    .buttonBorderShape(.capsule)
    .disabled(coordinator.applyingConfiguration)
    .overlay {
      if coordinator.applyingConfiguration {
        ProgressView(L("正在应用设置…", "Applying settings…"))
          .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
      }
    }
    .alert(L("存储错误", "Storage Error"), isPresented: Binding(
      get: { coordinator.storageError != nil },
      set: { if !$0 { coordinator.storageError = nil } }
    )) {
      Button(L("好", "OK")) { coordinator.storageError = nil }
    } message: { Text(coordinator.storageError ?? "") }
    .toolbar(removing: .title)
    .environment(\.locale, l10n.locale)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .onReceive(Self.microphoneRefresh(in: .default, status: AudioRecorder.authorizationStatus)) { status in
      if coordinator.micAuthStatus != status {
        coordinator.micAuthStatus = status
      }
    }
    .sheet(isPresented: $nav.showOnboarding) {
      OnboardingView(coordinator: coordinator, nav: nav, onStart: { InputMethodSetup.shared.start(retry: true) })
    }
    .background {
      // The developer edition's notice comes before the guide; the guide follows the answer.
      Color.clear.sheet(isPresented: $developer.showNotice) {
        DeveloperNoticeView { save in
          developer.answer(save)
          if !coordinator.settings.hasCompletedOnboarding {
            DispatchQueue.main.async { nav.openGuide(resuming: coordinator.settings) }
          }
        }
      }
    }
    .onAppear { developer.noticeIfNeeded() }
  }

  @ViewBuilder private var detail: some View {
    switch nav.selection ?? .input {
    case .input: InputMethodPage(coordinator: coordinator, nav: nav)
    case .appearance: AppearancePage(coordinator: coordinator)
    case .dictionary: DictionaryPage(coordinator: coordinator)
    case .dictation: DictationPage(coordinator: coordinator, nav: nav)
    case .general: GeneralPage(coordinator: coordinator, nav: nav)
    }
  }
}

private struct SidebarVibrancy: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let v = NSVisualEffectView()
    v.material = .sidebar
    v.blendingMode = .behindWindow
    v.state = .followsWindowActiveState
    return v
  }
  func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - Sidebar

private struct Sidebar: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @ObservedObject private var setup = InputMethodSetup.shared
  @ObservedObject private var lifecycle = AppLifecycle.shared
  @ObservedObject private var sync: ProfileSyncService
  // Observed so dictation readiness follows downloads, sign-in and saved keys.
  @ObservedObject private var models = QwenLocalModelManager.shared
  @ObservedObject private var appleSpeech = AppleSpeechModelManager.shared
  @ObservedObject private var oauth = OpenAIOAuthManager.shared
  @Namespace private var selectionNamespace
  /// Read from the system on appear and whenever input sources or the app's focus change.
  @State private var inputMethod = RimeConfigManager.IMKInstallState.ready
  @State private var needsRepair = false
  @State private var keyChanges = 0

  init(coordinator: DictationCoordinator, nav: NavigationModel) {
    _coordinator = ObservedObject(wrappedValue: coordinator)
    _nav = ObservedObject(wrappedValue: nav)
    _sync = ObservedObject(wrappedValue: coordinator.profileSync)
  }

  private var activePage: StudioPage { nav.selection ?? .input }

  private var notice: SidebarNotice? {
    _ = keyChanges
    #if MOMONGA_TESTS
    if let pinned = SidebarNotice.testPinned { return pinned }
    #endif
    return SidebarNotice.current(inputMethod: inputMethod, needsRepair: needsRepair,
                                 dictation: .dictation(coordinator), syncFailing: sync.status.problem != nil,
                                 update: lifecycle.updateOutcome)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      SidebarBrandLockup(cinema: nav.logoCinema)

      ScrollView(.vertical, showsIndicators: false) {
        sidebarItems
        .padding(.horizontal, SidebarItemRow.inset)
        .padding(.bottom, 12)
      }

      Spacer(minLength: 0)

      // Only real problems, each a click away from the page that fixes it. Nothing when all is well.
      if let notice {
        SidebarNoticeRow(notice: notice) { open(notice.page) }
          .transition(.opacity)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .animation(.easeOut(duration: 0.2), value: notice)
    .onAppear(perform: refreshInputMethod)
    .onReceive(Self.inputMethodChanges()) { _ in refreshInputMethod() }
    .onChange(of: setup.phase) { _, _ in refreshInputMethod() }
    .onReceive(NotificationCenter.default.publisher(for: KeychainStore.didChange).receive(on: RunLoop.main)) { _ in
      keyChanges &+= 1
    }
  }

  private var sidebarItems: some View {
    VStack(alignment: .leading, spacing: 3) {
      ForEach(StudioPage.allCases) { page in
        SidebarItemRow(
          page: page,
          label: page.label,
          selected: activePage == page,
          showBadgeDot: page == .general && UpdateListState.showsSidebarDot(updater.availableUpdateKinds),
          namespace: selectionNamespace
        ) {
          withAnimation(.snappy(duration: 0.22, extraBounce: 0.0)) { nav.selection = page }
        }
      }
    }
  }

  private func open(_ page: StudioPage) {
    if page == .dictation {
      nav.showDictationSettings()
    } else {
      withAnimation(.snappy(duration: 0.22, extraBounce: 0.0)) { nav.selection = page }
    }
  }

  private func refreshInputMethod() {
    inputMethod = RimeConfigManager.shared.imkInstallState()
    needsRepair = SidebarNotice.needsRepair(setup.phase, repair: InputMethodInstaller.lastRepair)
  }

  /// The system confirmation may arrive while the window is open, or in System Settings.
  private static func inputMethodChanges() -> AnyPublisher<Void, Never> {
    DistributedNotificationCenter.default()
      .publisher(for: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String))
      .map { _ in () }
      .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).map { _ in () })
      .receive(on: DispatchQueue.main)
      .eraseToAnyPublisher()
  }
}

struct SidebarItemRow: View {
  /// The rows' inset from the sidebar's edges.
  static let inset: CGFloat = 10

  let page: StudioPage
  let label: String
  let selected: Bool
  var showBadgeDot: Bool = false
  let namespace: Namespace.ID
  let action: () -> Void

  @State private var hovering = false
  @Environment(\.colorScheme) private var scheme
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    let px = 1 / max(displayScale, 1)
    Button(action: action) {
      HStack(spacing: 9) {
        Image(systemName: page.symbol)
          .font(.system(size: 13.5, weight: selected ? .medium : .regular))
          .foregroundStyle(selected ? Color.primary : (hovering ? Color.primary.opacity(0.82) : Color.secondary))
          .frame(width: 18, alignment: .center)

        Text(label)
          .font(.system(size: 13, weight: selected ? .medium : .regular))
          .foregroundStyle(selected ? Color.primary : (hovering ? Color.primary.opacity(0.88) : Color.primary.opacity(0.76)))
          .lineLimit(1)

        Spacer(minLength: 0)

        if showBadgeDot {
          Circle()
            .fill(Color.danger)
            .frame(width: 6, height: 6)
            .padding(.trailing, 2)
        }
      }
      .padding(.horizontal, 11)
      .frame(height: 34)
      .background {
        if selected {
          Capsule(style: .circular)
            .fill(scheme == .dark ? Color.white.opacity(0.115) : Color.white.opacity(0.86))
            .overlay(
              Capsule(style: .circular).strokeBorder(
                scheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.065),
                lineWidth: px
              )
            )
            .shadow(color: scheme == .light ? .black.opacity(0.045) : .clear, radius: 2, y: 0.5)
            .matchedGeometryEffect(id: "sidebarSelection", in: namespace)
        } else if hovering {
          Capsule(style: .circular)
            .fill(scheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.04))
        }
      }
      .contentShape(Capsule(style: .circular))
    }
    .buttonStyle(.plain)
    .onHover { over in
      withAnimation(.easeOut(duration: 0.12)) { hovering = over }
    }
    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
  }
}

/// The one problem the sidebar's bottom line reports, most urgent first, and the page that
/// fixes it. Nil when everything works.
struct SidebarNotice: Equatable {
  let text: String
  let tone: StatusLine.Tone
  let page: StudioPage

  #if MOMONGA_TESTS
  /// Offscreen renders pin the line, including states this Mac can't reach, such as an engine
  /// that needs a newer macOS.
  nonisolated(unsafe) static var testPinned: SidebarNotice?

  /// Every line the sidebar can show, in its order, from the code that picks it. The download is
  /// at 100% and the version long, the widest each gets. Width checks and renders use these.
  static func testEveryLine() -> [(state: String, notice: SidebarNotice)] {
    func current(_ inputMethod: RimeConfigManager.IMKInstallState = .ready, repair: Bool = false,
                 sync: Bool = false, update: AppUpdate.Outcome? = nil) -> SidebarNotice {
      Self.current(inputMethod: inputMethod, needsRepair: repair, dictation: nil, syncFailing: sync, update: update)!
    }
    func dictation(conflicts: Int = 0, microphone: AVAuthorizationStatus = .authorized,
                   _ readiness: DictationReadiness = .ready) -> SidebarNotice {
      Self.dictation(conflicts: conflicts, of: 2, microphone: microphone, readiness: readiness)!
    }
    return [
      ("repair", current(repair: true)),
      ("off", current(.installedDisabled)),
      ("someKeysTaken", dictation(conflicts: 1)),
      ("keysTaken", dictation(conflicts: 2)),
      ("microphone", dictation(microphone: .denied)),
      ("speechKey", dictation(.needsKey(.recognition))),
      ("polishKey", dictation(.needsKey(.polish))),
      ("signIn", dictation(.needsSignIn)),
      ("model", dictation(.needsDownload(size: "~1.7 GB"))),
      ("languagePack", dictation(.needsDownload(size: nil))),
      ("downloading", dictation(.downloading(percent: 100))),
      ("unsupported", dictation(.unsupported)),
      ("sync", current(sync: true)),
      ("updated", current(update: .updated(version: "2.10.10"))),
      ("updateFailed", current(update: .restored(version: "2.10.9", reason: "disk"))),
    ]
  }
  #endif

  static func current(inputMethod: RimeConfigManager.IMKInstallState, needsRepair: Bool,
                      dictation: SidebarNotice?, syncFailing: Bool,
                      update: AppUpdate.Outcome?) -> SidebarNotice? {
    if needsRepair {
      return SidebarNotice(text: L("修复小飞鼠", "Repair Momonga"), tone: .attention, page: .input)
    }
    if inputMethod != .ready {
      return SidebarNotice(text: L("启用小飞鼠", "Enable Momonga"), tone: .attention, page: .input)
    }
    if let dictation { return dictation }
    if syncFailing {
      return SidebarNotice(text: L("检查同步", "Check Sync"), tone: .attention, page: .general)
    }
    if let update {
      return SidebarNotice(text: update.succeeded ? update.message : L("更新失败", "Update Failed"),
                           tone: update.succeeded ? .ok : .attention, page: .general)
    }
    return nil
  }

  /// Dictation that is on but can't start. Off is a choice, not a problem.
  @MainActor static func dictation(_ coordinator: DictationCoordinator) -> SidebarNotice? {
    guard coordinator.settings.dictationEnabled else { return nil }
    return dictation(conflicts: coordinator.hotKeyConflicts.count, of: coordinator.settings.hotKeys.count,
                     microphone: coordinator.micAuthStatus, readiness: coordinator.readiness)
  }

  /// A shortcut another app holds comes first, then the microphone, then what the engine needs,
  /// which is only worked out when nothing before it is wrong.
  static func dictation(conflicts: Int, of keys: Int, microphone: AVAuthorizationStatus,
                        readiness: @autoclosure () -> DictationReadiness) -> SidebarNotice? {
    if conflicts > 0 {
      return SidebarNotice(text: conflicts < keys ? L("部分快捷键冲突", "Shortcut in Use") : L("快捷键冲突", "Shortcut Conflict"),
                           tone: .attention, page: .dictation)
    }
    if microphone != .authorized {
      return SidebarNotice(text: L("允许使用麦克风", "Allow Microphone"), tone: .attention, page: .dictation)
    }
    let readiness = readiness()
    switch readiness {
    case .ready: return nil
    case .downloading: return SidebarNotice(text: readiness.message, tone: .working, page: .dictation)
    default: return SidebarNotice(text: readiness.message, tone: .attention, page: .dictation)
    }
  }

  /// A failed installation or launch-time repair leaves a copy that may not work.
  static func needsRepair(_ phase: InputMethodSetup.Phase, repair: InputMethodInstaller.Repair?) -> Bool {
    if case .failed = phase { return true }
    if case .failed = repair { return true }
    return false
  }
}

struct SidebarNoticeRow: View {
  let notice: SidebarNotice
  let action: () -> Void
  @Environment(\.displayScale) private var displayScale
  @State private var hovering = false

  var body: some View {
    let px = 1 / max(displayScale, 1)
    Button(action: action) {
      VStack(spacing: 0) {
        Rectangle()
          .fill(Color.hairline)
          .frame(height: px)
          .padding(.horizontal, 14)
        HStack(spacing: 4) {
          StatusLine(tone: notice.tone, text: notice.text)
          Spacer(minLength: 6)
          Image(systemName: "chevron.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.tertiary)
            .opacity(hovering ? 1 : 0.5)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 40)
        .background(hovering ? Color.fillSubtle : Color.clear)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(L("前往“\(notice.page.label)”", "Open \(notice.page.label)"))
    .onHover { over in
      withAnimation(.easeOut(duration: 0.12)) { hovering = over }
    }
  }
}
