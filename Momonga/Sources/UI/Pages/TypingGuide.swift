import SwiftUI

/// Keep setup edits separate from the settings window until the user confirms.
struct TypingGuideDraft {
  private let initial: RimeSettingsSnapshot
  private let baseline: RimeSettingsSnapshot
  var settings: RimeSettingsSnapshot

  init(_ snapshot: RimeSettingsSnapshot = .init(), target: PinyinScheme? = nil, pending: TypingChanges? = nil) {
    if let target, snapshot.target != .scheme(target) {
      baseline = RimeConfigManager.shared.setupSnapshot(for: target)
    } else { baseline = snapshot }
    initial = pending?.applying(to: baseline) ?? baseline
    settings = initial
  }

  var hasChanges: Bool { settings != initial }

  var changes: TypingChanges { TypingChanges(baseline, settings) }
}

struct TypingGuide: View {
  @Binding var settings: RimeSettingsSnapshot

  var body: some View {
    VStack(spacing: 14) {
      Card {
        shift(L("左 Shift", "Left Shift"), $settings.shiftLAction)
        RowDivider()
        shift(L("右 Shift", "Right Shift"), $settings.shiftRAction)
      }
      if settings.supportsPinyinOptions {
        PinyinOptionsCard(settings: $settings)
      }
    }
    .frame(maxWidth: 560)
  }

  private func shift(_ title: String, _ action: Binding<AsciiSwitchAction>) -> some View {
    FieldRow(title: title, detail: example(action.wrappedValue), controlWidth: 190) {
      Picker(title, selection: action) {
        ForEach(AsciiSwitchAction.allCases) { option in
          Text(option.displayName).tag(option)
        }
      }
      .labelsHidden()
    }
  }

  private func example(_ action: AsciiSwitchAction) -> String {
    switch action {
    case .commitCode: L("输入 nihao，再切到英文", "Insert nihao and switch to English")
    case .commitText: L("输入所选候选词，如「你好」，再切到英文", "Insert the selected word, e.g. 你好, and switch to English")
    case .inlineAscii: L("临时改用英文，回车输入 nihao 后回到中文", "Use English until Return inserts nihao, then resume Chinese")
    case .clear: L("丢弃 nihao，再切到英文", "Discard nihao and switch to English")
    case .noop: L("继续选词，保持中文输入", "Keep choosing a Chinese candidate")
    }
  }
}
