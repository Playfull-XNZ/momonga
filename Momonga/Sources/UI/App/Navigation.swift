import SwiftUI

enum StudioPage: String, CaseIterable, Identifiable, Hashable {
  case input
  case appearance
  case dictionary
  case dictation
  case general

  var id: String { rawValue }

  /// Short label used in the sidebar and the Go menu.
  var label: String {
    switch self {
    case .input: return L("输入", "Input")
    case .appearance: return L("外观", "Appearance")
    case .dictionary: return L("词典", "Dictionary")
    case .dictation: return L("听写", "Dictation")
    case .general: return L("通用", "General")
    }
  }

  var symbol: String {
    switch self {
    case .input: return "keyboard"
    case .appearance: return "paintbrush"
    case .dictionary: return "character.book.closed"
    case .dictation: return "waveform"
    case .general: return "gearshape"
    }
  }
}

/// Where the window opens for a request from the input menu, the command line, a dictation card or an older version.
enum StudioLink: Equatable {
  case page(StudioPage)
  case history

  init?(_ raw: String) {
    if let page = StudioPage(rawValue: raw) {
      self = .page(page)
      return
    }
    // Names used by 1.x, whose input method can still be running during an update.
    switch raw {
    case "history", "home": self = .history
    case "inputMethod": self = .page(.input)
    case "recognition", "voice", "polish": self = .page(.dictation)
    case "experiments": self = .page(.general)
    default: return nil
    }
  }
}

@MainActor
final class NavigationModel: ObservableObject {
  @Published var selection: StudioPage? = .input
  /// Set when something asks for the dictation history. The 听写 page shows it and clears the flag.
  @Published var historyRequested = false
  @Published var showOnboarding: Bool = false
  @Published var onboardingStep: Int = 0
  @Published private(set) var dictationScrollTrigger = 0

  func open(_ link: StudioLink) {
    switch link {
    case .page(let page): selection = page
    case .history:
      selection = .dictation
      historyRequested = true
    }
  }

  func showHistory() { open(.history) }

  func openGuide(resuming settings: AppSettings? = nil) {
    let saved = settings?.hasCompletedOnboarding == false ? settings?.onboardingStep : nil
    onboardingStep = saved.flatMap(GuideStep.init(rawValue:))?.rawValue ?? 0
    showOnboarding = true
  }

  func showDictationSettings() {
    if selection == .dictation { dictationScrollTrigger &+= 1 }
    selection = .dictation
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
