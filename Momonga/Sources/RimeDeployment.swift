import AppKit
import Darwin
import Foundation

/// Cross-process advisory POSIX `flock` coordinating `Momonga` and `MomongaIME`
/// (`SquirrelICloudSync`) on `~/Library/Rime/.momonga-rime.lock`.
enum RimeDirectoryLock {
  static let lockFilename = ".momonga-rime.lock"

  private final class LockSlot: @unchecked Sendable {
    let mutex = NSRecursiveLock()
    var depth: Int = 0
    var fd: Int32 = -1
  }

  private final class Registry: @unchecked Sendable {
    private let guardLock = NSLock()
    private var slots: [String: LockSlot] = [:]

    func slot(for path: String) -> LockSlot {
      guardLock.withLock {
        if let existing = slots[path] { return existing }
        let created = LockSlot()
        slots[path] = created
        return created
      }
    }
  }

  private static let registry = Registry()

  /// Acquires an exclusive advisory `flock(LOCK_EX)` on `<directory>/.momonga-rime.lock`.
  /// Reentrant on the same thread and serialized across threads in the same process.
  static func withLock<T>(at directory: URL, wait: Bool = true, _ body: () throws -> T) throws -> T {
    let dir = directory.standardizedFileURL
    let key = dir.appendingPathComponent(lockFilename).path
    let slot = registry.slot(for: key)

    if wait { slot.mutex.lock() }
    else if !slot.mutex.try() { throw POSIXError(.EAGAIN) }
    defer { slot.mutex.unlock() }

    if slot.depth == 0 {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let fd = open(key, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
      guard fd >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      while flock(fd, wait ? LOCK_EX : (LOCK_EX | LOCK_NB)) != 0 {
        let err = errno
        if err == EINTR { continue }
        _ = close(fd)
        throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
      }
      slot.fd = fd
    }
    slot.depth += 1
    defer {
      slot.depth -= 1
      if slot.depth == 0 && slot.fd >= 0 {
        let fd = slot.fd
        slot.fd = -1
        _ = flock(fd, LOCK_UN)
        _ = close(fd)
      }
    }
    return try body()
  }

  /// Runs `withLock` off the Swift cooperative thread pool so waiting on a cross-process
  /// `flock` never blocks Swift concurrency workers.
  static func withLockAsync<T: Sendable>(
    at directory: URL,
    _ body: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await withCheckedThrowingContinuation { cont in
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          cont.resume(returning: try withLock(at: directory, body))
        } catch {
          cont.resume(throwing: error)
        }
      }
    }
  }
}

/// Reentrant actor methods may suspend across the IME reply. Keep the whole
/// write → deploy → rollback operation exclusive, including that suspension.
actor RimeMutations {
  static let shared = RimeMutations()

  private final class ActiveTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() { lock.withLock { count += 1 } }
    func decrement() { lock.withLock { count = max(0, count - 1) } }
    var isActive: Bool { lock.withLock { count > 0 } }
  }

  private static let tracker = ActiveTracker()
  static var hasActiveMutation: Bool { tracker.isActive }

  private var active = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func run<T>(_ operation: () async throws -> T) async rethrows -> T {
    Self.tracker.increment()
    defer { Self.tracker.decrement() }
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
final class DeployReceipt {
  private let results: NotificationCenter
  private let terminations: NotificationCenter

  init(results: NotificationCenter = DistributedNotificationCenter.default(),
       terminations: NotificationCenter = NSWorkspace.shared.notificationCenter) {
    self.results = results
    self.terminations = terminations
  }

  var observer: NSObjectProtocol?
  var termObserver: NSObjectProtocol?
  var timeout: Task<Void, Never>?
  var reply: CheckedContinuation<Bool, Never>?

  func finish(_ ok: Bool) {
    guard let pending = reply else { return }
    reply = nil
    timeout?.cancel()
    timeout = nil
    if let observer { results.removeObserver(observer) }
    observer = nil
    if let termObserver { terminations.removeObserver(termObserver) }
    termObserver = nil
    pending.resume(returning: ok)
  }

  func send(
    targetPID: Int32, timeoutAfter: Duration = .seconds(90),
    request: (String) -> Void = { id in
      DistributedNotificationCenter.default().postNotificationName(
        .init("MomongaReloadNotification"), object: id, userInfo: nil, deliverImmediately: true)
    }
  ) async -> Bool {
    await withCheckedContinuation { continuation in
      reply = continuation
      let id = UUID().uuidString
      observer = results.addObserver(forName: .init("MomongaDeploymentResult"), object: id, queue: .main) { [self] note in
        let ok = note.userInfo?["success"] as? Bool == true
        MainActor.assumeIsolated { finish(ok) }
      }
      // Fail fast only if the specific target MomongaIME PID exits or crashes while deploying;
      // do not abort when an unrelated or duplicate sibling process terminates.
      termObserver = terminations.addObserver(
        forName: NSWorkspace.didTerminateApplicationNotification,
        object: nil,
        queue: .main
      ) { [self] note in
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.processIdentifier == targetPID {
          MainActor.assumeIsolated { finish(false) }
        }
      }
      timeout = Task {
        try? await Task.sleep(for: timeoutAfter)
        if !Task.isCancelled { finish(false) }
      }
      request(id)
      if kill(targetPID, 0) != 0 && errno == ESRCH {
        finish(false)
      }
    }
  }
}

extension RimeConfigManager {
  /// nil when the input method isn't running. It deploys changed files when it starts.
  @MainActor
  static func requestDeployment() async -> Bool? {
    guard let pid = shared.inputMethodPID() else { return nil }
    return await DeployReceipt().send(targetPID: Int32(pid))
  }
}
