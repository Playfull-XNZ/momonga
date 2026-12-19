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

      FormSection(
        title: L("更新", "Updates"),
        footer: updater.wanxiangInstalled
          ? L("更新万象拼音组件时，个人词典、学习记录及现有设置均会保留。", "Updating Wanxiang components preserves your personal dictionary, learned words, and settings.")
          : (updater.iceInstalled
             ? L("重新安装雾凇拼音时，个人词典、学习记录及现有设置均会保留。", "Reinstalling Rime Ice preserves your personal dictionary, learned words, and settings.")
             : nil)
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
            .disabled(updater.isCommitting)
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
            .foregroundStyle(updater.controls.canStartUpdate ? Color.accentColor : Color.secondary)
            .disabled(!updater.controls.canStartUpdate)

            if updater.availableUpdateCount > 0 && !updater.isBlockingBusy {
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
        VStack(spacing: 12) {
          Card {
            coreVersionRow
            if updater.wanxiangInstalled {
              let wanxiangInactive = updater.activeScheme != nil && updater.activeScheme != .wanxiang
              if wanxiangInactive {
                RowDivider(leading: 54)
                inactiveWanxiangRow
              } else {
                RowDivider(leading: 54)

                updateItemRow(
                  kind: .wanxiangDicts,
                  icon: "books.vertical",
                  detail: dictsDetail(inactive: false),
                  hasUpdate: updater.hasDictsUpdate,
                  remoteAvailable: updater.remoteDicts != nil,
                  sizeText: updater.remoteDicts.map { WanxiangUpdateManager.formatBytes($0.sizeBytes) }
                )
                RowDivider(leading: 54)

                updateItemRow(
                  kind: .wanxiangSchema,
                  icon: "doc.text",
                  detail: schemaDetail(inactive: false),
                  hasUpdate: updater.hasSchemaUpdate,
                  remoteAvailable: updater.remoteSchema != nil,
                  sizeText: updater.remoteSchema.map { WanxiangUpdateManager.formatBytes($0.sizeBytes) }
                )
                RowDivider(leading: 54)

                updateItemRow(
                  kind: .wanxiangGrammar,
                  icon: "brain",
                  detail: grammarDetail(inactive: false),
                  hasUpdate: updater.hasGrammarUpdate,
                  remoteAvailable: updater.remoteGrammar != nil,
                  sizeText: updater.remoteGrammar.map { WanxiangUpdateManager.formatBytes($0.sizeBytes) },
                  onUninstall: updater.localGrammarDate != nil ? { confirmUninstallGrammar = true } : nil
                )
              }
            }

            if updater.iceInstalled {
              RowDivider(leading: 54)
              iceVersionRow
            }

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
          flashBackup(ok, ok ? L("已恢复默认设置（已自动保存重置前备份）", "Settings restored (safety backup saved)") : L("保存或部署失败，请检查输入法状态及配置文件。", "Failed to save or deploy. Check the input method status and configuration."))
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

  @ViewBuilder
  private func updateItemRow(
    kind: CloudUpdateKind,
    icon: String,
    detail: String,
    hasUpdate: Bool,
    remoteAvailable: Bool,
    sizeText: String?,
    isInactive: Bool = false,
    onUninstall: (() -> Void)? = nil
  ) -> some View {
    let isUpdatingThis = updater.activeUpdateKind == kind
    let isBusyElsewhere = updater.isChecking || (updater.isBlockingBusy && !isUpdatingThis)
    let optionalDownload = kind == .wanxiangGrammar && updater.localGrammarDate == nil

    HStack(alignment: .center, spacing: 12) {
      RowIcon(symbol: icon)
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(kind.title)
            .font(.rowTitle)
            .foregroundStyle(.primary)
          if isInactive {
            StatusPill(text: L("未使用", "Inactive"), color: .secondary)
          }
          if hasUpdate && !isUpdatingThis && !optionalDownload {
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
        .disabled(updater.isCommitting)
        .controlSize(.small)
      } else {
        HStack(spacing: 8) {
          if optionalDownload {
            Button(L("下载", "Download")) {
              updater.startUpdate(kind)
            }
            .controlSize(.small)
            .disabled(isBusyElsewhere)
          } else if hasUpdate {
            Button(sizeText != nil ? L("更新 (\(sizeText!))", "Update (\(sizeText!))") : L("更新", "Update")) {
              updater.startUpdate(kind)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isBusyElsewhere)
          } else if remoteAvailable {
            if !isInactive {
              StatusPill(text: L("已是最新", "Up to Date"), color: .ok, symbol: "checkmark")
            }
            Button(L("重新安装", "Reinstall")) {
              updater.startUpdate(kind)
            }
            .controlSize(.small)
            .disabled(isBusyElsewhere)
          } else {
            Button(L("更新", "Update")) {
              updater.startUpdate(kind)
            }
            .controlSize(.small)
            .disabled(isBusyElsewhere)
          }
          if let onUninstall {
            Button(L("卸载", "Uninstall"), action: onUninstall)
              .controlSize(.small)
              .disabled(isBusyElsewhere)
          }
        }
      }
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 54)
  }

  private var inactiveWanxiangRow: some View {
    let isBusyElsewhere = !updater.controls.canStartUpdate
    let detail: String = {
      var parts = [String]()
      if !updater.localSchemaVersion.isEmpty {
        parts.append("v\(WanxiangUpdateManager.normalizeVersion(updater.localSchemaVersion))")
      }
      if updater.localGrammarDate != nil {
        parts.append(L("含语法模型", "Includes grammar model"))
      }
      if parts.isEmpty {
        return L("已下载于本机，可在“拼音与按键”中切换启用", "Installed on this Mac; switch to it in Pinyin & Keys")
      }
      return parts.joined(separator: " · ") + L(" · 可在“拼音与按键”中切换启用", " · Switch in Pinyin & Keys")
    }()
    return HStack(alignment: .center, spacing: 12) {
      RowIcon(symbol: "doc.text")
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(L("万象拼音", "Wanxiang Pinyin"))
            .font(.rowTitle)
            .foregroundStyle(.primary)
          StatusPill(text: L("未使用", "Inactive"), color: .secondary)
        }
        Text(detail)
          .font(.rowDetail)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 10)
      Button(L("卸载", "Uninstall")) {
        confirmUninstallScheme = .wanxiang
      }
      .controlSize(.small)
      .disabled(isBusyElsewhere)
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 54)
  }

  private var iceVersionRow: some View {
    let isUpdatingIce = updater.activeUpdateKind == .icePinyin
    let isBusyElsewhere = updater.isChecking || (updater.isBlockingBusy && !isUpdatingIce)
    let isInactive = updater.activeScheme != nil && updater.activeScheme != .ice

    return HStack(alignment: .center, spacing: 12) {
      RowIcon(symbol: "snowflake")
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(L("雾凇拼音", "Rime Ice"))
            .font(.rowTitle)
            .foregroundStyle(.primary)
          if isInactive {
            StatusPill(text: L("未使用", "Inactive"), color: .secondary)
          }
        }
        if isUpdatingIce {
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
          Text(L("\(IcePinyin.version) · 固定版本", "\(IcePinyin.version) · Fixed version"))
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 10)
      if isUpdatingIce {
        Button(L("取消", "Cancel")) {
          updater.cancelUpdate()
        }
        .disabled(updater.isCommitting)
        .controlSize(.small)
      } else {
        HStack(spacing: 8) {
          Button(L("重新安装", "Reinstall")) {
            updater.startUpdate(.icePinyin)
          }
          .controlSize(.small)
          .disabled(isBusyElsewhere)
          if isInactive {
            Button(L("卸载", "Uninstall")) {
              confirmUninstallScheme = .ice
            }
            .controlSize(.small)
            .disabled(isBusyElsewhere)
          }
        }
      }
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 54)
  }

  private var coreVersionRow: some View {
    let isUpdatingSelf = updater.activeUpdateKind == .momongaApp
    let isBusyElsewhere = updater.isChecking || (updater.isBlockingBusy && !isUpdatingSelf)
    let hasRepo = !coordinator.settings.momongaReleaseRepo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

    return HStack(alignment: .center, spacing: 12) {
      MomongaLogoShape()
        .fill(Color.secondary, style: FillStyle(eoFill: true))
        .frame(width: 17, height: 14)
        .frame(width: 26, height: 26)
        .background(Color.fillMedium, in: Circle())
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(CloudUpdateKind.momongaApp.title)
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
          .disabled(updater.isCommitting)
          .controlSize(.small)
        } else if updater.hasMomongaAppUpdate {
          let sizeText = updater.remoteMomongaRelease?.assetSizeBytes.map { WanxiangUpdateManager.formatBytes($0) }
          Button(sizeText != nil ? L("更新 (\(sizeText!))", "Update (\(sizeText!))") : L("更新", "Update")) {
            updater.startUpdate(.momongaApp, momongaRepo: coordinator.settings.momongaReleaseRepo)
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
          .disabled(isBusyElsewhere)
          repoConfigButton()
        } else if hasRepo {
          if updater.remoteMomongaRelease != nil {
            StatusPill(text: L("已是最新", "Up to Date"), color: .ok, symbol: "checkmark")
          }
          repoConfigButton()
        } else {
          Button(L("更新源…", "Source…")) {
            repoDraft = coordinator.settings.momongaReleaseRepo
            showReleaseRepoPopover = true
          }
          .controlSize(.small)
          .disabled(!updater.controls.canEditConfiguration)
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

  private func repoConfigButton() -> some View {
    IconButton(symbol: "link", help: L("设置更新源", "Configure Update Source")) {
      repoDraft = coordinator.settings.momongaReleaseRepo
      showReleaseRepoPopover = true
    }
    .disabled(!updater.controls.canEditConfiguration)
    .popover(isPresented: $showReleaseRepoPopover, arrowEdge: .bottom) {
      releaseRepoPopoverContent
    }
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

  // MARK: - Formatted Details

  private func versionDetail(_ current: String, latest: String?) -> String {
    let version = WanxiangUpdateManager.normalizeVersion(current)
    let installed = version.isEmpty ? L("未知", "Unknown") : version
    guard let latest else { return installed }
    return "\(installed) → \(WanxiangUpdateManager.normalizeVersion(latest))"
  }

  private func dateDetail(_ current: Date?, latest: Date?) -> String {
    let installed = WanxiangUpdateManager.formatDate(current)
    guard let latest else { return installed }
    return "\(installed) → \(WanxiangUpdateManager.formatDate(latest))"
  }

  private var coreVersionDetail: String {
    versionDetail(updater.localAppVersion,
                  latest: updater.hasMomongaAppUpdate ? updater.remoteMomongaRelease?.latestTag : nil)
  }

  private func dictsDetail(inactive: Bool) -> String {
    dateDetail(updater.localDictsDate, latest: (!inactive && updater.hasDictsUpdate) ? updater.remoteDicts?.updatedAt : nil)
  }

  private func schemaDetail(inactive: Bool) -> String {
    versionDetail(updater.localSchemaVersion, latest: (!inactive && updater.hasSchemaUpdate) ? updater.remoteSchema?.versionLabel : nil)
  }

  private func grammarDetail(inactive: Bool) -> String {
    if updater.localGrammarDate == nil {
      let size = updater.remoteGrammar.map { WanxiangUpdateManager.formatBytes($0.sizeBytes) }
        ?? L("约 384 MB", "About 384 MB")
      return L("可选 · \(size)", "Optional · \(size)")
    }
    let showUpdate = !inactive && updater.hasGrammarUpdate
    let date = dateDetail(updater.localGrammarDate, latest: showUpdate ? updater.remoteGrammar?.updatedAt : nil)
    guard !showUpdate, updater.localGrammarSizeBytes > 0 else { return date }
    return "\(date) · \(WanxiangUpdateManager.formatBytes(updater.localGrammarSizeBytes))"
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
