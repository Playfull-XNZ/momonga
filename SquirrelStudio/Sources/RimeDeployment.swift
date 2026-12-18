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
  var timeout: Task<Void, Never>?
  var reply: CheckedContinuation<Bool, Never>?

  func finish(_ ok: Bool) {
    guard let pending = reply else { return }
    reply = nil
    timeout?.cancel()
    timeout = nil
    if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
    observer = nil
    pending.resume(returning: ok)
  }

  func send() async -> Bool {
    await withCheckedContinuation { continuation in
      reply = continuation
      let id = UUID().uuidString
      let center = DistributedNotificationCenter.default()
      observer = center.addObserver(forName: .init("MomongaDeploymentResult"), object: id, queue: .main) { [self] note in
        let ok = note.userInfo?["success"] as? Bool == true
        Task { @MainActor in finish(ok) }
      }
      timeout = Task {
        try? await Task.sleep(for: .seconds(90))
        if !Task.isCancelled { finish(false) }
      }
      center.postNotificationName(.init("MomongaReloadNotification"), object: id, userInfo: nil, deliverImmediately: true)
    }
  }
}

extension RimeConfigManager {
  @MainActor
  static func requestDeployment() async -> Bool {
    guard shared.squirrelRunningPID() != nil else { return false }
    return await DeployReceipt().send()
  }
}
