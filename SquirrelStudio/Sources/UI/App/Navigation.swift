import SwiftUI

enum StudioPage: String, CaseIterable, Identifiable, Hashable {
  case appearance
  case inputMethod
  case dictionary
  case home
  case voice
  case recognition
  case polish
  case general

  var id: String { rawValue }

  /// Short label used in the sidebar and the Go menu.
  var label: String {
    switch self {
    case .appearance: return L("外观", "Appearance")
    case .inputMethod: return L("拼音与按键", "Pinyin & Keys")
    case .dictionary: return L("个人词典", "Dictionary")
    case .home: return L("听写记录", "History")
    case .voice: return L("快捷键", "Shortcuts")
    case .recognition: return L("语音识别", "Recognition")
    case .polish: return L("AI 整理", "AI Polish")
    case .general: return L("通用", "General")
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
    }
  }
}

@MainActor
final class NavigationModel: ObservableObject {
  @Published var selection: StudioPage? = .appearance
  @Published var showOnboarding: Bool = false
  @Published var onboardingStep: Int = 0
  let logoCinema = MomongaCinemaController()
}
