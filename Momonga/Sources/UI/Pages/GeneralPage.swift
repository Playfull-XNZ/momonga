import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct GeneralPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @ObservedObject private var qwenModels = QwenLocalModelManager.shared
  @ObservedObject private var appleSpeech = AppleSpeechModelManager.shared
  @State private var launchAtLogin = false
  @State private var appFeedback: (ok: Bool, text: String)?
  @State private var iCloudEnabled = false
  @State private var iCloudDisplayPath = ""
  @State private var enablingICloudSync = false
  @State private var backupFeedback: (ok: Bool, text: String)?
  @State private var managingComponents = false
  @State private var showReleaseRepoPopover = false
  @State private var repoDraft = ""
  @State private var confirmResetAll = false
  @State private var confirmUninstallGrammar = false
  @State private var confirmUninstallScheme: PinyinScheme?
  @State private var pendingImport: RimeConfigManager.BackupPreview?

  var body: some View {
    Page(
      title: L("通用", "General"),
      subtitle: L("语言、更新与备份", "Language, updates, and backups")
    ) {
      FormSection(L("应用", "App")) {
        Card {
          SettingRow(
            title: L("语言", "Language"),
            detail: L("应用与输入法菜单显示语言", "Display language for app and input menu"),
            icon: "globe"
          ) {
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
          RowDivider(leading: 54)
          SettingRow(
            title: L("登录时启动听写", "Start Dictation at Login"),
            detail: (coordinator.settings.dictationEnabled || launchAtLogin)
              ? L("登录时在后台运行以监听听写快捷键；拼音输入法由系统自动管理", "Runs in the background at login to listen for dictation shortcuts; the Pinyin input method is managed automatically by macOS")
              : L("启用语音听写后生效；拼音输入法由系统自动管理", "Available when dictation is enabled; the Pinyin input method is managed automatically by macOS"),
            icon: "power"
          ) {
            Toggle(L("登录时启动听写", "Start Dictation at Login"), isOn: $launchAtLogin)
              .toggleStyle(.switch)
              .controlSize(.small)
              .labelsHidden()
              .onChange(of: launchAtLogin) { _, on in
                guard on != LaunchAgentHelper.isEnabled() else { return }
                if !LaunchAgentHelper.setEnabled(on) {
                  launchAtLogin = LaunchAgentHelper.isEnabled()
                  flashApp(false, L("无法更新登录启动项，请检查文件权限。", "Unable to update login item. Check file permissions."))
                }
              }
          }
          .dictationSetting(coordinator.settings.dictationEnabled || launchAtLogin)
          RowDivider(leading: 54)
          ToggleRow(
            title: L("菜单栏听写图标", "Dictation Menu Bar Icon"),
            detail: L("在菜单栏显示听写图标，便于开关听写、拷贝结果和切换整理模式", "Show a dictation menu in the menu bar to toggle dictation, copy results, and switch polish modes"),
            icon: "menubar.rectangle",
            isOn: coordinator.binding(\.showMenuBarIcon)
          )
          RowDivider(leading: 54)
          SettingRow(
            title: L("设置向导", "Setup Guide"),
            detail: L("重新配置输入法安装、拼音方案与语音听写", "Review input method, Pinyin scheme, and dictation setup"),
            icon: "sparkles.rectangle.stack"
          ) {
            Button(L("打开向导…", "Open Guide…")) {
              nav.onboardingStep = 0
              nav.showOnboarding = true
            }
            .controlSize(.small)
            .disabled(!updater.controls.canOpenGuide(downloadingModel: qwenModels.activeInstallModelID != nil || appleSpeech.activeInstallLocaleID != nil))
          }
          if let appFeedback {
            RowDivider(leading: 0)
            ResultLine(ok: appFeedback.ok, text: appFeedback.text)
              .padding(.horizontal, Metrics.rowInset)
              .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
          }
        }
      }

      updateSection

      FormSection(L("同步与备份", "Sync & Backup")) {
        Card {
          SettingRow(
            title: L("iCloud 同步", "iCloud Sync"),
            detail: iCloudEnabled
              ? L("\(iCloudDisplayPath) · 在多台 Mac 间合并用户词库，不覆盖其他设备数据", "\(iCloudDisplayPath) · Merges user vocabulary across Macs without overwriting other devices")
              : L("通过 iCloud 云盘按设备目录合并多台 Mac 的用户词库并备份本机配置", "Merges user vocabulary across Macs and backs up local settings in iCloud Drive"),
            icon: "icloud"
          ) {
            if iCloudEnabled {
              HStack(spacing: 8) {
                Button(L("立即同步", "Sync Now")) {
                  let ok = RimeConfigManager.shared.triggerSync()
                  flashBackup(ok, ok ? L("已开始同步用户词库", "User dictionary sync started") : L("小飞鼠输入法未运行", "Momonga Input Method is not running"))
                }
                .controlSize(.small)
                Button(L("打开文件夹", "Open Folder")) {
                  RimeConfigManager.shared.openICloudSyncDirectory()
                }
                .controlSize(.small)
              }
            } else {
              HStack(spacing: 8) {
                if enablingICloudSync {
                  ProgressView().controlSize(.mini)
                }
                Button(L("启用同步", "Enable Sync")) {
                  enableICloudSync()
                }
                .controlSize(.small)
                .disabled(enablingICloudSync)
              }
            }
          }
          RowDivider(leading: 54)
          SettingRow(
            title: L("配置备份", "Configuration Backup"),
            detail: L("导出或还原输入法配置与偏好，不含密钥", "Export or restore settings and preferences (excludes API keys)"),
            icon: "archivebox"
          ) {
            HStack(spacing: 8) {
              Button(L("导出…", "Export…")) { exportBackup() }
                .controlSize(.small)
              Button(L("导入…", "Import…")) { importBackup() }
                .controlSize(.small)
                .disabled(!updater.controls.canEditConfiguration)
            }
          }
          if let backupFeedback {
            RowDivider(leading: 0)
            ResultLine(ok: backupFeedback.ok, text: backupFeedback.text)
              .padding(.horizontal, Metrics.rowInset)
              .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
          }
        }
      }

      FormSection(L("重置", "Reset")) {
        Card {
          SettingRow(
            title: L("恢复默认设置", "Reset All Settings"),
            detail: L("还原输入法与听写偏好设置；密钥、登录状态、词典、听写记录与本地模型将保持不变", "Resets input method and dictation preferences; keys, sign-in status, dictionaries, history, and local models are preserved"),
            icon: "arrow.counterclockwise"
          ) {
            Button(L("恢复默认…", "Reset…")) {
              confirmResetAll = true
            }
            .controlSize(.small)
            .disabled(!updater.controls.canEditConfiguration)
          }
        }
      }
    }
    .onAppear {
      refresh()
    }
    .onChange(of: l10n.revision) { _, _ in
      refresh()
    }
    .onChange(of: nav.showOnboarding) { _, shown in
      if !shown {
        refresh()
      }
    }
    .alert(L("导入配置备份？", "Restore Configuration Backup?"), isPresented: Binding(
      get: { pendingImport != nil },
      set: { if !$0 { pendingImport = nil } }
    )) {
      Button(L("取消", "Cancel"), role: .cancel) { pendingImport = nil }
      Button(L("覆盖并导入", "Restore"), role: .destructive) {
        guard let preview = pendingImport else { return }
        pendingImport = nil
        guard updater.controls.canEditConfiguration else {
          flashBackup(false, L("正在更新或检查更新，请稍后再试。", "An update or update check is in progress. Try again shortly."))
          return
        }
        performImportBackup(preview)
      }
    } message: {
      Text(
        (pendingImport?.hasAppSettings == true
          ? L(
            "请仅导入来源可信的备份文件。导入应用设置将替换现有服务地址，并自动关闭语音听写与云端词典共享（本地识别模式将同步关闭云端整理），请在核对服务地址后再重新启用。本机密钥、更新源、记录保存偏好及设备标识将被保留。",
            "Only restore backups from trusted sources. Importing app settings replaces existing service URLs and disables dictation and cloud vocabulary sharing (cloud polish is turned off for local recognition); verify the URLs before re-enabling them. Local keys, update source, history preferences, and device identity will remain on this Mac."
          )
          : L(
            "将还原此备份中的输入法配置文件并重新部署，不会改动当前应用偏好与听写设置。",
            "Restores the input method configuration files from this backup and redeploys. Your current app preferences and dictation settings will not be changed."
          )
        ) + (pendingImport.map { $0.details.isEmpty ? "" : "\n\n" + $0.details } ?? "")
      )
    }
    .alert(L("卸载万象语法模型？", "Uninstall Wanxiang Grammar Model?"), isPresented: $confirmUninstallGrammar) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("卸载", "Uninstall"), role: .destructive) {
        Task { await updater.uninstallGrammar() }
      }
    } message: {
      Text(L(
        "将移除约 384 MB 的语法模型文件并重新部署。万象基础方案、个人词典及学习记录均会保留，稍后可随时重新下载。",
        "Removes the ~384 MB grammar model file and redeploys. Wanxiang base Pinyin, your personal dictionary, and learned words are preserved, and you can download it again anytime."
      ))
    }
    .alert(
      L("卸载\(confirmUninstallScheme?.title ?? "")？", "Uninstall \(confirmUninstallScheme?.title ?? "")?"),
      isPresented: Binding(
        get: { confirmUninstallScheme != nil },
        set: { if !$0 { confirmUninstallScheme = nil } }
      )
    ) {
      Button(L("取消", "Cancel"), role: .cancel) { confirmUninstallScheme = nil }
      Button(L("卸载", "Uninstall"), role: .destructive) {
        guard let scheme = confirmUninstallScheme else { return }
        confirmUninstallScheme = nil
        Task { await updater.uninstallInactiveScheme(scheme) }
      }
    } message: {
      if let scheme = confirmUninstallScheme {
        Text(
          scheme == .wanxiang && updater.localGrammarDate != nil
            ? L("将移除万象拼音的方案、词库及语法模型文件并重新部署。当前正在使用的拼音方案、个人词典与学习记录均会保留。",
                "Removes Wanxiang scheme, dictionary, and grammar model files and redeploys. Your active Pinyin scheme, personal dictionary, and learned words are preserved.")
            : L("将移除\(scheme.title)的方案与词库文件并重新部署。当前正在使用的拼音方案、个人词典与学习记录均会保留。",
                "Removes \(scheme.title) scheme and dictionary files and redeploys. Your active Pinyin scheme, personal dictionary, and learned words are preserved.")
        )
      }
    }
    .alert(L("恢复全部默认设置？", "Reset All Settings to Defaults?"), isPresented: $confirmResetAll) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Reset"), role: .destructive) {
        guard updater.controls.canEditConfiguration else {
          flashBackup(false, L("正在更新或检查更新，请稍后再试。", "An update or update check is in progress. Try again shortly."))
          return
        }
        Task {
          let ok = await coordinator.resetAllSettingsToDefaults()
          refresh()
          let restored = coordinator.iconNeedsRestart
            ? L("已恢复默认设置。重启 Mac 后将显示飞鼠头像。", "Settings restored. Restart your Mac to use the Momonga icon.")
            : L("已恢复默认设置（已自动保存重置前备份）", "Settings restored (safety backup saved)")
          flashBackup(ok, ok ? restored : L("保存或部署失败，请检查输入法状态及配置文件。", "Failed to save or deploy. Check the input method status and configuration."))
        }
      }
    } message: {
      Text(L(
        "重置前将自动保存一份安全备份。钥匙串中的 API Key、ChatGPT 登录状态、个人词典、用户词库、听写记录及已下载的本地模型均会完整保留。",
        "A backup will be saved automatically before resetting. Your Keychain API keys, ChatGPT sign-in, personal dictionary, learned vocabulary, dictation history, and downloaded local models will be preserved."
      ))
    }
  }

  // MARK: - Update Rows

  private var updateSection: some View {
    let list = UpdateListState(
      available: updater.availableUpdateKinds, active: updater.activeUpdateKind,
      managing: managingComponents, wanxiang: updater.wanxiangInstalled,
      ice: updater.iceInstalled, scheme: updater.activeScheme
    )
    let failure = updater.lastActionFeedback.flatMap { $0.ok ? nil : $0.text } ?? updater.checkError

    return FormSection(title: L("更新", "Updates")) {
      HStack(spacing: 10) {
        if updater.isUpdatingAll {
          Text(L("正在更新 \(max(1, updater.batchIndex))/\(updater.batchTotal)", "Updating \(max(1, updater.batchIndex))/\(updater.batchTotal)"))
            .monospacedDigit()
            .foregroundStyle(.secondary)
        } else if updater.isChecking {
          ProgressView().controlSize(.mini)
          Text(L("正在检查…", "Checking…")).foregroundStyle(.secondary)
        } else {
          Button {
            Task { await updater.checkAll(momongaRepo: coordinator.settings.momongaReleaseRepo, silent: false) }
          } label: {
            Label(L("检查更新", "Check for Updates"), systemImage: "arrow.clockwise")
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
          .disabled(!updater.controls.canStartUpdate)
          if list.showUpdateAll && !updater.isBlockingBusy {
            Button(L("全部更新", "Update All")) {
              managingComponents = false
              updater.startUpdateAll(momongaRepo: coordinator.settings.momongaReleaseRepo)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
          }
        }
      }
      .font(.rowDetail)
    } content: {
      Card {
        ForEach(list.rows) { kind in
          if kind != .momongaApp { RowDivider(leading: 54) }
          updateRow(kind, list: list, hasError: failure != nil)
        }
        if let failure, !updater.isBusy {
          RowDivider(leading: 0)
          ResultLine(ok: false, text: failure)
            .padding(.horizontal, Metrics.rowInset)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        }
      }
      HStack(spacing: 8) {
        if let date = updater.lastCheckedAt {
          let when = Calendar.current.isDateInToday(date) ? L("今天", "Today") : WanxiangUpdateManager.formatDate(date)
          Text(L("上次检查　\(when)", "Last checked  \(when)"))
        }
        Spacer(minLength: 0)
        Button { managingComponents.toggle() } label: {
          HStack(spacing: 4) {
            Text(list.disclosureTitle)
            Image(systemName: list.disclosureSymbol)
              .font(.system(size: 9, weight: .semibold)).accessibilityHidden(true)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
      .font(.rowDetail)
      .foregroundStyle(.secondary)
      .padding(.horizontal, 4)
      .padding(.bottom, 4)
      Card {
        ToggleRow(
          title: L("每日检查更新", "Check for Updates Daily"),
          icon: "arrow.triangle.2.circlepath",
          isOn: coordinator.binding(\.autoCheckUpdates)
        )
        if updater.wanxiangInstalled && updater.activeScheme == .wanxiang {
          RowDivider(leading: 54)
          ToggleRow(
            title: L("自动更新万象词库", "Update Wanxiang Dictionaries Automatically"),
            icon: "arrow.down.circle",
            isOn: coordinator.binding(\.autoUpdateWanxiangDicts)
          )
          .opacity(coordinator.settings.autoCheckUpdates ? 1 : 0.45)
          .disabled(!coordinator.settings.autoCheckUpdates)
        }
      }
    }
  }

  private func updateRow(_ kind: CloudUpdateKind, list: UpdateListState, hasError: Bool) -> some View {
    let active = list.active == kind
    let pending = list.available.contains(kind)
    let app = kind == .momongaApp
    let inactive = list.inactiveScheme(for: kind)
    let optionalModel = kind == .wanxiangGrammar && updater.localGrammarDate == nil
    let title = inactive == .wanxiang ? L("万象拼音", "Wanxiang Pinyin") : kind.title

    return HStack(spacing: 12) {
      if app {
        MomongaLogoShape()
          .fill(Color.secondary, style: FillStyle(eoFill: true))
          .frame(width: 17, height: 14)
          .frame(width: 26, height: 26)
          .background(Color.fillMedium, in: Circle())
          .accessibilityHidden(true)
      } else {
        RowIcon(symbol: updateSymbol(kind))
      }
      VStack(alignment: .leading, spacing: 2) {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
          Text(title).font(.rowTitle)
          if app && !active {
            Text(version(updater.localAppVersion)).font(.rowDetail).foregroundStyle(.secondary)
          }
        }
        if active {
          Text(updater.activePhase).font(.rowDetail).foregroundStyle(.secondary).monospacedDigit()
          ProgressView(value: updater.activeProgress)
            .progressViewStyle(.linear)
            .controlSize(.small)
        } else if !app || pending {
          Text(updateDetail(kind, pending: pending, inactive: inactive != nil))
            .font(.rowDetail).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 6)
      if active {
        Button(L("取消", "Cancel")) { updater.cancelUpdate() }
          .disabled(updater.isCommitting)
      } else {
        if app && list.managing {
          Button(L("更新源…", "Source…")) {
            repoDraft = coordinator.settings.momongaReleaseRepo
            showReleaseRepoPopover = true
          }
          .disabled(!updater.controls.canEditConfiguration)
          .popover(isPresented: $showReleaseRepoPopover, arrowEdge: .bottom) {
            releaseRepoPopoverContent
          }
        }
        if pending {
          let update = Button(L("更新", "Update")) {
            managingComponents = false
            updater.startUpdate(kind, momongaRepo: app ? coordinator.settings.momongaReleaseRepo : "")
          }
          .disabled(!updater.controls.canStartUpdate)
          if list.showUpdateAll {
            update.buttonStyle(.bordered)
          } else {
            update.buttonStyle(.borderedProminent)
          }
        } else if app {
          if !list.managing && list.available.isEmpty && !hasError && !updater.isBusy && !updater.isChecking
            && updater.remoteMomongaRelease != nil && !coordinator.settings.momongaReleaseRepo.isEmpty {
            Text(L("已是最新", "Up to Date")).font(.rowDetail).foregroundStyle(.secondary)
          }
        } else if list.managing && inactive != .wanxiang {
          Button(optionalModel ? L("下载", "Download") : L("重新安装", "Reinstall")) {
            updater.startUpdate(kind)
          }
          .disabled(!updater.controls.canStartUpdate)
        }
        if list.managing, inactive != nil || (kind == .wanxiangGrammar && !optionalModel) {
          Button(L("卸载", "Uninstall"), role: .destructive) {
            if let inactive { confirmUninstallScheme = inactive }
            else { confirmUninstallGrammar = true }
          }
          .disabled(!updater.controls.canStartUpdate)
        }
      }
    }
    .controlSize(.small)
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 54)
  }

  private func updateSymbol(_ kind: CloudUpdateKind) -> String {
    switch kind {
    case .wanxiangDicts: return "books.vertical"
    case .wanxiangSchema: return "doc.text"
    case .wanxiangGrammar: return "brain"
    case .icePinyin: return "snowflake"
    case .switchScheme: return "arrow.left.arrow.right"
    case .momongaApp: return "app"
    }
  }

  private func version(_ raw: String) -> String {
    let value = WanxiangUpdateManager.normalizeVersion(raw)
    return value.isEmpty ? L("未知", "Unknown") : value
  }

  private func updateDetail(_ kind: CloudUpdateKind, pending: Bool, inactive: Bool) -> String {
    let label: String
    var bytes: Int64?
    switch kind {
    case .momongaApp:
      guard let release = updater.remoteMomongaRelease else { return "" }
      label = version(release.latestTag)
      bytes = release.assetSizeBytes
    case .wanxiangDicts:
      label = WanxiangUpdateManager.formatDate(pending ? updater.remoteDicts?.updatedAt : updater.localDictsDate)
      if pending { bytes = updater.remoteDicts?.sizeBytes }
    case .wanxiangSchema:
      label = version(pending ? updater.remoteSchema?.versionLabel ?? "" : updater.localSchemaVersion)
      if pending { bytes = updater.remoteSchema?.sizeBytes }
    case .wanxiangGrammar:
      if updater.localGrammarDate == nil {
        let size = updater.remoteGrammar.map { WanxiangUpdateManager.formatBytes($0.sizeBytes) } ?? L("约 384 MB", "About 384 MB")
        return L("可选 · \(size)", "Optional · \(size)")
      }
      label = WanxiangUpdateManager.formatDate(pending ? updater.remoteGrammar?.updatedAt : updater.localGrammarDate)
      bytes = pending ? updater.remoteGrammar?.sizeBytes : updater.localGrammarSizeBytes
    case .icePinyin:
      label = IcePinyin.version
    case .switchScheme:
      return ""
    }
    var parts = [label]
    if let bytes, bytes > 0 { parts.append(WanxiangUpdateManager.formatBytes(bytes)) }
    if inactive {
      if kind == .wanxiangSchema && updater.localGrammarDate != nil {
        parts.append(L("含语法模型", "Includes grammar model"))
      }
      parts.append(L("未使用", "Inactive"))
    }
    return parts.joined(separator: " · ")
  }

  private var releaseRepoPopoverContent: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(L("小飞鼠更新源", "Momonga Update Source"))
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(.primary)

      Text(L("默认 GitHub 仓库为 \(AppSettings.defaultMomongaReleaseRepo)", "Default GitHub repository: \(AppSettings.defaultMomongaReleaseRepo)"))
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      InputField(
        placeholder: AppSettings.defaultMomongaReleaseRepo,
        text: $repoDraft,
        monospaced: true
      )

      HStack(spacing: 8) {
        if !coordinator.settings.momongaReleaseRepo.isEmpty {
          Button(L("清除", "Clear")) {
            repoDraft = ""
            coordinator.updateSettings { $0.momongaReleaseRepo = "" }
            updater.clearMomongaRelease()
            showReleaseRepoPopover = false
          }
          .controlSize(.small)
        }
        if repoDraft.trimmingCharacters(in: .whitespacesAndNewlines) != AppSettings.defaultMomongaReleaseRepo {
          Button(L("默认", "Default")) {
            repoDraft = AppSettings.defaultMomongaReleaseRepo
          }
          .controlSize(.small)
        }
        Spacer(minLength: 0)
        Button(L("保存并检查", "Save & Check")) {
          let cleaned = repoDraft.trimmingCharacters(in: .whitespacesAndNewlines)
          let previous = coordinator.settings.momongaReleaseRepo.trimmingCharacters(in: .whitespacesAndNewlines)
          coordinator.updateSettings { $0.momongaReleaseRepo = cleaned }
          if cleaned != previous {
            updater.clearMomongaRelease()
          }
          showReleaseRepoPopover = false
          Task {
            await updater.checkAll(momongaRepo: cleaned, silent: false)
          }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }
    }
    .disabled(!updater.controls.canEditConfiguration)
    .padding(14)
    .frame(width: 290)
  }

  // MARK: - Actions

  private func refresh() {
    launchAtLogin = LaunchAgentHelper.isEnabled()
    iCloudEnabled = RimeConfigManager.shared.isICloudSyncEnabled()
    iCloudDisplayPath = RimeConfigManager.shared.iCloudSyncDisplayPath()
    updater.refreshLocalInfo()
  }

  typealias SyncResult = (ok: Bool, enabled: Bool, path: String)

  static func enableSync(_ operation: @escaping @Sendable () -> SyncResult) async -> SyncResult {
    await Task.detached(priority: .userInitiated, operation: operation).value
  }

  private func enableICloudSync() {
    guard !enablingICloudSync else { return }
    enablingICloudSync = true
    Task { @MainActor in
      let result = await Self.enableSync {
        let mgr = RimeConfigManager.shared
        let ok = mgr.enableICloudSync()
        return (ok, mgr.isICloudSyncEnabled(), mgr.iCloudSyncDisplayPath())
      }
      enablingICloudSync = false
      iCloudEnabled = result.enabled
      iCloudDisplayPath = result.path
      flashBackup(
        result.ok,
        result.ok
          ? L("已启用 iCloud 同步", "iCloud Sync enabled")
          : L("无法启用 iCloud 同步", "Unable to enable iCloud Sync")
      )
    }
  }

  private func exportBackup() {
    guard coordinator.flushAppearance() else { return }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.zip]
    let df = DateFormatter()
    df.dateFormat = "yyyyMMdd-HHmm"
    panel.nameFieldStringValue = "Momonga-Backup-\(df.string(from: Date())).zip"
    panel.title = L("导出配置备份", "Export Configuration Backup")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task {
      let result = await Task.detached(priority: .userInitiated) {
        RimeConfigManager.shared.exportBackup(to: url)
      }.value
      switch result {
      case .success(let count):
        flashBackup(true, L("已导出 \(count) 项配置文件", count == 1 ? "Exported 1 configuration file" : "Exported \(count) configuration files"))
      case .failure(let err):
        flashBackup(false, L("导出失败：\(err.localizedDescription)", "Export failed: \(err.localizedDescription)"))
      }
    }
  }

  private func importBackup() {
    guard updater.controls.canEditConfiguration else { return }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.zip]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.title = L("选择配置备份", "Choose Configuration Backup")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    let current = coordinator.settings
    Task {
      do {
        pendingImport = try await Task.detached {
          try RimeConfigManager.shared.previewBackup(from: url, current: current)
        }.value
      } catch { flashBackup(false, error.localizedDescription) }
    }
  }

  private func performImportBackup(_ preview: RimeConfigManager.BackupPreview) {
    Task {
      switch await coordinator.importConfiguration(preview) {
      case .success(let count):
        refresh()
        flashBackup(true, L("已还原 \(count) 项配置文件", count == 1 ? "Restored 1 configuration file" : "Restored \(count) configuration files"))
      case .failure(let err):
        flashBackup(false, L("还原失败：\(err.localizedDescription)", "Restore failed: \(err.localizedDescription)"))
      }
    }
  }

  private func flashApp(_ ok: Bool, _ text: String) {
    withAnimation(.snappy) { appFeedback = (ok, text) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
      if appFeedback?.text == text { withAnimation(.snappy) { appFeedback = nil } }
    }
  }

  private func flashBackup(_ ok: Bool, _ text: String) {
    withAnimation(.snappy) { backupFeedback = (ok, text) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
      if backupFeedback?.text == text { withAnimation(.snappy) { backupFeedback = nil } }
    }
  }
}

/// The updater owns eligibility and install order. Display order always puts the app first.
struct UpdateListState {
  let available: [CloudUpdateKind]
  let active: CloudUpdateKind?
  let managing: Bool
  let wanxiang: Bool
  let ice: Bool
  let scheme: PinyinScheme?

  var disclosureTitle: String { managing ? L("收起", "Show Less") : L("管理组件", "Manage Components") }
  var disclosureSymbol: String { managing ? "chevron.up" : "chevron.down" }

  var showUpdateAll: Bool { available.count > 1 }

  func inactiveScheme(for kind: CloudUpdateKind) -> PinyinScheme? {
    switch (kind, scheme) {
    case (.wanxiangSchema, .ice): return .wanxiang
    case (.icePinyin, .wanxiang): return .ice
    default: return nil
    }
  }

  var rows: [CloudUpdateKind] {
    var result: [CloudUpdateKind] = [.momongaApp]
    for kind in CloudUpdateKind.allCases where kind != .momongaApp {
      if active == kind || available.contains(kind) {
        result.append(kind)
      } else if managing {
        switch kind {
        case .wanxiangSchema where wanxiang: result.append(kind)
        case .wanxiangDicts, .wanxiangGrammar:
          if wanxiang && scheme != .ice { result.append(kind) }
        case .icePinyin where ice: result.append(kind)
        default: break
        }
      }
    }
    return result
  }
}
