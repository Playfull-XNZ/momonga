import AppKit
import SwiftUI

struct VocabularySyncRow: View {
  @ObservedObject private var service: ProfileSyncService
  private var manager: RimeConfigManager { service.manager }
  let onboarding: Bool

  init(coordinator: DictationCoordinator, onboarding: Bool = false) {
    service = coordinator.profileSync
    self.onboarding = onboarding
  }
  @State private var state: RimeConfigManager.SyncState?
  @State private var showDetails = false
  @State private var busy = false
  @State private var error: String?
  @State private var feedback = RowFeedback()
  @State private var revision = 0

  var body: some View {
    SettingRow(title: onboarding && state?.path == nil
               ? L("在其他 Mac 上同步吗？", "Sync across Macs?") : L("云同步", "Cloud Sync"),
               detail: summary, icon: "icloud") {
      HStack(spacing: 8) {
        if busy || state == nil {
          ProgressView().controlSize(.mini)
        } else if let state {
          if state.enabled && !onboarding && service.conflicts.isEmpty {
            Button(L("立即同步", "Sync Now")) { perform(.request) }
          }
          Button(state.path == nil ? L("设置同步…", "Set Up…") :
                  state.syncsProfile && !service.conflicts.isEmpty ? L("查看差异…", "Review…") : L("管理…", "Manage…")) {
            error = nil
            showDetails = true
          }
        }
      }
      .controlSize(.small)
      .fixedSize()
    }
    .task(id: revision) {
      guard !busy, !showDetails else { return }
      let next = await Self.background { manager.syncState() }
      if !Task.isCancelled, !busy, !showDetails { state = next }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      if !showDetails { revision += 1 }
    }
    .sheet(isPresented: $showDetails, onDismiss: { revision += 1 }) {
      if let state {
        SyncFolderSheet(state: state, busy: busy || service.running, error: $error, perform: perform,
                        conflicts: service.conflicts, resolve: service.resolve, issue: service.issue)
          .interactiveDismissDisabled(busy)
      }
    }
    feedback.row()
  }

  private var summary: String {
    guard let state else { return L("正在读取设置…", "Reading settings…") }
    guard let path = state.path else {
      return onboarding ? L("可选。同步个人词典、常用词和输入设置。", "Optional. Sync your dictionary, frequent words and typing settings.")
                        : L("未开启 · 个人词典、常用词和输入设置", "Off · Dictionary, word rankings and typing settings")
    }
    if state.syncsProfile {
      if let issue = service.issue { return issue }
      if !service.conflicts.isEmpty {
        return L("有 \(service.conflicts.count) 项设置需要选择", "Review conflicting settings (\(service.conflicts.count))")
      }
    }
    let status = state.paused ? L("已暂停", "Paused")
      : !state.enabled ? L("请检查文件夹", "Check folder")
      : state.confirmed == nil ? L("仅常用词自动合并", "Word rankings only") : L("自动同步", "Automatic")
    let folder = state.folder.map { folder in
      let display = manager.syncDisplayPath(folder)
      return display == folder.path ? folder.lastPathComponent : display
    } ?? (path as NSString).lastPathComponent
    return status + " · " + folder
  }

  static func background<T: Sendable>(_ operation: @escaping @Sendable () -> T) async -> T {
    await Task.detached(priority: .userInitiated, operation: operation).value
  }

  private func perform(_ action: RimeConfigManager.SyncAction) {
    guard let expected = state, !busy else { return }
    busy = true
    error = nil
    Task { @MainActor in
      let (result, next) = await Self.background { [manager] in
        let result = Result { try manager.changeSync(action, from: expected) }
        return (result, manager.syncState())
      }
      state = next
      busy = false
      switch result {
      case .success(let outcome):
        service.configured(next)
        showDetails = false
        switch outcome {
        case .saved:
          feedback.show(true, next.path == nil
            ? L("已断开，文件已保留", "Disconnected. Your files were kept.")
            : L("自动同步已暂停，文件已保留", "Auto-sync paused. Your files were kept."))
        case .requested: feedback.show(true, L("已发送同步请求。传输进度请在访达中查看。", "Sync requested. Check transfer progress in Finder."))
        case .deferred: feedback.show(true, L("已请求同步。常用词将在输入法运行并空闲后合并。", "Sync requested. Word rankings merge when the keyboard is running and idle."))
        }
      case .failure(let problem):
        let message = Self.message(problem)
        if showDetails { error = message } else { feedback.show(false, message, duration: .seconds(9)) }
      }
    }
  }

  static func message(_ error: Error) -> String {
    switch error {
    case let failure as POSIXError where failure.code.rawValue == EWOULDBLOCK:
      return L("词库正在使用中，请稍后重试。", "Vocabulary is busy. Try again shortly.")
    case RimeConfigManager.SyncFailure.noCloud:
      return L("请在系统设置中开启 iCloud 云盘，或选择其他文件夹。", "Turn on iCloud Drive in System Settings or choose another folder.")
    case RimeConfigManager.SyncFailure.changed:
      return L("同步设置已更改。请重新打开此窗口，核对位置。", "Settings changed. Reopen this window to review the folder.")
    case RimeConfigManager.SyncFailure.inactive:
      return L("输入法暂未运行。下次使用小飞鼠时再试。", "Try again when the Momonga input method is running.")
    case RimeConfigManager.SyncFailure.chooseFolder:
      return L("请为小飞鼠单独选择一个文件夹。", "Choose a dedicated folder for Momonga.")
    case RimeSyncSafety.Issue.symbolicLink:
      return L("同步已停止，以免复制其他位置的文件。请移除词库或同步文件夹中的符号链接后重试。", "Sync stopped to protect files outside these folders. Remove symbolic links from the dictionary or sync folder and retry.")
    default:
      return L("小飞鼠无法读写文件。请检查文件夹权限后重试。", "Momonga can’t read or write files. Check folder permissions and try again.")
    }
  }
}

struct SyncFolderSheet: View {
  let state: RimeConfigManager.SyncState
  let busy: Bool
  @Binding var error: String?
  let perform: (RimeConfigManager.SyncAction) -> Void

  var conflicts: [ProfileSync.Conflict] = []
  var resolve: (ProfileSync.Choice) -> Void = { _ in }
  var issue: String?

  @Environment(\.dismiss) private var dismiss
  @State private var selection: URL?
  @State private var confirmDisconnect = false
  @State private var folderError: String?
  private let manager = RimeConfigManager.shared
  private var target: URL { selection ?? state.folder ?? manager.suggestedSyncFolder }
  private var configured: Bool { state.path != nil }
  private var changed: Bool { target.path != state.path }
  private var needsSetup: Bool { changed || !state.enabled }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 10) {
        Image(systemName: "icloud").font(.title).foregroundStyle(.tint)
        Text(L("云同步", "Cloud Sync")).font(.title2.bold())
        Spacer()
        if configured {
          Text(state.paused ? L("已暂停", "Paused") : state.enabled
            ? (state.confirmed == nil ? L("仅常用词自动合并", "Word rankings only") : L("自动同步已开启", "Auto-sync on"))
            : L("需要检查", "Needs attention"))
            .foregroundStyle(.secondary)
        }
      }
      VStack(alignment: .leading, spacing: 7) {
        HStack(spacing: 8) {
          Text(changed ? L("将使用的文件夹", "Proposed folder") : L("同步文件夹", "Sync folder"))
            .font(.headline)
          Spacer()
          if target.path != manager.suggestedSyncFolder.path {
            Button(L("用默认文件夹", "Use Default Folder")) { select(manager.suggestedSyncFolder) }
          }
          Button(L("选择文件夹…", "Choose Folder…")) { choose() }
        }
        .controlSize(.small)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Image(systemName: "folder.fill").foregroundStyle(.secondary)
          Text(manager.syncDisplayPath(target))
            .lineLimit(3).truncationMode(.middle).help(manager.syncDisplayPath(target)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
          if !changed && state.accessible {
            Button(L("在访达中打开", "Show in Finder")) {
              if !NSWorkspace.shared.open(target) { folderError = L("无法打开，请重新选择文件夹。", "Can’t open this folder. Choose it again.") }
            }.buttonStyle(.link)
          }
        }
        if changed {
          Text(L("请在每台 Mac 上选择同一个云盘文件夹。", "Choose the same cloud folder on each Mac."))
        }
        Text(folderNote).font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(14)
      .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
      if !changed && state.syncsProfile && !conflicts.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          Text(L("要保留哪个值？", "Which value should you keep?")).font(.headline)
          Text(L("其他更改已自动合并。选择后，已开启同步的 Mac 会采用这个值。",
                 "Other changes merge automatically. Your choice applies to all synced Macs."))
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          ScrollView {
            VStack(spacing: 12) {
              ForEach(conflicts, id: \.key) { conflict in
                HStack {
                  Text(ProfilePreferences.label(conflict.key))
                  Spacer()
                  ViewThatFits(in: .horizontal) {
                    HStack { options(for: conflict) }.fixedSize()
                    Menu(L("选择…", "Choose…")) { options(for: conflict) }.frame(width: 116)
                  }
                }
              }
            }.padding(.trailing, 8)
          }.frame(height: min(154, CGFloat(conflicts.count * 38)))
        }
      } else {
        rule("text.book.closed", L("个人词典和常用词", "Dictionary and word rankings"),
             L("新增和删除的词条会同步。在同一拼音方案中，你常选的词也会排得更靠前。",
               "Additions and deletions sync across Macs. Frequent words rank higher in the same Pinyin scheme."))
        rule("slider.horizontal.3", L("输入设置", "Typing settings"),
             L("自动合并外观、按键和拼音设置。同一项有不同改动时，由你选择保留哪个值。",
               "Appearance, keys and Pinyin settings merge automatically. You choose between conflicting changes."))
        rule("clock", L("同步时间", "When it syncs"),
             L("小飞鼠运行时自动检查，离线修改会在云盘恢复后合并。常用词在输入法空闲时更新。",
               "Momonga checks while running. Offline changes merge when files are available. Word rankings update when idle."))
        Text(L("能打开此文件夹的人可以看到你的词条、设置和各台 Mac 的文本备份。",
               "Anyone with access can read your words, settings and per-Mac text backups."))
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      if configured && !changed && state.confirmed == nil {
        Text(L("确认后，个人词典和输入设置也会在各台 Mac 间自动合并。", "Confirm to start merging your dictionary and typing settings too."))
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      if let text = folderError ?? error ?? (changed ? nil : issue) {
        ResultLine(ok: false, text: text)
      }
      Divider()
      HStack {
        if configured {
          Button(L("断开…", "Disconnect…")) { confirmDisconnect = true }
        }
        Spacer()
        if busy { ProgressView().controlSize(.small) }
        if needsSetup {
          Button(L("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
          Button(changed || state.confirmed == nil ? L("确认并开启同步", "Confirm & Enable") : state.paused
                ? L("恢复自动同步", "Resume Auto-Sync") : L("重新连接", "Reconnect")) {
            perform(.connect(target))
          }
          .buttonStyle(.borderedProminent)
        } else {
          Button(L("暂停自动同步", "Pause Auto-Sync")) { perform(.pause) }
          if state.confirmed == nil {
            Button(L("确认并同步", "Confirm & Sync")) { perform(.connect(target)) }.buttonStyle(.borderedProminent)
          } else {
            Button(conflicts.isEmpty ? L("完成", "Done") : L("稍后决定", "Decide Later")) { dismiss() }.keyboardShortcut(.defaultAction)
          }
        }
      }
    }
    .padding(22)
    .frame(width: 490)
    .fixedSize(horizontal: false, vertical: true)
    .disabled(busy)
    .alert(L("断开云同步？", "Disconnect Cloud Sync?"), isPresented: $confirmDisconnect) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("断开", "Disconnect"), role: .destructive) { perform(.disconnect) }
    } message: {
      Text(L("这台 Mac 将停止使用原文件夹。已合并的词和文件会保留。此操作不会更改 macOS 权限。",
             "This Mac will stop using the folder. Merged words and files are kept. macOS permissions won’t change."))
    }
  }

  private func options(for conflict: ProfileSync.Conflict) -> some View {
    ForEach(conflict.values, id: \.self) { value in
      Button(ProfilePreferences.display(value, for: conflict.key)) {
        resolve(.init(conflict: conflict, value: value))
      }
    }
  }

  private var folderNote: String {
    if changed {
      let action = configured ? L("确认后切换同步文件夹。", "The sync folder changes only after confirmation. ")
                              : L("确认后才会开始同步。", "Sync starts after confirmation. ")
      return action + L("文件夹权限由 macOS 管理，已有权限时可能不会弹窗。",
                        "macOS manages folder access and may not ask again.")
    }
    if !state.accessible { return L("无法访问此文件夹。请检查权限或重新选择。", "Folder unavailable. Check access or choose another folder.") }
    if let date = state.confirmed {
      return Self.confirmationText(date)
    }
    return L("沿用之前的文件夹。没有早期授权记录。",
             "Using your previous folder. The original access date is unknown.")
  }

  static func confirmationText(_ date: Date) -> String {
    let time = date.formatted(.dateTime.locale(L10n.shared.locale).year().month().day().hour().minute())
    return L("上次在小飞鼠中确认于 ", "Last confirmed in Momonga on ") + time +
      L("。文件夹权限由 macOS 管理。", ". macOS manages folder access.")
  }

  private func rule(_ icon: String, _ title: String, _ text: String) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: icon).frame(width: 18).foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 3) {
        Text(title).font(.headline)
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func select(_ url: URL) {
    selection = url
    folderError = nil
    error = nil
  }

  private func choose() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = L("选择", "Choose")
    panel.message = L("请选择只有你能访问的文件夹。", "Choose a folder only you can access.")
    panel.begin { response in
      if response == .OK, let url = panel.url { select(url) }
    }
  }
}
