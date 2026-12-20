import AppKit
import Carbon
import AVFoundation
import Combine
import SwiftUI

struct StudioRootView: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @Environment(\.displayScale) private var displayScale

  static func microphoneRefresh(in center: NotificationCenter, status: @escaping () -> AVAuthorizationStatus)
    -> some Publisher<AVAuthorizationStatus, Never> {
    center.publisher(for: NSApplication.didBecomeActiveNotification).map { _ in status() }
  }

  var body: some View {
    let px = 1 / max(displayScale, 1)
    HStack(spacing: 0) {
      Sidebar(coordinator: coordinator, nav: nav)
        .frame(width: 204)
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
  }

  @ViewBuilder private var detail: some View {
    switch nav.selection ?? .appearance {
    case .appearance: AppearancePage(coordinator: coordinator)
    case .inputMethod: InputMethodPage(coordinator: coordinator, nav: nav)
    case .dictionary: DictionaryPage(coordinator: coordinator)
    case .home: HomePage(coordinator: coordinator, nav: nav)
    case .voice: VoicePage(coordinator: coordinator, nav: nav)
    case .recognition: RecognitionPage(coordinator: coordinator, nav: nav)
    case .polish: PolishPage(coordinator: coordinator, nav: nav)
    case .general: GeneralPage(coordinator: coordinator, nav: nav)
    case .experiments: ExperimentsPage(coordinator: coordinator)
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
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @Namespace private var selectionNamespace

  private var activePage: StudioPage { nav.selection ?? .appearance }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // Sidebar brand header
      SidebarBrandLockup(cinema: nav.logoCinema)

      ScrollView(.vertical, showsIndicators: false) {
        VStack(alignment: .leading, spacing: 18) {
          sidebarGroup(L("输入法", "Input Method"), pages: [.appearance, .inputMethod, .dictionary])
          sidebarGroup(L("听写", "Dictation"), pages: [.recognition, .voice, .polish, .home])
          sidebarGroup(L("系统", "System"), pages: StudioPage.systemPages)
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 12)
      }

      Spacer(minLength: 0)

      let isShortcutConflict = coordinator.settings.dictationEnabled
        && !coordinator.isRecording
        && !coordinator.isProcessing
        && !coordinator.hotKeyConflicts.isEmpty
      Button {
        if isShortcutConflict {
          nav.selection = .voice
        } else {
          nav.showDictationSettings()
        }
      } label: {
        SidebarStatus(coordinator: coordinator)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(isShortcutConflict ? L("前往快捷键", "Open Shortcuts") : L("前往语音识别", "Open Speech Recognition"))
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private func sidebarGroup(_ title: String, pages: [StudioPage]) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(title)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 12)
        .padding(.bottom, 3)

      ForEach(pages) { page in
        SidebarItemRow(
          page: page,
          label: page.label,
          selected: activePage == page,
          showBadgeDot: page == .general && updater.hasAnyAvailableUpdate,
          namespace: selectionNamespace
        ) {
          withAnimation(.snappy(duration: 0.22, extraBounce: 0.0)) {
            if page == .recognition { nav.showDictationSettings() }
            else { nav.selection = page }
          }
        }
        .opacity(!coordinator.settings.dictationEnabled && (page == .voice || page == .polish) ? 0.55 : 1)
      }
    }
  }
}

private struct SidebarItemRow: View {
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

/// Show status here and route changes to the main dictation switch.
struct SidebarStatus: View {
  @ObservedObject var coordinator: DictationCoordinator
  // Observed so the status follows downloads, sign-in and saved keys.
  @ObservedObject private var models = QwenLocalModelManager.shared
  @ObservedObject private var appleSpeech = AppleSpeechModelManager.shared
  @ObservedObject private var oauth = OpenAIOAuthManager.shared
  @ObservedObject private var l10n = L10n.shared
  @Environment(\.displayScale) private var displayScale
  @State private var hovering = false
  @State private var keyChanges = 0

  init(coordinator: DictationCoordinator) { _coordinator = ObservedObject(wrappedValue: coordinator) }

  var state: (text: String, color: Color, glow: Bool) {
    if !coordinator.settings.dictationEnabled { return (L("听写已关闭", "Dictation Off"), .secondary.opacity(0.45), false) }
    if coordinator.isRecording { return (L("正在听写…", "Dictating…"), .danger, true) }
    if coordinator.isProcessing {
      let polishes = coordinator.settings.polishMode != .raw
        && coordinator.settings.llmProvider != .asrBuiltIn
      return (polishes ? L("正在整理…", "Polishing…") : L("正在识别…", "Transcribing…"), .accentColor, true)
    }
    if !coordinator.hotKeyConflicts.isEmpty {
      let partial = coordinator.hotKeyConflicts.count < coordinator.settings.hotKeys.count
      return (partial ? L("部分快捷键冲突", "Shortcut in Use") : L("快捷键冲突", "Shortcut Conflict"), .warn, true)
    }
    if coordinator.micAuthStatus != .authorized {
      return (L("需要麦克风权限", "Microphone Required"), .warn, true)
    }
    let readiness = coordinator.readiness
    return (readiness.message, readiness == .ready ? .ok : .warn, true)
  }

  var body: some View {
    let _ = keyChanges
    let s = state
    let px = 1 / max(displayScale, 1)
    VStack(spacing: 0) {
      Rectangle()
        .fill(Color.hairline)
        .frame(height: px)
        .padding(.horizontal, 14)

      HStack(spacing: 7) {
        StatusDot(color: s.color, size: 6, glow: false)
        Text(s.text)
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(coordinator.isRecording || coordinator.isProcessing || hovering ? Color.primary : Color.secondary)
          .lineLimit(1)
        Spacer(minLength: 8)
        Image(systemName: "chevron.right")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(.tertiary)
          .opacity(hovering ? 1 : 0.45)
      }
      .padding(.horizontal, 16)
      .frame(height: 40)
      .background(hovering ? Color.fillSubtle : Color.clear)
    }
    .onHover { over in
      withAnimation(.easeOut(duration: 0.12)) { hovering = over }
    }
    .onReceive(NotificationCenter.default.publisher(for: KeychainStore.didChange).receive(on: RunLoop.main)) { _ in
      keyChanges &+= 1
    }
    .animation(.easeOut(duration: 0.2), value: s.text)
  }
}

