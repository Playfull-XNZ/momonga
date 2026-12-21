import SwiftUI

/// Keep setup edits separate from the settings window until the user confirms.
/// `target` is the scheme being set up, which may still be downloading.
struct TypingGuideDraft {
  private let initial: RimeSettingsSnapshot
  var settings: RimeSettingsSnapshot

  init(_ snapshot: RimeSettingsSnapshot = .init(), target: PinyinScheme? = nil) {
    if let target, snapshot.target != .scheme(target) {
      initial = RimeConfigManager.shared.snapshot(for: .scheme(target))
    } else { initial = snapshot }
    settings = initial
  }

  var hasChanges: Bool { settings != initial }

  /// The choices made here on top of `current`. Anything else, even a setting
  /// another Mac changed meanwhile, stays as it is.
  func applying(to current: RimeSettingsSnapshot) -> RimeSettingsSnapshot {
    var result = current
    func keep<Value: Equatable>(_ field: WritableKeyPath<RimeSettingsSnapshot, Value>) {
      if settings[keyPath: field] != initial[keyPath: field] { result[keyPath: field] = settings[keyPath: field] }
    }
    keep(\.shiftLAction)
    keep(\.shiftRAction)
    keep(\.asciiPunctuation)
    keep(\.fuzzyPinyin)
    keep(\.enableCorrection)
    keep(\.emojiEnabled)
    return result
  }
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
