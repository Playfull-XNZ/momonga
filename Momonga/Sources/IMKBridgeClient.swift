import AppKit
import Carbon

struct IMKPrepareResult {
  let ok: Bool
  let reason: String
  let deferred: Bool
  let frontApp: String
  let frontAppName: String
  let previousInputSource: String
  fileprivate let session: UUID
  let pid: pid_t
}

struct IMKCommitResult {
  let ok: Bool
  let reason: String
  let clientBundleID: String
  let activationMs: Int
}

@MainActor
final class IMKBridgeClient {
  private var preview: Task<Void, Never>?
  private var currentSession: UUID?

  init() {
    IMKEndpoint.removeLegacyFiles()
  }

  static func claimMenuToggle(_ id: UUID) async -> Bool {
    let response = await exchange(IMKRequest(operation: .claimMenuToggle, session: id))
    return response.ok
  }

  func prepare(switchNow: Bool, expectedPID: pid_t? = nil) async -> IMKPrepareResult {
    let id = UUID()
    let target = NSWorkspace.shared.frontmostApplication
    let bundle = target?.bundleIdentifier ?? ""
    let name = target?.localizedName ?? ""
    let pid = target?.processIdentifier ?? 0
    func result(_ reply: IMKReply) -> IMKPrepareResult {
      IMKPrepareResult(
        ok: reply.ok, reason: reply.reason, deferred: !switchNow, frontApp: bundle,
        frontAppName: name, previousInputSource: reply.previousInputSource, session: id, pid: pid
      )
    }
    guard !Task.isCancelled, pid > 0, !bundle.isEmpty else { return result(.failure("no_client")) }
    if let expectedPID, pid != expectedPID { return result(.failure("focus_changed")) }
    guard !IsSecureEventInputEnabled() else { return result(.failure("secure_input")) }
    preview?.cancel()
    currentSession = id
    let request = IMKRequest(operation: .prepare, session: id, pid: pid, bundle: bundle, switchNow: switchNow)
    let reply = await Self.exchange(request)
    guard !Task.isCancelled, currentSession == id, reply.ok else {
      restore(result(reply))
      return result(reply.ok ? .failure("focus_changed") : reply)
    }
    return result(reply)
  }

  func commit(text: String, prep: IMKPrepareResult) async -> IMKCommitResult {
    guard prep.ok, currentSession == prep.session else {
      return IMKCommitResult(ok: false, reason: "focus_changed", clientBundleID: "", activationMs: 0)
    }
    preview?.cancel()
    let request = IMKRequest(operation: .commit, session: prep.session, text: text)
    let reply = await Self.exchange(request)
    if !reply.ok { restore(prep) }
    if currentSession == prep.session { currentSession = nil }
    return IMKCommitResult(
      ok: reply.ok, reason: reply.reason, clientBundleID: reply.ok ? prep.frontApp : "",
      activationMs: reply.activationMs
    )
  }

  func updateMarkedText(_ text: String, prep: IMKPrepareResult, onResult: ((Bool) -> Void)? = nil) {
    guard prep.ok, currentSession == prep.session, !prep.deferred else { return }
    preview?.cancel()
    let request = IMKRequest(operation: .preview, session: prep.session, text: text)
    preview = Task {
      let reply = await Self.exchange(request)
      guard !Task.isCancelled else { return }
      onResult?(reply.ok)
    }
  }

  func restore(_ prep: IMKPrepareResult) {
    if currentSession == prep.session {
      preview?.cancel()
      currentSession = nil
    }
    let request = IMKRequest(operation: .restore, session: prep.session)
    Task { _ = await Self.exchange(request) }
  }

  /// Synchronous best-effort restore used during app termination so the previous input source
  /// is restored before the process exits.
  func restoreSyncBestEffort(_ prep: IMKPrepareResult) {
    if currentSession == prep.session {
      preview?.cancel()
      currentSession = nil
    }
    let request = IMKRequest(operation: .restore, session: prep.session)
    _ = try? IMKSocket().exchange(request, timeout: 0.35)
  }

  private nonisolated static func exchange(_ request: IMKRequest) async -> IMKReply {
    guard !Task.isCancelled, let socket = try? IMKSocket() else { return .failure("bridge_timeout") }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async {
          let result = try? socket.exchange(request)
          cont.resume(returning: result ?? .failure("bridge_timeout"))
        }
      }
    } onCancel: {
      socket.cancel()
    }
  }
}
