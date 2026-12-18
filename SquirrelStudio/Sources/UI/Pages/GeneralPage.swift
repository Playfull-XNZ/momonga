import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct GeneralPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @State private var launchAtLogin = LaunchAgentHelper.isEnabled()
  @State private var iCloudEnabled = false
  @State private var iCloudDisplayPath = ""
  @State private var backupFeedback: (ok: Bool, text: String)?
  @State private var showReleaseRepoPopover = false
  @State private var repoDraft = ""
  @State private var confirmResetAll = false
  @State private var pendingImportURL: URL?

  var body: some View {
    Page(
      title: L("通用", "General"),
      subtitle: L("语言、云端更新与配置备份", "Language, cloud updates, and configuration backup")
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
            title: L("开机启动听写", "Start Dictation at Login"),
            detail: L("登录时后台监听听写快捷键；打字输入法始终由系统自动运行", "Keep dictation shortcut active at login; typing always runs automatically"),
            icon: "power"
          ) {
            Toggle("", isOn: $launchAtLogin)
              .toggleStyle(.switch)
              .controlSize(.small)
              .labelsHidden()
              .onChange(of: launchAtLogin) { _, on in LaunchAgentHelper.setEnabled(on) }
          }
          RowDivider(leading: 54)
          ToggleRow(
            title: L("菜单栏听写图标", "Dictation Menu Bar Icon"),
            detail: L("在菜单栏显示听写快捷菜单（拷贝结果、切整理模式）", "Show quick dictation menu in the menu bar"),
            icon: "menubar.rectangle",
            isOn: coordinator.binding(\.showMenuBarIcon)
          )
          RowDivider(leading: 54)
          SettingRow(
            title: L("系统权限", "Permissions"),
            detail: L("不申请辅助功能、输入监控或屏幕录制权限", "No Accessibility, Input Monitoring, or Screen Recording needed"),
            icon: "checkmark.shield"
          ) {
            StatusPill(text: L("免授权", "None Needed"), color: .ok, symbol: "checkmark")
          }
          RowDivider(leading: 54)
          SettingRow(
            title: L("设置向导", "Setup Guide"),
            detail: L("重新检查输入法安装、词库与听写配置", "Re-run input method, dictionary, and dictation setup"),
            icon: "sparkles.rectangle.stack"
          ) {
            Button(L("打开向导", "Open Guide")) {
              nav.onboardingStep = 0
              nav.showOnboarding = true
            }
            .controlSize(.small)
          }
        }
      }

      FormSection(
        title: L("云端更新", "Cloud Updates"),
        footer: L("万象更新会自动保留个人词典、用户词库与自定义配置。", "Wanxiang updates keep your personal dictionary, userdb, and custom settings.")
      ) {
        HStack(spacing: 10) {
          if updater.isUpdatingAll {
            HStack(spacing: 6) {
              ProgressView().controlSize(.mini)
              Text(L("正在更新 \(updater.batchIndex)/\(updater.batchTotal)", "Updating \(updater.batchIndex)/\(updater.batchTotal)"))
                .font(.rowDetail)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
            Button(L("取消", "Cancel")) {
              updater.cancelUpdate()
            }
            .buttonStyle(.plain)
            .font(.rowDetail)
            .foregroundStyle(Color.accentColor)
          } else {
            if let last = updater.lastCheckedAt, !updater.isChecking {
              Text(L("上次检查：\(WanxiangUpdateManager.formatDate(last))", "Checked \(WanxiangUpdateManager.formatDate(last))"))
                .font(.rowDetail)
                .foregroundStyle(.tertiary)
            }
            if updater.isChecking {
              ProgressView().controlSize(.mini)
            }
            Button(L("检查更新", "Check Now")) {
              Task {
                await updater.checkAll(momongaRepo: coordinator.settings.momongaReleaseRepo, silent: false)
              }
            }
            .buttonStyle(.plain)
            .font(.rowDetail)
            .foregroundStyle((updater.isChecking || updater.isBusy) ? Color.secondary : Color.accentColor)
            .disabled(updater.isChecking || updater.isBusy)

            if updater.availableUpdateCount > 0 && !updater.isBusy {
              let count = updater.availableUpdateCount
              Button(
                count > 1
                  ? L("全部更新 (\(count))", "Update All (\(count))")
                  : L("全部更新", "Update All")
              ) {
                updater.startUpdateAll(momongaRepo: coordinator.settings.momongaReleaseRepo)
              }
              .buttonStyle(.borderedProminent)
              .controlSize(.small)
            }
          }
        }
      } content: {
        Card {
          ToggleRow(
            title: L("自动检查更新", "Automatically Check for Updates"),
            detail: L("每日启动时检查万象词库、方案与小飞鼠更新", "Check daily for Wanxiang and Momonga updates"),
            icon: "arrow.triangle.2.circlepath",
            isOn: coordinator.binding(\.autoCheckUpdates)
          )
          RowDivider(leading: 54)
          ToggleRow(
            title: L("自动更新万象词库", "Auto-Update Wanxiang Dictionaries"),
            detail: L("检测到每日词库更新时静默下载并重新部署", "Silently download daily dictionary updates and redeploy"),
            icon: "arrow.down.circle",
            isOn: coordinator.binding(\.autoUpdateWanxiangDicts)
          )
          RowDivider(leading: 54)

          updateItemRow(
            kind: .wanxiangDicts,
            icon: "books.vertical",
            detail: dictsDetail,
            hasUpdate: updater.hasDictsUpdate,
            remoteAvailable: updater.remoteDicts != nil,
            sizeText: updater.remoteDicts.map { WanxiangUpdateManager.formatBytes($0.sizeBytes) }
          )
          RowDivider(leading: 54)

          updateItemRow(
            kind: .wanxiangSchema,
            icon: "doc.text",
            detail: schemaDetail,
            hasUpdate: updater.hasSchemaUpdate,
            remoteAvailable: updater.remoteSchema != nil,
            sizeText: updater.remoteSchema.map { WanxiangUpdateManager.formatBytes($0.sizeBytes) }
          )
          RowDivider(leading: 54)

          updateItemRow(
            kind: .wanxiangGrammar,
            icon: "brain",
            detail: grammarDetail,
            hasUpdate: updater.hasGrammarUpdate,
            remoteAvailable: updater.remoteGrammar != nil,
            sizeText: updater.remoteGrammar.map { WanxiangUpdateManager.formatBytes($0.sizeBytes) }
          )
          RowDivider(leading: 54)

          coreVersionRow

          if let err = updater.checkError {
            RowDivider(leading: 0)
            ResultLine(ok: false, text: err)
              .padding(.horizontal, Metrics.rowInset)
              .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
          } else if let fb = updater.lastActionFeedback {
            RowDivider(leading: 0)
            ResultLine(ok: fb.ok, text: fb.text)
              .padding(.horizontal, Metrics.rowInset)
              .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
          }
        }
      }

      FormSection(L("同步与备份", "Sync & Backup")) {
        Card {
          SettingRow(
            title: L("iCloud 同步", "iCloud Sync"),
            detail: iCloudEnabled
              ? L("\(iCloudDisplayPath) · 仅合并多机词库，不覆盖其他设备", "\(iCloudDisplayPath) · Merges user vocabulary across Macs")
              : L("在 iCloud 云盘按设备目录合并用户词库并备份本机配置", "Merges user vocabulary across Macs in iCloud Drive"),
            icon: "icloud"
          ) {
            if iCloudEnabled {
              HStack(spacing: 8) {
                Button(L("立即同步", "Sync Now")) {
                  let ok = RimeConfigManager.shared.triggerSync()
                  flashBackup(ok, ok ? L("已开始同步用户词库", "User dictionary sync started") : L("未检测到小飞鼠输入法", "Momonga input method not detected"))
                }
                .controlSize(.small)
                Button(L("打开文件夹", "Open Folder")) {
                  RimeConfigManager.shared.openICloudSyncDirectory()
                }
                .controlSize(.small)
              }
            } else {
              Button(L("开启同步", "Enable Sync")) {
                let ok = RimeConfigManager.shared.enableICloudSync()
                iCloudEnabled = RimeConfigManager.shared.isICloudSyncEnabled()
                iCloudDisplayPath = RimeConfigManager.shared.iCloudSyncDisplayPath()
                flashBackup(ok, ok ? L("已开启 iCloud 同步", "iCloud Sync enabled") : L("无法开启 iCloud 同步", "Failed to enable iCloud Sync"))
              }
              .controlSize(.small)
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
            }
          }
          RowDivider(leading: 54)
          SettingRow(
            title: L("恢复默认设置", "Reset All Settings"),
            detail: L("还原输入法与听写偏好；保留密钥、登录态、词典、词库、记录与本地模型", "Restores preferences; keeps keys, sign-in, dictionaries, history, and local models"),
            icon: "arrow.counterclockwise"
          ) {
            Button(L("恢复默认…", "Reset…")) {
              confirmResetAll = true
            }
            .controlSize(.small)
          }
          if let backupFeedback {
            RowDivider(leading: 0)
            ResultLine(ok: backupFeedback.ok, text: backupFeedback.text)
              .padding(.horizontal, Metrics.rowInset)
              .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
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
      get: { pendingImportURL != nil },
      set: { if !$0 { pendingImportURL = nil } }
    )) {
      Button(L("取消", "Cancel"), role: .cancel) { pendingImportURL = nil }
      Button(L("覆盖并导入", "Restore"), role: .destructive) {
        guard let url = pendingImportURL else { return }
        pendingImportURL = nil
        performImportBackup(from: url)
      }
    } message: {
      Text(L(
        "将用备份中的配置覆盖当前的输入法配置与偏好设置，并自动重新部署（不会清除钥匙串密钥与本地模型）。",
        "This overwrites your current input method and app settings with the backup and redeploys. Keychain keys and local models are kept."
      ))
    }
    .alert(L("恢复全部默认设置？", "Reset All Settings to Defaults?"), isPresented: $confirmResetAll) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Reset"), role: .destructive) {
        let ok = coordinator.resetAllSettingsToDefaults()
        refresh()
        flashBackup(ok, ok ? L("已恢复默认设置（已自动保存重置前备份）", "Settings restored (safety backup saved)") : L("已恢复应用设置，但重新部署失败", "App settings restored, but IME deploy failed"))
      }
    } message: {
      Text(L(
        "重置前会自动保存一份备份。你的钥匙串 API Key、ChatGPT 登录态、个人词典、用户打字词库、听写记录与已下载的本地模型都会完整保留。",
        "A safety backup is saved first. Your Keychain API keys, ChatGPT sign-in, personal dictionary, typing userdb, dictation history, and downloaded models are preserved."
      ))
    }
  }

  // MARK: - Update Rows

  @ViewBuilder
  private func updateItemRow(
    kind: CloudUpdateKind,
    icon: String,
    detail: String,
    hasUpdate: Bool,
    remoteAvailable: Bool,
    sizeText: String?
  ) -> some View {
    let isUpdatingThis = updater.activeUpdateKind == kind
    let isBusyElsewhere = updater.isBusy && !isUpdatingThis

    HStack(alignment: .center, spacing: 12) {
      RowIcon(symbol: icon)
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(kind.title)
            .font(.rowTitle)
            .foregroundStyle(.primary)
          if hasUpdate && !isUpdatingThis {
            Circle()
              .fill(Color.danger)
              .frame(width: 6, height: 6)
          }
        }
        if isUpdatingThis {
          VStack(alignment: .leading, spacing: 5) {
            Text(updater.activePhase)
              .font(.rowDetail)
              .foregroundStyle(.secondary)
              .monospacedDigit()
              .lineLimit(1)
            if let prog = updater.activeProgress {
              ProgressView(value: prog)
                .progressViewStyle(.linear)
                .controlSize(.small)
            } else {
              ProgressView()
                .progressViewStyle(.linear)
                .controlSize(.small)
            }
          }
          .padding(.trailing, 8)
        } else {
          Text(detail)
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      Spacer(minLength: 10)

      if isUpdatingThis {
        Button(L("取消", "Cancel")) {
          updater.cancelUpdate()
        }
        .controlSize(.small)
      } else if hasUpdate {
        Button(sizeText != nil ? L("更新 (\(sizeText!))", "Update (\(sizeText!))") : L("更新", "Update")) {
          updater.startUpdate(kind)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .disabled(isBusyElsewhere)
      } else if remoteAvailable {
        HStack(spacing: 8) {
          StatusPill(text: L("已最新", "Up to Date"), color: .ok, symbol: "checkmark")
          Button(L("重装", "Reinstall")) {
            updater.startUpdate(kind)
          }
          .controlSize(.small)
          .disabled(isBusyElsewhere)
        }
      } else {
        Button(L("更新", "Update")) {
          updater.startUpdate(kind)
        }
        .controlSize(.small)
        .disabled(isBusyElsewhere)
      }
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 54)
  }

  private var coreVersionRow: some View {
    let isUpdatingSelf = updater.activeUpdateKind == .momongaApp
    let isBusyElsewhere = updater.isBusy && !isUpdatingSelf
    let hasRepo = !coordinator.settings.momongaReleaseRepo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

    return HStack(alignment: .center, spacing: 12) {
      RowIcon(symbol: "cpu")
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(L("小飞鼠应用与输入法", "Momonga App & IME"))
            .font(.rowTitle)
            .foregroundStyle(.primary)
          if updater.hasMomongaAppUpdate && !isUpdatingSelf {
            Circle()
              .fill(Color.danger)
              .frame(width: 6, height: 6)
          }
        }
        if isUpdatingSelf {
          VStack(alignment: .leading, spacing: 5) {
            Text(updater.activePhase)
              .font(.rowDetail)
              .foregroundStyle(.secondary)
              .monospacedDigit()
              .lineLimit(1)
            if let prog = updater.activeProgress {
              ProgressView(value: prog)
                .progressViewStyle(.linear)
                .controlSize(.small)
            } else {
              ProgressView()
                .progressViewStyle(.linear)
                .controlSize(.small)
            }
          }
          .padding(.trailing, 8)
        } else {
          Text(coreVersionDetail)
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 10)
      HStack(spacing: 8) {
        if isUpdatingSelf {
          Button(L("取消", "Cancel")) {
            updater.cancelUpdate()
          }
          .controlSize(.small)
        } else if updater.hasMomongaAppUpdate {
          let sizeText = updater.remoteMomongaRelease?.assetSizeBytes.map { WanxiangUpdateManager.formatBytes($0) }
          Button(sizeText != nil ? L("更新 (\(sizeText!))", "Update (\(sizeText!))") : L("更新", "Update")) {
            updater.startUpdate(.momongaApp, momongaRepo: coordinator.settings.momongaReleaseRepo)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .disabled(isBusyElsewhere)
          repoConfigButton
        } else if hasRepo {
          if updater.remoteMomongaRelease != nil {
            StatusPill(text: L("已最新", "Up to Date"), color: .ok, symbol: "checkmark")
          }
          repoConfigButton
        } else {
          Button(L("更新源…", "Source…")) {
            repoDraft = coordinator.settings.momongaReleaseRepo
            showReleaseRepoPopover = true
          }
          .controlSize(.small)
          .disabled(isBusyElsewhere)
          .popover(isPresented: $showReleaseRepoPopover, arrowEdge: .bottom) {
            releaseRepoPopoverContent
          }
        }
      }
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 54)
  }

  private var repoConfigButton: some View {
    IconButton(symbol: "link", help: L("设置小飞鼠发布仓库", "Configure Momonga Release Repo")) {
      repoDraft = coordinator.settings.momongaReleaseRepo
      showReleaseRepoPopover = true
    }
    .popover(isPresented: $showReleaseRepoPopover, arrowEdge: .bottom) {
      releaseRepoPopoverContent
    }
  }

  private var releaseRepoPopoverContent: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(L("小飞鼠发布仓库", "Momonga Release Repo"))
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(.primary)

      Text(L("填写 GitHub 仓库（默认 \(AppSettings.defaultMomongaReleaseRepo)），用于自动检测与一键更新小飞鼠本体。", "Enter a GitHub repo (default: \(AppSettings.defaultMomongaReleaseRepo)) to enable one-click self-updates for Momonga."))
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
          coordinator.updateSettings { $0.momongaReleaseRepo = cleaned }
          showReleaseRepoPopover = false
          Task {
            await updater.checkAll(momongaRepo: cleaned, silent: false)
          }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
      }
    }
    .padding(14)
    .frame(width: 290)
  }

  // MARK: - Formatted Details

  private var dictsDetail: String {
    let localStr = WanxiangUpdateManager.formatDate(updater.localDictsDate)
    if let remote = updater.remoteDicts {
      let remoteStr = WanxiangUpdateManager.formatDate(remote.updatedAt)
      if updater.hasDictsUpdate {
        return L("当前：\(localStr) · 云端最新：\(remoteStr)", "Installed: \(localStr) · Latest: \(remoteStr)")
      }
      return L("当前：\(localStr) · 每日自动同步新词热词", "Installed: \(localStr) · Daily community dictionary")
    }
    return L("当前：\(localStr) · 每日词库", "Installed: \(localStr) · Daily dictionary")
  }

  private var schemaDetail: String {
    let localVer = updater.localSchemaVersion.isEmpty ? L("未知", "Unknown") : "v\(WanxiangUpdateManager.normalizeVersion(updater.localSchemaVersion))"
    if let remote = updater.remoteSchema {
      if updater.hasSchemaUpdate {
        return L("当前：\(localVer) · 云端最新：\(remote.versionLabel)", "Installed: \(localVer) · Latest: \(remote.versionLabel)")
      }
      return L("当前：\(localVer) · 万象基础方案", "Installed: \(localVer) · Wanxiang Base schema")
    }
    return L("当前：\(localVer) · 万象基础方案与规则脚本", "Installed: \(localVer) · Wanxiang Base schema & scripts")
  }

  private var grammarDetail: String {
    let localStr = WanxiangUpdateManager.formatDate(updater.localGrammarDate)
    let sizeStr = updater.localGrammarSizeBytes > 0 ? " (\(WanxiangUpdateManager.formatBytes(updater.localGrammarSizeBytes)))" : ""
    if let remote = updater.remoteGrammar {
      let remoteStr = WanxiangUpdateManager.formatDate(remote.updatedAt)
      if updater.hasGrammarUpdate {
        return L("当前：\(localStr)\(sizeStr) · 云端最新：\(remoteStr)", "Installed: \(localStr)\(sizeStr) · Latest: \(remoteStr)")
      }
      return L("当前：\(localStr)\(sizeStr) · LTS 语法模型", "Installed: \(localStr)\(sizeStr) · LTS grammar model")
    }
    return L("当前：\(localStr)\(sizeStr) · 提升整句与长词推理准确率", "Installed: \(localStr)\(sizeStr) · Improves sentence fluency")
  }

  private var coreVersionDetail: String {
    if let rel = updater.remoteMomongaRelease, updater.hasMomongaAppUpdate {
      return L(
        "当前：\(updater.localAppVersion) · 云端最新：\(rel.latestTag)",
        "Installed: \(updater.localAppVersion) · Latest: \(rel.latestTag)"
      )
    }
    let repo = coordinator.settings.momongaReleaseRepo.trimmingCharacters(in: .whitespacesAndNewlines)
    if !repo.isEmpty {
      return L("小飞鼠 \(updater.localAppVersion) · \(repo)", "Momonga \(updater.localAppVersion) · \(repo)")
    }
    return L("小飞鼠 \(updater.localAppVersion) · 暂未配置发布源", "Momonga \(updater.localAppVersion) · No release source configured")
  }

  // MARK: - Actions

  private func refresh() {
    launchAtLogin = LaunchAgentHelper.isEnabled()
    iCloudEnabled = RimeConfigManager.shared.isICloudSyncEnabled()
    iCloudDisplayPath = RimeConfigManager.shared.iCloudSyncDisplayPath()
    updater.refreshLocalInfo()
  }

  private func exportBackup() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.zip]
    let df = DateFormatter()
    df.dateFormat = "yyyyMMdd-HHmm"
    panel.nameFieldStringValue = "Momonga-Backup-\(df.string(from: Date())).zip"
    panel.title = L("导出配置备份", "Export Configuration Backup")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    switch RimeConfigManager.shared.exportBackup(to: url) {
    case .success(let count):
      flashBackup(true, L("已导出 \(count) 项配置文件", count == 1 ? "Exported 1 configuration file" : "Exported \(count) configuration files"))
    case .failure(let err):
      flashBackup(false, L("导出失败：\(err.localizedDescription)", "Export failed: \(err.localizedDescription)"))
    }
  }

  private func importBackup() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.zip]
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    panel.title = L("选择配置备份", "Choose Configuration Backup")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    pendingImportURL = url
  }

  private func performImportBackup(from url: URL) {
    switch RimeConfigManager.shared.restoreBackup(from: url) {
    case .success(let res):
      if res.restoredAppSettings {
        coordinator.reloadSettingsFromDisk()
      }
      refresh()
      flashBackup(true, L("已还原 \(res.filesRestored) 项配置并重新部署", res.filesRestored == 1 ? "Restored 1 file and redeployed" : "Restored \(res.filesRestored) files and redeployed"))
    case .failure(let err):
      flashBackup(false, L("还原失败：\(err.localizedDescription)", "Restore failed: \(err.localizedDescription)"))
    }
  }

  private func flashBackup(_ ok: Bool, _ text: String) {
    withAnimation(.snappy) { backupFeedback = (ok, text) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
      if backupFeedback?.text == text { withAnimation(.snappy) { backupFeedback = nil } }
    }
  }
}
