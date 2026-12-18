import SwiftUI

struct PinyinSchemeRow: View {
  var canApply = true

  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @State private var choice: PinyinScheme?
  @State private var includeGrammar = false
  @State private var feedback: (ok: Bool, text: String)?

  private var selection: PinyinScheme {
    updater.switchingTo ?? choice ?? updater.activeScheme ?? .wanxiang
  }

  private var installed: Bool {
    selection == .wanxiang ? updater.wanxiangInstalled : updater.iceInstalled
  }

  private var offerGrammar: Bool {
    selection == .wanxiang && !installed && updater.localGrammarDate == nil
  }

  private var detail: String {
    if updater.switchingTo != nil {
      if updater.activeUpdateKind == .switchScheme && !updater.isCommitting {
        return L("正在切换…", "Switching…")
      }
      return updater.activePhase.isEmpty ? L("正在准备…", "Preparing…") : updater.activePhase
    }
    if installed {
      return selection == updater.activeScheme ? L("使用中", "In use") : L("已下载", "Downloaded")
    }
    return selection == .ice
      ? L("精简全拼 · 约 16 MB", "Lightweight Pinyin · About 16 MB")
      : L("全拼 · 支持联想与纠错", "Pinyin with suggestions and correction")
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) {
          heading.fixedSize()
          Spacer(minLength: 0)
          controls.fixedSize()
        }
        VStack(alignment: .leading, spacing: 8) {
          heading
          controls.padding(.leading, 38)
        }
      }
      if updater.switchingTo != nil {
        ProgressView(value: updater.activeProgress)
          .progressViewStyle(.linear)
          .controlSize(.small)
          .padding(.leading, 38)
      } else if offerGrammar {
        Toggle(L("同时下载语法模型（约 384 MB）", "Include grammar model (about 384 MB)"), isOn: $includeGrammar)
          .toggleStyle(.checkbox)
          .controlSize(.small)
          .padding(.leading, 38)
      }
      if let feedback {
        ResultLine(ok: feedback.ok, text: feedback.text)
          .padding(.leading, 38)
      }
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .onChange(of: updater.activeScheme) { _, _ in choice = nil }
    .onChange(of: updater.switchingTo) { _, target in
      feedback = target == nil ? updater.lastActionFeedback : nil
    }
  }

  private var heading: some View {
    HStack(spacing: 12) {
      RowIcon(symbol: "character.book.closed")
      VStack(alignment: .leading, spacing: 2) {
        Text(L("拼音方案", "Pinyin Scheme")).font(.rowTitle)
        Text(detail)
          .font(.rowDetail)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var controls: some View {
    HStack(spacing: 10) {
      Picker(L("拼音方案", "Pinyin Scheme"), selection: Binding(
        get: { selection },
        set: {
          choice = $0
          feedback = nil
        }
      )) {
        ForEach(PinyinScheme.allCases) { scheme in
          Text(scheme == .wanxiang ? L("万象", "Wanxiang") : L("雾凇", "Rime Ice"))
            .tag(scheme)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .frame(minWidth: 144)
      .disabled(updater.isBusy)

      if updater.switchingTo != nil {
        Button(L("取消", "Cancel")) { updater.cancelUpdate() }
          .disabled(updater.isCommitting)
      } else if !installed || selection != updater.activeScheme {
        Button(installed ? L("切换", "Switch") : L("下载并使用", "Download & Use")) {
          feedback = nil
          updater.useScheme(selection, includeGrammar: offerGrammar && includeGrammar)
          if updater.switchingTo == nil { feedback = updater.lastActionFeedback }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canApply || updater.isBusy || updater.isChecking)
      }
    }
    .controlSize(.small)
  }
}
