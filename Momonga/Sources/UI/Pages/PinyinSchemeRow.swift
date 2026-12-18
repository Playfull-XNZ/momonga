import SwiftUI

struct PinyinSchemeRow: View {
  var canApply = true
  var guided = false
  var pending: Binding<Bool> = .constant(false)

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @State private var choice: PinyinScheme?
  @State private var compare = false
  @State private var includeGrammar = false
  @State private var feedback: (ok: Bool, text: String)?

  private var expanded: Bool { guided || compare }
  private var selection: PinyinScheme {
    updater.switchingTo ?? choice ?? updater.activeScheme ?? .wanxiang
  }

  private func installed(_ scheme: PinyinScheme) -> Bool {
    scheme == .wanxiang ? updater.wanxiangInstalled : updater.iceInstalled
  }

  private var needsApply: Bool { !installed(selection) || selection != updater.activeScheme }
  private var offerGrammar: Bool {
    selection == .wanxiang && !installed(selection) && updater.localGrammarDate == nil
  }

  private func status(_ scheme: PinyinScheme) -> String {
    if installed(scheme) {
      return scheme == updater.activeScheme ? L("使用中", "In use") : L("已下载", "Downloaded")
    }
    // The Wanxiang base and daily tables are separate downloads.
    return scheme == .ice ? L("下载约 16 MB", "About 16 MB to download") : L("下载约 48 MB", "About 48 MB to download")
  }

  private func select(_ scheme: PinyinScheme) {
    choice = scheme
    feedback = nil
  }

  var body: some View {
    VStack(alignment: .leading, spacing: expanded ? 14 : 8) {
      if !guided { heading }
      if expanded {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 14) { options }
            .frame(minWidth: 548, idealWidth: 548)
          VStack(spacing: 10) { options }
        }
        .fixedSize(horizontal: false, vertical: true)
        .disabled(updater.isBusy)
        .transition(reduceMotion ? .identity : .opacity)
      }

      if updater.switchingTo != nil {
        HStack(spacing: 16) {
          VStack(alignment: .leading, spacing: 5) {
            Text(progressDetail).font(.rowDetail).foregroundStyle(.secondary)
            ProgressView(value: updater.activeProgress)
              .progressViewStyle(.linear)
              .controlSize(.small)
          }
          Button(L("取消", "Cancel")) { updater.cancelUpdate() }
            .disabled(updater.isCommitting)
        }
        .padding(.leading, expanded ? 0 : 38)
      } else if expanded {
        HStack(spacing: 16) {
          if offerGrammar {
            grammarToggle
          } else {
            Text(schemeHint)
              .font(.system(size: 12.5))
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          Spacer(minLength: 0)
          applyButton.controlSize(guided ? .large : .regular)
        }
        .frame(minHeight: 48)
      } else if offerGrammar {
        grammarToggle.padding(.leading, 38)
      }
      if let feedback, !feedback.ok {
        ResultLine(ok: false, text: feedback.text)
          .padding(.leading, expanded ? 0 : 38)
      } else if expanded {
        Text(L("两套方案共用个人词典，分别学习选词，随时可以切换。",
               "Both share your personal dictionary and learn separately. Switch at any time."))
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity)
      }
    }
    .padding(.horizontal, guided ? 0 : Metrics.rowInset)
    .padding(.vertical, guided ? 0 : 10)
    .onChange(of: needsApply, initial: true) { _, value in pending.wrappedValue = value }
    .onChange(of: updater.activeScheme) { _, _ in choice = nil }
    .onChange(of: updater.switchingTo) { _, target in
      feedback = target == nil ? updater.lastActionFeedback : nil
    }
  }

  private var options: some View {
    ForEach(PinyinScheme.allCases) { scheme in
      option(scheme)
    }
  }

  private func option(_ scheme: PinyinScheme) -> some View {
    let wanxiang = scheme == .wanxiang
    return GuideChoiceCard(
      symbol: wanxiang ? "doc.text" : "snowflake",
      title: scheme.title,
      status: status(scheme),
      inUse: installed(scheme) && scheme == updater.activeScheme,
      audience: wanxiang
        ? L("日常主力 · 越用越懂你", "Daily driver · adapts to you")
        : L("轻量极简 · 省空间", "Lightweight · minimal"),
      benefit: wanxiang
        ? L("自带个人上下文习惯学习、拼音纠错与每日词库更新。", "Personal context learning, typo correction, and daily dictionary updates.")
        : L("纯原生全拼、中英混输与 Emoji，体积极小部署快。", "Pure native Pinyin with English and emoji; compact and fast."),
      tradeoff: wanxiang
        ? L("不装模型也能打字；加装 384 MB 语法模型可强化长句预测。", "Works on its own; add the optional 384 MB grammar model for long sentences.")
        : L("词库版本固定不按日更新，无上下文联想与语法模型。", "Fixed dictionary without daily updates, context prediction, or grammar model."),
      selected: selection == scheme
    ) { select(scheme) }
  }

  private var grammarToggle: some View {
    Toggle(isOn: $includeGrammar) {
      VStack(alignment: .leading, spacing: 3) {
        Text(L("同时加装万象语法模型（约 384 MB · 可选）", "Include Wanxiang grammar model (~384 MB · optional)"))
          .font(.rowTitle)
          .fixedSize(horizontal: false, vertical: true)
        Text(L("为万象提供整句长句预测与上下文排序，减少翻页选词；不装也能用，稍后可在「通用」补装。",
               "Improves whole-sentence prediction and context ranking for Wanxiang. Optional—add later in General."))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .toggleStyle(.checkbox)
    .controlSize(.small)
  }

  private var schemeHint: String {
    if selection == .wanxiang && updater.localGrammarDate == nil {
      return installed(.wanxiang)
        ? L("万象 Base 已就绪，当前未装长句语法模型；需要时可在「通用」补装。",
            "Wanxiang Base is ready without the grammar model. Add it anytime in General.")
        : L("不装语法模型也能打字。需要时可在「通用」中补装。",
            "Pinyin works without the grammar model. Add it in General if needed.")
    }
    if installed(selection) {
      return selection == .wanxiang
        ? L("万象 Base 与长句语法模型均已安装，离线即可切换使用。",
            "Wanxiang Base and the grammar model are installed and ready offline.")
        : L("已安装在这台 Mac 上，切换时无需重新下载。", "Installed on this Mac. No download needed to switch.")
    }
    return L("首次下载后就能离线打字。", "Type offline after the first download.")
  }

  private var progressDetail: String {
    if updater.activeUpdateKind == .switchScheme && !updater.isCommitting {
      return L("正在切换…", "Switching…")
    }
    return updater.activePhase.isEmpty ? L("正在准备…", "Preparing…") : updater.activePhase
  }

  private var heading: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 12) {
        schemeLabel.fixedSize()
        Spacer(minLength: 0)
        controls
      }
      VStack(alignment: .leading, spacing: 8) {
        schemeLabel
        controls.padding(.leading, 38)
      }
    }
  }

  private var schemeLabel: some View {
    HStack(spacing: 12) {
      RowIcon(symbol: "character.book.closed")
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 8) {
          Text(L("拼音方案", "Pinyin Scheme")).font(.rowTitle)
          Button(compare ? L("收起", "Hide") : L("怎么选？", "Compare")) {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) { compare.toggle() }
          }
          .buttonStyle(.link)
          .font(.rowDetail)
        }
        if !compare {
          Text(status(selection)).font(.rowDetail).foregroundStyle(.secondary)
        }
      }
    }
  }

  @ViewBuilder private var controls: some View {
    if !compare {
      HStack(spacing: 10) {
        Picker(L("拼音方案", "Pinyin Scheme"), selection: Binding(get: { selection }, set: select)) {
          Text(L("万象", "Wanxiang")).tag(PinyinScheme.wanxiang)
          Text(L("雾凇", "Rime Ice")).tag(PinyinScheme.ice)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 156)
        .disabled(updater.isBusy)
        if updater.switchingTo == nil { applyButton.controlSize(.small) }
      }
    }
  }

  @ViewBuilder private var applyButton: some View {
    if needsApply {
      Button(installed(selection) ? L("切换", "Switch") : L("下载并使用", "Download & Use")) {
        feedback = nil
        updater.useScheme(selection, includeGrammar: offerGrammar && includeGrammar)
        if updater.switchingTo == nil { feedback = updater.lastActionFeedback }
      }
      .buttonStyle(.borderedProminent)
      .fixedSize()
      .disabled(!canApply || updater.isBusy || updater.isChecking)
    }
  }
}
