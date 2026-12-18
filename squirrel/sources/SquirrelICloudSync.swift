//
//  SquirrelICloudSync.swift
//  Squirrel
//
//  Native, in-process, idle-aware background sync for Rime user data via `sync_dir`
//  (e.g., iCloud Drive). Runs entirely inside Squirrel with zero external scripts or LaunchAgents.
//

import AppKit
import CoreGraphics
import Foundation

final class SquirrelICloudSync {
  private static let checkInterval: TimeInterval = 300       // Check every 5 minutes
  private static let minLocalSyncInterval: TimeInterval = 900 // At most once per 15 min for local-only changes
  private static let minKeyboardIdle: TimeInterval = 30      // Never run while typing
  private static let initialDelay: TimeInterval = 45         // Wait 45s after launch before first check

  private static let ignoredUserDBFiles: Set<String> = ["LOCK", "LOG", "LOG.old"]
  private static let watchedUserYAMLs: [String] = [
    "personal.dict.yaml",
    "custom_phrase.dict.yaml",
    "squirrel.custom.yaml",
    "wanxiang.custom.yaml",
    "default.custom.yaml"
  ]

  private weak var delegate: SquirrelApplicationDelegate?
  private var timer: Timer?
  private var wakeObserver: NSObjectProtocol?
  private var isSyncing = false

  private var lastSyncTime: Date = .distantPast
  private var lastLocalMtime: TimeInterval = 0
  private var lastRemoteMtime: TimeInterval = 0

  init(delegate: SquirrelApplicationDelegate) {
    self.delegate = delegate
  }

  func start() {
    stop()
    // Seed baseline from existing synced snapshot so a fresh Squirrel restart doesn't redundantly sync
    if let cfg = readSyncConfig() {
      let exported = cfg.syncDir
        .appendingPathComponent(cfg.installationId, isDirectory: true)
        .appendingPathComponent("wanxiang.userdb.txt")
      if let attrs = try? FileManager.default.attributesOfItem(atPath: exported.path),
         let mtime = attrs[.modificationDate] as? Date {
        lastSyncTime = mtime
        lastLocalMtime = mtime.timeIntervalSince1970
        lastRemoteMtime = mtime.timeIntervalSince1970
      }
    }

    // Initial check after launch settles
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.initialDelay) { [weak self] in
      self?.checkAndSyncIfNeeded(reasonHint: "startup")
    }

    // Periodic lightweight timer
    let t = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
      self?.checkAndSyncIfNeeded(reasonHint: "periodic")
    }
    t.tolerance = 30
    RunLoop.main.add(t, forMode: .common)
    timer = t

    // Check shortly after waking from sleep to pull changes from other Macs
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
        self?.checkAndSyncIfNeeded(reasonHint: "wake")
      }
    }
  }

  func stop() {
    timer?.invalidate()
    timer = nil
    if let obs = wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(obs)
      wakeObserver = nil
    }
  }

  deinit {
    stop()
  }

  // MARK: - Core Sync Flow

  private func checkAndSyncIfNeeded(reasonHint: String) {
    guard !isSyncing, let delegate = delegate else { return }

    // Never interfere while candidate panel is open or Rime is already in maintenance
    if delegate.panel?.isVisible == true || delegate.rimeAPI.is_maintenance_mode() {
      return
    }

    // Never interfere while the user is typing
    let keyIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    let modIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .flagsChanged)
    guard min(keyIdle, modIdle) >= Self.minKeyboardIdle else {
      return
    }

    guard let cfg = readSyncConfig() else {
      return
    }

    isSyncing = true
    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard let self = self else { return }
      self.performBackgroundCheck(cfg: cfg, reasonHint: reasonHint)
    }
  }

  private func performBackgroundCheck(cfg: SyncConfig, reasonHint: String) {
    // 1. Ensure sync directory exists
    let fm = FileManager.default
    if !fm.fileExists(atPath: cfg.syncDir.path) {
      try? fm.createDirectory(at: cfg.syncDir, withIntermediateDirectories: true)
    }

    // 2. Trigger native iCloud download for any `.icloud` placeholder files from other Macs
    materializeUbiquitousFiles(in: cfg.syncDir, excluding: cfg.installationId)

    // 3. Detect local or remote changes
    let localMtime = computeLocalMtime()
    let remoteMtime = computeRemoteMtime(in: cfg.syncDir, excluding: cfg.installationId)
    let elapsed = Date().timeIntervalSince(lastSyncTime)

    let remoteChanged = remoteMtime > lastRemoteMtime + 1.0
    let localChanged = localMtime > lastLocalMtime + 1.0
    let shouldSync = remoteChanged || (localChanged && elapsed >= Self.minLocalSyncInterval) || (elapsed >= 86400)

    guard shouldSync else {
      finishSyncing()
      return
    }

    // 4. Re-check idle & trigger quiet in-process Rime sync on main thread
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let delegate = self.delegate else {
        self?.finishSyncing()
        return
      }
      let keyIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
      guard keyIdle >= Self.minKeyboardIdle,
            delegate.panel?.isVisible != true,
            !delegate.rimeAPI.is_maintenance_mode() else {
        self.finishSyncing()
        return
      }

      let myWanxiangTxt = cfg.syncDir
        .appendingPathComponent(cfg.installationId, isDirectory: true)
        .appendingPathComponent("wanxiang.userdb.txt")
      let beforeWrite = (try? fm.attributesOfItem(atPath: myWanxiangTxt.path)[.modificationDate] as? Date) ?? .distantPast

      delegate.suppressDeployNotifications = true
      let started = delegate.rimeAPI.sync_user_data()
      if !started {
        delegate.suppressDeployNotifications = false
        self.finishSyncing()
        return
      }

      // Wait on background queue for librime deployer thread to finish so post-sync mtimes are accurate.
      DispatchQueue.global(qos: .utility).async { [weak self] in
        guard let self = self else { return }
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
          if let delegate = self.delegate, !delegate.rimeAPI.is_maintenance_mode() {
            let afterWrite = (try? fm.attributesOfItem(atPath: myWanxiangTxt.path)[.modificationDate] as? Date) ?? .distantPast
            if afterWrite > beforeWrite {
              break
            }
          }
          Thread.sleep(forTimeInterval: 0.4)
        }
        Thread.sleep(forTimeInterval: 0.8)

        let postLocal = self.computeLocalMtime()
        let postRemote = self.computeRemoteMtime(in: cfg.syncDir, excluding: cfg.installationId)

        DispatchQueue.main.async { [weak self] in
          guard let self = self else { return }
          self.delegate?.suppressDeployNotifications = false
          self.lastSyncTime = Date()
          self.lastLocalMtime = max(localMtime, postLocal)
          self.lastRemoteMtime = max(remoteMtime, postRemote)
          self.isSyncing = false
          print("SquirrelICloudSync: synced (\(reasonHint), remote=\(remoteChanged), local=\(localChanged))")
        }
      }
    }
  }

  private func finishSyncing() {
    DispatchQueue.main.async { [weak self] in
      self?.isSyncing = false
    }
  }

  // MARK: - Helpers

  private struct SyncConfig {
    let installationId: String
    let syncDir: URL
  }

  private func readSyncConfig() -> SyncConfig? {
    let yamlURL = SquirrelApp.userDir.appendingPathComponent("installation.yaml")
    guard let text = try? String(contentsOf: yamlURL, encoding: .utf8) else { return nil }

    var installId: String?
    var syncDirStr: String?
    for rawLine in text.split(whereSeparator: \.isNewline) {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("#") { continue }
      if line.hasPrefix("installation_id:") {
        installId = parseYAMLStringValue(String(line.dropFirst("installation_id:".count)))
      } else if line.hasPrefix("sync_dir:") {
        syncDirStr = parseYAMLStringValue(String(line.dropFirst("sync_dir:".count)))
      }
    }
    guard let id = installId, !id.isEmpty, let dir = syncDirStr, !dir.isEmpty else {
      return nil
    }
    let expanded = (dir as NSString).expandingTildeInPath
    return SyncConfig(installationId: id, syncDir: URL(fileURLWithPath: expanded, isDirectory: true))
  }

  private func parseYAMLStringValue(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespaces)
    if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
      if s.count >= 2 {
        s = String(s.dropFirst().dropLast())
      }
    }
    return s.trimmingCharacters(in: .whitespaces)
  }

  private func materializeUbiquitousFiles(in syncDir: URL, excluding myId: String) {
    let fm = FileManager.default
    guard let subdirs = try? fm.contentsOfDirectory(at: syncDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
      return
    }
    var requested = false
    for dir in subdirs {
      guard dir.lastPathComponent != myId,
            (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
        continue
      }
      guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
        continue
      }
      for item in items where item.lastPathComponent.hasPrefix(".") && item.lastPathComponent.hasSuffix(".icloud") {
        try? fm.startDownloadingUbiquitousItem(at: item)
        requested = true
      }
    }
    if requested {
      let deadline = Date().addingTimeInterval(10)
      while Date() < deadline {
        var stillPending = false
        for dir in subdirs where dir.lastPathComponent != myId {
          if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
             items.contains(where: { $0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent.hasSuffix(".icloud") }) {
            stillPending = true
            break
          }
        }
        if !stillPending { break }
        Thread.sleep(forTimeInterval: 0.8)
      }
    }
  }

  private func computeLocalMtime() -> TimeInterval {
    let fm = FileManager.default
    var latest: TimeInterval = 0
    if let entries = try? fm.contentsOfDirectory(at: SquirrelApp.userDir, includingPropertiesForKeys: [.isDirectoryKey]) {
      for entry in entries where entry.pathExtension == "userdb" {
        guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              let files = try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]) else {
          continue
        }
        for f in files {
          if Self.ignoredUserDBFiles.contains(f.lastPathComponent) { continue }
          if let rv = try? f.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
             rv.isRegularFile == true,
             let mtime = rv.contentModificationDate?.timeIntervalSince1970,
             mtime > latest {
            latest = mtime
          }
        }
      }
    }
    for name in Self.watchedUserYAMLs {
      let url = SquirrelApp.userDir.appendingPathComponent(name)
      if let attrs = try? fm.attributesOfItem(atPath: url.path),
         let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970,
         mtime > latest {
        latest = mtime
      }
    }
    return latest
  }

  private func computeRemoteMtime(in syncDir: URL, excluding myId: String) -> TimeInterval {
    let fm = FileManager.default
    var latest: TimeInterval = 0
    guard let subdirs = try? fm.contentsOfDirectory(at: syncDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
      return 0
    }
    for dir in subdirs {
      guard dir.lastPathComponent != myId,
            (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
            let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
        continue
      }
      for f in files where f.lastPathComponent.hasSuffix(".userdb.txt") {
        if let mtime = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970,
           mtime > latest {
          latest = mtime
        }
      }
    }
    return latest
  }
}
