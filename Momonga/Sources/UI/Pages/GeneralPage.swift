import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct GeneralPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @ObservedObject private var lifecycle = AppLifecycle.shared
  @ObservedObject private var sync: ProfileSyncService
  @Environment(\.expandAllSections) private var expandAll
  @State private var backupFeedback = RowFeedback()
  @State private var resetFeedback = RowFeedback()
  @State private var managing = false
  @State private var confirmReset = false
  @State private var confirmUninstallGrammar = false
  @State private var confirmUninstallScheme: PinyinScheme?
  @State private var pendingImport: RimeConfigManager.BackupPreview?
  @State private var showUninstall = false

  init(coordinator: DictationCoordinator, nav: NavigationModel) {
    _coordinator = ObservedObject(wrappedValue: coordinator)
    _nav = ObservedObject(wrappedValue: nav)
    _sync = ObservedObject(wrappedValue: coordinator.profileSync)
  }

  /// Settings sync is on, so a reset or an imported backup can also go to the other Macs.
  private var syncsSettings: Bool { sync.status.carriesOver.contains(.settings) }

  var body: some View {
    Page(title: L("通用", "General")) {
      Card {
        SettingRow(title: L("语言", "Language"), icon: "globe") {
          SegmentedControl(
            selection: coordinator.binding(\.appLanguage),
            options: [
              SegmentOption(.system, L("跟随系统", "System")),
              SegmentOption(.zhHans, "中文"),
              SegmentOption(.en, "English"),
            ],
            size: .compact,
            distribution: .fill
          )
          .frame(width: 224)
        }
      }

      updateSection

      FormSection(L("同步与备份", "Sync & Backup"),
                  footer: L("备份含个人词典和服务地址，不含密钥和听写记录。",
                            "Backups include your personal dictionary and service addresses, but not keys or dictation history.")) {
        Card {
          VocabularySyncRow(coordinator: coordinator)
          RowDivider(leading: 54)
          LinkRow(title: L("导出备份", "Export Backup"), icon: "square.and.arrow.up") { exportBackup() }
          RowDivider(leading: 54)
          LinkRow(title: L("导入备份", "Import Backup"), icon: "square.and.arrow.down") { importBackup() }
            .disabled(!updater.controls.canEditConfiguration)
          backupFeedback.row()
        }
      }

      FormSection(L("问题报告", "Problem Reports")) {
        Card { ProblemReportRows(diagnostics: .shared) }
      }

      Card {
        // Launch at login and the menu bar icon follow dictation. This row only explains it.
        SettingRow(title: L("后台运行", "Background"), detail: lifecycle.residencyReason, icon: "power") { EmptyView() }
        RowDivider(leading: 54)
        LinkRow(title: L("重新打开向导", "Open Setup Guide"), icon: "sparkles") {
          nav.openGuide(resuming: coordinator.settings)
        }
        RowDivider(leading: 54)
        LinkRow(title: L("恢复默认设置", "Reset All Settings"), icon: "arrow.counterclockwise") { confirmReset = true }
          .disabled(!updater.controls.canEditConfiguration)
        resetFeedback.row()
      }

      Card {
        Button { showUninstall = true } label: {
          HStack(spacing: 12) {
            RowIcon(symbol: "trash", tint: .danger)
            Text(L("卸载小飞鼠", "Uninstall Momonga")).font(.rowTitle).foregroundStyle(Color.danger)
            Spacer(minLength: 16)
          }
          .padding(.horizontal, Metrics.rowInset)
          .padding(.vertical, 10)
          .frame(minHeight: 48)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(lifecycle.uninstalling)
      }
    }
    .onAppear { updater.refreshLocalInfo() }
    .onChange(of: l10n.revision) { _, _ in updater.refreshLocalInfo() }
    .onChange(of: nav.showOnboarding) { _, shown in if !shown { updater.refreshLocalInfo() } }
    .sheet(isPresented: $showUninstall) { UninstallSheet(lifecycle: lifecycle, shared: lifecycle.rimeIsShared) }
    .alert(L("导入备份？", "Import Backup?"), isPresented: Binding(
      get: { pendingImport != nil },
      set: { if !$0 { pendingImport = nil } }
    )) {
      Button(syncsSettings ? L("只导入这台 Mac", "Import to This Mac") : L("导入", "Import"), role: .destructive) {
        performImport(.thisMac)
      }
      if syncsSettings {
        Button(L("导入所有 Mac", "Import to All Macs"), role: .destructive) { performImport(.allMacs) }
      }
      Button(L("取消", "Cancel"), role: .cancel) { pendingImport = nil }
    } message: {
      Text(
        (pendingImport?.hasAppSettings == true
          ? L("只导入你信任的备份。会替换应用设置，并关闭听写和云端词典共享，请核对服务地址后再打开。本机的密钥不变。",
              "Only import a backup you trust. It replaces app settings and turns off dictation and cloud vocabulary sharing. Check the service addresses before turning them on again. Keys on this Mac stay.")
          : L("会从备份恢复输入设置，应用和听写设置不变。",
              "Restores typing settings from the backup. App and dictation settings stay the same.")
        ) + (pendingImport.map { $0.details.isEmpty ? "" : "\n\n" + $0.details } ?? "")
      )
    }
    .alert(L("卸载长句增强？", "Uninstall Long Sentence Boost?"), isPresented: $confirmUninstallGrammar) {
      Button(L("卸载", "Uninstall"), role: .destructive) { Task { await updater.uninstallGrammar() } }
      Button(L("取消", "Cancel"), role: .cancel) {}
    } message: {
      Text(L("将释放约 384 MB 空间。万象拼音、个人词典和选词习惯会保留，可以随时重新下载。",
             "Frees about 384 MB. You keep Wanxiang Pinyin, your personal dictionary and word rankings, and can download it again anytime."))
    }
    .alert(
      L("卸载\(confirmUninstallScheme?.title ?? "")？", "Uninstall \(confirmUninstallScheme?.title ?? "")?"),
      isPresented: Binding(
        get: { confirmUninstallScheme != nil },
        set: { if !$0 { confirmUninstallScheme = nil } }
      )
    ) {
      Button(L("卸载", "Uninstall"), role: .destructive) {
        guard let scheme = confirmUninstallScheme else { return }
        confirmUninstallScheme = nil
        Task { await updater.uninstallInactiveScheme(scheme) }
      }
      Button(L("取消", "Cancel"), role: .cancel) { confirmUninstallScheme = nil }
    } message: {
      if let scheme = confirmUninstallScheme {
        Text(L("将移除\(scheme.title)和它的词库。正在使用的词库、个人词典和选词习惯会保留。",
               "Removes \(scheme.title) and its dictionaries. The dictionary you use, your personal dictionary and word rankings stay."))
      }
    }
    .alert(L("恢复默认设置？", "Reset All Settings?"), isPresented: $confirmReset) {
      Button(syncsSettings ? L("只恢复这台 Mac", "Reset This Mac") : L("恢复默认", "Reset"), role: .destructive) {
        reset(.thisMac)
      }
      if syncsSettings {
        Button(L("所有 Mac 都恢复", "Reset All Macs"), role: .destructive) { reset(.allMacs) }
      }
      Button(L("取消", "Cancel"), role: .cancel) {}
    } message: {
      Text(L("会先自动备份。密钥、登录状态、个人词典、选词习惯、听写记录和下载的模型会保留。",
             "Momonga backs up your settings first. You keep your keys, sign-ins, personal dictionary, word rankings, dictation history and downloaded models."))
    }
  }

  // MARK: - Updates

  private var updateSection: some View {
    let list = UpdateListState(available: updater.availableUpdateKinds, active: updater.activeUpdateKind)
    let manage = ManagedComponent.list(active: updater.activeScheme, wanxiang: updater.wanxiangInstalled,
                                       ice: updater.iceInstalled, grammar: updater.localGrammarDate != nil)
    let failure = updater.lastActionFeedback.flatMap { $0.ok ? nil : $0.text } ?? updater.checkError
    // A failed check or action first, otherwise how the last app update went, once.
    let result: (tone: StatusLine.Tone, text: String)? = failure.map { (.attention, $0) }
      ?? lifecycle.updateOutcome.map { ($0.succeeded ? .ok : .attention, $0.message) }

    return FormSection(L("更新", "Updates")) {
      Card {
        appRow(list)
        ForEach(list.rows) { kind in
          RowDivider(leading: 54)
          componentRow(kind, list: list)
        }
        if !updater.isBusy, let result {
          RowDivider(leading: 0)
          StatusLine(tone: result.tone, text: result.text)
            .padding(.horizontal, Metrics.rowInset)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        }
      }
      Card {
        ToggleRow(title: L("每日检查更新", "Check for Updates Daily"), icon: "arrow.triangle.2.circlepath",
                  isOn: coordinator.binding(\.autoCheckUpdates))
        if updater.wanxiangInstalled && updater.activeScheme == .wanxiang {
          RowDivider(leading: 54)
          ToggleRow(title: L("自动更新万象词库", "Update Wanxiang Dictionaries Automatically"), icon: "arrow.down.circle",
                    isOn: coordinator.binding(\.autoUpdateWanxiangDicts))
            .opacity(coordinator.settings.autoCheckUpdates ? 1 : 0.45)
            .disabled(!coordinator.settings.autoCheckUpdates)
        }
      }
      if !manage.isEmpty { manageComponents(manage) }
    }
  }

  private func appRow(_ list: UpdateListState) -> some View {
    let status = UpdateListState.appStatus(
      checking: updater.isChecking, updating: updater.isUpdatingAll ? (max(1, updater.batchIndex), updater.batchTotal) : nil,
      available: list.available.count, failed: !updater.failedChecks.isEmpty, checked: updater.lastCheckedAt != nil)
    return HStack(spacing: 12) {
      MomongaLogoShape()
        .fill(Color.secondary, style: FillStyle(eoFill: true))
        .frame(width: 17, height: 14)
        .frame(width: 26, height: 26)
        .background(Color.fillMedium, in: Circle())
        .accessibilityHidden(true)
      HStack(alignment: .firstTextBaseline, spacing: 5) {
        Text(L("小飞鼠 ", "Momonga ") + Self.version(updater.localAppVersion)).font(.rowTitle)
        if let status {
          Text("· " + status).font(.rowTitle).foregroundStyle(.secondary).monospacedDigit()
        }
      }
      Spacer(minLength: 8)
      if updater.isChecking {
        ProgressView().controlSize(.small)
      } else if list.showUpdateAll && list.active == nil && !updater.isBlockingBusy {
        Button(L("全部更新", "Update All")) {
          managing = false
          updater.startUpdateAll()
        }
        .buttonStyle(.borderedProminent)
      } else if list.available.isEmpty && !updater.isBusy {
        Button(L("检查更新", "Check for Updates")) {
          lifecycle.dismissUpdateOutcome()
          Task { await updater.checkAll(silent: false) }
        }
        .disabled(!updater.controls.canStartUpdate)
      }
    }
    .controlSize(.small)
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 50)
  }

  private func componentRow(_ kind: CloudUpdateKind, list: UpdateListState) -> some View {
    let active = list.active == kind
    return HStack(spacing: 12) {
      RowIcon(symbol: Self.symbol(kind))
      VStack(alignment: .leading, spacing: 3) {
        Text(Self.title(kind)).font(.rowTitle)
        if active {
          Text(updater.activePhase).font(.rowDetail).foregroundStyle(.secondary).monospacedDigit()
          ProgressView(value: updater.activeProgress)
            .progressViewStyle(.linear)
            .controlSize(.small)
        } else if let detail = updateDetail(kind) {
          Text(detail).font(.rowDetail).foregroundStyle(.secondary)
        }
      }
      Spacer(minLength: 6)
      if active {
        Button(L("取消", "Cancel")) { updater.cancelUpdate() }
          .disabled(updater.isCommitting)
      } else {
        let update = Button(L("更新", "Update")) {
          managing = false
          updater.startUpdate(kind)
        }
        .disabled(!updater.controls.canStartUpdate)
        if list.showUpdateAll { update.buttonStyle(.bordered) } else { update.buttonStyle(.borderedProminent) }
      }
    }
    .controlSize(.small)
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 52)
  }

  private func manageComponents(_ items: [ManagedComponent]) -> some View {
    let open = managing || expandAll
    return VStack(alignment: .leading, spacing: Metrics.sectionHeaderGap) {
      Button { managing.toggle() } label: {
        HStack(spacing: 4) {
          Text(L("管理组件", "Manage Components"))
          Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .bold))
            .rotationEffect(.degrees(open ? 90 : 0))
        }
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityValue(open ? L("已展开", "Expanded") : L("已收起", "Collapsed"))
      if open {
        Card {
          ForEach(Array(items.enumerated()), id: \.element) { index, item in
            if index > 0 { RowDivider(leading: 54) }
            manageRow(item)
          }
        }
      }
    }
  }

  private func manageRow(_ item: ManagedComponent) -> some View {
    let title: String
    let detail: String
    let symbol: String
    switch item {
    case .scheme(let scheme):
      title = scheme.title
      detail = L("未使用", "Not in use")
      symbol = scheme == .ice ? "snowflake" : "doc.text"
    case .grammar:
      title = Self.title(.wanxiangGrammar)
      detail = updater.localGrammarSizeBytes > 0 ? WanxiangUpdateManager.formatBytes(updater.localGrammarSizeBytes) : L("约 384 MB", "About 384 MB")
      symbol = Self.symbol(.wanxiangGrammar)
    }
    return SettingRow(title: title, detail: detail, icon: symbol) {
      Button(L("卸载", "Uninstall"), role: .destructive) {
        switch item {
        case .scheme(let scheme): confirmUninstallScheme = scheme
        case .grammar: confirmUninstallGrammar = true
        }
      }
      .controlSize(.small)
      .disabled(!updater.controls.canStartUpdate)
    }
  }

  /// Names on this page avoid the words for how the input method works inside.
  static func title(_ kind: CloudUpdateKind) -> String {
    switch kind {
    case .momongaApp: return L("小飞鼠", "Momonga")
    case .wanxiangSchema: return PinyinScheme.wanxiang.title
    case .wanxiangDicts: return L("万象词库", "Wanxiang Dictionaries")
    case .wanxiangGrammar: return L("长句增强", "Long Sentence Boost")
    case .icePinyin: return PinyinScheme.ice.title
    case .switchScheme: return L("切换词库", "Switching Dictionaries")
    }
  }

  private static func symbol(_ kind: CloudUpdateKind) -> String {
    switch kind {
    case .wanxiangDicts: return "books.vertical"
    case .wanxiangSchema: return "doc.text"
    case .wanxiangGrammar: return "text.line.first.and.arrowtriangle.forward"
    case .icePinyin: return "snowflake"
    case .switchScheme: return "arrow.left.arrow.right"
    case .momongaApp: return "app"
    }
  }

  static func version(_ raw: String) -> String {
    let value = WanxiangUpdateManager.normalizeVersion(raw)
    return value.isEmpty ? L("未知", "Unknown") : value
  }

  /// What the update brings: its version or date and its size.
  private func updateDetail(_ kind: CloudUpdateKind) -> String? {
    let label: String
    var bytes: Int64?
    switch kind {
    case .momongaApp:
      guard let release = updater.remoteMomongaRelease else { return nil }
      label = Self.version(release.latestTag)
      bytes = release.assetSizeBytes
    case .wanxiangDicts:
      label = WanxiangUpdateManager.formatDate(updater.remoteDicts?.updatedAt)
      bytes = updater.remoteDicts?.sizeBytes
    case .wanxiangSchema:
      label = Self.version(updater.remoteSchema?.versionLabel ?? "")
      bytes = updater.remoteSchema?.sizeBytes
    case .wanxiangGrammar:
      label = WanxiangUpdateManager.formatDate(updater.remoteGrammar?.updatedAt)
      bytes = updater.remoteGrammar?.sizeBytes
    case .icePinyin:
      label = IcePinyin.version
    case .switchScheme:
      return nil
    }
    var parts = [label]
    if let bytes, bytes > 0 { parts.append(WanxiangUpdateManager.formatBytes(bytes)) }
    return parts.joined(separator: " · ")
  }

  // MARK: - Actions

  private func reset(_ scope: ProfileScope) {
    guard updater.controls.canEditConfiguration else {
      resetFeedback.show(false, L("正在更新或检查更新，请稍后再试。", "An update or update check is in progress. Try again shortly."))
      return
    }
    Task {
      let outcome = await coordinator.resetAllSettingsToDefaults(scope: scope)
      updater.refreshLocalInfo()
      switch outcome {
      case .complete:
        resetFeedback.show(true, coordinator.iconNeedsRestart
          ? L("已恢复默认设置。重启 Mac 后将显示飞鼠头像。", "Settings restored. Restart your Mac to use the Momonga icon.")
          : L("已恢复默认设置，之前的设置已备份。", "Settings restored. A backup of your previous settings was saved."))
      case .failed:
        resetFeedback.show(false, L("无法备份或应用设置，没有做任何更改。", "Couldn’t back up or apply settings. Nothing was changed."))
      case .iconUnchanged:
        resetFeedback.show(false, L("设置已恢复，图标未更改。请在“外观”中重试。", "Settings reset, but the icon didn’t change. Try again in Appearance."))
      }
    }
  }

  private func exportBackup() {
    guard coordinator.flushAppearance() else { return }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.zip]
    let df = DateFormatter()
    df.dateFormat = "yyyyMMdd-HHmm"
    panel.nameFieldStringValue = "Momonga-Backup-\(df.string(from: Date())).zip"
    panel.title = L("导出备份", "Export Backup")
    panel.message = L("备份含个人词典和服务地址，请妥善保管。", "The backup includes your personal dictionary and service addresses. Keep it safe.")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task {
      let result = await Task.detached(priority: .userInitiated) {
        RimeConfigManager.shared.exportBackup(to: url)
      }.value
      switch result {
      case .success(let count):
        backupFeedback.show(true, L("已导出 \(count) 项设置", count == 1 ? "Exported 1 item" : "Exported \(count) items"))
      case .failure(let err):
        backupFeedback.show(false, L("导出失败：\(err.localizedDescription)", "Export failed: \(err.localizedDescription)"))
      }
    }
  }

  private func importBackup() {
    guard updater.controls.canEditConfiguration else { return }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.zip]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.title = L("选择备份", "Choose a Backup")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    let current = coordinator.settings
    Task {
      do {
        pendingImport = try await Task.detached {
          try RimeConfigManager.shared.previewBackup(from: url, current: current)
        }.value
      } catch { backupFeedback.show(false, error.localizedDescription) }
    }
  }

  private func performImport(_ scope: ProfileScope) {
    guard let preview = pendingImport else { return }
    pendingImport = nil
    guard updater.controls.canEditConfiguration else {
      backupFeedback.show(false, L("正在更新或检查更新，请稍后再试。", "An update or update check is in progress. Try again shortly."))
      return
    }
    Task {
      switch await coordinator.importConfiguration(preview, scope: scope) {
      case .success(let count):
        updater.refreshLocalInfo()
        backupFeedback.show(true, L("已导入 \(count) 项设置", count == 1 ? "Imported 1 item" : "Imported \(count) items"))
      case .failure(let err):
        backupFeedback.show(false, L("导入失败：\(err.localizedDescription)", "Import failed: \(err.localizedDescription)"))
      }
    }
  }
}

/// What the 更新 card lists: only what can be updated or is updating, the app first.
struct UpdateListState {
  let available: [CloudUpdateKind]
  let active: CloudUpdateKind?

  var showUpdateAll: Bool { available.count > 1 }

  var rows: [CloudUpdateKind] {
    let order = [CloudUpdateKind.momongaApp] + CloudUpdateKind.allCases.filter { $0 != .momongaApp }
    return order.filter { $0 == active || available.contains($0) }
  }

  /// The dot on 通用 in the sidebar is only for a new version of 小飞鼠. 万象 publishes its word
  /// lists nightly, so its updates are listed here without a dot.
  static func showsSidebarDot(_ available: [CloudUpdateKind]) -> Bool { available.contains(.momongaApp) }

  /// The words after 「小飞鼠 2.0.0 ·」. Nil before the first check or when the check failed,
  /// which the card explains in its own line.
  static func appStatus(checking: Bool, updating: (index: Int, total: Int)?, available: Int,
                        failed: Bool, checked: Bool) -> String? {
    if checking { return L("正在检查…", "Checking…") }
    if let updating { return L("正在更新 \(updating.index)/\(updating.total)", "Updating \(updating.index) of \(updating.total)") }
    if available > 0 { return L("\(available) 个更新", available == 1 ? "1 update" : "\(available) updates") }
    if failed || !checked { return nil }
    return L("已是最新", "Up to date")
  }
}

/// Something 管理组件 can remove: the 词库 not in use, or the large optional model.
enum ManagedComponent: Hashable {
  case scheme(PinyinScheme)
  case grammar

  static func list(active: PinyinScheme?, wanxiang: Bool, ice: Bool, grammar: Bool) -> [ManagedComponent] {
    var result: [ManagedComponent] = []
    if active == .ice && wanxiang { result.append(.scheme(.wanxiang)) }
    if active == .wanxiang && ice { result.append(.scheme(.ice)) }
    if grammar { result.append(.grammar) }
    return result
  }
}

/// Confirms what goes away. When Squirrel shares the typing folder, the user decides what
/// happens to it; otherwise the folder is only Momonga's and goes to the Trash with the app.
struct UninstallSheet: View {
  @ObservedObject var lifecycle: AppLifecycle
  /// Squirrel uses the same typing folder.
  let shared: Bool
  @Environment(\.dismiss) private var dismiss
  @State private var rime = Uninstaller.Rime.ownFiles
  @State private var problem: String?

  static func removed(shared: Bool) -> [String] {
    var items = [L("小飞鼠输入法", "The Momonga input method"),
                 L("设置、听写记录和下载的语音模型", "Settings, dictation history and downloaded speech models"),
                 L("保存的服务密钥和登录状态", "Saved service keys and sign-ins"),
                 L("登录时启动", "Opening at login")]
    if !shared {
      items.append(L("词库、个人词典和输入习惯，移到废纸篓", "Dictionaries, personal words and typing history, moved to the Trash"))
    }
    return items + [L("小飞鼠 App，移到废纸篓", "The Momonga app, moved to the Trash")]
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(L("卸载小飞鼠？", "Uninstall Momonga?")).font(.headline)
      VStack(alignment: .leading, spacing: 6) {
        ForEach(Self.removed(shared: shared), id: \.self) { item in
          Label(item, systemImage: "minus.circle")
            .font(.rowTitle)
            .foregroundStyle(.primary)
        }
      }
      Text(L("同步文件夹会保留，其他 Mac 可能还在使用。", "Your sync folder stays, since other Macs may still use it."))
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if shared {
        VStack(alignment: .leading, spacing: 6) {
          Text(L("鼠须管也在使用这台 Mac 上的输入设置和词库：", "Squirrel also uses the typing settings and dictionaries on this Mac:"))
            .font(.rowTitle)
            .fixedSize(horizontal: false, vertical: true)
          Picker(L("输入设置和词库", "Typing settings and dictionaries"), selection: $rime) {
            Text(L("只删除小飞鼠的文件", "Remove only Momonga’s files")).tag(Uninstaller.Rime.ownFiles)
            Text(L("全部保留", "Keep everything")).tag(Uninstaller.Rime.keep)
            Text(L("全部删除，包括鼠须管的", "Remove everything, including Squirrel’s")).tag(Uninstaller.Rime.everything)
          }
          .pickerStyle(.radioGroup)
          .labelsHidden()
        }
      }
      if let problem { ResultLine(ok: false, text: problem) }
      HStack {
        if lifecycle.uninstalling {
          ProgressView().controlSize(.small)
          Text(L("正在卸载…", "Uninstalling…")).font(.rowDetail).foregroundStyle(.secondary)
        }
        Spacer()
        Button(L("取消", "Cancel")) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(L("卸载", "Uninstall"), role: .destructive) {
          problem = lifecycle.uninstall(rime: shared ? rime : .everything)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color.danger)
      }
      .padding(.top, 4)
    }
    .padding(22)
    .frame(width: 440)
    .fixedSize(horizontal: false, vertical: true)
    .disabled(lifecycle.uninstalling)
    .interactiveDismissDisabled(lifecycle.uninstalling)
  }
}
