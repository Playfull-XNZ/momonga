import AppKit
import Carbon

struct IMKPrepareResult {
  let ok: Bool
  let reason: String
  let reasonDetail: String?
  let deferred: Bool
  let frontApp: String
  let frontAppName: String
  let previousInputSource: String
  /// What stands before the cursor in the target field, for the speech model and AI cleanup.
  let context: String?
  /// What the person corrected after earlier dictations, by typing with the input method.
  var corrections: [IMKCorrection] = []
  fileprivate let session: UUID
  let pid: pid_t
}

#if MOMONGA_TESTS
extension IMKPrepareResult {
  static func fixture(ok: Bool, previous: String?, deferred: Bool = true, context: String? = nil) -> Self {
    Self(ok: ok, reason: ok ? "" : "bridge_timeout", reasonDetail: ok ? nil : "read_timeout",
         deferred: deferred, frontApp: "test", frontAppName: "test", previousInputSource: previous ?? "",
         context: context, corrections: [], session: UUID(), pid: 1)
  }
}
#endif

struct IMKCommitResult {
  let ok: Bool
  let reason: String
  let reasonDetail: String?
  /// The input method's other client at a failure, by bundle ID, for the developer log and history (V2.1-PAL-51).
  var otherClient: String? = nil
}

/// Secure Input is one switch for the whole Mac, and another app can leave it
/// on for minutes. macOS never lets an input method serve a password field, so
/// while 小飞鼠 stays the current input source, a switch that was already on
/// when the dictation started belongs to another app. The input method still
/// checks the field before it writes. In every other case the switch counts.
final class SecureInputCheck: @unchecked Sendable {
  private let lock = NSLock()
  private var heldElsewhere = false
  private let isOn: @Sendable () -> Bool
  private let momongaIsCurrent: @MainActor () -> Bool

  init(isOn: @escaping @Sendable () -> Bool = { IsSecureEventInputEnabled() },
       momongaIsCurrent: @escaping @MainActor () -> Bool) {
    self.isOn = isOn
    self.momongaIsCurrent = momongaIsCurrent
  }

  /// Call before the microphone starts.
  @MainActor func begin() {
    let held = isOn() && momongaIsCurrent()
    lock.withLock { heldElsewhere = held }
  }

  /// Notices macOS switching to ABC for a password field.
  @MainActor func refresh() {
    if !momongaIsCurrent() { lock.withLock { heldElsewhere = false } }
  }

  /// Safe on any thread.
  var isActive: Bool {
    let on = isOn()
    return lock.withLock {
      if !on { heldElsewhere = false }
      return on && !heldElsewhere
    }
  }
}

@MainActor
final class IMKBridgeClient {
  private struct PendingPreview {
    let session: UUID
    let text: String
    let onlyIfVisible: Bool
    let onResult: ((IMKReply) -> Void)?
  }

  private static let previewMinInterval: TimeInterval = 0.06
  private var previewTask: Task<Void, Never>?
  private var previewTaskGeneration: UInt64 = 0
  private var pendingPreview: PendingPreview?
  private var sendingPreviewID: IMKRequest.PreviewID?
  private var visiblePreviewID: IMKRequest.PreviewID?
  private var lastPreviewSentUptime: TimeInterval = 0
  private var currentSession: UUID?

  private let send: @MainActor (IMKRequest) async -> IMKReply
  let secureInput: SecureInputCheck
  /// Gets what the person corrected after the last dictation, when a prepare reply carries it.
  var onCorrections: (@MainActor ([IMKCorrection]) -> Void)?

  #if MOMONGA_TESTS
  init(testExchange: @escaping @MainActor (IMKRequest) async -> IMKReply,
       secureInput: SecureInputCheck = SecureInputCheck(isOn: { false }, momongaIsCurrent: { false })) {
    send = testExchange
    self.secureInput = secureInput
  }

  func setTestSession(_ prep: IMKPrepareResult) {
    cancelPendingPreview()
    currentSession = prep.session
  }

  var testPreviewTask: Task<Void, Never>? { previewTask }
  #endif

  init(secureInput: SecureInputCheck) {
    send = Self.exchange
    self.secureInput = secureInput
  }

  static func canInterrupt() async -> Bool {
    let response = await exchange(IMKRequest(operation: .canInterrupt, session: UUID()))
    return response.ok
  }

  /// What the user dictionary learned. nil: the input method isn't running or didn't answer.
  static func learnedWords() async -> [LearnedEntry]? {
    let reply = await exchange(IMKRequest(operation: .learnedWords, session: UUID()))
    return reply.ok ? reply.learned ?? [] : nil
  }

  /// Deletes learned words as ⌃⇧⌫ does. false: one or more weren't deleted.
  static func forgetLearned(_ entries: [LearnedEntry]) async -> Bool {
    var request = IMKRequest(operation: .forgetLearned, session: UUID())
    request.learned = entries
    return await exchange(request).ok
  }

  static func claimMenuToggle(_ id: UUID) async -> Bool {
    let response = await exchange(IMKRequest(operation: .claimMenuToggle, session: id))
    return response.ok
  }

  func prepare(
    switchNow: Bool,
    switchBack: Bool,
    usePalette: Bool = true,
    expectedPID: pid_t? = nil,
    fallbackPreviousSource: String? = nil,
    recordingStarted: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) async -> IMKPrepareResult {
    let id = UUID()
    let target = NSWorkspace.shared.frontmostApplication
    let bundle = target?.bundleIdentifier ?? ""
    let name = target?.localizedName ?? ""
    let pid = target?.processIdentifier ?? 0
    func result(_ reply: IMKReply) -> IMKPrepareResult {
      IMKPrepareResult(
        ok: reply.ok, reason: reply.reason, reasonDetail: reply.reasonDetail,
        deferred: !switchNow, frontApp: bundle, frontAppName: name,
        previousInputSource: reply.previousInputSource, context: reply.boundedContext,
        corrections: reply.boundedCorrections, session: id, pid: pid
      )
    }
    guard !Task.isCancelled else { return result(.failure("no_client", detail: "client_cancelled")) }
    guard pid > 0, !bundle.isEmpty else { return result(.failure("no_client", detail: "no_frontmost_app")) }
    if let expectedPID, pid != expectedPID { return result(.failure("focus_changed", detail: "expected_pid_mismatch")) }
    guard !secureInput.isActive else { return result(.failure("secure_input", detail: "secure_input_os")) }
    cancelPendingPreview()
    currentSession = id
    let request = IMKRequest(
      operation: .prepare,
      session: id,
      pid: pid,
      bundle: bundle,
      switchNow: switchNow,
      fallbackPreviousSource: fallbackPreviousSource,
      switchBack: switchBack,
      usePalette: usePalette,
      recordingStarted: recordingStarted
    )
    let reply = await send(request)
    // The input method hands pieces over once, so they count even when this prepare is dropped.
    if reply.ok, case let pieces = reply.boundedCorrections, !pieces.isEmpty { onCorrections?(pieces) }
    guard !Task.isCancelled, currentSession == id, reply.ok else {
      if reply.ok || reply.reason == "bridge_timeout" {
        restore(result(reply))
      } else if currentSession == id {
        currentSession = nil
      }
      if reply.ok {
        return result(.failure("focus_changed", detail: Task.isCancelled ? "client_cancelled" : "session_superseded"))
      }
      return result(reply)
    }
    return result(reply)
  }

  /// `explicitRetry`: the person asked for this insert with 「重新填入」 (V2.1-PAL-51).
  func commit(text: String, prep: IMKPrepareResult, explicitRetry: Bool = false) async -> IMKCommitResult {
    guard prep.ok, currentSession == prep.session else {
      return IMKCommitResult(
        ok: false,
        reason: "focus_changed",
        reasonDetail: prep.ok ? "session_mismatch_client" : (prep.reasonDetail ?? "prep_not_ok")
      )
    }
    // Consume ownership before yielding. A reentrant callback cannot submit a
    // second commit or revive marked text while the first reply is pending.
    currentSession = nil
    cancelPendingPreview()
    var request = IMKRequest(operation: .commit, session: prep.session, text: text)
    if explicitRetry { request.explicitRetry = true }
    var reply = await send(request)
    if !reply.ok && (reply.reason == "bridge_timeout" || reply.reason == "commit_reply_lost") {
      restore(prep)
      if reply.reason == "commit_reply_lost" { reply.reason = "insert_unconfirmed" }
    }
    return IMKCommitResult(ok: reply.ok, reason: reply.reason, reasonDetail: reply.reasonDetail, otherClient: reply.otherClient)
  }

  /// Coalesces and serializes live preview updates so at most one preview IPC is in flight at a
  /// time, preventing rapid ASR partials from exhausting the bridge accept slots or starving commit.
  @discardableResult
  func updateMarkedText(_ text: String, prep: IMKPrepareResult, onlyIfVisible: Bool = false,
                        onResult: ((IMKReply) -> Void)? = nil) -> Bool {
    guard prep.ok, currentSession == prep.session, !prep.deferred else { return false }
    guard !onlyIfVisible || visiblePreviewID != nil else { return false }
    pendingPreview = PendingPreview(session: prep.session, text: text, onlyIfVisible: onlyIfVisible, onResult: onResult)
    guard previewTask == nil else { return true }

    previewTaskGeneration &+= 1
    let gen = previewTaskGeneration
    previewTask = Task { [weak self] in
      defer {
        if let self, self.previewTaskGeneration == gen {
          self.previewTask = nil
        }
      }
      while let self, !Task.isCancelled {
        guard let next = self.pendingPreview else { break }
        self.pendingPreview = nil
        guard self.currentSession == next.session else { break }

        let elapsed = ProcessInfo.processInfo.systemUptime - self.lastPreviewSentUptime
        if elapsed < Self.previewMinInterval {
          let delayMs = max(1, Int(ceil((Self.previewMinInterval - elapsed) * 1000)))
          try? await Task.sleep(for: .milliseconds(delayMs))
          guard !Task.isCancelled, self.currentSession == next.session else { break }
          if let newer = self.pendingPreview, newer.session == next.session {
            continue
          }
        }

        // Never revive a discarded mark while waiting for the final transcript.
        if next.onlyIfVisible && self.visiblePreviewID == nil { continue }
        let request = IMKRequest(operation: next.onlyIfVisible ? .refreshPreview : .preview,
                                 session: next.session, text: next.text)
        self.lastPreviewSentUptime = request.issued
        self.sendingPreviewID = request.previewID
        var reply = await send(request)
        guard !Task.isCancelled, self.currentSession == next.session else { break }
        // The editor may discard the mark before the socket reply reaches us.
        if reply.ok && reply.reason.isEmpty && self.sendingPreviewID == nil {
          reply.reason = "preview_deferred"
        }
        self.visiblePreviewID = reply.ok && reply.reason.isEmpty ? self.sendingPreviewID : nil
        self.sendingPreviewID = nil
        next.onResult?(reply)
        if !reply.ok {
          self.pendingPreview = nil
          break
        }
      }
    }
    return true
  }

  func consumePreviewLoss(_ token: String) -> Bool {
    if token == sendingPreviewID?.lossToken {
      sendingPreviewID = nil
    } else if token != visiblePreviewID?.lossToken {
      return false
    }
    visiblePreviewID = nil
    return true
  }

  func restore(_ prep: IMKPrepareResult) {
    if currentSession == prep.session {
      cancelPendingPreview()
      currentSession = nil
    }
    guard prep.ok || prep.reason == "bridge_timeout" else { return }
    let request = IMKRequest(operation: .restore, session: prep.session)
    Task { [send] in _ = await send(request) }
  }

  /// A restore whose answer says what became of the live text: `draft_cleared` when none is left
  /// in the field (the palette took it back or never showed it), `draft_left` when the palette
  /// could not take it back. The ordinary path answers neither.
  func restoreReporting(_ prep: IMKPrepareResult) async -> IMKReply {
    if currentSession == prep.session {
      cancelPendingPreview()
      currentSession = nil
    }
    guard prep.ok || prep.reason == "bridge_timeout" else { return IMKReply() }
    return await send(IMKRequest(operation: .restore, session: prep.session))
  }

  /// Synchronous best-effort restore used during app termination so the previous input source
  /// is restored before the process exits.
  func restoreSyncBestEffort(_ prep: IMKPrepareResult) {
    if currentSession == prep.session {
      cancelPendingPreview()
      currentSession = nil
    }
    guard prep.ok || prep.reason == "bridge_timeout" else { return }
    let request = IMKRequest(operation: .restore, session: prep.session)
    _ = try? IMKSocket().exchange(request, timeout: 0.35)
  }

  private func cancelPendingPreview() {
    previewTaskGeneration &+= 1
    sendingPreviewID = nil
    visiblePreviewID = nil
    pendingPreview = nil
    previewTask?.cancel()
    previewTask = nil
  }

  // The peer can disconnect before or after the write. Once the entire
  // commit was sent, a missing reply cannot rule out insertion.
  nonisolated static func transportFailure(_ error: Error, operation: IMKRequest.Operation, sent: Bool) -> IMKReply {
    let detail = (error as? IMKSocket.Failure)?.detailCode ?? "transport_error"
    return .failure(sent && operation == .commit ? "commit_reply_lost" : "bridge_timeout", detail: detail)
  }

  /// Every request to the input method and its reply, in the developer edition's log.
  private nonisolated static func exchange(_ request: IMKRequest) async -> IMKReply {
    let started = Date()
    let reply = await transmit(request)
    devLog("imk", "\(request.operation) ok=\(reply.ok) reason=\(reply.reason) detail=\(reply.reasonDetail ?? "")"
      + " \(Int(Date().timeIntervalSince(started) * 1000))ms chars=\(request.text.count)"
      + (reply.otherClient.map { " other_client=\($0)" } ?? ""))
    return reply
  }

  private nonisolated static func transmit(_ request: IMKRequest) async -> IMKReply {
    guard !Task.isCancelled else { return .failure("bridge_timeout", detail: "client_cancelled") }
    let socket: IMKSocket
    do {
      socket = try IMKSocket()
    } catch let failure as IMKSocket.Failure {
      return .failure("bridge_timeout", detail: failure.detailCode)
    } catch {
      return .failure("bridge_timeout", detail: "socket_init_error")
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async {
          var sent = false
          do {
            let reply = try socket.exchange(request) { sent = true }
            cont.resume(returning: reply)
          } catch {
            cont.resume(returning: transportFailure(error, operation: request.operation, sent: sent))
          }
        }
      }
    } onCancel: {
      socket.cancel()
    }
  }
}
