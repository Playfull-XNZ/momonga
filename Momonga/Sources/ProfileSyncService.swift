import Foundation
import Combine
import SystemConfiguration

/// What the sync page can truthfully say. Built by ProfileSyncService.
struct ProfileSyncStatus: Equatable, Sendable {
  enum Content: String, CaseIterable, Sendable {
    case personalDictionary, wordOrder, settings

    var title: String {
      switch self {
      case .personalDictionary: return L("个人词典", "Personal dictionary")
      case .wordOrder: return L("常用词顺序和词频", "Word order and frequency")
      case .settings: return L("输入和外观设置", "Typing and appearance settings")
      }
    }
  }

  /// Writing to the folder is not uploading. Only iCloud reports an upload.
  enum Delivery: Equatable, Sendable {
    case none, savedToFolder, uploading, uploaded

    var title: String? {
      switch self {
      case .none: return nil
      case .savedToFolder: return L("已写入同步文件夹，由云盘负责上传", "Saved to the sync folder. Your cloud drive uploads it.")
      case .uploading: return L("正在上传到 iCloud", "Uploading to iCloud")
      case .uploaded: return L("已上传到 iCloud", "Uploaded to iCloud")
      }
    }
  }

  struct Problem: Equatable, Sendable {
    let message: String
    let nextStep: String
    let retry: Date?
  }

  /// Where the data lives, ready to display.
  var folder: String?
  /// Macs that agreed to sync with this folder, and when.
  var macs: [ProfileSync.Mac] = []
  /// Other devices in the folder without a name: Macs on 1.x, or IDs no longer in use.
  var otherDevices = 0
  /// What another Mac gets from this folder.
  var carriesOver: [Content] = []
  var paused = false
  var lastSuccess: Date?
  var delivery = Delivery.none
  var problem: Problem?
  /// Things that did not stop syncing but are worth knowing, each with what happens next.
  var notes: [String] = []
}

/// Where a reset or an imported backup applies.
enum ProfileScope: Sendable { case thisMac, allMacs }

/// Runs in the companion, independent of keyboard activation and word ranking sync.
@MainActor
final class ProfileSyncService: ObservableObject {
  @Published private(set) var conflicts: [ProfileSync.Conflict] = []
  /// One line for the sync row: what happened and what happens next.
  @Published private(set) var issue: String?
  @Published private(set) var running = false
  @Published private(set) var status = ProfileSyncStatus()
  private weak var owner: DictationCoordinator?
  let manager: RimeConfigManager
  private var timer: Task<Void, Never>?
  private var pending: Task<Void, Never>?
  private var enabled = false
  private var generation = 0
  private var choice: ProfileSync.Choice?
  private var failures = 0
  private var retryAt: Date?
  /// Settings sync renewed a copied record and word sync still uses the copied ID.
  private var renewWordSyncID = false

  init(owner: DictationCoordinator, manager: RimeConfigManager) {
    self.owner = owner
    self.manager = manager
  }

  deinit { timer?.cancel(); pending?.cancel() }

  func start() {
    guard timer == nil else { return }
    schedule(after: 4)
    timer = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(300)) } catch { return }
        self?.automatic(after: 0)
      }
    }
  }

  func localChange() {
    if enabled { automatic(after: 4) }
  }

  func configured(_ state: RimeConfigManager.SyncState) {
    generation += 1
    pending?.cancel()
    choice = nil
    issue = nil
    conflicts = []
    failures = 0
    retryAt = nil
    status = ProfileSyncStatus()
    describe(state)
    enabled = state.syncsProfile
    if enabled { schedule(after: 0) }
  }

  func resolve(_ decision: ProfileSync.Choice) {
    choice = decision
    schedule(after: 0)
  }

  /// Keeps a reset or import on this Mac. Call while the change is being applied,
  /// before syncing can run again. `false` lets the next sync share it.
  func keepLocal(_ keep: Bool) async {
    await Task.detached(priority: .userInitiated) { [manager] in try? manager.keepProfileLocal(keep) }.value
  }

  /// Automatic attempts wait out the back-off after repeated errors.
  private func automatic(after seconds: Int) {
    if let retryAt, retryAt > Date() { return }
    schedule(after: seconds)
  }

  private func schedule(after seconds: Int) {
    pending?.cancel()
    pending = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
      guard !Task.isCancelled, let self else { return }
      self.pending = nil
      await self.run()
    }
  }

  private func describe(_ state: RimeConfigManager.SyncState) {
    status.folder = state.folder.map(manager.syncDisplayPath)
    status.paused = state.paused
    status.carriesOver = !state.enabled ? [] : state.syncsProfile ? ProfileSyncStatus.Content.allCases : [.wordOrder]
  }

  nonisolated static func computerName() -> String {
    (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "Mac"
  }

  func run() async {
    guard let owner else { return }
    guard !running else { schedule(after: 2); return }
    running = true
    defer { running = false }
    let version = generation
    let state = await Task.detached(priority: .utility) { [manager] in manager.syncState() }.value
    guard generation == version else { return }
    describe(state)
    enabled = state.syncsProfile
    guard enabled else {
      conflicts = []
      choice = nil
      if state.confirmed != nil && !state.paused {
        report(L("同步文件夹暂时不可用", "The sync folder is unavailable"),
               L("文件夹可能被移动或所在的磁盘未连接。恢复后会自动继续，也可以点「更改…」重新选择。",
                 "It may have moved, or its disk is not connected. Syncing resumes when it is back. You can also click Change… to choose it again."),
               retry: nil)
      } else {
        issue = nil
        status.problem = nil
      }
      return
    }
    guard owner.readyForProfile else { schedule(after: 15); return }
    let original = owner.rimeSnapshot
    let terms = owner.settings.personalTerms
    let decision = choice
    let identity = state.confirmed.map { ProfileSync.Identity(name: Self.computerName(), agreed: $0) }
    do {
      let plan = try await Task.detached(priority: .utility) { [manager] in
        try manager.withProfile(at: state) { root, folder in
          guard manager.loadSnapshot() == original else { throw RimeConfigManager.SyncFailure.changed }
          return try ProfileSync.exchange(root: root, folder: folder, snapshot: original,
                                          defaults: manager.inputDefaults(for: original.target),
                                          terms: terms, choice: decision, identity: identity)
        }
      }.value
      guard generation == version else { return }
      if decision != nil { choice = nil }
      conflicts = plan.conflicts
      guard let applied = try await owner.applyProfile(plan, original: original, terms: terms, state: state) else {
        if version == generation {
          issue = L("有更改等待应用，输入法空闲后会自动应用", "Changes are waiting. They apply when typing is idle.")
          schedule(after: 15)
        }
        return
      }
      guard generation == version else { return }
      let delivery = try await Task.detached(priority: .utility) { [manager] in
        try manager.withProfile(at: state) { root, folder in
          try ProfileSync.acknowledge(plan, root: root, folder: folder, applied: applied.snapshot, terms: applied.terms)
          return plan.report.published ? Self.delivery(folder.appendingPathComponent(ProfileFiles.documentName(plan.report.device)))
            : ProfileSyncStatus.Delivery.none
        }
      }.value
      guard generation == version else { return }
      succeeded(plan.report, delivery: delivery, state: state)
      if plan.report.renewedIdentity || renewWordSyncID {
        // The copy carried librime's installation ID too. Retried after the next sync if this fails.
        renewWordSyncID = (try? await Task.detached(priority: .utility) { [manager] in
          try manager.renewSyncIdentity(from: state)
        }.value) == nil
      }
    } catch {
      guard generation == version else { return }
      failed(error)
    }
  }

  nonisolated private static func delivery(_ file: URL) -> ProfileSyncStatus.Delivery {
    guard let values = try? file.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey,
                                                          .ubiquitousItemIsUploadingKey]),
          values.isUbiquitousItem == true else { return .savedToFolder }
    if values.ubiquitousItemIsUploaded == true { return .uploaded }
    return values.ubiquitousItemIsUploading == true ? .uploading : .savedToFolder
  }

  private func succeeded(_ report: ProfileSync.Report, delivery: ProfileSyncStatus.Delivery,
                         state: RimeConfigManager.SyncState) {
    failures = 0
    retryAt = nil
    status.problem = nil
    status.lastSuccess = Date()
    status.delivery = delivery
    var macs = report.macs
    if !macs.contains(where: \.isThisMac), let agreed = state.confirmed {
      macs.insert(.init(device: report.device, name: Self.computerName(), agreed: agreed, seen: Date(), isThisMac: true), at: 0)
    }
    status.macs = macs
    status.otherDevices = report.unnamed
    status.notes = Self.notes(report)
    issue = status.notes.first
    // Merge the rest as soon as it has downloaded.
    if report.downloading > 0 || !report.published { schedule(after: 60) }
  }

  static func notes(_ report: ProfileSync.Report) -> [String] {
    var notes = [String]()
    if report.downloading > 0 || !report.published {
      notes.append(L("部分同步文件仍在从云端下载，下载完成后会自动合并。",
                     "Some sync files are still downloading. They merge automatically when ready."))
    }
    if report.unreadable > 0 {
      notes.append(L("已跳过 \(report.unreadable) 台 Mac 无法读取的同步文件，其余内容已同步。在那台 Mac 上打开小飞鼠会重新生成它。",
                     "Skipped unreadable sync files from \(report.unreadable) Mac(s). Everything else synced. Opening Momonga on that Mac writes the file again."))
    }
    if report.damaged > 0 {
      notes.append(L("已跳过 \(report.damaged) 条损坏的同步内容，其余内容已同步。",
                     "Skipped \(report.damaged) damaged item(s). Everything else synced."))
    }
    if report.unsupported > 0 {
      notes.append(L("有 \(report.unsupported) 项设置来自其他版本的小飞鼠，这台 Mac 保留了自己的值。各台 Mac 更新到同一版本后会一致。",
                     "\(report.unsupported) setting(s) come from another version of Momonga. This Mac kept its own values. They match once every Mac runs the same version."))
    }
    if report.renewedIdentity {
      notes.append(L("这台 Mac 的同步记录是从另一台 Mac 复制来的（常见于迁移或克隆磁盘），已为这台 Mac 单独建立。",
                     "This Mac’s sync record was copied from another Mac, which happens after migrating or cloning a disk. This Mac now has its own."))
    }
    if report.rebuiltRecord {
      notes.append(L("本机的同步记录无法读取，已重新建立。与其他 Mac 不同的设置会列出来供你选择。",
                     "This Mac’s sync record was unreadable and has been rebuilt. Settings that differ from other Macs are listed for you to choose."))
    }
    return notes
  }

  private func failed(_ error: Error) {
    switch error {
    case let failure as POSIXError where failure.code.rawValue == EWOULDBLOCK:
      schedule(after: 5)
      return
    case RimeConfigManager.SyncFailure.changed:
      if owner?.readyForProfile == true { owner?.refreshSystemStatus() }
      schedule(after: 5)
      return
    case RimeConfigManager.SyncFailure.inactive:
      schedule(after: 5)
      return
    default:
      break
    }
    failures += 1
    let delay = Self.delay(after: failures)
    let retry = Date().addingTimeInterval(TimeInterval(delay))
    retryAt = retry
    let (message, next) = Self.explain(error)
    report(message, next, retry: retry)
    schedule(after: delay)
  }

  /// 30 s, then doubling to at most 30 minutes, instead of hammering a broken folder.
  nonisolated static func delay(after failures: Int) -> Int { min(30 << min(max(failures, 1) - 1, 6), 1800) }

  private func report(_ message: String, _ next: String, retry: Date?) {
    status.problem = .init(message: message, nextStep: next, retry: retry)
    issue = message + L("。", ". ") + next
  }

  static func explain(_ error: Error) -> (String, String) {
    let later = L("小飞鼠会自动重试。", "Momonga retries automatically.")
    switch error {
    case ProfileFiles.Issue.waiting:
      return (L("同步文件夹还在从云端下载", "The sync folder is still downloading"),
              L("下载完成后会自动继续。", "Syncing continues when it finishes."))
    case ProfileFiles.Issue.missing:
      return (L("找不到同步文件夹", "Can’t find the sync folder"),
              L("它可能被移动、改名，或所在的磁盘未连接。恢复后会自动继续，也可以点「更改…」重新选择。",
                "It may have been moved or renamed, or its disk is not connected. Syncing resumes when it is back, or click Change… to choose it again."))
    case ProfileFiles.Issue.denied:
      return (L("没有权限读取同步文件夹", "No permission to read the sync folder"),
              L("请点「更改…」重新选择这个文件夹，或在“系统设置 > 隐私与安全性 > 文件与文件夹”中允许小飞鼠访问。",
                "Click Change… to choose the folder again, or allow Momonga in System Settings > Privacy & Security > Files and Folders."))
    case ProfileFiles.Issue.invalid:
      return (L("同步文件夹的路径不受支持", "The sync folder’s path is not supported"),
              L("路径中含有替身或符号链接。请点「更改…」选择实际的文件夹。",
                "The path contains an alias or symbolic link. Click Change… and choose the actual folder."))
    case ProfileFiles.Issue.limit:
      return (L("同步文件夹里的文件过多或过大", "Too many or too large files in the sync folder"),
              L("最多支持 64 台设备、共 32 MB。请删除不再使用的 Mac 留下的 Momonga- 文件。",
                "Up to 64 devices and 32 MB are supported. Delete Momonga- files left by Macs you no longer use."))
    case DictationCoordinator.ProfileApplyFailure.notSaved:
      return (L("其他 Mac 上改的输入设置没能存到这台 Mac", "Typing settings from another Mac couldn’t be saved on this Mac"), later)
    case ProfileFiles.Issue.conflict:
      return (L("同步文件在写入时被修改", "A sync file changed while it was being written"), later)
    case ProfileFiles.Issue.damaged:
      return (L("本机的同步记录无法读取", "This Mac’s sync record is unreadable"),
              L("下次同步时会重新建立。", "It is rebuilt on the next sync."))
    case let failure as CocoaError where failure.code == .fileWriteOutOfSpace:
      return (L("磁盘空间不足，无法保存同步文件", "Not enough disk space to save sync files"),
              L("请释放空间。", "Free up some space.") + later)
    case let failure as CocoaError where failure.isFileError:
      return (L("无法写入同步文件", "Can’t write sync files"),
              L("请检查磁盘和云盘的可用空间，以及文件夹是否可写。", "Check free space on your disk and cloud drive, and that the folder is writable.") + later)
    default:
      return (L("暂时无法同步", "Can’t sync right now"),
              later + L("如果一直出现，请在「通用」中报告问题。", " If this keeps happening, report it from General."))
    }
  }
}

private extension CocoaError {
  var isFileError: Bool { code.rawValue >= CocoaError.fileNoSuchFile.rawValue && code.rawValue <= CocoaError.fileWriteVolumeReadOnly.rawValue }
}
