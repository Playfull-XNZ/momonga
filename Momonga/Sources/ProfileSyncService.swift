import Foundation
import Combine

/// Runs in the companion, independent of keyboard activation and word ranking sync.
@MainActor
final class ProfileSyncService: ObservableObject {
  @Published private(set) var conflicts: [ProfileSync.Conflict] = []
  @Published private(set) var issue: String?
  @Published private(set) var running = false
  private weak var owner: DictationCoordinator?
  let manager: RimeConfigManager
  private var timer: Task<Void, Never>?
  private var pending: Task<Void, Never>?
  private var enabled = false
  private var generation = 0
  private var choice: ProfileSync.Choice?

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
        self?.schedule(after: 0)
      }
    }
  }

  func localChange() {
    if enabled { schedule(after: 4) }
  }

  func configured(_ state: RimeConfigManager.SyncState) {
    generation += 1
    pending?.cancel()
    choice = nil
    issue = nil
    conflicts = []
    enabled = state.syncsProfile
    if enabled { schedule(after: 0) }
  }

  func resolve(_ decision: ProfileSync.Choice) {
    choice = decision
    schedule(after: 0)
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

  func run() async {
    guard let owner else { return }
    guard !running else { schedule(after: 2); return }
    running = true
    defer { running = false }
    let version = generation
    let state = await Task.detached(priority: .utility) { [manager] in manager.syncState() }.value
    guard generation == version else { return }
    enabled = state.syncsProfile
    guard enabled else {
      conflicts = []
      choice = nil
      issue = state.confirmed != nil && !state.paused ? L("等待同步文件夹恢复可用", "Waiting for the sync folder") : nil
      return
    }
    guard owner.readyForProfile else { schedule(after: 15); return }
    let original = owner.rimeSnapshot
    let terms = owner.settings.personalTerms
    let decision = choice
    do {
      let plan = try await Task.detached(priority: .utility) { [manager] in
        try manager.withProfile(at: state) { root, folder in
          guard manager.loadSnapshot() == original else { throw RimeConfigManager.SyncFailure.changed }
          var snapshot = original
          snapshot.canEditWordGuard = manager.supportsWordGuard
          return try ProfileSync.exchange(root: root, folder: folder, snapshot: snapshot,
                                          defaults: manager.inputDefaults(for: snapshot.target),
                                          terms: terms, choice: decision)
        }
      }.value
      guard generation == version else { return }
      if decision != nil { choice = nil }
      conflicts = plan.conflicts
      issue = nil
      guard await owner.applyProfile(plan, original: original, terms: terms, state: state) else {
        if version == generation {
          issue = L("等待应用更改，将自动重试", "Changes pending. Will retry automatically.")
          schedule(after: 15)
        }
        return
      }
      guard generation == version else { return }
      try await Task.detached(priority: .utility) { [manager] in
        try manager.withProfile(at: state) { root, folder in
          try ProfileSync.acknowledge(plan, root: root, folder: folder)
        }
      }.value
    } catch {
      guard generation == version else { return }
      switch error {
      case let failure as POSIXError where failure.code.rawValue == EWOULDBLOCK:
        schedule(after: 5)
      case RimeConfigManager.SyncFailure.changed:
        if owner.readyForProfile { owner.refreshSystemStatus() }
        schedule(after: 5)
      case ProfileFiles.Issue.waiting:
        issue = L("等待云盘下载，将自动重试", "Waiting for files to download. Will retry automatically.")
        schedule(after: 30)
      case ProfileFiles.Issue.conflict:
        issue = L("请在云盘中解决文件冲突后重试", "Resolve the file conflict in your cloud drive and retry.")
      case ProfileFiles.Issue.invalid, is DecodingError:
        issue = L("同步文件有误，请在访达中检查文件夹", "Invalid sync file. Check the folder in Finder.")
      case ProfileFiles.Issue.limit:
        issue = L("同步文件过大或设备过多，请检查文件夹", "Sync folder exceeds the size or device limit.")
      default:
        issue = L("暂时无法同步，请检查文件夹和读写权限", "Can’t sync. Check the folder and its permissions.")
      }
    }
  }
}
