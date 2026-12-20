//
//  SquirrelICloudSync.swift
//  Squirrel
//

import AppKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation

struct RimeSyncLocation: Equatable {
  let installationId: String
  let syncDir: URL
  let userDir: URL
}

// Track each peer separately. A newer timestamp on one Mac must not hide a
// replacement, deletion or delayed download from another Mac. Compare peer
// exports by content: librime rewrites its export on every pass, and a new
// date alone would have two Macs start each other's sync for as long as both
// are awake. This Mac's own export folder is librime's to write and is never
// a reason to sync again.
struct RimeSyncSnapshot {
  struct Stamp: Equatable {
    let modified: Date
    let size: Int
    let inode: UInt64
  }

  enum ScanError: Error { case unavailable, pending, conflict }
  enum Availability { case ready, download, conflict, unavailable }
  let location: RimeSyncLocation
  private(set) var local: [String: Stamp] = [:]
  private(set) var remote: [String: SHA256.Digest] = [:]

  private static let ignoredDBFiles: Set<String> = ["LOCK", "LOG", "LOG.old"]
  private static let watchedYAMLs: Set<String> = [
    "personal.dict.yaml", "custom_phrase.dict.yaml", "squirrel.custom.yaml",
    "wanxiang.custom.yaml", "momonga_ice.custom.yaml", "default.custom.yaml"
  ]

  /// Local changes since `before`. The deployer rewrites LevelDB journals each
  /// time it opens a database, so database files the sync left behind by `end`
  /// don't count. Later writes, YAML and restored files with old dates do.
  func changedLocally(since before: Self, syncedAt end: Date) -> Bool {
    Set(local.keys).union(before.local.keys).contains { key in
      guard local[key] != before.local[key] else { return false }
      return !key.contains(".userdb/") || (local[key]?.modified ?? .distantPast) > end
    }
  }

  static func read(_ location: RimeSyncLocation,
                   download: (URL) throws -> Void = FileManager.default.startDownloadingUbiquitousItem,
                   inspect: (URL) throws -> Availability = cloudState) throws -> Self {
    let fm = FileManager.default
    var snapshot = Self(location: location)
    func entries(_ url: URL) throws -> [URL] {
      try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    }
    func isDirectory(_ url: URL) throws -> Bool {
      let state = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard state.isSymbolicLink != true else { throw ScanError.unavailable }
      return state.isDirectory == true
    }
    func stamp(_ url: URL) throws -> Stamp {
      let attrs = try fm.attributesOfItem(atPath: url.path)
      guard attrs[.type] as? FileAttributeType == .typeRegular,
            let modified = attrs[.modificationDate] as? Date,
            let size = attrs[.size] as? NSNumber, let inode = attrs[.systemFileNumber] as? NSNumber
      else { throw ScanError.unavailable }
      return Stamp(modified: modified, size: size.intValue, inode: inode.uint64Value)
    }
    func digest(_ url: URL) throws -> SHA256.Digest {
      _ = try stamp(url)  // Regular files only.
      let handle = try FileHandle(forReadingFrom: url)
      defer { try? handle.close() }
      var hash = SHA256()
      while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
      return hash.finalize()
    }
    for entry in try entries(location.userDir) {
      let name = entry.lastPathComponent
      if name == SquirrelICloudSync.lockFileName { continue }
      if entry.pathExtension == "userdb", try isDirectory(entry) {
        for file in try entries(entry) where !ignoredDBFiles.contains(file.lastPathComponent) {
          guard try !isDirectory(file) else { continue }
          snapshot.local[name + "/" + file.lastPathComponent] = try stamp(file)
        }
      } else if watchedYAMLs.contains(name) {
        snapshot.local[name] = try stamp(entry)
      }
    }

    var pending = false
    func ready(_ url: URL) throws -> Bool {
      let name = url.lastPathComponent
      let placeholder = name.hasPrefix(".") && name.hasSuffix(".icloud")
      switch try placeholder ? .download : inspect(url) {
      case .ready: return true
      case .conflict: throw ScanError.conflict
      case .unavailable: throw ScanError.unavailable
      case .download:
        try download(url)
        pending = true
        return false
      }
    }

    // A missing cloud mount is not an empty directory. Never create a local
    // replacement for it, or treat an incomplete enumeration as a snapshot.
    guard try ready(location.syncDir) else { throw ScanError.pending }
    for dir in try entries(location.syncDir) {
      let peer = dir.lastPathComponent
      if peer == location.installationId || (peer.hasPrefix(".") && !peer.hasSuffix(".icloud")) { continue }
      guard try ready(dir) else { continue }
      // Skip non-directory or symlinked unrelated files placed in RimeSync.
      guard (try? isDirectory(dir)) == true else { continue }
      for file in try entries(dir) {
        let name = file.lastPathComponent
        guard name.hasSuffix(".userdb.txt") || name.hasSuffix(".userdb.txt.icloud") else { continue }
        guard try ready(file) else { continue }
        snapshot.remote[peer + "/" + name] = try digest(file)
      }
    }
    if pending { throw ScanError.pending }
    return snapshot
  }

  private static func cloudState(_ url: URL) throws -> Availability {
    let state = try url.resourceValues(forKeys: [
      .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey,
      .ubiquitousItemHasUnresolvedConflictsKey
    ])
    if state.ubiquitousItemHasUnresolvedConflicts == true { return .conflict }
    if state.ubiquitousItemDownloadingError != nil { return .unavailable }
    if let status = state.ubiquitousItemDownloadingStatus, status != .current { return .download }
    return .ready
  }
}

struct RimeSyncProgress {
  private(set) var confirmed: RimeSyncSnapshot?
  private(set) var completedAt: Date?
  private(set) var retryAfter: Date?
  private var retryDelay: TimeInterval = 300

  func canCheck(at now: Date) -> Bool { retryAfter.map { now >= $0 } ?? true }

  func needsSync(_ snapshot: RimeSyncSnapshot, at now: Date) -> Bool {
    guard canCheck(at: now) else { return false }
    guard let confirmed, let completedAt, confirmed.location == snapshot.location else { return true }
    let elapsed = now.timeIntervalSince(completedAt)
    return retryAfter != nil || snapshot.remote != confirmed.remote ||
      (elapsed >= 900 && snapshot.changedLocally(since: confirmed, syncedAt: completedAt)) || elapsed >= 86400
  }

  mutating func fail(at now: Date) {
    retryAfter = now.addingTimeInterval(retryDelay)
    retryDelay = min(retryDelay * 2, 3600)
  }

  /// `before` is the snapshot that started the sync. Peer files that arrived
  /// since then still differ from it and start another pass.
  mutating func complete(_ before: RimeSyncSnapshot, at now: Date) {
    confirmed = before
    completedAt = now
    retryAfter = nil
    retryDelay = 300
  }
}

final class SquirrelICloudSync {
  static let lockFileName = ".momonga-rime.lock"
  private static func autoSyncPaused(_ userDir: URL) -> Bool {
    FileManager.default.fileExists(atPath: userDir.appendingPathComponent(".momonga-auto-sync-paused").path)
  }
  private enum Deployment { case awaitingStart, running }
  private enum LockResult { case acquired(Int32), busy, unavailable }
  private enum ScanOutcome {
    case unconfigured
    case locked
    case snapshot(RimeSyncLocation, RimeSyncSnapshot)
    case pending
    case failed
  }

  private weak var delegate: SquirrelApplicationDelegate?
  private let idle: () -> Bool
  private let isDeploying: () -> Bool
  private let isDictationActive: () -> Bool
  private let prepareForSync: () -> Void
  private let onLibrimeSyncEnded: () -> Void
  private let timeout: TimeInterval
  private var timer: Timer?
  private var wakeObserver: NSObjectProtocol?
  private var checkID: UUID?
  private var deployment: Deployment?
  private var manualSync = false
  private var baseline: RimeSyncSnapshot?
  private var pendingManual: (id: UUID, quiet: Bool, deadline: TimeInterval)?
  private var syncLockFD: Int32 = -1
  private var lockReleaseWork: DispatchWorkItem?
  private(set) var progress = RimeSyncProgress()
  /// True from the sync request until librime reports the result. Its success
  /// completes the pass. iCloud uploads the export on its own schedule.
  var isLibrimeSyncActive: Bool { deployment != nil }

  init(delegate: SquirrelApplicationDelegate, timeout: TimeInterval = 60,
       idle: @escaping () -> Bool = {
         let keys = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
         let modifiers = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .flagsChanged)
         return min(keys, modifiers) >= 30
       },
       isDeploying: @escaping () -> Bool = { false },
       isDictationActive: @escaping () -> Bool = { false },
       prepareForSync: @escaping () -> Void = {},
       onLibrimeSyncEnded: @escaping () -> Void = {}) {
    self.delegate = delegate
    self.timeout = timeout
    self.idle = idle
    self.isDeploying = isDeploying
    self.isDictationActive = isDictationActive
    self.prepareForSync = prepareForSync
    self.onLibrimeSyncEnded = onLibrimeSyncEnded
  }

  func start() {
    stop()
    // A previous export's mtime cannot prove that an interrupted sync completed.
    let timer = Timer(timeInterval: 300, repeats: true) { [weak self] _ in self?.checkAndSyncIfNeeded() }
    timer.tolerance = 30
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
    DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self, weak timer] in
      if timer?.isValid == true { self?.checkAndSyncIfNeeded() }
    }
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { [weak self, weak timer] _ in
      DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
        if timer?.isValid == true { self?.checkAndSyncIfNeeded() }
      }
    }
  }

  func stop() {
    pendingManual = nil
    timer?.invalidate()
    timer = nil
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
      self.wakeObserver = nil
    }
    endCheck(forceReleaseLock: true)
  }

  deinit { stop() }

  // All state and librime interactions run on the main thread. Only filesystem
  // scans and installation.yaml reads are dispatched to a worker, and stale results are discarded by ID.
  private func canStart(manual: Bool = false) -> Bool {
    guard let delegate else { return false }
    if syncLockFD >= 0 && checkID == nil && !delegate.rimeAPI.is_maintenance_mode() {
      releaseSyncLock()
    }
    return delegate.panel?.isVisible != true
      && !isDeploying()
      && !isDictationActive()
      && !delegate.rimeAPI.is_maintenance_mode()
      && syncLockFD < 0
      && (manual || idle())
  }

  // A click or --sync also works with a non-iCloud sync directory. Skip the
  // automatic idle interval, but wait for input, deployment and file writes.
  func requestManualSync(quiet: Bool) {
    guard deployment == nil else { return }
    if pendingManual != nil {
      if !quiet { pendingManual?.quiet = false }
      return
    }
    let id = UUID()
    pendingManual = (id, quiet, ProcessInfo.processInfo.systemUptime + timeout)
    attemptManualSync(id)
  }

  private func attemptManualSync(_ id: UUID) {
    guard let pending = pendingManual, pending.id == id else { return }
    guard deployment == nil, ProcessInfo.processInfo.systemUptime < pending.deadline else {
      pendingManual = nil
      return
    }
    if checkID == nil, canStart(manual: true) {
      switch Self.tryAcquireRimeLock(in: SquirrelApp.userDir, exclusive: true) {
      case .acquired(let fd):
        preflight(id: id, fd: fd, before: nil)
        return
      case .busy: break
      case .unavailable:
        pendingManual = nil
        return
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      self?.attemptManualSync(id)
    }
  }

  func checkAndSyncIfNeeded() {
    guard checkID == nil, pendingManual == nil, progress.canCheck(at: Date()), canStart() else { return }
    let id = UUID()
    checkID = id
    scheduleTimeout(id)
    scan(id: id) { sync, location, before in
      guard sync.pendingManual == nil, sync.canStart(),
            sync.progress.needsSync(before, at: Date()) else {
        sync.endCheck()
        return
      }
      switch Self.tryAcquireRimeLock(in: location.userDir, exclusive: true) {
      case .acquired(let fd):
        sync.preflight(id: id, fd: fd, before: before)
      case .busy:
        // Another process holds .momonga-rime.lock (e.g. Momonga updating Rime config); defer without backoff.
        sync.endCheck()
        return
      case .unavailable:
        sync.fail()
        return
      }
    }
  }

  private static func safeToExport(in userDir: URL, expected: RimeSyncLocation?) -> Bool {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let config = RimeSyncConfiguration(at: userDir.appendingPathComponent("installation.yaml"))
    let target: URL
    if config.path != nil {
      guard let directory = config.directory, let id = config.installationID else { return false }
      if let expected, id != expected.installationId || directory != expected.syncDir { return false }
      target = directory
    } else {
      // Manual sync without sync_dir uses Rime's local default.
      guard expected == nil else { return false }
      target = userDir.appendingPathComponent("sync", isDirectory: true)
    }
    do {
      try RimeSyncSafety.validate(userDir: userDir, syncDir: target)
      return true
    } catch { return false }
  }

  // Check only when about to export. Keep the write lock until librime takes
  // over so a change in the settings app cannot redirect a queued request.
  private func preflight(id: UUID, fd: Int32, before: RimeSyncSnapshot?) {
    let userDir = SquirrelApp.userDir
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let safe = Self.safeToExport(in: userDir, expected: before?.location)
      let paused = Self.autoSyncPaused(userDir)
      DispatchQueue.main.async { [weak self] in
        guard let self else { close(fd); return }
        let manual = before == nil
        func current() -> Bool { (manual ? self.pendingManual?.id : self.checkID) == id }
        guard current() else { close(fd); return }
        let quiet = !manual || self.pendingManual?.quiet == true
        // A quiet request from Settings respects a later pause. The explicit
        // input menu action still works while auto-sync is paused.
        let expired = manual && ProcessInfo.processInfo.systemUptime >= (self.pendingManual?.deadline ?? 0)
        guard safe, !(quiet && paused), !expired else {
          close(fd)
          if manual { self.pendingManual = nil }
          else if safe { self.endCheck() }
          else { self.fail() }
          return
        }
        func ready() -> Bool {
          self.canStart(manual: manual) && (manual || self.pendingManual == nil)
        }
        let prepared = ready()
        if prepared { self.prepareForSync() }
        guard current() else { close(fd); return }
        guard prepared, ready() else {
          close(fd)
          if manual { self.attemptManualSync(id) }
          else { self.endCheck() }
          return
        }
        if manual { self.pendingManual = nil }
        self.beginSync(fd: fd, quiet: quiet, before: before)
      }
    }
  }

  private func beginSync(fd: Int32, quiet: Bool, before: RimeSyncSnapshot?) {
    guard let delegate else { close(fd); endCheck(); return }
    syncLockFD = fd
    manualSync = before == nil
    baseline = before
    let request = UUID()
    checkID = request
    deployment = .awaitingStart
    delegate.suppressDeployNotifications = quiet
    scheduleTimeout(request)
    guard delegate.rimeAPI.sync_user_data() else { fail(); return }
  }

  func observeDeployment(_ event: String) {
    guard let deployment else {
      if syncLockFD >= 0, (event == "success" || event == "failure"),
         delegate?.rimeAPI.is_maintenance_mode() != true {
        releaseSyncLock()
      }
      return
    }
    switch (deployment, event) {
    case (.awaitingStart, "start"):
      self.deployment = .running
    case (.running, "success"):
      if let baseline { progress.complete(baseline, at: Date()) }
      endCheck()
    case (_, "failure"), (_, "start"):
      fail()
    default:
      break
    }
  }

  private func scheduleTimeout(_ id: UUID) {
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
      guard let self, self.checkID == id else { return }
      self.fail()
    }
  }

  private func scan(id: UUID, pendingRetries: Int = 0,
                    then: @escaping (SquirrelICloudSync, RimeSyncLocation, RimeSyncSnapshot) -> Void) {
    let userDir = SquirrelApp.userDir
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let outcome: ScanOutcome = {
        let lockResult = Self.tryAcquireRimeLock(in: userDir, exclusive: false)
        let sharedFD: Int32
        switch lockResult {
        case .acquired(let fd):
          sharedFD = fd
        case .busy:
          return .locked
        case .unavailable:
          return .failed
        }
        defer {
          if sharedFD >= 0 { close(sharedFD) }
        }
        guard let location = Self.readSyncConfig(userDir: userDir) else { return .unconfigured }
        do {
          let snapshot = try RimeSyncSnapshot.read(location)
          return .snapshot(location, snapshot)
        } catch RimeSyncSnapshot.ScanError.pending {
          return .pending
        } catch {
          return .failed
        }
      }()
      DispatchQueue.main.async {
        guard let self, self.checkID == id else { return }
        switch outcome {
        case .unconfigured, .locked:
          self.endCheck()
        case .snapshot(let location, let snapshot):
          then(self, location, snapshot)
        case .pending where pendingRetries < 4:
          // Peer .icloud placeholders just triggered download; re-check briefly instead of escalating to 5-60m backoff.
          DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.checkID == id else { return }
            self.scan(id: id, pendingRetries: pendingRetries + 1, then: then)
          }
        case .pending, .failed:
          self.fail()
        }
      }
    }
  }

  private func fail() {
    if !manualSync { progress.fail(at: Date()) }
    endCheck()
  }

  private func releaseSyncLock() {
    lockReleaseWork?.cancel()
    lockReleaseWork = nil
    if syncLockFD >= 0 {
      close(syncLockFD)
      syncLockFD = -1
    }
  }

  private func scheduleDeferredLockRelease() {
    guard syncLockFD >= 0, lockReleaseWork == nil else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.lockReleaseWork = nil
      guard self.syncLockFD >= 0 else { return }
      if self.delegate?.rimeAPI.is_maintenance_mode() == true {
        self.scheduleDeferredLockRelease()
      } else {
        self.releaseSyncLock()
      }
    }
    lockReleaseWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
  }

  private func endCheck(forceReleaseLock: Bool = false) {
    let wasLibrimeActive = isLibrimeSyncActive
    if wasLibrimeActive { delegate?.suppressDeployNotifications = false }
    deployment = nil
    manualSync = false
    baseline = nil
    checkID = nil
    if !forceReleaseLock && syncLockFD >= 0 && delegate?.rimeAPI.is_maintenance_mode() == true {
      scheduleDeferredLockRelease()
    } else {
      releaseSyncLock()
    }
    if wasLibrimeActive {
      onLibrimeSyncEnded()
    }
  }

  private static func tryAcquireRimeLock(in userDir: URL, exclusive: Bool) -> LockResult {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: userDir.path, isDirectory: &isDir), isDir.boolValue else {
      return .unavailable
    }
    let lockURL = userDir.appendingPathComponent(lockFileName)
    let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { return .unavailable }
    let mode = (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB
    while true {
      if flock(fd, mode) == 0 {
        return .acquired(fd)
      }
      if errno == EINTR { continue }
      let err = errno
      close(fd)
      return (err == EWOULDBLOCK || err == EAGAIN) ? .busy : .unavailable
    }
  }

  private static func readSyncConfig(userDir: URL) -> RimeSyncLocation? {
    dispatchPrecondition(condition: .notOnQueue(.main))
    guard !autoSyncPaused(userDir) else { return nil }
    let config = RimeSyncConfiguration(at: userDir.appendingPathComponent("installation.yaml"))
    guard let id = config.installationID, let directory = config.directory else { return nil }
    return RimeSyncLocation(installationId: id, syncDir: directory, userDir: userDir)
  }
}
