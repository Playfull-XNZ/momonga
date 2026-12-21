import AppKit
import SwiftUI

/// The 同步 row on 通用 and the optional row at the end of the guide. Both open `SyncSheet`,
/// which says what syncs, whether it works and what to do next.
struct VocabularySyncRow: View {
  @ObservedObject private var service: ProfileSyncService
  private var manager: RimeConfigManager { service.manager }
  let onboarding: Bool

  init(coordinator: DictationCoordinator, onboarding: Bool = false) {
    service = coordinator.profileSync
    self.onboarding = onboarding
  }

  @State private var state: RimeConfigManager.SyncState?
  @State private var showSheet = false
  @State private var busy = false
  @State private var message: SyncMessage?
  @State private var revision = 0

  var body: some View {
    content
      .task(id: revision) {
        guard !busy else { return }
        let next = await Self.background { [manager] in manager.syncState() }
        if !Task.isCancelled, !busy { state = next }
      }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
        if !showSheet { revision += 1 }
      }
      .sheet(isPresented: $showSheet, onDismiss: { message = nil; revision += 1 }) {
        if let state {
          SyncSheet(state: state, status: service.status, conflicts: service.conflicts,
                    running: service.running, busy: busy, message: message,
                    perform: perform, resolve: service.resolve)
            .interactiveDismissDisabled(busy)
        }
      }
  }

  @ViewBuilder private var content: some View {
    let summary = Self.summary(state, status: service.status, conflicts: service.conflicts.count)
    if onboarding {
      Card {
        if state?.path == nil {
          SettingRow(title: L("在多台 Mac 上同步？", "Sync Across Your Macs?"), icon: "icloud") {
            Button(L("设置同步…", "Set Up Sync…")) { showSheet = true }
              .controlSize(.small)
              .disabled(state == nil)
          }
        } else {
          LinkRow(title: L("同步", "Sync"), value: summary, icon: "icloud") { showSheet = true }
        }
      }
    } else {
      LinkRow(title: L("同步", "Sync"), value: summary, icon: "icloud") { showSheet = true }
        .disabled(state == nil)
    }
  }

  /// The value on the row: one word for the state, details live in the sheet.
  static func summary(_ state: RimeConfigManager.SyncState?, status: ProfileSyncStatus, conflicts: Int) -> String? {
    guard let state else { return nil }
    guard state.path != nil else { return L("未开启", "Off") }
    if state.paused { return L("已暂停", "Paused") }
    if !state.enabled || status.problem != nil { return L("需要处理", "Needs Attention") }
    if conflicts > 0 { return L("\(conflicts) 项待选择", "\(conflicts) to Review") }
    return state.confirmed == nil ? L("仅常用词顺序", "Word Order Only") : L("已开启", "On")
  }

  static func background<T: Sendable>(_ operation: @escaping @Sendable () -> T) async -> T {
    await Task.detached(priority: .userInitiated, operation: operation).value
  }

  private func perform(_ action: RimeConfigManager.SyncAction) {
    guard let expected = state, !busy else { return }
    busy = true
    message = nil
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
        switch outcome {
        case .saved:
          if next.path == nil { message = SyncMessage(ok: true, text: L("已关闭同步，文件已保留。", "Sync is off. Your files were kept.")) }
          else if next.paused { message = SyncMessage(ok: true, text: L("已暂停，文件已保留。", "Paused. Your files were kept.")) }
        case .requested:
          message = SyncMessage(ok: true, text: L("已开始同步。", "Syncing started."))
        case .deferred:
          message = SyncMessage(ok: true, text: L("常用词顺序会在输入法空闲时合并。", "Word order merges when typing is idle."))
        }
      case .failure(let problem):
        message = SyncMessage(ok: false, text: Self.message(problem))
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

struct SyncMessage: Equatable {
  let ok: Bool
  let text: String
}

/// Answers three questions from the sync status: what syncs and with which Macs, whether it
/// works, and what to do now. Turning sync on starts here too.
struct SyncSheet: View {
  let state: RimeConfigManager.SyncState
  let status: ProfileSyncStatus
  var conflicts: [ProfileSync.Conflict] = []
  var running = false
  var busy = false
  var message: SyncMessage?
  let perform: (RimeConfigManager.SyncAction) -> Void
  var resolve: (ProfileSync.Choice) -> Void = { _ in }

  @Environment(\.dismiss) private var dismiss
  @State private var selection: URL?
  @State private var confirmDisconnect = false
  @State private var folderError: String?
  private let manager = RimeConfigManager.shared

  private var configured: Bool { state.path != nil }
  private var target: URL { selection ?? state.folder ?? manager.suggestedSyncFolder }
  private var choosing: Bool { !configured || (selection != nil && selection?.path != state.path) }

  /// Whether sync works, in one line, and the one action that fixes it if any.
  enum Health: Equatable {
    case problem(String), paused, unreachable, waiting, syncing, synced(Date)
  }

  static func health(_ state: RimeConfigManager.SyncState, _ status: ProfileSyncStatus, running: Bool) -> Health {
    if let problem = status.problem { return .problem(problem.message) }
    if state.paused { return .paused }
    if !state.enabled { return .unreachable }
    if running { return .syncing }
    if let date = status.lastSuccess { return .synced(date) }
    return .waiting
  }

  /// 「个人词典、常用词顺序和词频」, or in English one sentence: "Personal dictionary, word order and frequency".
  static func contents(_ items: [ProfileSyncStatus.Content]) -> String {
    guard !items.isEmpty else { return L("无", "Nothing") }
    let english = L10n.shared.isEnglish
    return items.enumerated().map { index, item in
      index == 0 || !english ? item.title : item.title.prefix(1).lowercased() + item.title.dropFirst()
    }.joined(separator: L("、", ", "))
  }

  /// 「3 分钟前」: when a Mac last synced, in the window's language.
  static func when(_ date: Date, now: Date = Date()) -> String {
    if abs(now.timeIntervalSince(date)) < 60 { return L("刚刚", "just now") }
    let formatter = RelativeDateTimeFormatter()
    formatter.locale = L10n.shared.locale
    formatter.unitsStyle = .full
    return formatter.localizedString(for: date, relativeTo: now)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Label(L("同步", "Sync"), systemImage: "icloud")
        .font(.headline)
      if choosing { chooser } else { overview }
      if let text = folderError ?? message?.text {
        ResultLine(ok: folderError == nil && message?.ok == true, text: text)
      }
      footer
        .padding(.top, 4)
    }
    .padding(22)
    .frame(width: 480)
    .fixedSize(horizontal: false, vertical: true)
    .disabled(busy)
    .alert(L("关闭同步？", "Turn Off Sync?"), isPresented: $confirmDisconnect) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("关闭同步", "Turn Off"), role: .destructive) { perform(.disconnect) }
    } message: {
      Text(L("这台 Mac 不再使用这个文件夹。已同步的词和文件会保留。",
             "This Mac stops using the folder. Words and files already synced are kept."))
    }
  }

  // MARK: Turning it on

  private var chooser: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(L("让你的 Mac 使用同一份个人词典、常用词顺序和输入设置。",
             "Use the same personal dictionary, word order and typing settings on your Macs."))
        .font(.rowTitle)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      Card {
        SettingRow(title: L("文件夹", "Folder"), detail: manager.syncDisplayPath(target), icon: "folder") {
          HStack(spacing: 8) {
            if target.path != manager.suggestedSyncFolder.path {
              Button(L("用默认文件夹", "Use Default")) { select(manager.suggestedSyncFolder) }
            }
            Button(L("选择…", "Choose…")) { choose() }
          }
          .controlSize(.small)
          .fixedSize()
        }
      }
      Text(L("每台 Mac 选同一个文件夹。能打开这个文件夹的人可以看到你的词条和设置。",
             "Choose the same folder on each Mac. Anyone who can open it can read your words and settings."))
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  // MARK: Overview

  private var overview: some View {
    VStack(alignment: .leading, spacing: 12) {
      healthLine
      Card {
        detailRow(L("同步的内容", "What Syncs"), Self.contents(status.carriesOver))
        ForEach(status.macs, id: \.device) { mac in
          RowDivider()
          detailRow(mac.isThisMac ? L("\(mac.name)（这台 Mac）", "\(mac.name) (This Mac)") : mac.name,
                    (mac.seen ?? mac.agreed).map { L("最近同步 ", "Synced ") + Self.when($0) } ?? L("尚未同步", "Not synced yet"))
        }
        if status.otherDevices > 0 {
          RowDivider()
          detailRow(L("其他设备", "Other Devices"),
                    L("\(status.otherDevices) 台，旧版本或已不再使用", "\(status.otherDevices), on an older version or no longer used"))
        }
        RowDivider()
        SettingRow(title: L("文件夹", "Folder"), detail: status.folder ?? manager.syncDisplayPath(target)) {
          HStack(spacing: 8) {
            Button(L("在访达中显示", "Show in Finder")) {
              if !NSWorkspace.shared.open(target) { folderError = L("无法打开，请重新选择文件夹。", "Can’t open this folder. Choose it again.") }
            }
            .disabled(!state.accessible)
            Button(L("更改…", "Change…")) { choose() }
          }
          .controlSize(.small)
          .fixedSize()
        }
      }
      if state.enabled && state.confirmed == nil {
        StatusLine(tone: .info, text: L("目前只同步常用词顺序。", "Only word order syncs now."),
                   actionTitle: L("全部同步", "Sync Everything")) { perform(.connect(target)) }
      }
      if state.syncsProfile && !conflicts.isEmpty { conflictList }
      ForEach(status.notes, id: \.self) { note in
        StatusLine(tone: .info, text: note)
      }
    }
  }

  @ViewBuilder private var healthLine: some View {
    switch Self.health(state, status, running: running) {
    case .problem(let text):
      VStack(alignment: .leading, spacing: 4) {
        StatusLine(tone: .attention, text: text)
        if let next = status.problem?.nextStep {
          Text(next).font(.rowDetail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 20)
        }
      }
    case .paused:
      StatusLine(tone: .info, text: L("已暂停", "Paused"), actionTitle: L("继续同步", "Resume")) { perform(.connect(target)) }
    case .unreachable:
      StatusLine(tone: .attention, text: L("无法使用同步文件夹", "Can’t use the sync folder"),
                 actionTitle: L("重新连接", "Reconnect")) { perform(.connect(target)) }
    case .syncing:
      StatusLine(tone: .working, text: L("正在同步…", "Syncing…"))
    case .synced(let date):
      VStack(alignment: .leading, spacing: 4) {
        StatusLine(tone: .ok, text: L("上次同步 ", "Last synced ") + Self.when(date))
        if let delivery = status.delivery.title {
          Text(delivery).font(.rowDetail).foregroundStyle(.secondary).padding(.leading, 20)
        }
      }
    case .waiting:
      StatusLine(tone: .working, text: L("等待第一次同步", "Waiting for the first sync"))
    }
  }

  private func detailRow(_ title: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(title).font(.rowTitle)
      Spacer(minLength: 12)
      Text(value)
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.trailing)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 40)
  }

  private var conflictList: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(L("这些设置在各台 Mac 上不同，要保留哪个？", "These settings differ between Macs. Which should stay?"))
        .font(.rowTitle)
        .fixedSize(horizontal: false, vertical: true)
      ScrollView {
        VStack(spacing: 10) {
          ForEach(conflicts, id: \.key) { conflict in
            HStack {
              Text(ProfilePreferences.label(conflict.key)).font(.rowDetail)
              Spacer()
              Menu(L("选择…", "Choose…")) {
                ForEach(conflict.values, id: \.self) { value in
                  Button(ProfilePreferences.display(value, for: conflict.key)) {
                    resolve(.init(conflict: conflict, value: value))
                  }
                }
              }
              .fixedSize()
            }
          }
        }
        .padding(.trailing, 8)
      }
      .frame(height: min(140, CGFloat(conflicts.count) * 34))
    }
  }

  // MARK: Footer

  private var footer: some View {
    HStack {
      if configured && !choosing {
        Button(L("关闭同步…", "Turn Off…")) { confirmDisconnect = true }
        if state.enabled {
          Button(L("暂停", "Pause")) { perform(.pause) }
        }
      }
      Spacer()
      if busy { ProgressView().controlSize(.small) }
      if choosing {
        Button(L("取消", "Cancel")) {
          if configured { selection = nil } else { dismiss() }
        }
        .keyboardShortcut(.cancelAction)
        Button(configured ? L("使用这个文件夹", "Use This Folder") : L("开启同步", "Turn On Sync")) {
          perform(.connect(target))
        }
        .buttonStyle(.borderedProminent)
      } else {
        if state.enabled && conflicts.isEmpty {
          Button(L("立即同步", "Sync Now")) { perform(.request) }
        }
        Button(L("完成", "Done")) { dismiss() }
          .keyboardShortcut(.defaultAction)
      }
    }
  }

  private func select(_ url: URL) {
    selection = url
    folderError = nil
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
