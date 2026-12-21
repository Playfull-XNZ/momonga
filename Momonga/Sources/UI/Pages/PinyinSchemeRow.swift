import SwiftUI

/// Selecting a card can prepare packages. Only a confirmed deployment
/// makes that scheme current, even if a previous build is still on disk.
struct PinyinPlan {
  enum Action: Equatable { case download, activate, proceed }
  var choice: PinyinScheme?
  var includeGrammar = false

  func selected(active: PinyinScheme?) -> PinyinScheme {
    choice ?? active ?? .wanxiang
  }

  func action(active: PinyinScheme?, installed: Bool) -> Action {
    guard installed else { return .download }
    return selected(active: active) == active ? .proceed : .activate
  }

  @MainActor mutating func choose(_ scheme: PinyinScheme, updater: WanxiangUpdateManager) {
    if let pending = updater.pendingScheme, pending != scheme, !updater.cancelSetup(pending) { return }
    if let choice, choice != scheme, !updater.cancelSetup(choice) { return }
    choice = scheme
    if !updater.installed(scheme) { updater.preload(scheme) }
    updater.lastSchemeFeedback = nil
  }

  @MainActor func action(_ updater: WanxiangUpdateManager) -> Action {
    let selected = selected(active: updater.activeScheme)
    return action(active: updater.activeScheme, installed: updater.installed(selected))
  }
}

struct PinyinSchemeRow: View {
  var canApply = true
  var guided = false
  @Binding var plan: PinyinPlan

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @State private var compare = false
  @Environment(\.expandAllSections) private var expandAll
  @State private var feedback: (ok: Bool, text: String)?
  @State private var initiatedGrammar = false

  private var expanded: Bool { guided || compare }
  private var selection: PinyinScheme {
    plan.choice ?? updater.pendingScheme ?? updater.activeScheme ?? .wanxiang
  }

  private func installed(_ scheme: PinyinScheme) -> Bool {
    updater.installed(scheme)
  }

  private var needsApply: Bool { selection != updater.activeScheme || !installed(selection) }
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
    switch updater.packageStates[scheme] {
    case .fetching(let progress):
      return L("正在下载", "Downloading") + (progress.map { " · \(Int($0 * 100))%" } ?? "")
    case .ready:
      return L("已下载，待应用", "Downloaded · Pending")
    case .failed:
      return L("下载未完成", "Incomplete")
    case nil: break
    }
    return scheme == .ice ? L("未安装 · 约 16 MB", "Not installed · ~16 MB") : L("未安装 · 约 48 MB", "Not installed · ~48 MB")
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
    plan.choose(scheme, updater: updater)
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
        .transition(reduceMotion ? .identity : .opacity)
      }

      if case .fetching(let progress) = updater.packageStates[selection] {
        HStack(spacing: 14) {
          ProgressView(value: progress).progressViewStyle(.linear).controlSize(.small)
          Button(L("取消", "Cancel")) { updater.cancelSetup(selection) }.controlSize(.small)
        }
      } else if isSchemeBusy {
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
      if !isSchemeBlockingBusy || needsApply {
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
            if !guided { applyButton.controlSize(.regular) }
          }
          .frame(minHeight: 48)
        } else if offerGrammar {
          grammarToggle.padding(.leading, 38)
        }
      }
      if updater.pendingScheme == nil, !isSchemeBusy {
        HStack {
          if updater.lastSchemeFeedback?.ok == false && (updater.pendingTyping != nil || updater.pendingGrammar) {
            Button(L("重试", "Retry")) { updater.retrySetup() }
          }
          if updater.pendingTyping != nil && (updater.waitingForIdle || updater.lastSchemeFeedback?.ok == false || !canApply) {
            Button(L("取消待应用的按键设置", "Cancel Pending Typing Changes")) {
              updater.replacePendingTyping(with: nil)
            }
          }
        }.controlSize(.small)
      }
      if let issue = updater.setupStorageError {
        ResultLine(ok: false, text: issue)
      } else if updater.waitingForIdle {
        Text(L("输入法空闲后会自动应用设置。", "Settings will apply when the input method is idle."))
          .font(.rowDetail).foregroundStyle(.secondary)
      } else if case .failed(let reason) = updater.packageStates[selection] {
        ResultLine(ok: false, text: reason)
      } else if let feedback = feedback ?? updater.lastSchemeFeedback, !feedback.ok, !isSchemeBlockingBusy {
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
    .onAppear {
      if !guided && updater.pendingScheme != nil { plan = updater.setupPlan }
      if expandAll { compare = true }
    }
    .onChange(of: updater.activeScheme) { _, active in
      if plan.choice == active { plan.choice = nil }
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
        : L("适合轻量输入", "For a smaller download"),
      benefit: wanxiang
        ? L("支持上下文学习、拼音纠错及每日词库更新。", "Includes contextual learning, typo correction, and daily dictionary updates.")
        : L("支持全拼、中英混输和 Emoji。", "Supports full Pinyin, English words, and emoji."),
      tradeoff: wanxiang
        ? L("无需额外模型即可使用，也可增强长句预测。", "Works on its own. Add a grammar model for longer sentences.")
        : L("词库版本固定，无每日更新和上下文联想。", "No daily dictionary updates or contextual suggestions."),
      selected: selection == scheme
    ) { select(scheme) }
  }

  private var grammarToggle: some View {
    Toggle(isOn: $plan.includeGrammar) {
      VStack(alignment: .leading, spacing: 3) {
        Text(L("同时安装万象语法模型（可选，约 384 MB）", "Also install Wanxiang Grammar Model (optional, ~384 MB)"))
          .font(.rowTitle)
          .fixedSize(horizontal: false, vertical: true)
        Text(L("改善长句选词，也可稍后在“通用”中下载。",
               "Improves word choices in long sentences. Also available later in General."))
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
        ? L("已安装于本机，点按“切换并继续”即可生效。",
            "Installed on this Mac. Click Switch and Continue to activate it.")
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
        : L("雾凇拼音已就绪，可离线使用。", "Wusong Pinyin is ready for offline use.")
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

  static func picker(selection: Binding<PinyinScheme>) -> some View {
    SegmentedControl(
      selection: selection,
      options: [
        SegmentOption(PinyinScheme.wanxiang, L("万象", "Wanxiang")),
        SegmentOption(PinyinScheme.ice, L("雾凇", "Wusong")),
      ],
      size: .compact,
      distribution: .equalFit
    )
    .fixedSize(horizontal: true, vertical: false)
  }

  @ViewBuilder private var controls: some View {
    if !compare {
      HStack(spacing: 10) {
        Self.picker(selection: Binding(get: { selection }, set: select))
        if !isSchemeBlockingBusy || needsApply {
          if canInstallGrammar {
            installGrammarButton.controlSize(.small)
          }
          applyButton.controlSize(.small)
        }
      }
    }
  }

  @ViewBuilder private var installGrammarButton: some View {
    if updater.pendingGrammar && updater.pendingScheme == nil {
      Button(L("取消语法模型下载", "Cancel Grammar Download")) { updater.cancelPendingGrammar() }
    } else {
      grammarDownloadButton
    }
  }

  private var grammarDownloadButton: some View {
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

  private var applyTitle: String {
    switch updater.packageStates[selection] {
    case .fetching: return L("下载后使用", "Use When Ready")
    case .failed: return L("重试下载", "Retry Download")
    case .ready: return L("使用", "Use")
    case nil: return installed(selection) ? L("切换", "Switch") : L("下载并使用", "Download & Use")
    }
  }

  @ViewBuilder private var applyButton: some View {
    if needsApply && updater.switchingTo != selection {
      if updater.pendingScheme == selection && (updater.lastSchemeFeedback?.ok != false || updater.setupStorageError != nil) {
        if case .fetching = updater.packageStates[selection] {
          EmptyView()
        } else {
          Button(L("取消待应用", "Cancel Pending")) { updater.cancelSetup(selection) }
        }
      } else {
        Button(applyTitle) {
          feedback = nil
          updater.useScheme(selection, includeGrammar: offerGrammar && plan.includeGrammar)
        }
        .buttonStyle(.borderedProminent)
        .fixedSize()
      }
    }
  }

  private var applyDisabledHelp: String {
    if !canApply {
      return L("请先启用输入法并完成未保存的更改。",
               "Enable the input method and apply any pending changes first.")
    }
    if updater.isChecking && canInstallGrammar {
      return L("正在检查更新，请稍候。", "Checking for updates. Please wait.")
    }
    return ""
  }
}
