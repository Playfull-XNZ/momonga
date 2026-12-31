import AppKit
import Carbon
import Combine
import SwiftUI

/// 输入: the window's first page. Whether 小飞鼠 can be used now, which 词库 it types with, and
/// the keys and options most people change. Every change is saved as it is made.
struct InputMethodPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @ObservedObject private var setup = InputMethodSetup.shared
  @ObservedObject private var lifecycle = AppLifecycle.shared
  @State private var installState: RimeConfigManager.IMKInstallState = .notInstalled
  @State private var showingComparison = false
  @State private var showingApps = false
  @State private var confirmReset = false
  @State private var confirmRemoveGrammar = false
  @State private var removingGrammar = false
  @State private var grammarError: String?
  @State private var working = false
  @State private var feedback = RowFeedback()
  @Environment(\.expandAllSections) private var expandAll

  // Each change is saved right away, so wait while an update writes the same files.
  private var settingsLocked: Bool { !updater.controls.canEditConfiguration }

  var body: some View {
    Page(title: L("输入", "Input")) {
      statusCard
      schemeCard
      FormSection(L("按键与选项", "Keys & Options")) {
        keysCard.disabled(settingsLocked)
      }
      Card {
        LinkRow(title: L("默认英文的应用", "Apps That Start in English"), value: appsValue) { showingApps = true }
      }
      .disabled(settingsLocked)
      AdvancedSection { advanced }
    }
    .onAppear(perform: refresh)
    .onChange(of: setup.phase) { _, _ in refreshInstallState() }
    .onChange(of: updater.activeScheme) { _, _ in coordinator.refreshSystemStatus() }
    .onChange(of: nav.showOnboarding) { _, shown in
      if !shown { refresh() }
    }
    // Enabling or removing 小飞鼠 in System Settings, and coming back from there. The plugin may
    // have said something about 长句增强's model meanwhile.
    .onReceive(Self.systemChanges) { _ in
      refreshInstallState()
      updater.refreshLanguageModel()
    }
    .sheet(isPresented: $showingApps) {
      AsciiAppsSheet(apps: $coordinator.rimeDraft.asciiModeApps)
    }
    .alert(L("恢复输入设置的默认值？", "Restore Input Defaults?"), isPresented: $confirmReset) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Restore Defaults"), role: .destructive, action: reset)
    } message: {
      Text(L("按键、拼音选项和默认英文的应用会恢复默认，词库和词典不变。",
             "Keys, Pinyin options and apps that start in English go back to their defaults. Your dictionaries stay."))
    }
    .alert(L("移除长句增强？", "Remove Long Sentence Boost?"), isPresented: $confirmRemoveGrammar) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("移除", "Remove"), role: .destructive) {
        removingGrammar = true
        Task {
          await updater.uninstallGrammar()
          if let result = updater.lastActionFeedback, !result.ok { grammarError = result.text }
          removingGrammar = false
        }
      }
    } message: {
      Text(Self.removeBoostMessage(installed: updater.modelForms))
    }
  }

  // MARK: Status

  private var statusCard: some View {
    let status = Status(install: installState, phase: setup.phase)
    return Card {
      HStack(spacing: 12) {
        Image(nsImage: NSApp.applicationIconImage)
          .resizable()
          .interpolation(.high)
          .frame(width: 38, height: 38)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 6) {
            StatusMark(tone: status.tone)
            Text(status.title)
              .font(.system(size: 14, weight: .semibold))
              .fixedSize(horizontal: false, vertical: true)
          }
          if let detail = status.showsShortcut ? lifecycle.switchShortcut.description : status.detail {
            Text(detail)
              .font(.rowDetail)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        Spacer(minLength: 12)
        if let action = status.actionTitle {
          Button(action) {
            if setup.phase == .leftover { setup.removeInSettings() } else { setup.start(retry: true) }
          }
            .disabled(updater.isCommitting)
        }
      }
      .padding(.horizontal, Metrics.rowInset)
      .padding(.vertical, 14)

      if let squirrel = updater.squirrelApp {
        RowDivider(leading: 0)
        StatusLine(tone: .attention,
                   text: L("鼠须管和小飞鼠共用输入设置，同时使用会互相覆盖，请只保留一个。",
                         "Squirrel shares input settings with Momonga, so using both makes them overwrite each other. Keep only one."),
                   actionTitle: L("在访达中显示", "Show in Finder")) {
          NSWorkspace.shared.activateFileViewerSelecting([squirrel])
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 10)
      }
      switch coordinator.inputSaveStatus {
      case .deferred:
        RowDivider(leading: 0)
        StatusLine(tone: .info, text: L("已保存，下次使用小飞鼠时生效", "Saved. It takes effect the next time you use Momonga."))
          .padding(.horizontal, Metrics.rowInset)
          .padding(.vertical, 10)
      case .failed:
        RowDivider(leading: 0)
        StatusLine(tone: .attention, text: L("更改没有保存，已恢复原来的设置", "The change wasn’t saved, so the previous setting is back."))
          .padding(.horizontal, Metrics.rowInset)
          .padding(.vertical, 10)
      default:
        EmptyView()
      }
    }
  }

  // MARK: 词库

  private var selection: PinyinScheme { updater.pendingScheme ?? updater.activeScheme ?? .wanxiang }

  private var schemeCard: some View {
    let chosen = selection
    let pending = updater.pendingScheme == chosen
    let line = SchemeLine(updater.progress(of: chosen), pending: pending,
                            failed: pending && updater.lastSchemeFeedback?.ok == false,
                            storageError: updater.setupStorageError, builtIn: updater.activeScheme == nil,
                            enabled: installState == .ready)
    return Card {
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 12) {
          HStack(spacing: 5) {
            Text(L("词库", "Pinyin Dictionary")).font(.rowTitle)
            Button { showingComparison.toggle() } label: {
              Image(systemName: "info.circle")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("两种词库的区别", "How they differ"))
            .accessibilityLabel(L("两种词库的区别", "How they differ"))
            .popover(isPresented: $showingComparison, arrowEdge: .bottom) {
              SchemeComparison().padding(14)
            }
          }
          Spacer(minLength: 12)
          SegmentedControl(
            selection: Binding(get: { chosen }, set: choose),
            options: [
              SegmentOption(PinyinScheme.wanxiang, L("万象", "Wanxiang")),
              SegmentOption(PinyinScheme.ice, L("雾凇", "Wusong")),
            ],
            size: .compact,
            distribution: .equalFit
          )
          .fixedSize()
          .disabled(updater.isCommitting)
        }
        StatusLine(tone: line.tone, text: line.text, actionTitle: line.actionTitle) {
          switch line.next {
          case .retry where updater.pendingScheme == chosen: updater.retrySetup()
          case .retry, .download, .use: updater.useScheme(chosen, includeGrammar: false)
          case .none: break
          }
        }
      }
      .padding(.horizontal, Metrics.rowInset)
      .padding(.vertical, 12)
      // The screenshots show the popover's text in place, since a popover is its own window.
      if expandAll {
        RowDivider()
        SchemeComparison()
          .padding(.horizontal, Metrics.rowInset)
          .padding(.vertical, 12)
      }
    }
  }

  /// Choosing a 词库 uses it as soon as it is ready. Choosing the one in use again cancels the other.
  private func choose(_ scheme: PinyinScheme) {
    guard scheme != selection else { return }
    if scheme == updater.activeScheme && updater.installed(scheme) {
      if let pending = updater.pendingScheme { updater.cancelSetup(pending) }
    } else {
      updater.useScheme(scheme, includeGrammar: false)
    }
  }

  // MARK: Keys and options

  private var keysCard: some View {
    let draft = coordinator.rimeDraft
    return Card {
      if draft.supportsPinyinOptions {
        layoutRow
        RowDivider()
      }
      ToggleRow(title: L("Shift 切换中英文", "Switch Chinese/English with Shift"),
                isOn: $coordinator.rimeDraft.shiftSwitches)
      RowDivider()
      ToggleRow(title: L("Caps Lock 切换中英文", "Switch Chinese/English with Caps Lock"),
                isOn: $coordinator.rimeDraft.capsLockSwitches)
      if draft.supportsPinyinOptions {
        if draft.canEditFuzzyPinyin {
          RowDivider()
          FuzzyPinyinRow(pairs: $coordinator.rimeDraft.fuzzyPinyin)
            .id(draft.target)
        }
        if let detail = Self.correctionDetail(draft) {
          RowDivider()
          ToggleRow(title: L("拼音容错", "Typo Tolerance"), detail: detail, isOn: $coordinator.rimeDraft.enableCorrection)
        }
        // The built-in pinyin has neither emoji nor traditional characters of its own.
        if draft.target != .bundled {
          RowDivider()
          ToggleRow(title: L("繁体字", "Traditional Characters"), isOn: $coordinator.rimeDraft.traditional)
          RowDivider()
          ToggleRow(title: L("Emoji 候选", "Emoji Suggestions"), isOn: $coordinator.rimeDraft.emojiEnabled)
        }
        RowDivider()
        ToggleRow(title: L("中文时使用英文标点", "English Punctuation in Chinese"),
                  isOn: $coordinator.rimeDraft.asciiPunctuation)
        RowDivider()
        // Next to 英文标点, the example says what else it changes.
        ToggleRow(title: L("全角字符", "Full-Width Characters"),
                  detail: L("打出 １２３、ＡＢＣ，而不是 123、ABC", "Types １２３ and ＡＢＣ instead of 123 and ABC"),
                  isOn: $coordinator.rimeDraft.fullShape)
      }
    }
  }

  /// 拼音方式, first in the card. Spelling rules of the user's own show as 自定义 until a layout
  /// is picked.
  private var layoutRow: some View {
    let draft = coordinator.rimeDraft
    return FieldRow(title: L("拼音方式", "Pinyin Layout"), detail: Self.layoutDetail(draft), controlWidth: 220) {
      Picker(L("拼音方式", "Pinyin Layout"), selection: $coordinator.rimeDraft.pinyinLayout) {
        Text(PinyinLayout.full.title).tag(PinyinLayout?.some(.full))
        Divider()
        ForEach(PinyinLayout.shuangpin) { layout in
          Text(layout.title).tag(PinyinLayout?.some(layout))
        }
        if draft.pinyinLayout == nil {
          Divider()
          Text(L("自定义", "Custom")).tag(PinyinLayout?.none)
        }
      }
      .labelsHidden()
    }
  }

  /// A 双拼 layout chosen while the built-in pinyin is in use waits for 万象 or 雾凇.
  static func layoutDetail(_ draft: RimeSettingsSnapshot) -> String? {
    draft.target == .bundled && draft.pinyinLayout != .full ? L("用万象或雾凇时生效", "Applies with Wanxiang or Wusong") : nil
  }

  /// What 拼音容错 accepts in the 词库 in use, or nil without the switch. 雾凇's typo rules are for
  /// full pinyin and share one list with 模糊拼音, so its switch is there only in full pinyin while
  /// 模糊拼音 can be changed. 万象's switch adds librime's correction of nearby keys, which works in
  /// every layout, to upstream's typo rules for full pinyin.
  static func correctionDetail(_ draft: RimeSettingsSnapshot) -> String? {
    switch draft.target {
    case .scheme(.wanxiang):
      return draft.pinyinLayout == .full
        ? L("字母顺序打反、按到相邻键也能认，如 hoa → 好", "Accepts swapped letters and nearby-key typos, like hoa for hao")
        : L("按到相邻键也能认", "Accepts nearby-key typos")
    case .scheme(.ice):
      return draft.canEditFuzzyPinyin && draft.pinyinLayout == .full
        ? L("字母顺序打反也能认，如 hoa → 好", "Accepts swapped letters, like hoa for hao") : nil
    case .bundled, nil:
      return nil
    }
  }

  private var appsValue: String {
    let count = coordinator.rimeDraft.asciiModeApps.count
    if count == 0 { return L("无", "None") }
    return L("\(count) 个", count == 1 ? "1 app" : "\(count) apps")
  }

  // MARK: 高级

  @ViewBuilder private var advanced: some View {
    Card {
      keyRow(L("左 Shift", "Left Shift"), $coordinator.rimeDraft.shiftLAction)
      RowDivider()
      keyRow(L("右 Shift", "Right Shift"), $coordinator.rimeDraft.shiftRAction)
      RowDivider()
      keyRow(L("Caps Lock", "Caps Lock"), $coordinator.rimeDraft.capsLockAction)
    }
    .disabled(settingsLocked)

    if updater.activeScheme == .wanxiang {
      FormSection(L("万象", "Wanxiang")) {
        Card {
          ToggleRow(title: L("` 输入间隔号", "` Types a Middle Dot (·)"), isOn: $coordinator.rimeDraft.backtickMiddleDot)
          RowDivider()
          ToggleRow(title: L("上下文调序", "Context-Aware Order"), isOn: $coordinator.rimeDraft.contextReorderEnabled)
          RowDivider()
          grammarRow
        }
        .disabled(settingsLocked)
      }
    } else if updater.activeScheme == .ice {
      FormSection(L("雾凇", "Wusong")) {
        Card {
          grammarRow
        }
        .disabled(settingsLocked)
      }
    }

    VStack(alignment: .leading, spacing: 10) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) {
          reloadButton
          folderButton
          Spacer(minLength: 12)
          resetButton
        }
        VStack(alignment: .leading, spacing: 10) {
          HStack(spacing: 10) {
            reloadButton
            folderButton
          }
          resetButton
        }
      }
      if let result = feedback.result {
        StatusLine(tone: result.ok ? .ok : .attention, text: result.text)
          .padding(.horizontal, 4)
      }
    }
  }

  private func keyRow(_ title: String, _ action: Binding<AsciiSwitchAction>) -> some View {
    FieldRow(title: title, controlWidth: 220) {
      Picker(title, selection: action) {
        ForEach(AsciiSwitchAction.allCases) { option in
          Text(option.displayName).tag(option)
        }
      }
      .labelsHidden()
    }
  }

  /// 长句增强, a language model for the 词库 in use, one setting for 万象 and 雾凇 (the row is in the
  /// section of the one in use): on while its files are here, while it waits for the model an
  /// update needs, and while it downloads. Off cancels a download that waits (while one runs, every
  /// setting is locked), or removes the files after asking. This is the only place it is removed, like the local dictation model in its own row;
  /// 管理组件 on 通用 lists only the unused 词库. Where it isn't available it stays off and says why.
  /// 联想建议 had its row below: it ranked with 2.0's grammar, which is gone, so it did nothing.
  private var grammarRow: some View {
    let available = LanguageModel.available
    let downloading = updater.activeUpdateKind == .wanxiangGrammar
    let on = available && (updater.boostOn || updater.pendingGrammar || downloading)
    let failed = !downloading && updater.pendingGrammar && updater.lastSchemeFeedback?.ok == false
    let notice = Self.boostNotice(available: available, installed: updater.modelForms, update: updater.modelUpdate,
                                  unsupported: updater.neuralEngineUnsupported)
    let busy = downloading || failed || updater.pendingGrammar || grammarError != nil
    let detail: String? = {
      if downloading {
        return updater.activeProgress.map { L("正在下载 \(Int($0 * 100))%", "Downloading \(Int($0 * 100))%") }
          ?? L("正在下载…", "Downloading…")
      }
      // The failure names its cause (`WanxiangUpdateManager.failureMessage`).
      if failed { return updater.lastSchemeFeedback?.text ?? L("下载失败", "Download failed") }
      if updater.pendingGrammar { return L("等待下载…", "Waiting to download…") }
      return grammarError ?? notice?.text
    }()
    return SettingRow(title: Self.boostTitle(available: available, wanted: updater.wantedForm, on: on), detail: detail) {
      if failed {
        Button(L("重试", "Retry")) { updater.retrySetup() }
          .controlSize(.small)
      } else if !busy, let notice, let label = notice.button {
        Button(label) { act(notice) }
          .controlSize(.small)
          .disabled(updater.isCommitting || removingGrammar)
      }
      Toggle(L("长句增强", "Long Sentence Boost"), isOn: Binding(get: { on }, set: setGrammar))
        .toggleStyle(.switch)
        .controlSize(.small)
        .labelsHidden()
        .disabled(!available || updater.isCommitting || removingGrammar)
    }
  }

  /// What the 长句增强 row says when it can't work as it is, cause first, and its button.
  enum BoostNotice: Equatable {
    /// An Intel Mac: the plugin is only built for Apple silicon.
    case intel
    /// From 2.0 or 2.1: the grammar is gone, and the model this Mac wants isn't here yet.
    case newModel(bytes: Int64)
    /// The plugin found the files damaged.
    case damaged(bytes: Int64)
    /// The plugin said the Neural Engine can't run Core ML's form; the CPU's can.
    case cpuInstead(bytes: Int64)

    var text: String {
      switch self {
      case .intel:
        return L("这台 Mac 使用 Intel 处理器，长句增强只能在搭载 Apple 芯片的 Mac 上使用。",
                 "This Mac has an Intel processor. Long Sentence Boost needs a Mac with Apple silicon.")
      case .newModel(let bytes):
        let size = InputMethodPage.megabytes(bytes)
        return L("长句增强已改用新的语言模型，旧版的文件已删除。下载约 \(size) MB 后即可使用。",
                 "Long Sentence Boost now uses a new language model, and the old files were deleted. Download it (~\(size) MB) to use it.")
      case .damaged(let bytes):
        let size = InputMethodPage.megabytes(bytes)
        return L("语言模型的文件已损坏，长句增强暂时不起作用。需要重新下载（约 \(size) MB）。",
                 "The language model’s files are damaged, so Long Sentence Boost isn’t working. Download them again (~\(size) MB).")
      case .cpuInstead(let bytes):
        let size = InputMethodPage.megabytes(bytes)
        return L("这台 Mac 的神经网络引擎运行不了语言模型，长句增强暂时不起作用。可以改用 CPU 版本（下载约 \(size) MB）。",
                 "This Mac’s Neural Engine can’t run the language model, so Long Sentence Boost isn’t working. You can use the CPU version instead (~\(size) MB download).")
      }
    }

    var button: String? {
      switch self {
      case .intel: return nil
      case .newModel: return L("下载", "Download")
      case .damaged: return L("重新下载", "Download Again")
      case .cpuInstead: return L("下载 CPU 版本", "Download CPU Version")
      }
    }
  }

  /// `update` is what 长句增强 still needs (`WanxiangUpdateManager.modelUpdate`), `unsupported` the
  /// plugin's word that the Neural Engine can't run the model (`neuralEngineUnsupported`).
  static func boostNotice(available: Bool, installed: [LanguageModel.Form], update: LanguageModel.Form?,
                          unsupported: Bool) -> BoostNotice? {
    guard available else { return .intel }
    if unsupported { return .cpuInstead(bytes: LanguageModel.downloadSize(.cpu)) }
    guard let update else { return nil }
    let bytes = LanguageModel.downloadSize(update)
    if installed.contains(update) { return .damaged(bytes: bytes) }
    // The CPU's form was asked for and its download didn't finish.
    if update == .cpu && installed.contains(.neuralEngine) { return .cpuInstead(bytes: bytes) }
    return .newModel(bytes: bytes)
  }

  /// The row's title: while it is off, with what turning it on downloads on this Mac. When it is on,
  /// nothing is left to download, or the size is in the detail and on its button.
  static func boostTitle(available: Bool, wanted: LanguageModel.Form?, on: Bool) -> String {
    guard available, !on, let wanted else { return L("长句增强", "Long Sentence Boost") }
    let size = megabytes(LanguageModel.downloadSize(wanted))
    return L("长句增强（下载约 \(size) MB）", "Long Sentence Boost (~\(size) MB download)")
  }

  static func removeBoostMessage(installed: [LanguageModel.Form]) -> String {
    let size = megabytes(LanguageModel.downloadSize(installed.contains(.neuralEngine) ? .neuralEngine : .cpu))
    return L("下载的约 \(size) MB 文件会被删除，需要时可以再次下载。",
             "The ~\(size) MB download is deleted. You can download it again anytime.")
  }

  /// Megabytes as the sizes on this page count them: millions of bytes, rounded.
  static func megabytes(_ bytes: Int64) -> Int64 { (bytes + 500_000) / 1_000_000 }

  private func act(_ notice: BoostNotice) {
    grammarError = nil
    switch notice {
    case .intel: break
    case .newModel, .damaged: updater.useScheme(updater.boostScheme, includeGrammar: true)
    case .cpuInstead: updater.useCPUModel()
    }
  }

  private func setGrammar(_ on: Bool) {
    grammarError = nil
    if on {
      updater.useScheme(updater.boostScheme, includeGrammar: true)
    } else if let pending = updater.pendingScheme, pending == updater.boostScheme {
      updater.cancelSetup(pending)
    } else if updater.pendingGrammar {
      updater.cancelPendingGrammar()
      // Only waiting for a model: off is off.
      if updater.modelForms.isEmpty { updater.forgetBoost() }
    } else if !updater.modelForms.isEmpty {
      confirmRemoveGrammar = true
    } else if updater.boostWanted {
      updater.forgetBoost()
    }
  }

  private var reloadButton: some View {
    Button(L("重新载入输入法", "Reload Input Method"), action: reload)
      .disabled(working || settingsLocked || installState != .ready)
  }

  private var folderButton: some View {
    Button(L("打开配置文件夹", "Open Configuration Folder")) {
      RimeConfigManager.shared.openRimeDirectory()
    }
  }

  private var resetButton: some View {
    Button(L("恢复默认…", "Restore Defaults…")) { confirmReset = true }
      .disabled(working || settingsLocked || coordinator.isInputMethodAtDefault)
  }

  private func reload() {
    working = true
    Task {
      let ok = await coordinator.reloadInputMethod()
      feedback.show(ok, ok ? L("已重新载入", "Reloaded")
                           : L("没能重新载入。请确认小飞鼠已启用，再试一次。", "Couldn’t reload. Make sure Momonga is enabled, then try again."))
      working = false
    }
  }

  private func reset() {
    working = true
    Task {
      let ok = await coordinator.resetInputMethodToDefaults()
      feedback.show(ok, ok ? L("已恢复默认设置", "Defaults restored")
                           : L("没能恢复默认设置。请确认小飞鼠已启用，再试一次。", "Couldn’t restore the defaults. Make sure Momonga is enabled, then try again."))
      working = false
    }
  }

  // MARK: Refresh

  /// The input source list changed, or the user came back from System Settings.
  private static let systemChanges: AnyPublisher<Void, Never> = DistributedNotificationCenter.default()
    .publisher(for: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String))
    .map { _ in () }
    .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).map { _ in () })
    .receive(on: DispatchQueue.main)
    .eraseToAnyPublisher()

  private func refreshInstallState() {
    installState = RimeConfigManager.shared.imkInstallState()
  }

  private func refresh() {
    setup.refresh()
    coordinator.refreshSystemStatus()
    refreshInstallState()
    updater.refreshLocalInfo()
  }
}

// MARK: - State shown on the page

extension InputMethodPage {
  /// The status card: what is true about 小飞鼠 now, and at most one thing to do next. Every
  /// action starts the same setup again, which installs, enables and selects 小飞鼠.
  struct Status: Equatable {
    var tone: StatusLine.Tone
    var title: String
    var detail: String? = nil
    var actionTitle: String? = nil
    /// Enabled: the card teaches the shortcut this Mac uses to switch, in place of a detail.
    var showsShortcut = false

    init(tone: StatusLine.Tone, title: String, detail: String? = nil, actionTitle: String? = nil, showsShortcut: Bool = false) {
      self.tone = tone
      self.title = title
      self.detail = detail
      self.actionTitle = actionTitle
      self.showsShortcut = showsShortcut
    }

    init(install: RimeConfigManager.IMKInstallState, phase: InputMethodSetup.Phase) {
      let off = L("小飞鼠未启用", "Momonga isn’t enabled")
      let enabling = L("正在启用小飞鼠…", "Enabling Momonga…")
      let repair = L("需要修复", "Needs repair")
      // Enabled is enabled, whether or not 小飞鼠 is the input source in use right now.
      if install == .ready, phase != .leftover {
        self.init(tone: .ok, title: L("小飞鼠已启用", "Momonga is enabled"), showsShortcut: true)
        return
      }
      switch phase {
      case .preparing, .registering, .reopening:
        self.init(tone: .working, title: enabling, detail: phase.message)
      // The setup's own words for these two point at the guide and at a help page this page doesn't have.
      case .awaiting:
        self.init(tone: .working, title: enabling,
                  detail: L("请在系统提示中点“允许”或“添加”。", "Choose Allow or Add in the system prompt."))
      case .leftover:
        self.init(tone: .attention, title: L("小飞鼠不在输入法菜单里", "Momonga isn’t in the input menu"),
                  detail: phase.message, actionTitle: L("打开系统设置", "Open System Settings"))
      case .rejected:
        self.init(tone: .attention, title: repair,
                  detail: L("macOS 没有接受启用请求，可以再试一次。", "macOS didn’t accept the request. You can try again."),
                  actionTitle: L("修复", "Repair"))
      case .delayed:
        self.init(tone: .attention, title: off, detail: phase.message, actionTitle: L("重试", "Retry"))
      case .notRegistered, .failed:
        self.init(tone: .attention, title: repair, detail: phase.message, actionTitle: L("修复", "Repair"))
      case .idle, .deferred, .pending, .ready:
        self.init(tone: .attention, title: off, actionTitle: L("启用", "Enable"))
      }
    }
  }

  /// The line under the 词库 choice: where the chosen 词库 stands, never just that it was chosen.
  struct SchemeLine: Equatable {
    enum Next: Equatable { case none, retry, download, use }
    var tone: StatusLine.Tone
    var text: String
    var next = Next.none

    init(tone: StatusLine.Tone, text: String, next: Next = .none) {
      self.tone = tone
      self.text = text
      self.next = next
    }

    /// `pending` is the choice waiting to be installed; `failed` says its last attempt failed.
    /// `builtIn` means no 词库 is in use yet, so the built-in pinyin types meanwhile.
    init(_ progress: WanxiangUpdateManager.SchemeProgress, pending: Bool, failed: Bool, storageError: String?,
         builtIn: Bool, enabled: Bool) {
      func percent(_ fraction: Double?) -> String { fraction.map { " \(Int($0 * 100))%" } ?? "…" }
      if progress.inUse {
        self.init(tone: .ok, text: L("使用中", "In use"))
        return
      }
      if let storageError {
        self.init(tone: .attention, text: storageError, next: .retry)
        return
      }
      switch progress.download {
      case .failed:
        self.init(tone: .attention, text: L("下载失败", "Download failed"), next: .retry)
        return
      case .running(let fraction):
        let text = L("正在下载", "Downloading") + percent(fraction)
        self.init(tone: .working, text: builtIn ? text + L(" · 下载完成前先用内置拼音", " · Built-in Pinyin works until then") : text)
        return
      case .notStarted, .waiting, .done: break
      }
      switch progress.install {
      case .running(let fraction):
        self.init(tone: .working, text: L("正在安装", "Installing") + percent(fraction))
        return
      case .failed:
        self.init(tone: .attention, text: L("安装失败", "Couldn’t install"), next: .retry)
        return
      case .notStarted, .waiting, .done: break
      }
      if pending {
        if failed {
          self.init(tone: .attention, text: L("安装失败", "Couldn’t install"), next: .retry)
        } else if progress.install != .done && progress.download != .done {
          self.init(tone: .working, text: L("正在下载…", "Downloading…"))
        } else if enabled {
          self.init(tone: .working, text: L("正在安装…", "Installing…"))
        } else {
          self.init(tone: .info, text: L("已下载，启用小飞鼠后使用", "Downloaded. Ready once Momonga is enabled."))
        }
        return
      }
      if progress.install == .done || progress.download == .done {
        self.init(tone: .info, text: L("已下载，未使用", "Downloaded, not in use"), next: .use)
      } else {
        self.init(tone: .info, text: builtIn ? L("未下载 · 正在用内置拼音", "Not downloaded · Using built-in Pinyin") : L("未下载", "Not downloaded"),
                  next: .download)
      }
    }

    var actionTitle: String? {
      switch next {
      case .none: nil
      case .retry: L("重试", "Retry")
      case .download: L("下载", "Download")
      case .use: L("使用", "Use")
      }
    }
  }
}

extension RimeSettingsSnapshot {
  /// The main switch over both Shift keys. On means a key switches between Chinese and English;
  /// how it switches is the per-key action under 高级, which turning the switch on keeps.
  var shiftSwitches: Bool {
    get { shiftLAction != .noop || shiftRAction != .noop }
    set {
      shiftLAction = Self.switching(shiftLAction, newValue)
      shiftRAction = Self.switching(shiftRAction, newValue)
    }
  }

  var capsLockSwitches: Bool {
    get { capsLockAction != .noop }
    set { capsLockAction = Self.switching(capsLockAction, newValue) }
  }

  /// Whether Shift or Caps Lock switches 中/英 at all, by the rule the input method uses to show
  /// its 中/英 item in the menu bar.
  var switchKeysWork: Bool {
    CandidateAppearance.switchesLanguage([shiftLAction, shiftRAction, capsLockAction].map(\.rawValue))
  }

  private static func switching(_ action: AsciiSwitchAction, _ on: Bool) -> AsciiSwitchAction {
    on ? (action == .noop ? .commitCode : action) : .noop
  }
}

// MARK: - Parts

/// The tone marks StatusLine uses, sized for the status card's title.
private struct StatusMark: View {
  let tone: StatusLine.Tone

  var body: some View {
    switch tone {
    case .ok:
      Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.ok)
    case .working:
      ProgressView().controlSize(.small)
    case .attention:
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.warn)
    case .info:
      Image(systemName: "info.circle").foregroundStyle(.secondary)
    }
  }
}

private struct SchemeComparison: View {
  var body: some View {
    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
      GridRow {
        Text(L("万象", "Wanxiang")).font(.rowTitle.weight(.medium))
        Text(L("词库更全，更新更勤", "Larger dictionary, updated more often"))
          .font(.rowTitle)
          .foregroundStyle(.secondary)
      }
      GridRow {
        Text(L("雾凇", "Wusong")).font(.rowTitle.weight(.medium))
        Text(L("轻量，版本固定", "Lightweight, fixed version"))
          .font(.rowTitle)
          .foregroundStyle(.secondary)
      }
    }
    .fixedSize()
  }
}

struct FuzzyPinyinRow: View {
  @Binding var pairs: Set<FuzzyPinyinPair>
  @State private var showingPairs = false
  @State private var previous = FuzzyPinyinPair.recommended

  var body: some View {
    let title = L("模糊拼音", "Fuzzy Pinyin")
    SettingRow(title: title) {
      if !pairs.isEmpty {
        Button(L("选择…", "Choose…")) { showingPairs = true }
          .controlSize(.small)
          .popover(isPresented: $showingPairs, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 14) {
              group(L("声母", "Initials"), [.z, .c, .s, .n, .f, .r])
              Divider()
              group(L("韵母", "Finals"), [.an, .en, .inIng])
            }
            .padding(16)
            .frame(width: 314)
          }
      }
      Toggle(title, isOn: Binding(get: { !pairs.isEmpty }, set: { enabled in
        if !enabled { previous = pairs }
        pairs = enabled ? previous : []
      }))
      .toggleStyle(.switch)
      .controlSize(.small)
      .labelsHidden()
    }
  }

  private func group(_ title: String, _ values: [FuzzyPinyinPair]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(.rowDetail).foregroundStyle(.secondary)
      LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), spacing: 10) {
        ForEach(values, id: \.self) { pair in
          Toggle(pair.rawValue, isOn: Binding(get: { pairs.contains(pair) }, set: { selected in
            if selected { pairs.insert(pair) }
            else { pairs.remove(pair) }
          }))
          .toggleStyle(.checkbox)
          .disabled(pairs.count == 1 && pairs.contains(pair))
        }
      }
    }
  }
}

// MARK: - Apps that start in English

private struct AsciiAppsSheet: View {
  @Binding var apps: [String]
  @Environment(\.dismiss) private var dismiss
  @State private var running: [AsciiAppOption] = []

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 4) {
        Text(L("默认英文的应用", "Apps That Start in English")).font(.headline)
        Text(L("切换到这些应用时，小飞鼠改用英文。", "Momonga switches to English when you switch to these apps."))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Card {
        if apps.isEmpty {
          Text(L("还没有添加应用", "No apps yet"))
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 88)
        } else {
          ScrollView {
            VStack(spacing: 0) {
              ForEach(Array(apps.enumerated()), id: \.element) { index, bundleID in
                if index > 0 { RowDivider(leading: 50) }
                AsciiAppRow(bundleID: bundleID, displayName: AppNameCache.displayName(for: bundleID, fallbackMap: Self.presetNameMap)) {
                  withAnimation(.snappy(duration: 0.2)) { apps.removeAll { $0 == bundleID } }
                }
              }
            }
          }
          .frame(maxHeight: 264)
          .fixedSize(horizontal: false, vertical: true)
        }
      }
      HStack {
        addMenu
        Spacer()
        Button(L("完成", "Done")) { dismiss() }
          .keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(width: 400)
    .onAppear { running = Self.loadRunningApps() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      running = Self.loadRunningApps()
    }
  }

  private var addMenu: some View {
    let added = Set(apps)
    let runningApps = running.filter { !added.contains($0.bundleID) }
    let presets = Self.presetApps.filter { !added.contains($0.bundleID) }
    return Menu {
      if !runningApps.isEmpty {
        Section(L("正在运行", "Running")) {
          ForEach(runningApps) { app in Button(app.name) { add(app.bundleID) } }
        }
      }
      if !presets.isEmpty {
        Section(L("常用工具", "Popular Tools")) {
          ForEach(presets) { app in Button(app.name) { add(app.bundleID) } }
        }
      }
      if runningApps.isEmpty && presets.isEmpty {
        Text(L("没有可添加的应用", "No more apps to add"))
      }
    } label: {
      Label(L("添加", "Add"), systemImage: "plus")
    }
    .fixedSize()
  }

  private func add(_ bundleID: String) {
    guard !apps.contains(bundleID) else { return }
    withAnimation(.snappy(duration: 0.2)) { apps = (apps + [bundleID]).sorted() }
  }

  private static var presetApps: [AsciiAppOption] {
    [
      AsciiAppOption(bundleID: "com.apple.Spotlight", name: L("聚焦", "Spotlight")),
      AsciiAppOption(bundleID: "com.apple.Terminal", name: L("终端", "Terminal")),
      AsciiAppOption(bundleID: "com.googlecode.iterm2", name: "iTerm2"),
      AsciiAppOption(bundleID: "com.mitchellh.ghostty", name: "Ghostty"),
      AsciiAppOption(bundleID: "dev.warp.Warp-Stable", name: "Warp"),
      AsciiAppOption(bundleID: "com.microsoft.VSCode", name: "VS Code"),
      AsciiAppOption(bundleID: "com.todesktop.230313mzl4w4u92", name: "Cursor"),
      AsciiAppOption(bundleID: "com.apple.dt.Xcode", name: "Xcode"),
      AsciiAppOption(bundleID: "dev.zed.Zed", name: "Zed"),
      AsciiAppOption(bundleID: "com.raycast.macos", name: "Raycast"),
    ]
  }

  private static var presetNameMap: [String: String] {
    Dictionary(uniqueKeysWithValues: presetApps.map { ($0.bundleID, $0.name) })
  }

  @MainActor
  private static func loadRunningApps() -> [AsciiAppOption] {
    let own = Bundle.main.bundleIdentifier
    var seen = Set<String>()
    var result: [AsciiAppOption] = []
    for app in NSWorkspace.shared.runningApplications {
      guard app.activationPolicy == .regular, let id = app.bundleIdentifier, !id.isEmpty, id != own,
            seen.insert(id).inserted else { continue }
      let localized = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      result.append(AsciiAppOption(bundleID: id, name: localized.isEmpty
        ? AppNameCache.displayName(for: id, fallbackMap: presetNameMap) : localized))
    }
    return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
  }
}

private struct AsciiAppOption: Identifiable, Hashable {
  let bundleID: String
  let name: String
  var id: String { bundleID }
}

@MainActor
private enum AppNameCache {
  private static var cache: [String: String?] = [:]
  private static let maxEntries = 128

  static func displayName(for bundleID: String, fallbackMap: [String: String]) -> String {
    if let hit = cache[bundleID] {
      return hit ?? fallbackMap[bundleID] ?? bundleID
    }
    if cache.count >= maxEntries { cache.removeAll(keepingCapacity: true) }
    if let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }),
       let localized = running.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
       !localized.isEmpty {
      cache[bundleID] = localized
      return localized
    }
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
      let raw = FileManager.default.displayName(atPath: url.path)
      let cleaned = raw.hasSuffix(".app") ? String(raw.dropLast(4)) : raw
      if !cleaned.isEmpty {
        cache[bundleID] = cleaned
        return cleaned
      }
    }
    cache[bundleID] = .some(nil)
    return fallbackMap[bundleID] ?? bundleID
  }
}

private struct AsciiAppRow: View {
  let bundleID: String
  let displayName: String
  let onRemove: () -> Void
  @State private var hovering = false

  var body: some View {
    HStack(spacing: 12) {
      HStack(spacing: 12) {
        if let icon = AppIconCache.icon(for: bundleID) {
          Image(nsImage: icon)
            .resizable()
            .interpolation(.high)
            .frame(width: 22, height: 22)
        } else {
          Image(systemName: "app.dashed")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.tertiary)
            .frame(width: 22, height: 22)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.fillMedium))
        }
        Text(displayName)
          .font(.rowTitle)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      .help(bundleID)
      Spacer(minLength: 8)
      IconButton(symbol: "xmark", help: L("移除", "Remove"), action: onRemove)
        .opacity(hovering ? 1 : 0.45)
    }
    .padding(.horizontal, Metrics.rowInset)
    .frame(height: 44)
    .contentShape(Rectangle())
    .onHover { hovering = $0 }
    .animation(.easeOut(duration: 0.14), value: hovering)
  }
}
