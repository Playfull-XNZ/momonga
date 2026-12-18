//
//  SquirrelICloudSync.swift
//  Squirrel
//

import AppKit
import CoreGraphics
import Foundation

struct RimeSyncLocation: Equatable {
  let installationId: String
  let syncDir: URL
  let userDir: URL
}

// Track each peer separately. A newer timestamp on one Mac must not hide a
// replacement, deletion or delayed download from another Mac.
struct RimeSyncSnapshot {
  struct Stamp: Equatable {
    let modified: Date
    let size: Int
    let inode: UInt64
  }

  enum ScanError: Error { case unavailable, pending, conflict }
  enum Availability { case ready, download, uploading, conflict, unavailable }
  let location: RimeSyncLocation
  private(set) var local: [String: Stamp] = [:]
  private(set) var remote: [String: Stamp] = [:]
  private(set) var exports: [String: Stamp] = [:]
  private var requiredExports = Set<String>()

  private static let ignoredDBFiles: Set<String> = ["LOCK", "LOG", "LOG.old"]
  private static let watchedYAMLs: Set<String> = [
    "personal.dict.yaml", "custom_phrase.dict.yaml", "squirrel.custom.yaml",
    "wanxiang.custom.yaml", "momonga_ice.custom.yaml", "default.custom.yaml"
  ]

  func confirmsExport(after before: Self) -> Bool {
    guard location == before.location else { return false }
    // A new installation without any user DB only produces installation.yaml.
    if before.requiredExports.isEmpty { return exports["installation.yaml"] != nil }
    return before.requiredExports.allSatisfy { name in
      guard let current = exports[name], current.size > 0 else { return false }
      return current != before.exports[name]
    }
  }

  func checkpoint(afterExport after: Self) -> Self {
    var checkpoint = self
    // The deployer rotates LevelDB journals each time it opens a database.
    // Absorb only that database's changes through its own confirmed export.
    // Peer files, YAML and later writes must remain eligible for another pass.
    for name in requiredExports.intersection(after.requiredExports) {
      guard let exported = after.exports[name] else { continue }
      let prefix = String(name.dropLast(".txt".count)) + "/"
      let database = after.local.filter { $0.key.hasPrefix(prefix) }
      guard database.values.allSatisfy({ $0.modified <= exported.modified }) else { continue }
      checkpoint.local = checkpoint.local.filter { !$0.key.hasPrefix(prefix) }
      checkpoint.local.merge(database) { _, next in next }
    }
    return checkpoint
  }

  static func read(_ location: RimeSyncLocation,
                   download: (URL) throws -> Void = FileManager.default.startDownloadingUbiquitousItem,
                   inspect: (URL, Bool) throws -> Availability = cloudState) throws -> Self {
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
    for entry in try entries(location.userDir) {
      let name = entry.lastPathComponent
      if entry.pathExtension == "userdb", try isDirectory(entry) {
        snapshot.requiredExports.insert(name + ".txt")
        for file in try entries(entry) where !ignoredDBFiles.contains(file.lastPathComponent) {
          guard try !isDirectory(file) else { continue }
          snapshot.local[name + "/" + file.lastPathComponent] = try stamp(file)
        }
      } else if watchedYAMLs.contains(name) {
        snapshot.local[name] = try stamp(entry)
      }
    }

    var pending = false
    func ready(_ url: URL, ownExport: Bool = false) throws -> Bool {
      let name = url.lastPathComponent
      let placeholder = name.hasPrefix(".") && name.hasSuffix(".icloud")
      let state = try placeholder ? .download : inspect(url, ownExport)
      switch state {
      case .ready: return true
      case .conflict: throw ScanError.conflict
      case .unavailable: throw ScanError.unavailable
      case .download:
        try download(url)
        pending = true
        return false
      case .uploading:
        pending = true
        return false
      }
    }

    // A missing cloud mount is not an empty directory. Never create a local
    // replacement for it, or treat an incomplete enumeration as a snapshot.
    guard try ready(location.syncDir) else { throw ScanError.pending }
    for dir in try entries(location.syncDir) {
      let peer = dir.lastPathComponent
      if peer.hasPrefix(".") && !peer.hasSuffix(".icloud") { continue }
      guard try ready(dir) else { continue }
      // Skip non-directory or symlinked unrelated files placed in RimeSync.
      guard (try? isDirectory(dir)) == true else { continue }
      let own = peer == location.installationId
      for file in try entries(dir) {
        let name = file.lastPathComponent
        guard name.hasSuffix(".userdb.txt") || name.hasSuffix(".userdb.txt.icloud") ||
              (own && ["installation.yaml", ".installation.yaml.icloud"].contains(name)) else { continue }
        guard try ready(file, ownExport: own) else { continue }
        if own {
          snapshot.exports[name] = try stamp(file)
        } else {
          snapshot.remote[peer + "/" + name] = try stamp(file)
        }
      }
    }
    if pending { throw ScanError.pending }
    return snapshot
  }

  private static func cloudState(_ url: URL, ownExport: Bool) throws -> Availability {
    let state = try url.resourceValues(forKeys: [
      .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey,
      .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemUploadingErrorKey,
      .ubiquitousItemIsUploadedKey
    ])
    if state.ubiquitousItemHasUnresolvedConflicts == true { return .conflict }
    if state.ubiquitousItemDownloadingError != nil ||
        (ownExport && state.ubiquitousItemUploadingError != nil) { return .unavailable }
    if ownExport && state.ubiquitousItemIsUploaded == false { return .uploading }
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
      (snapshot.local != confirmed.local && elapsed >= 900) || elapsed >= 86400
  }

  mutating func fail(at now: Date) {
    retryAfter = now.addingTimeInterval(retryDelay)
    retryDelay = min(retryDelay * 2, 3600)
  }

  mutating func complete(_ checkpoint: RimeSyncSnapshot, at now: Date) {
    confirmed = checkpoint
    completedAt = now
    retryAfter = nil
    retryDelay = 300
  }
}

final class SquirrelICloudSync {
  private enum Deployment { case awaitingStart, running, succeeded }
  private weak var delegate: SquirrelApplicationDelegate?
  private let idle: () -> Bool
  private let timeout: TimeInterval
  private var timer: Timer?
  private var wakeObserver: NSObjectProtocol?
  private var checkID: UUID?
  private var deployment: Deployment?
  private(set) var progress = RimeSyncProgress()
  var isAwaitingCompletion: Bool { deployment != nil }
  /// True only while librime itself is executing maintenance/sync, not while waiting for iCloud upload.
  var isLibrimeSyncActive: Bool { deployment == .awaitingStart || deployment == .running }

  init(delegate: SquirrelApplicationDelegate, timeout: TimeInterval = 20,
       idle: @escaping () -> Bool = {
         let keys = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
         let modifiers = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .flagsChanged)
         return min(keys, modifiers) >= 30
       }) {
    self.delegate = delegate
    self.timeout = timeout
    self.idle = idle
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
    timer?.invalidate()
    timer = nil
    if let wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
      self.wakeObserver = nil
    }
    endCheck()
  }

  deinit { stop() }

  // All state and librime interactions run on the main thread. Only filesystem
  // scans are dispatched to a worker, and stale results are discarded by ID.
  private func canStart() -> Bool {
    guard let delegate else { return false }
    return delegate.panel?.isVisible != true && !delegate.rimeAPI.is_maintenance_mode() && idle()
  }

  func checkAndSyncIfNeeded() {
    guard checkID == nil, progress.canCheck(at: Date()), canStart(),
          let location = readSyncConfig() else { return }
    let id = UUID()
    checkID = id
    scheduleTimeout(id)
    scan(location, id: id) { sync, before in
      guard let delegate = sync.delegate, sync.canStart(), sync.readSyncConfig() == location,
            sync.progress.needsSync(before, at: Date()) else {
        sync.endCheck()
        return
      }
      let request = UUID()
      sync.checkID = request
      sync.deployment = .awaitingStart
      delegate.suppressDeployNotifications = true
      sync.scheduleTimeout(request)
      guard delegate.rimeAPI.sync_user_data() else {
        sync.fail()
        return
      }
      sync.poll(request, before: before)
    }
  }

  func observeDeployment(_ event: String) {
    guard let deployment else { return }
    switch (deployment, event) {
    case (.awaitingStart, "start"): self.deployment = .running
    case (.running, "success"): self.deployment = .succeeded
    case (_, "failure"), (_, "start"): fail()
    default: break
    }
  }

  private func scheduleTimeout(_ id: UUID) {
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
      guard let self, self.checkID == id else { return }
      self.fail()
    }
  }

  private func poll(_ id: UUID, before: RimeSyncSnapshot) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      guard let self, self.checkID == id, let delegate = self.delegate else { return }
      guard self.deployment == .succeeded, !delegate.rimeAPI.is_maintenance_mode() else {
        self.poll(id, before: before)
        return
      }
      self.scan(before.location, id: id, waitingFor: before) { sync, after in
        guard sync.readSyncConfig() == before.location else {
          sync.endCheck()
          return
        }
        guard after.confirmsExport(after: before) else {
          sync.poll(id, before: before)
          return
        }
        sync.progress.complete(before.checkpoint(afterExport: after), at: Date())
        sync.endCheck()
      }
    }
  }

  private func scan(_ location: RimeSyncLocation, id: UUID, waitingFor before: RimeSyncSnapshot? = nil,
                    pendingRetries: Int = 0,
                    then: @escaping (SquirrelICloudSync, RimeSyncSnapshot) -> Void) {
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let result = Result { try RimeSyncSnapshot.read(location) }
      DispatchQueue.main.async {
        guard let self, self.checkID == id else { return }
        switch result {
        case .success(let snapshot): then(self, snapshot)
        case .failure(RimeSyncSnapshot.ScanError.pending) where before != nil:
          if let before { self.poll(id, before: before) }
        case .failure(RimeSyncSnapshot.ScanError.pending) where before == nil && pendingRetries < 4:
          // Peer .icloud placeholders just triggered download; re-check briefly instead of escalating to 5-60m backoff.
          DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.checkID == id else { return }
            self.scan(location, id: id, waitingFor: nil, pendingRetries: pendingRetries + 1, then: then)
          }
        case .failure: self.fail()
        }
      }
    }
  }

  private func fail() {
    progress.fail(at: Date())
    endCheck()
  }

  private func endCheck() {
    if isAwaitingCompletion { delegate?.suppressDeployNotifications = false }
    deployment = nil
    checkID = nil
  }

  private func readSyncConfig() -> RimeSyncLocation? {
    let yamlURL = SquirrelApp.userDir.appendingPathComponent("installation.yaml")
    guard let text = try? String(contentsOf: yamlURL, encoding: .utf8) else { return nil }
    var installationId: String?
    var syncDir: String?
    for rawLine in text.split(whereSeparator: \.isNewline) {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("installation_id:") {
        installationId = parseYAMLStringValue(String(line.dropFirst("installation_id:".count)))
      } else if line.hasPrefix("sync_dir:") {
        syncDir = parseYAMLStringValue(String(line.dropFirst("sync_dir:".count)))
      }
    }
    guard let id = installationId, !id.isEmpty, !id.hasPrefix("."), !id.contains("/"),
          let syncDir, !syncDir.isEmpty else { return nil }
    let expanded = (syncDir as NSString).expandingTildeInPath
    guard expanded.hasPrefix("/"), expanded != "/" else { return nil }
    return RimeSyncLocation(installationId: id, syncDir: URL(fileURLWithPath: expanded, isDirectory: true),
                            userDir: SquirrelApp.userDir)
  }

  private func parseYAMLStringValue(_ raw: String) -> String {
    var inSingle = false
    var inDouble = false
    var escaped = false
    var endIndex = raw.endIndex
    var idx = raw.startIndex
    while idx < raw.endIndex {
      let ch = raw[idx]
      if escaped {
        escaped = false
      } else if ch == "\\" && inDouble {
        escaped = true
      } else if ch == "'" && !inDouble {
        inSingle.toggle()
      } else if ch == "\"" && !inSingle {
        inDouble.toggle()
      } else if ch == "#" && !inSingle && !inDouble {
        endIndex = idx
        break
      }
      idx = raw.index(after: idx)
    }
    var s = String(raw[..<endIndex]).trimmingCharacters(in: .whitespaces)
    if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
      if s.count >= 2 { s = String(s.dropFirst().dropLast()) }
    }
    return s.trimmingCharacters(in: .whitespaces)
  }
}
