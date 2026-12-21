import SwiftUI

/// The 听写 page. Until it is rebuilt as one page, it switches between the former dictation pages.
struct DictationPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @State private var part = Part.recognition

  enum Part: CaseIterable {
    case recognition, shortcuts, polish, history

    var label: String {
      switch self {
      case .recognition: return L("语音识别", "Recognition")
      case .shortcuts: return L("快捷键", "Shortcuts")
      case .polish: return L("AI 整理", "AI Polish")
      case .history: return L("听写记录", "History")
      }
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      Picker(L("听写", "Dictation"), selection: $part) {
        ForEach(Part.allCases, id: \.self) { Text($0.label).tag($0) }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      .padding(.top, 14)
      switch part {
      case .recognition: RecognitionPage(coordinator: coordinator, nav: nav)
      case .shortcuts: VoicePage(coordinator: coordinator, nav: nav)
      case .polish: PolishPage(coordinator: coordinator, nav: nav)
      case .history: HomePage(coordinator: coordinator, nav: nav)
      }
    }
    .onChange(of: nav.historyRequested, initial: true) { _, requested in
      guard requested else { return }
      part = .history
      nav.historyRequested = false
    }
    .onChange(of: nav.dictationScrollTrigger) { part = .recognition }
  }
}
