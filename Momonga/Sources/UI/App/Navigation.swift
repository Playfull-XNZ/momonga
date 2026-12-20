import SwiftUI

enum StudioPage: String, CaseIterable, Identifiable, Hashable {
  case appearance
  case inputMethod
  case dictionary
  case recognition
  case voice
  case polish
  case home
  case general
  case experiments

  static let systemPages: [Self] = [.general, .experiments]

  var id: String { rawValue }

  /// Short label used in the sidebar and the Go menu.
  var label: String {
    switch self {
    case .appearance: return L("外观", "Appearance")
    case .inputMethod: return L("拼音与按键", "Pinyin & Keys")
    case .dictionary: return L("个人词典", "Personal Dictionary")
    case .home: return L("听写记录", "History")
    case .voice: return L("快捷键与输入", "Shortcuts & Input")
    case .recognition: return L("语音识别", "Speech Recognition")
    case .polish: return L("AI 整理", "AI Polish")
    case .general: return L("通用", "General")
    case .experiments: return L("实验性功能", "Experiments")
    }
  }

  var symbol: String {
    switch self {
    case .appearance: return "paintbrush"
    case .inputMethod: return "keyboard"
    case .dictionary: return "character.book.closed"
    case .home: return "clock"
    case .voice: return "command"
    case .recognition: return "waveform.and.mic"
    case .polish: return "sparkles"
    case .general: return "gearshape"
    case .experiments: return "flask"
    }
  }
}

@MainActor
final class NavigationModel: ObservableObject {
  @Published var selection: StudioPage? = .appearance
  @Published var showOnboarding: Bool = false
  @Published var onboardingStep: Int = 0
  @Published private(set) var dictationScrollTrigger = 0

  func openGuide(resuming settings: AppSettings? = nil) {
    let saved = settings?.hasCompletedOnboarding == false ? settings?.onboardingStep : nil
    onboardingStep = saved.flatMap(GuideStep.init(rawValue:))?.rawValue ?? 0
    showOnboarding = true
  }

  func showDictationSettings() {
    if selection == .recognition { dictationScrollTrigger &+= 1 }
    selection = .recognition
  }

  let logoCinema = MomongaCinemaController()
}

/// Only operations that write configuration or install updates share the update queue.
struct UpdateControls {
  let busy: Bool
  let checking: Bool
  let blocking: Bool

  var canStartUpdate: Bool { !blocking && !checking }
  var canEditConfiguration: Bool { !busy && !checking }
}

extension WanxiangUpdateManager {
  var controls: UpdateControls {
    UpdateControls(busy: isBusy, checking: isChecking, blocking: isBlockingBusy)
  }
}
