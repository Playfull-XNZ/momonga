import AppKit
import Foundation

/// Reentrant actor methods may suspend across the IME reply. Keep the whole
/// write → deploy → rollback operation exclusive, including that suspension.
actor RimeMutations {
  static let shared = RimeMutations()
  private var active = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func run<T>(_ operation: () async throws -> T) async rethrows -> T {
    if active { await withCheckedContinuation { waiters.append($0) } }
    active = true
    defer {
      if waiters.isEmpty { active = false }
      else { waiters.removeFirst().resume() }
    }
    return try await operation()
  }
}

@MainActor
private final class DeployReceipt {
  var observer: NSObjectProtocol?
  var termObserver: NSObjectProtocol?
  var timeout: Task<Void, Never>?
  var reply: CheckedContinuation<Bool, Never>?

  func finish(_ ok: Bool) {
    guard let pending = reply else { return }
    reply = nil
    timeout?.cancel()
    timeout = nil
    if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
    observer = nil
    if let termObserver { NSWorkspace.shared.notificationCenter.removeObserver(termObserver) }
    termObserver = nil
    pending.resume(returning: ok)
  }

  func send(targetPID: Int32) async -> Bool {
    await withCheckedContinuation { continuation in
      reply = continuation
      let id = UUID().uuidString
      let center = DistributedNotificationCenter.default()
      observer = center.addObserver(forName: .init("MomongaDeploymentResult"), object: id, queue: .main) { [self] note in
        let ok = note.userInfo?["success"] as? Bool == true
        Task { @MainActor in finish(ok) }
      }
      // Fail fast if MomongaIME exits or crashes while deploying instead of hanging 90 seconds.
      termObserver = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didTerminateApplicationNotification,
        object: nil,
        queue: .main
      ) { [self] note in
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.processIdentifier == targetPID || app.bundleIdentifier == "app.momonga.inputmethod.Momonga" {
          Task { @MainActor in finish(false) }
        }
      }
      timeout = Task {
        try? await Task.sleep(for: .seconds(90))
        if !Task.isCancelled { finish(false) }
      }
      center.postNotificationName(.init("MomongaReloadNotification"), object: id, userInfo: nil, deliverImmediately: true)
      if kill(targetPID, 0) != 0 && errno == ESRCH {
        finish(false)
      }
    }
  }
}

extension RimeConfigManager {
  @MainActor
  static func requestDeployment() async -> Bool {
    guard let pid = shared.inputMethodPID() else { return false }
    return await DeployReceipt().send(targetPID: Int32(pid))
  }
}
