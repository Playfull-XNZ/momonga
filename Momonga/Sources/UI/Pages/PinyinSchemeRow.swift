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
  @State private var initiatedGrammar = false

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

  private func status(_ scheme: PinyinScheme, collapsed: Bool = false) -> String {
    if installed(scheme) {
      if scheme == updater.activeScheme {
        if collapsed && scheme == .wanxiang && updater.localGrammarDate == nil {
          return L("使用中 · 未装语法模型", "In Use · No Grammar Model")
        }
        return L("使用中", "In Use")
      }
      return L("已下载", "Downloaded")
    }
    // The Wanxiang base and daily tables are separate downloads.
    return scheme == .ice ? L("需下载约 16 MB", "About 16 MB download") : L("需下载约 48 MB", "About 48 MB download")
  }

  private var isSchemeBusy: Bool {
    updater.switchingTo != nil || (updater.isBusy && updater.activeUpdateKind != .momongaApp)
  }

  private var isSchemeBlockingBusy: Bool {
    updater.switchingTo != nil || (updater.isBlockingBusy && updater.activeUpdateKind != .momongaApp)
  }

  private var canInstallGrammar: Bool {
    !needsApply && selection == .wanxiang && installed(.wanxiang) && updater.localGrammarDate == nil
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
        .disabled(updater.isBlockingBusy)
        .transition(reduceMotion ? .identity : .opacity)
      }

      if isSchemeBusy {
        HStack(spacing: 16) {
          VStack(alignment: .leading, spacing: 5) {
            Text(progressDetail).font(.rowDetail).foregroundStyle(.secondary)
            ProgressView(value: updater.activeProgress)
              .progressViewStyle(.linear)
              .controlSize(.small)
          }
          if updater.switchingTo != nil || updater.activeUpdateKind == .wanxiangGrammar || updater.activeUpdateKind == .wanxiangDicts {
            Button(L("取消", "Cancel")) { updater.cancelUpdate() }
              .controlSize(guided ? .regular : .small)
              .disabled(updater.isCommitting)
          }
        }
        .padding(.leading, expanded ? 0 : 38)
      }
      if !isSchemeBlockingBusy {
        if expanded {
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
            if canInstallGrammar {
              installGrammarButton.controlSize(guided ? .large : .regular)
            }
            applyButton.controlSize(guided ? .large : .regular)
          }
          .frame(minHeight: 48)
        } else if offerGrammar {
          grammarToggle.padding(.leading, 38)
        }
      }
      if let feedback, !feedback.ok {
        ResultLine(ok: false, text: feedback.text)
          .padding(.leading, expanded ? 0 : 38)
      } else if expanded {
        Text(L("两套方案共用个人词典，独立记录输入习惯，可随时切换。",
               "Both schemes share your personal dictionary, learn independently, and can be switched at any time."))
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
      if target == nil { feedback = updater.lastSchemeFeedback } else { feedback = nil }
    }
    .onChange(of: updater.isBusy) { _, busy in
      if !busy && initiatedGrammar {
        initiatedGrammar = false
        feedback = updater.lastActionFeedback
      }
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
        ? L("适合日常高频输入", "Recommended for daily typing")
        : L("精简轻量，占用空间小", "Lightweight with minimal footprint"),
      benefit: wanxiang
        ? L("支持上下文学习、拼音纠错及每日词库更新。", "Includes contextual learning, typo correction, and daily dictionary updates.")
        : L("支持全拼、中英混输与 Emoji，体积小巧，部署迅速。", "Supports full Pinyin, mixed English, and emoji with fast deployment."),
      tradeoff: wanxiang
        ? L("基础方案可独立使用；可选安装约 384 MB 语法模型以提升长句准确度。", "Works on its own; an optional 384 MB grammar model improves long-sentence accuracy.")
        : L("采用固定版本词库，不提供每日更新、上下文联想及语法模型。", "Uses a fixed dictionary without daily updates, contextual suggestions, or a grammar model."),
      selected: selection == scheme
    ) { select(scheme) }
  }

  private var grammarToggle: some View {
    Toggle(isOn: $includeGrammar) {
      VStack(alignment: .leading, spacing: 3) {
        Text(L("同时安装万象语法模型（可选，约 384 MB）", "Also install Wanxiang Grammar Model (optional, ~384 MB)"))
          .font(.rowTitle)
          .fixedSize(horizontal: false, vertical: true)
        Text(L("提升长句预测与上下文排序准确度。此项为可选项，稍后可在“通用”中下载。",
               "Improves long-sentence prediction and contextual ranking. You can download it later in General."))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .toggleStyle(.checkbox)
    .controlSize(.small)
  }

  private var schemeHint: String {
    if installed(selection) && selection != updater.activeScheme {
      return guided
        ? L("已安装于本机，点按右侧“切换”即可生效，或重新选择当前方案继续。",
            "Installed on this Mac. Click Switch to activate it, or select your active scheme to continue.")
        : L("已安装于本机，点按右侧“切换”即可生效。",
            "Installed on this Mac. Click Switch to activate it.")
    }
    if selection == .wanxiang && installed(.wanxiang) && updater.localGrammarDate == nil {
      return L("万象拼音已就绪，尚未安装语法模型。可直接安装或稍后在“通用”中下载。",
               "Wanxiang Pinyin is ready without the grammar model. Install it now or later in General.")
    }
    if installed(selection) {
      return selection == .wanxiang
        ? L("万象拼音及语法模型均已安装，可离线使用。",
            "Wanxiang Pinyin and the grammar model are installed for offline use.")
        : L("雾凇拼音已就绪，可离线使用。", "Rime Ice is ready for offline use.")
    }
    if guided && updater.activeScheme != nil {
      return L("点按右侧“下载并使用”以切换，或重新选择当前方案继续。",
               "Click Download & Use to switch, or select your active scheme to continue.")
    }
    return L("完成首次下载后即可离线使用。", "Available offline after the initial download.")
  }

  private var progressDetail: String {
    let phase = updater.activePhase.isEmpty ? L("正在处理…", "Working…") : updater.activePhase
    if updater.batchTotal > 1 && updater.batchIndex > 0 {
      return L("步骤 \(updater.batchIndex)/\(updater.batchTotal) · \(phase)", "Step \(updater.batchIndex)/\(updater.batchTotal) · \(phase)")
    }
    if updater.activeUpdateKind == .switchScheme && !updater.isCommitting {
      return L("正在切换…", "Switching…")
    }
    if updater.switchingTo == nil, let title = updater.activeUpdateKind?.title {
      return "\(title) · \(phase)"
    }
    return phase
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
          Button(compare ? L("收起对比", "Hide Comparison") : L("方案对比", "Compare")) {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) { compare.toggle() }
          }
          .buttonStyle(.link)
          .font(.rowDetail)
        }
        if !compare {
          Text(status(selection, collapsed: true)).font(.rowDetail).foregroundStyle(.secondary)
        }
      }
    }
  }

  @ViewBuilder private var controls: some View {
    if !compare {
      HStack(spacing: 10) {
        SegmentedControl(
          selection: Binding(get: { selection }, set: select),
          options: [
            SegmentOption(PinyinScheme.wanxiang, L("万象", "Wanxiang")),
            SegmentOption(PinyinScheme.ice, L("雾凇", "Rime Ice")),
          ],
          size: .compact,
          distribution: .fill
        )
        .frame(width: 156)
        .disabled(updater.isBlockingBusy)
        if !isSchemeBlockingBusy {
          if canInstallGrammar {
            installGrammarButton.controlSize(.small)
          }
          applyButton.controlSize(.small)
        }
      }
    }
  }

  private var installGrammarButton: some View {
    Button(L("安装语法模型", "Install Grammar Model")) {
      feedback = nil
      initiatedGrammar = true
      updater.startUpdate(.wanxiangGrammar)
      if !updater.isBusy {
        initiatedGrammar = false
        feedback = updater.lastActionFeedback
      }
    }
    .fixedSize()
    .disabled(!canApply || !updater.controls.canStartUpdate)
    .help(applyDisabledHelp)
  }

  @ViewBuilder private var applyButton: some View {
    if needsApply {
      Button(installed(selection) ? L("切换", "Switch") : L("下载并使用", "Download & Use")) {
        feedback = nil
        updater.useScheme(selection, includeGrammar: offerGrammar && includeGrammar)
        if updater.switchingTo == nil { feedback = updater.lastSchemeFeedback ?? updater.lastActionFeedback }
      }
      .buttonStyle(.borderedProminent)
      .fixedSize()
      .disabled(!canApply || updater.isBlockingBusy || (updater.isChecking && !installed(selection) && selection == .wanxiang))
      .help(applyDisabledHelp)
    }
  }

  private var applyDisabledHelp: String {
    if !canApply {
      return L("请先部署或还原未保存的输入法更改，并确保小飞鼠输入法正在运行。",
               "Deploy or revert unsaved input method changes and ensure Momonga Input Method is running.")
    }
    if updater.isChecking && !installed(selection) && selection == .wanxiang {
      return L("正在检查更新，请稍候。", "Checking for updates. Please wait.")
    }
    return ""
  }
}
