import AppKit
import Carbon
import InputMethodKit

final class SquirrelDictationBridge {
  private static let momongaPrefix = "app.momonga.inputmethod.Momonga."
  private static let squirrelHansID = momongaPrefix + "Hans"
  private static let momongaIDs = [squirrelHansID, momongaPrefix + "Hant"]
  private static let abcID = "com.apple.keylayout.ABC"
  private static let listenerRetryDelays: [TimeInterval] = [0.1, 0.25, 0.5, 1.0, 2.0]
  private typealias Reply = (IMKReply) -> Void

  /// The main queue owns the previous input source and bound client identity.
  private final class Session {
    let request: IMKRequest
    let previousSource: String
    var expectedClientBundle: String
    weak var controller: SquirrelInputController?
    var clientID: ObjectIdentifier?
    var boundFromFreshActivation = false
    var switched = false
    var bounceSourceID: String?
    var bounced = false
    var restoreForceCheck = false
    var bounceCount = 0
    var tookFastPath = false
    var settledAfterNonEditable = false
    var hadNonEditableResult = false
    var rejectedClientIDs: Set<ObjectIdentifier> = []
    var preInsertRebinds = 0
    var prepared = false
    var controllerPrepared = false
    var previewing = false
    var committing = false
    var inserting = false
    var lastPreview: TimeInterval = 0
    var visiblePreviewID: IMKRequest.PreviewID?
    #if IMK_BRIDGE_TESTS
    var lostPreviewIDs: [IMKRequest.PreviewID] = []
    #endif
    var focusLost = false
    var focusLostDetail: String?
    var expiry: DispatchWorkItem?
    var pendingReply: Reply?
    var deferredCommit: (() -> Void)?

    init(_ request: IMKRequest, previousSource: String) {
      self.request = request
      self.previousSource = previousSource
      self.expectedClientBundle = request.bundle
    }

    func bind(_ controller: SquirrelInputController, freshActivation: Bool = false) {
      self.controller = controller
      clientID = controller.dictationClientIdentity
      boundFromFreshActivation = freshActivation
      controllerPrepared = false
    }

    // A disappearing mark may be the last event before the user stops speaking.
    // Consume its one-use ID before any client call can reenter the bridge.
    func losePreview() {
      guard let token = visiblePreviewID else { return }
      visiblePreviewID = nil
      guard !committing else { return }
      #if IMK_BRIDGE_TESTS
      lostPreviewIDs.append(token)
      #else
      DispatchQueue.global(qos: .userInitiated).async {
        DistributedNotificationCenter.default().postNotificationName(
          IMKRequest.previewLost, object: token.lossToken, userInfo: nil, deliverImmediately: true)
      }
      #endif
    }

    // A key can reach a replacement proxy before activateServer. Finish the
    // handoff before clearing the old mark, since that call can reenter IMK.
    func handOff(to replacement: SquirrelInputController?) {
      losePreview()
      let previous = controller, previousID = clientID
      if let replacement { bind(replacement, freshActivation: true) }
      else { clearBinding() }
      if let previous, previous !== replacement, previous.dictationClientIdentity == previousID {
        previous.clearDictationMarkedText()
      }
    }

    func clearBinding() {
      controller = nil
      clientID = nil
      controllerPrepared = false
      boundFromFreshActivation = false
    }
  }

  // Distributed notifications can wake the companion. Only the signed
  // companion can consume a pending input menu action, once, via this socket.
  private var menuToggle: (id: UUID, deadline: TimeInterval)?

  func issueMenuToggle() -> UUID? {
    guard listener != nil else { return nil }
    let id = UUID()
    menuToggle = (id, ProcessInfo.processInfo.systemUptime + 15)
    return id
  }

  private var started = false
  private var listener: DispatchSourceRead?
  private var listenerRetryWork: DispatchWorkItem?
  private var activationObserver: NSObjectProtocol?
  private var diagnosticsObserver: NSObjectProtocol?
  private var diagnostics: TraceBuffer?
  private var latestPrepare: TimeInterval = 0
  private var session: Session?
  private(set) weak var activeController: SquirrelInputController?
  private(set) var isBouncing = false
  private var transitionGraceUntil: TimeInterval = 0
  private var lastActivationUptime: TimeInterval = 0
  private var activationCallback: ((SquirrelInputController?) -> Void)?
  private var activationTimer: DispatchWorkItem?
  private var activationSettleWork: DispatchWorkItem?
  private weak var pendingSettledController: SquirrelInputController?
  private var activationSettleDelay: TimeInterval = 0
  private var settleRejectedClientID: ObjectIdentifier?
  private var settleAllowSameAfterUptime: TimeInterval = 0
  private weak var lastDeactivatedController: SquirrelInputController?
  private var lastDeactivatedBundle: String = ""
  private var lastDeactivatedUptime: TimeInterval = 0
  private var pendingRestore: (source: String, bounceSource: String?, forceCheck: Bool, work: DispatchWorkItem)?
  private var restoreVerifyWork: DispatchWorkItem?
  private var lastNonMomongaRestoreUptime: TimeInterval = 0
  private var lastNonMomongaRestoreTarget: String = ""

  var isTransitioningInputSource: Bool {
    isBouncing || activationCallback != nil || ProcessInfo.processInfo.systemUptime < transitionGraceUntil
  }

  var hasActiveSession: Bool {
    session != nil
  }

  var maintenanceBlocked: () -> Bool = { false }

  var hasPendingInput: Bool {
    hasActiveSession || pendingRestore != nil || isTransitioningInputSource
      || activeController?.hasActiveComposition == true
  }

  private var isRecentRestorePending: Bool {
    (ProcessInfo.processInfo.systemUptime - lastNonMomongaRestoreUptime) < 0.25
      && lastActivationUptime <= lastNonMomongaRestoreUptime
  }

  private func extendTransitionGrace(_ seconds: TimeInterval = 0.20) {
    let target = ProcessInfo.processInfo.systemUptime + seconds
    if target > transitionGraceUntil {
      transitionGraceUntil = target
    }
  }

  private func clearLastDeactivatedController() {
    lastDeactivatedController = nil
    lastDeactivatedBundle = ""
    lastDeactivatedUptime = 0
  }

  private func frontmostTarget() -> (pid: pid_t, bundle: String)? {
    #if IMK_BRIDGE_TESTS
    let target = IMKTestEnvironment.target
    return (target.0, target.1)
    #else
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    return (app.processIdentifier, app.bundleIdentifier ?? "")
    #endif
  }

  private func isSecureInput() -> Bool {
    #if IMK_BRIDGE_TESTS
    return IMKTestEnvironment.secure
    #else
    return IsSecureEventInputEnabled()
    #endif
  }

  // Main queue only. No client queries, preference reads or I/O while typing.
  private final class TraceBuffer {
    let authorization: DiagnosticAuthorization
    private var slots = [IMETraceEvent?](repeating: nil, count: 64)
    private var next = 0
    private var expiryScheduled = false
    private static let lifetime: TimeInterval = 120

    init(_ authorization: DiagnosticAuthorization) {
      self.authorization = authorization
    }

    func append(_ kind: IMETraceEvent.Kind, bundle: String?) {
      let now = IMETraceEvent.now
      slots[next] = IMETraceEvent(time: now, kind: kind, host: IMETraceEvent.hostCategory(bundle ?? ""), app: bundle)
      next = (next + 1) % slots.count
      if !expiryScheduled { scheduleExpiry(after: Self.lifetime) }
    }

    // Drop idle events even if the companion never requests a snapshot.
    private func scheduleExpiry(after delay: TimeInterval) {
      expiryScheduled = true
      DispatchQueue.main.asyncAfter(wallDeadline: .now() + delay) { [weak self] in
        guard let self else { return }
        let now = IMETraceEvent.now
        var remaining: TimeInterval?
        for i in slots.indices {
          guard let event = slots[i] else { continue }
          let delay = event.time + Self.lifetime - now
          if delay <= 0 { slots[i] = nil }
          else { remaining = min(remaining ?? delay, delay) }
        }
        expiryScheduled = false
        if let remaining { scheduleExpiry(after: remaining) }
      }
    }

    func snapshot(at now: TimeInterval) -> [IMETraceEvent] {
      (0..<slots.count).compactMap { offset in
        guard let event = slots[(next + offset) % slots.count], now - event.time < Self.lifetime else { return nil }
        return event
      }
    }
  }

  private func reloadDiagnostics() {
    guard started else { return }
    #if IMK_BRIDGE_TESTS
    let settings = IMKTestEnvironment.tracePreferences
    #else
    let suite = DiagnosticAuthorization.domain
    let settings = UserDefaults(suiteName: suite)?.persistentDomain(forName: suite)
    #endif
    guard let permission = DiagnosticAuthorization.read(from: settings) else {
      diagnostics = nil
      return
    }
    if diagnostics?.authorization != permission {
      diagnostics = TraceBuffer(permission)
    }
  }

  func recordTrace(_ kind: IMETraceEvent.Kind, bundle: String?) {
    guard let diagnostics, !isSecureInput() else { return }
    diagnostics.append(kind, bundle: bundle)
  }

  private func clientBundleMatchesRequest(
    _ clientBundle: String,
    expected: String,
    expectedPID: pid_t,
    freshActivation: Bool
  ) -> Bool {
    guard !expected.isEmpty else { return false }

    if clientBundle == "com.apple.UserNotificationCenter" || clientBundle == "com.apple.controlcenter" {
      return false
    }
    if clientBundle == "com.apple.Spotlight" && expected != "com.apple.Spotlight" {
      return false
    }

    if clientBundle == expected {
      return true
    }

    if clientBundle.isEmpty {
      guard freshActivation, !isSecureInput(), let front = frontmostTarget(), front.pid == expectedPID else {
        return false
      }
      return true
    }

    if clientBundle.hasPrefix(expected + ".") || expected.hasPrefix(clientBundle + ".") {
      return true
    }

    if clientBundle == "com.apple.WebKit.WebContent"
      || clientBundle.hasPrefix("com.apple.WebKit.")
      || clientBundle == "com.apple.appkit.xpc.openAndSavePanelService"
      || clientBundle == "com.apple.ViewBridgeAuxiliary" {
      return true
    }

    if (expected == "com.apple.systempreferences" || expected == "com.apple.SystemSettings")
      && (clientBundle.hasSuffix(".extension") || clientBundle.hasPrefix("com.apple.SystemSettings")) {
      return true
    }

    return false
  }

  func start() {
    guard !started else {
      if listener == nil && listenerRetryWork == nil {
        startListener(attempt: 0)
      }
      return
    }
    started = true
    IMKEndpoint.removeLegacyFiles()
    #if !IMK_BRIDGE_TESTS
    diagnosticsObserver = DistributedNotificationCenter.default().addObserver(
      forName: IMKRequest.diagnosticsChanged, object: nil, queue: .main
    ) { [weak self] _ in self?.reloadDiagnostics() }
    if activationObserver == nil {
      activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
      ) { [weak self] note in
        guard let self,
              let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if !self.lastDeactivatedBundle.isEmpty,
           let appBundle = app.bundleIdentifier,
           !self.clientBundleMatchesRequest(
             self.lastDeactivatedBundle,
             expected: appBundle,
             expectedPID: app.processIdentifier,
             freshActivation: false
           ) {
          self.clearLastDeactivatedController()
        }
        self.recordActivation(pid: app.processIdentifier, bundle: app.bundleIdentifier, active: app.isActive)
      }
    }
    #endif
    reloadDiagnostics()
    startListener(attempt: 0)
  }

  private static let sessionLifetime: TimeInterval = 600

  // A notification queued before prepare can arrive after the session starts.
  private func recordActivation(pid: pid_t, bundle: String?, active: Bool,
                                now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    guard let s = session, pid != s.request.pid else { return }
    if now - s.request.issued < 0.12, !active, frontmostTarget()?.pid == s.request.pid { return }
    s.focusLost = true
    s.focusLostDetail = "focus_lost_workspace(\(bundle ?? "pid_\(pid)"))"
    s.losePreview()
  }

  private func startListener(attempt: Int) {
    guard started, listener == nil else { return }
    listenerRetryWork?.cancel()
    listenerRetryWork = nil
    do {
      listener = try IMKSocket.listenForRequests { [weak self] request, socket, reply in
        self?.handle(request, socket: socket, reply: reply)
      }
    } catch {
      let delay = attempt < Self.listenerRetryDelays.count ? Self.listenerRetryDelays[attempt] : 5.0
      let retry = DispatchWorkItem { [weak self] in
        self?.startListener(attempt: attempt + 1)
      }
      listenerRetryWork = retry
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
    }
  }

  func stop() {
    started = false
    if let diagnosticsObserver { DistributedNotificationCenter.default().removeObserver(diagnosticsObserver) }
    diagnosticsObserver = nil
    diagnostics = nil
    listenerRetryWork?.cancel()
    listenerRetryWork = nil
    restoreVerifyWork?.cancel()
    restoreVerifyWork = nil
    menuToggle = nil
    if let s = session { end(s) }
    if let pending = pendingRestore {
      pending.work.cancel()
      pendingRestore = nil
      performRestore(to: pending.source, bounceSource: pending.bounceSource, forceCheck: pending.forceCheck)
    }
    isBouncing = false
    transitionGraceUntil = 0
    clearLastDeactivatedController()
    settleRejectedClientID = nil
    settleAllowSameAfterUptime = 0
    activationCallback = nil
    activationTimer?.cancel()
    activationTimer = nil
    activationSettleWork?.cancel()
    activationSettleWork = nil
    pendingSettledController = nil
    activationSettleDelay = 0
    if let observer = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    activationObserver = nil
    listener?.cancel()
    listener = nil
  }

  func syncActiveController(_ controller: SquirrelInputController) -> Bool {
    guard controller.hasActiveClient else { return false }
    if diagnostics != nil && activeController !== controller {
      recordTrace(.clientChange, bundle: controller.cachedClientBundleID)
    }
    activeController = controller
    lastActivationUptime = ProcessInfo.processInfo.systemUptime
    clearLastDeactivatedController()
    if let s = session, !s.inserting, focusFailure(s) == nil,
       clientBundleMatchesRequest(
         controller.activeClientBundleID,
         expected: s.expectedClientBundle,
         expectedPID: s.request.pid,
         freshActivation: true
       ) {
      if s.controller !== controller || s.clientID != controller.dictationClientIdentity {
        s.handOff(to: controller)
      }
    }
    // Clearing the previous mark can synchronously activate another controller.
    return activeController === controller
  }

  func controllerDidActivate(_ controller: SquirrelInputController, client: IMKTextInput?) {
    guard controller.hasActiveClient else { return }
    recordTrace(.imeEnter, bundle: controller.cachedClientBundleID)
    activeController = controller
    lastActivationUptime = ProcessInfo.processInfo.systemUptime
    clearLastDeactivatedController()

    if let s = session {
      if s.inserting {
        if s.clientID != nil,
           s.controller !== controller || s.clientID != controller.dictationClientIdentity {
          s.focusLost = true
          s.focusLostDetail = "focus_lost_inserting"
        }
      } else {
        if s.clientID != nil,
           s.controller !== controller || s.clientID != controller.dictationClientIdentity {
          if focusFailure(s) == nil,
             clientBundleMatchesRequest(
               controller.activeClientBundleID,
               expected: s.expectedClientBundle,
               expectedPID: s.request.pid,
               freshActivation: true
             ) {
            s.handOff(to: controller)
          } else {
            s.handOff(to: nil)
            guard session === s else { return }
            if let failure = focusFailureWithDetail(s) {
              s.focusLost = true
              s.focusLostDetail = s.focusLostDetail ?? failure.detail
            }
          }
        } else if s.clientID == nil, (s.request.switchNow || s.committing), activationCallback == nil {
          if focusFailure(s) == nil,
             clientBundleMatchesRequest(
               controller.activeClientBundleID,
               expected: s.expectedClientBundle,
               expectedPID: s.request.pid,
               freshActivation: true
             ) {
            s.bind(controller, freshActivation: true)
          }
        }
      }

      guard session === s else { return }
      if activationCallback != nil {
        if focusFailure(s) != nil {
          completeActivation(nil)
        } else if clientBundleMatchesRequest(
          controller.activeClientBundleID,
          expected: s.expectedClientBundle,
          expectedPID: s.request.pid,
          freshActivation: true
        ) {
          let id = controller.dictationClientIdentity
          let sameRejectedTooSoon = settleRejectedClientID != nil
            && id == settleRejectedClientID
            && ProcessInfo.processInfo.systemUptime < settleAllowSameAfterUptime
          if !sameRejectedTooSoon {
            scheduleSettledActivation(controller)
          }
        }
      }
    }
  }

  func controllerDidDeactivate(_ controller: SquirrelInputController) {
    if controller.hasActiveClient && (activeController === controller || session?.controller === controller) {
      recordTrace(.imeLeave, bundle: controller.cachedClientBundleID)
      lastDeactivatedController = controller
      // Querying a departing proxy can synchronously activate the next client.
      // A later rebind verifies the live bundle and editable range independently.
      lastDeactivatedBundle = controller.cachedClientBundleID ?? ""
      lastDeactivatedUptime = ProcessInfo.processInfo.systemUptime
    }
    if pendingSettledController === controller {
      pendingSettledController = nil
      activationSettleWork?.cancel()
      activationSettleWork = nil
    }
    if let s = session, s.controller === controller {
      s.losePreview()
      if s.inserting && s.clientID != nil {
        s.focusLost = true
        s.focusLostDetail = "focus_lost_inserting"
      } else {
        s.clearBinding()
        if let failure = focusFailureWithDetail(s) {
          s.focusLost = true
          s.focusLostDetail = s.focusLostDetail ?? failure.detail
        }
      }
    }
    if activeController === controller { activeController = nil }
  }

  func controllerDidInterruptDictation(_ controller: SquirrelInputController) {
    guard let s = session else { return }
    if s.controller === controller || (s.controller == nil && activeController === controller) {
      s.focusLost = true
      s.focusLostDetail = "focus_lost_key_interrupt"
      s.losePreview()
    }
  }

  func controllerDidClearPreview(_ controller: SquirrelInputController) {
    guard let s = session, s.controller === controller, s.clientID == controller.dictationClientIdentity else { return }
    s.losePreview()
  }

  private func scheduleSettledActivation(_ controller: SquirrelInputController) {
    guard activationCallback != nil else { return }
    if activationSettleDelay <= 0 {
      completeActivation(controller)
      return
    }
    pendingSettledController = controller
    activationSettleWork?.cancel()
    let delay = activationSettleDelay
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.activationCallback != nil else { return }
      self.activationSettleWork = nil
      if let ctrl = self.pendingSettledController,
         ctrl.hasActiveClient,
         ctrl === self.activeController {
        self.completeActivation(ctrl)
      } else {
        self.pendingSettledController = nil
      }
    }
    activationSettleWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  /// Never invokes `activationCallback` synchronously on `activateServer(_:)`'s call stack;
  /// always hops to the next main-queue turn so remote IMK XPC cannot re-enter activation.
  private func completeActivation(_ controller: SquirrelInputController?) {
    let callback = activationCallback
    activationCallback = nil
    activationTimer?.cancel()
    activationTimer = nil
    activationSettleWork?.cancel()
    activationSettleWork = nil
    pendingSettledController = nil
    activationSettleDelay = 0
    settleRejectedClientID = nil
    settleAllowSameAfterUptime = 0
    isBouncing = false
    guard let callback else { return }
    DispatchQueue.main.async {
      callback(controller)
    }
  }

  private func end(_ s: Session) {
    guard session === s else { return }
    let wasBouncing = isBouncing
    session = nil
    s.visiblePreviewID = nil
    s.expiry?.cancel()
    s.expiry = nil
    isBouncing = false
    settleRejectedClientID = nil
    settleAllowSameAfterUptime = 0
    activationCallback = nil
    activationTimer?.cancel()
    activationTimer = nil
    activationSettleWork?.cancel()
    activationSettleWork = nil
    pendingSettledController = nil
    activationSettleDelay = 0
    s.deferredCommit = nil
    if let pending = s.pendingReply {
      s.pendingReply = nil
      pending(.failure("focus_changed", detail: s.focusLostDetail ?? "session_ended"))
    }
    if let ctrl = s.controller, ctrl.dictationClientIdentity == s.clientID {
      ctrl.clearDictationMarkedText()
    }
    // Re-check after potential XPC spin: if a new session started during clearDictationMarkedText(),
    // do not restore an older input source over it.
    guard session == nil, pendingRestore == nil else { return }
    if s.switched, !s.previousSource.isEmpty {
      performRestore(
        to: s.previousSource,
        bounceSource: s.bounceSourceID,
        forceCheck: wasBouncing || s.bounced || s.restoreForceCheck
      )
    }
  }

  private func schedulePostCommitRestore(previous: String, bounceSource: String?, forceCheck: Bool) {
    pendingRestore?.work.cancel()
    pendingRestore = nil
    restoreVerifyWork?.cancel()
    restoreVerifyWork = nil
    var workRef: DispatchWorkItem?
    let work = DispatchWorkItem { [weak self] in
      guard let self, let pending = self.pendingRestore, pending.work === workRef else { return }
      self.pendingRestore = nil
      guard self.session == nil else { return }
      self.performRestore(to: previous, bounceSource: bounceSource, forceCheck: forceCheck)
    }
    workRef = work
    pendingRestore = (source: previous, bounceSource: bounceSource, forceCheck: forceCheck, work: work)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
  }

  private func performRestore(to previous: String, bounceSource: String?, forceCheck: Bool) {
    let current = currentInputSourceID() ?? ""
    let isKnownTransient = current.hasPrefix(Self.momongaPrefix)
      || current == Self.abcID
      || (bounceSource != nil && current == bounceSource)

    if current != previous && isKnownTransient {
      if !previous.hasPrefix(Self.momongaPrefix) {
        lastNonMomongaRestoreUptime = ProcessInfo.processInfo.systemUptime
        lastNonMomongaRestoreTarget = previous
      }
      extendTransitionGrace(0.20)
      _ = selectInputSource(id: previous)
    } else if forceCheck && bounceSource != nil && (current == previous || isKnownTransient) {
      // A bounce to ABC was just issued asynchronously before this session ended.
      // Re-select `previous` now and schedule one verification check so TSM cannot strand the user on ABC.
      if !previous.hasPrefix(Self.momongaPrefix) {
        lastNonMomongaRestoreUptime = ProcessInfo.processInfo.systemUptime
        lastNonMomongaRestoreTarget = previous
      }
      extendTransitionGrace(0.20)
      _ = selectInputSource(id: previous)
      restoreVerifyWork?.cancel()
      let verify = DispatchWorkItem { [weak self] in
        guard let self, self.session == nil, self.pendingRestore == nil else { return }
        self.restoreVerifyWork = nil
        let nowSource = self.currentInputSourceID() ?? ""
        if nowSource != previous,
           nowSource == Self.abcID || (bounceSource != nil && nowSource == bounceSource) {
          self.extendTransitionGrace(0.20)
          _ = self.selectInputSource(id: previous)
        }
      }
      restoreVerifyWork = verify
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: verify)
    }
  }

  private func localFocusFailure(_ s: Session) -> (reason: String, detail: String)? {
    guard session === s else { return ("focus_changed", "session_replaced") }
    if isSecureInput() { return ("secure_input", "secure_input_os") }
    guard !s.focusLost else { return ("focus_changed", s.focusLostDetail ?? "focus_lost") }
    guard let target = frontmostTarget(), target.pid > 0, target.pid == s.request.pid else {
      return ("focus_changed", "front_pid_mismatch")
    }
    guard !target.bundle.isEmpty, target.bundle == s.request.bundle else {
      return ("focus_changed", "front_bundle_mismatch")
    }
    return nil
  }

  private func focusFailureWithDetail(
    _ s: Session,
    _ controller: SquirrelInputController? = nil,
    freshActivation: Bool = false
  ) -> (reason: String, detail: String)? {
    if let failure = localFocusFailure(s) { return failure }
    if let controller {
      guard controller === activeController else { return ("focus_changed", "controller_not_active") }
      guard controller.hasActiveClient else { return ("focus_changed", "controller_no_client") }
      guard let id = controller.dictationClientIdentity else { return ("focus_changed", "controller_no_identity") }
      let clientBundle: String
      if let cached = controller.cachedClientBundleID, !cached.isEmpty {
        clientBundle = cached
      } else {
        // The first nonempty bundle ID may arrive after a nested focus or Secure Input change.
        clientBundle = controller.activeClientBundleID
        if let failure = localFocusFailure(s) { return failure }
        guard controller === activeController else { return ("focus_changed", "controller_not_active") }
        guard controller.dictationClientIdentity == id else { return ("focus_changed", "bound_client_mismatch") }
      }
      let allowFresh = freshActivation || s.boundFromFreshActivation || !s.tookFastPath
      guard clientBundleMatchesRequest(
        clientBundle,
        expected: s.expectedClientBundle,
        expectedPID: s.request.pid,
        freshActivation: allowFresh
      ) else {
        return ("focus_changed", "client_bundle_mismatch(\(clientBundle.isEmpty ? "empty" : clientBundle))")
      }
      if let bound = s.clientID, bound != id || controller !== s.controller {
        return ("focus_changed", "bound_client_mismatch")
      }
    }
    return nil
  }

  private func focusFailure(
    _ s: Session,
    _ controller: SquirrelInputController? = nil,
    freshActivation: Bool = false
  ) -> String? {
    focusFailureWithDetail(s, controller, freshActivation: freshActivation)?.reason
  }

  private func tryRebindLastDeactivatedController(for s: Session) -> SquirrelInputController? {
    let uptime = ProcessInfo.processInfo.systemUptime
    guard lastDeactivatedUptime > 0, (uptime - lastDeactivatedUptime) <= 10.0 else {
      if lastDeactivatedController != nil {
        clearLastDeactivatedController()
      }
      return nil
    }
    guard activeController == nil,
          focusFailure(s) == nil,
          currentInputSourceID()?.hasPrefix(Self.momongaPrefix) == true,
          let lastCtrl = lastDeactivatedController else {
      return nil
    }
    let rebound = lastCtrl.tryRebindLiveClient { clientBundle in
      self.clientBundleMatchesRequest(
        clientBundle,
        expected: s.expectedClientBundle,
        expectedPID: s.request.pid,
        freshActivation: true
      )
    }
    guard rebound,
          session === s,
          focusFailure(s) == nil,
          activeController == nil,
          lastCtrl.hasActiveClient else {
      return nil
    }
    activeController = lastCtrl
    lastActivationUptime = ProcessInfo.processInfo.systemUptime
    clearLastDeactivatedController()
    return lastCtrl
  }

  private func handle(_ req: IMKRequest, socket: IMKSocket, reply: @escaping Reply) {
    guard listener != nil, req.valid, socket.connected else { return }
    if req.operation == .diagnostics {
      reloadDiagnostics()
      guard let diagnostics, diagnostics.authorization.id == req.session, !isSecureInput() else {
        reply(.failure("diagnostics_disabled"))
        return
      }
      reply(IMKReply(diagnostics: diagnostics.snapshot(at: IMETraceEvent.now)))
      return
    }
    if req.operation == .canInterrupt {
      // No client calls, input text or session mutations in a maintenance probe.
      reply(maintenanceBlocked() || hasPendingInput ? .failure("input_busy") : IMKReply())
      return
    }
    if req.operation == .claimMenuToggle {
      guard let action = menuToggle, action.id == req.session,
            ProcessInfo.processInfo.systemUptime < action.deadline else {
        reply(.failure("invalid_action", detail: "menu_toggle_invalid"))
        return
      }
      menuToggle = nil
      reply(IMKReply())
      return
    }
    if req.operation == .prepare {
      guard req.issued > latestPrepare else {
        reply(.failure("focus_changed", detail: "prepare_stale"))
        return
      }
      latestPrepare = req.issued

      var inheritedSource: String?
      var inheritedSwitched = false
      var inheritedBounceSource: String?
      var inheritedForceCheck = false
      let hadPendingRestore = (pendingRestore != nil)
      if let pending = pendingRestore {
        pending.work.cancel()
        pendingRestore = nil
        inheritedSource = pending.source
        inheritedSwitched = true
        inheritedBounceSource = pending.bounceSource
        inheritedForceCheck = pending.forceCheck
      }
      restoreVerifyWork?.cancel()
      restoreVerifyWork = nil

      if let old = session {
        let oldWasBouncing = isBouncing
        if old.switched, !old.previousSource.isEmpty {
          if inheritedSource == nil {
            inheritedSource = old.previousSource
          }
          inheritedSwitched = true
          old.switched = false
        }
        if let oldBounce = old.bounceSourceID {
          inheritedBounceSource = oldBounce
        }
        if oldWasBouncing || old.bounced || old.restoreForceCheck {
          inheritedForceCheck = true
        }
        end(old)
        guard listener != nil else { return }
        guard req.issued == latestPrepare else {
          if req.valid && socket.connected {
            reply(.failure("focus_changed", detail: "session_replaced"))
          }
          return
        }
        guard req.valid, socket.connected else {
          if inheritedSwitched, let src = inheritedSource, !src.isEmpty,
             session == nil, pendingRestore == nil {
            performRestore(to: src, bounceSource: inheritedBounceSource, forceCheck: inheritedForceCheck)
          }
          return
        }
      }

      let currentSource = currentInputSourceID() ?? ""
      let recentRestore = isRecentRestorePending
      if inheritedSource == nil, recentRestore,
         currentSource.hasPrefix(Self.momongaPrefix),
         !lastNonMomongaRestoreTarget.isEmpty {
        inheritedSource = lastNonMomongaRestoreTarget
        inheritedSwitched = true
      }
      if inheritedSource == nil,
         !hadPendingRestore,
         let fallback = req.fallbackPreviousSource,
         !fallback.isEmpty,
         fallback != currentSource,
         currentSource.hasPrefix(Self.momongaPrefix) {
        inheritedSource = fallback
        inheritedSwitched = true
      }

      let s = Session(req, previousSource: inheritedSource ?? currentSource)
      if inheritedSwitched {
        s.switched = true
      }
      s.bounceSourceID = inheritedBounceSource
      s.restoreForceCheck = inheritedForceCheck
      session = s
      let expiry = DispatchWorkItem { [weak self, weak s] in
        if let s { self?.end(s) }
      }
      s.expiry = expiry
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.sessionLifetime, execute: expiry)
      if let failure = focusFailureWithDetail(s) {
        end(s)
        reply(.failure(failure.reason, detail: failure.detail))
        return
      }
      if currentSource.hasPrefix(Self.momongaPrefix),
         !recentRestore,
         let ctrl = activeController,
         ctrl.hasActiveClient,
         ctrl.activeClientBundleID == "com.apple.Spotlight" {
        s.expectedClientBundle = "com.apple.Spotlight"
      }
      if !req.switchNow {
        if s.previousSource.hasPrefix(Self.momongaPrefix),
           !recentRestore,
           let ctrl = activeController, ctrl.hasActiveClient,
           clientBundleMatchesRequest(
             ctrl.activeClientBundleID,
             expected: s.expectedClientBundle,
             expectedPID: s.request.pid,
             freshActivation: false
           ) {
          if let failure = focusFailureWithDetail(s, ctrl, freshActivation: false) {
            end(s)
            reply(.failure(failure.reason, detail: failure.detail))
            return
          }
          // Clear any active Rime preedit, but keep client binding deferred until commit so
          // transient IMK client re-activations in Safari WebKit or Electron do not drop focus.
          ctrl.prepareForDictation()
          guard self.session === s else {
            if req.valid && socket.connected {
              reply(.failure("focus_changed", detail: "session_replaced"))
            }
            return
          }
          guard req.valid, socket.connected else {
            end(s)
            return
          }
          if let failure = focusFailureWithDetail(s) {
            end(s)
            reply(.failure(failure.reason, detail: failure.detail))
            return
          }
        }
        s.prepared = true
        reply(IMKReply(previousInputSource: s.previousSource))
        return
      }
      acquire(s, request: req, socket: socket, reply: reply)
      return
    }

    guard let s = session else {
      reply(.failure("focus_changed", detail: "session_unknown"))
      return
    }
    guard s.request.session == req.session else {
      reply(.failure("focus_changed", detail: "session_mismatch"))
      return
    }
    if req.operation == .restore {
      end(s)
      reply(IMKReply())
      return
    }
    guard s.prepared else {
      reply(.failure("focus_changed", detail: "session_not_prepared"))
      return
    }
    guard !s.committing else {
      reply(.failure("focus_changed", detail: "commit_already_in_flight"))
      return
    }
    if let failure = focusFailureWithDetail(s) {
      end(s)
      reply(.failure(failure.reason, detail: failure.detail))
      return
    }
    if req.operation == .preview || req.operation == .refreshPreview {
      // The loss notification may still be in transit when recording stops.
      if req.operation == .refreshPreview && s.visiblePreviewID == nil {
        reply(IMKReply(reason: "preview_deferred"))
        return
      }
      guard s.request.switchNow else {
        reply(.failure("focus_changed", detail: "preview_not_enabled"))
        return
      }
      if req.issued <= s.lastPreview || s.previewing {
        reply(IMKReply(ok: true, reason: "preview_skipped"))
        return
      }
      guard socket.connected, req.valid else { return }

      if s.controller == nil,
         let ctrl = activeController,
         ctrl.hasActiveClient,
         clientBundleMatchesRequest(
           ctrl.activeClientBundleID,
           expected: s.expectedClientBundle,
           expectedPID: s.request.pid,
           freshActivation: false
         ),
         focusFailure(s, ctrl, freshActivation: false) == nil {
        s.bind(ctrl, freshActivation: false)
      }
      guard let controller = s.controller, focusFailure(s, controller, freshActivation: s.boundFromFreshActivation) == nil else {
        if let failure = focusFailureWithDetail(s) {
          end(s)
          reply(.failure(failure.reason, detail: failure.detail))
        } else {
          // Temporarily unbound mid same-app IMK proxy recycle: do NOT end the session so
          // recording and final commit survive cleanly.
          reply(IMKReply(ok: true, reason: "preview_deferred"))
        }
        return
      }
      s.lastPreview = req.issued
      s.previewing = true
      if !s.controllerPrepared {
        controller.prepareForDictation()
        if self.session === s, s.controller === controller {
          s.controllerPrepared = true
        }
        if self.session !== s || s.committing {
          s.previewing = false
          let deferred = (self.session === s) ? s.deferredCommit : nil
          s.deferredCommit = nil
          reply(.failure("focus_changed", detail: "preview_superseded_by_commit"))
          deferred?()
          return
        }
        guard socket.connected, req.valid else {
          s.previewing = false
          return
        }
        if focusFailure(s, controller, freshActivation: s.boundFromFreshActivation) != nil {
          s.previewing = false
          if let failure = focusFailureWithDetail(s) {
            end(s)
            reply(.failure(failure.reason, detail: failure.detail))
          } else {
            reply(IMKReply(ok: true, reason: "preview_deferred"))
          }
          return
        }
      }
      let updated = controller.updateDictationMarkedText(req.text) {
        self.focusFailure(s, controller, freshActivation: s.boundFromFreshActivation) == nil
          && socket.connected && req.valid && !s.committing
      }
      s.previewing = false
      if self.session !== s || s.committing {
        let deferred = (self.session === s) ? s.deferredCommit : nil
        s.deferredCommit = nil
        reply(.failure("focus_changed", detail: "preview_superseded_by_commit"))
        deferred?()
        return
      }
      guard updated, !s.focusLost, s.controller === controller, s.clientID == controller.dictationClientIdentity else {
        if let failure = focusFailureWithDetail(s) {
          end(s)
          reply(.failure(failure.reason, detail: failure.detail))
        } else {
          reply(IMKReply(ok: true, reason: "preview_deferred"))
        }
        return
      }
      s.visiblePreviewID = req.text.isEmpty ? nil : req.previewID
      reply(IMKReply())
      return
    }

    s.committing = true
    s.bounced = false
    s.bounceCount = 0
    s.settledAfterNonEditable = false
    s.hadNonEditableResult = false
    s.rejectedClientIDs.removeAll()
    s.preInsertRebinds = 0
    if s.previewing {
      s.pendingReply = reply
      s.deferredCommit = { [weak self] in
        guard let self, self.session === s, let pendingReply = s.pendingReply else { return }
        s.deferredCommit = nil
        self.acquire(s, request: req, socket: socket, reply: pendingReply)
      }
    } else {
      acquire(s, request: req, socket: socket, reply: reply)
    }
  }

  private func acquire(_ s: Session, request: IMKRequest, socket: IMKSocket, reply: @escaping Reply) {
    s.pendingReply = reply
    guard request.valid, socket.connected else {
      s.pendingReply = nil
      end(s)
      return
    }
    if let failure = focusFailureWithDetail(s) {
      failAcquire(s, reason: failure.reason, detail: failure.detail, reply: reply)
      return
    }

    let recentRestore = isRecentRestorePending
    let currentIsMomonga = currentInputSourceID()?.hasPrefix(Self.momongaPrefix) == true
    if !recentRestore,
       currentIsMomonga,
       let ctrl = activeController,
       ctrl.hasActiveClient,
       clientBundleMatchesRequest(
         ctrl.activeClientBundleID,
         expected: s.expectedClientBundle,
         expectedPID: s.request.pid,
         freshActivation: false
       ),
       (s.clientID == nil || (s.controller === ctrl && s.clientID == ctrl.dictationClientIdentity)) {
      s.tookFastPath = true
      finishAcquire(s, controller: ctrl, request: request, socket: socket, reply: reply)
      return
    }

    // Always clear stale bindings before entering selectAndWait / bounce so a newly activated
    // controller for the same app is never rejected against an outdated clientID.
    s.clearBinding()
    s.switched = true
    s.tookFastPath = false
    if currentIsMomonga {
      bounce(s, request: request, socket: socket, reply: reply)
    } else {
      selectAndWait(0.70, session: s, request: request, bounceStartedUptime: nil) { [weak self] controller, selectionFailed in
        guard let self, self.session === s else { return }
        if let controller {
          self.finishAcquire(s, controller: controller, request: request, socket: socket, reply: reply)
        } else if selectionFailed || self.focusFailure(s) != nil || !request.valid || !socket.connected {
          self.finishAcquire(s, controller: nil, request: request, socket: socket, reply: reply)
        } else {
          self.bounce(s, request: request, socket: socket, reply: reply)
        }
      }
    }
  }

  private func sendPendingReply(_ s: Session, _ response: IMKReply, reply: @escaping Reply) {
    if s.pendingReply != nil {
      s.pendingReply = nil
      reply(response)
    }
  }

  private func failAcquire(_ s: Session, reason: String, detail: String?, reply: @escaping Reply) {
    s.pendingReply = nil
    end(s)
    reply(.failure(reason, detail: detail))
  }

  private func completeCommitReply(
    _ s: Session,
    ok: Bool,
    reason: String,
    reasonDetail: String? = nil,
    activationMs: Int,
    reply: @escaping Reply
  ) {
    let restoreSource: String? = (s.switched && !s.previousSource.isEmpty) ? s.previousSource : nil
    let bounceSource = s.bounceSourceID
    let didBounce = s.bounced || s.restoreForceCheck
    s.switched = false
    s.pendingReply = nil
    end(s)
    reply(IMKReply(ok: ok, reason: reason, reasonDetail: ok ? nil : reasonDetail, activationMs: activationMs))
    if let previous = restoreSource {
      schedulePostCommitRestore(previous: previous, bounceSource: bounceSource, forceCheck: didBounce)
    }
  }

  private func recoverLostController(
    _ s: Session,
    noClientDetail: String,
    request: IMKRequest,
    socket: IMKSocket,
    reply: @escaping Reply
  ) -> Bool {
    guard s.preInsertRebinds < 2 else { return false }
    s.preInsertRebinds += 1
    s.clearBinding()
    s.tookFastPath = false

    func matchingLiveController() -> SquirrelInputController? {
      guard let live = activeController,
            live.hasActiveClient,
            clientBundleMatchesRequest(
              live.activeClientBundleID,
              expected: s.expectedClientBundle,
              expectedPID: s.request.pid,
              freshActivation: true
            ) else {
        return nil
      }
      return live
    }

    if let live = matchingLiveController() {
      finishAcquire(s, controller: live, request: request, socket: socket, reply: reply)
      return true
    }

    if let rebound = tryRebindLastDeactivatedController(for: s) {
      finishAcquire(s, controller: rebound, request: request, socket: socket, reply: reply)
      return true
    }
    guard session === s else { return true }
    guard request.valid, socket.connected else {
      s.pendingReply = nil
      end(s)
      return true
    }
    if let failure = focusFailureWithDetail(s) {
      failAcquire(s, reason: failure.reason, detail: failure.detail, reply: reply)
      return true
    }
    if let live = matchingLiveController() {
      finishAcquire(s, controller: live, request: request, socket: socket, reply: reply)
      return true
    }

    let remaining = request.deadline - ProcessInfo.processInfo.systemUptime
    guard remaining > 0.25 else { return false }
    waitForFollowUpActivation(duration: 0.18, rejectedClientID: nil) { [weak self] newerController in
      guard let self, self.session === s else { return }
      guard request.valid, socket.connected else {
        s.pendingReply = nil
        self.end(s)
        return
      }
      if let failure = self.focusFailureWithDetail(s) {
        self.failAcquire(s, reason: failure.reason, detail: failure.detail, reply: reply)
        return
      }
      if let newerController {
        s.tookFastPath = false
        self.finishAcquire(s, controller: newerController, request: request, socket: socket, reply: reply)
      } else if let rebound = self.tryRebindLastDeactivatedController(for: s) {
        s.tookFastPath = false
        self.finishAcquire(s, controller: rebound, request: request, socket: socket, reply: reply)
      } else if self.session !== s {
        return
      } else if !request.valid || !socket.connected {
        s.pendingReply = nil
        self.end(s)
      } else if let failure = self.focusFailureWithDetail(s) {
        self.failAcquire(s, reason: failure.reason, detail: failure.detail, reply: reply)
      } else if let live = self.activeController,
                live.hasActiveClient,
                self.clientBundleMatchesRequest(
                  live.activeClientBundleID,
                  expected: s.expectedClientBundle,
                  expectedPID: s.request.pid,
                  freshActivation: true
                ) {
        s.tookFastPath = false
        self.finishAcquire(s, controller: live, request: request, socket: socket, reply: reply)
      } else if s.bounceCount < 2,
                request.deadline - ProcessInfo.processInfo.systemUptime > 0.35 {
        s.switched = true
        self.bounce(s, request: request, socket: socket, reply: reply)
      } else {
        self.failAcquire(s, reason: "no_client", detail: noClientDetail, reply: reply)
      }
    }
    return true
  }

  private func finishAcquire(
    _ s: Session,
    controller: SquirrelInputController?,
    request: IMKRequest,
    socket: IMKSocket,
    reply: @escaping Reply
  ) {
    guard session === s else { return }
    isBouncing = false
    settleRejectedClientID = nil
    settleAllowSameAfterUptime = 0
    guard request.valid, socket.connected else {
      s.pendingReply = nil
      end(s)
      return
    }
    if let failure = focusFailureWithDetail(s) {
      failAcquire(s, reason: failure.reason, detail: failure.detail, reply: reply)
      return
    }
    guard var controller else {
      if s.hadNonEditableResult {
        let detail = s.bounced ? "non_editable_after_bounce(no_client)" : "non_editable_after_settle(no_client)"
        failAcquire(s, reason: "non_editable", detail: detail, reply: reply)
      } else {
        let detail = s.bounced
          ? "bounce_timeout(count=\(s.bounceCount))"
          : "acquire_timeout(switchNow=\(s.request.switchNow))"
        failAcquire(s, reason: "no_client", detail: detail, reply: reply)
      }
      return
    }

    // If a same-app activation replaced `controller` during the async hop off activateServer,
    // seamlessly adopt the fresh live controller instead of failing with a false focus_changed.
    if controller !== activeController,
       let live = activeController,
       live.hasActiveClient,
       clientBundleMatchesRequest(
         live.activeClientBundleID,
         expected: s.expectedClientBundle,
         expectedPID: s.request.pid,
         freshActivation: true
       ) {
      s.tookFastPath = false
      s.clearBinding()
      controller = live
    }
    let allowFresh = !s.tookFastPath

    if let failure = focusFailureWithDetail(s, controller, freshActivation: allowFresh) {
      guard session === s else { return }
      guard request.valid, socket.connected else {
        s.pendingReply = nil
        end(s)
        return
      }
      if focusFailure(s) == nil,
         recoverLostController(s, noClientDetail: "controller_lost_before_prepare", request: request, socket: socket, reply: reply) {
        return
      }
      let finalFailure = focusFailureWithDetail(s) ?? failure
      failAcquire(s, reason: finalFailure.reason, detail: finalFailure.detail, reply: reply)
      return
    }
    if s.clientID == nil {
      s.bind(controller, freshActivation: allowFresh)
    }
    if !s.controllerPrepared {
      controller.prepareForDictation()
      s.controllerPrepared = true
      // Preparing composition can re-enter IMK; re-verify invariants immediately.
      guard session === s else { return }
      guard request.valid, socket.connected else {
        s.pendingReply = nil
        end(s)
        return
      }
      if let failure = focusFailureWithDetail(s) {
        failAcquire(s, reason: failure.reason, detail: failure.detail, reply: reply)
        return
      }
      if let ctrlFailure = focusFailureWithDetail(s, controller, freshActivation: allowFresh) {
        guard session === s else { return }
        guard request.valid, socket.connected else {
          s.pendingReply = nil
          end(s)
          return
        }
        if focusFailure(s) == nil,
           recoverLostController(s, noClientDetail: "controller_lost_during_prepare", request: request, socket: socket, reply: reply) {
          return
        }
        let finalFailure = focusFailureWithDetail(s) ?? ctrlFailure
        failAcquire(s, reason: finalFailure.reason, detail: finalFailure.detail, reply: reply)
        return
      }
    }
    let activationMs = Int((ProcessInfo.processInfo.systemUptime - request.issued) * 1000)
    if request.operation == .prepare {
      s.prepared = true
      sendPendingReply(s, IMKReply(previousInputSource: s.previousSource, activationMs: activationMs), reply: reply)
      return
    }

    let remainingBeforeInsert = request.deadline - ProcessInfo.processInfo.systemUptime
    let canSettleAfterNonEditable = !s.settledAfterNonEditable
      && !s.tookFastPath
      && remainingBeforeInsert > (s.bounced ? 0.30 : 0.25)
    let canBounceAfterNonEditable = !s.bounced && remainingBeforeInsert > 0.35
    let isFinalAttempt = !(canSettleAfterNonEditable || canBounceAfterNonEditable)

    var allowedFailure: (reason: String, detail: String)?
    let result = {
      defer { s.inserting = false }
      return controller.insertDictationText(
        request.text,
        insertIfUnverified: isFinalAttempt,
        onWillInsert: { s.inserting = true }
      ) {
        let check = self.focusFailureWithDetail(s, controller, freshActivation: allowFresh)
        if let check { allowedFailure = check }
        return check == nil && request.valid && socket.connected
      }
    }()
    guard session === s else { return }
    guard request.valid, socket.connected else {
      s.pendingReply = nil
      end(s)
      return
    }

    if result.abortedBeforeInsert {
      if let sessionFailure = focusFailureWithDetail(s) {
        failAcquire(s, reason: sessionFailure.reason, detail: sessionFailure.detail, reply: reply)
        return
      }
      if recoverLostController(s, noClientDetail: "aborted_before_insert_no_rebind", request: request, socket: socket, reply: reply) {
        return
      }
      let fallback = allowedFailure ?? focusFailureWithDetail(s, controller, freshActivation: allowFresh)
      failAcquire(
        s,
        reason: fallback?.reason ?? "focus_changed",
        detail: fallback?.detail ?? "aborted_before_insert",
        reply: reply
      )
      return
    }

    if result.aborted {
      let failure = focusFailureWithDetail(s, controller, freshActivation: allowFresh) ?? allowedFailure
      failAcquire(
        s,
        reason: failure?.reason ?? "focus_changed",
        detail: failure?.detail ?? "aborted_during_insert",
        reply: reply
      )
      return
    }

    if let allowedFailure, !result.inserted {
      failAcquire(s, reason: allowedFailure.reason, detail: allowedFailure.detail, reply: reply)
      return
    }

    let editable = result.rangeBefore.location != NSNotFound
      || result.rangeAfter.location != NSNotFound
      || result.hasCaretGeometry
      || result.lengthDelta > 0
    let isNotificationCenter = result.clientBundleID == "com.apple.UserNotificationCenter"
    let ok = result.inserted && editable && !isNotificationCenter

    // If neither selection range, caret geometry, nor document growth was present, the active
    // controller may be a stale background tab (fast path) or Safari/Electron's outer window view
    // before WebContent activates. Settle / bounce to re-attach the true editable client.
    if !ok, !editable, !isNotificationCenter,
       focusFailure(s) == nil,
       request.valid, socket.connected {
      if let rejectedID = controller.dictationClientIdentity {
        s.rejectedClientIDs.insert(rejectedID)
      }
      let remaining = request.deadline - ProcessInfo.processInfo.systemUptime
      if !s.settledAfterNonEditable, !s.tookFastPath, remaining > (s.bounced ? 0.30 : 0.25) {
        s.settledAfterNonEditable = true
        s.hadNonEditableResult = true
        let rejectedID = controller.dictationClientIdentity
        let settleDuration: TimeInterval = s.bounced ? 0.25 : 0.18
        s.clearBinding()
        waitForFollowUpActivation(duration: settleDuration, rejectedClientID: rejectedID) { [weak self] newerController in
          guard let self, self.session === s else { return }
          guard request.valid, socket.connected else {
            s.pendingReply = nil
            self.end(s)
            return
          }
          if let failure = self.focusFailureWithDetail(s) {
            self.failAcquire(s, reason: failure.reason, detail: failure.detail, reply: reply)
            return
          }
          if let newerController {
            self.finishAcquire(s, controller: newerController, request: request, socket: socket, reply: reply)
          } else if let currentLive = self.activeController,
                    currentLive.hasActiveClient,
                    self.clientBundleMatchesRequest(
                      currentLive.activeClientBundleID,
                      expected: s.expectedClientBundle,
                      expectedPID: s.request.pid,
                      freshActivation: true
                    ) {
            // Electron single-view (RenderWidgetHostViewCocoa) can become editable in place
            // without a second activateServer: re-probe activeController when settle expires.
            self.finishAcquire(s, controller: currentLive, request: request, socket: socket, reply: reply)
          } else if !s.bounced,
                    request.deadline - ProcessInfo.processInfo.systemUptime > 0.35 {
            s.switched = true
            s.settledAfterNonEditable = false
            self.bounce(s, request: request, socket: socket, reply: reply)
          } else {
            self.completeCommitReply(
              s,
              ok: false,
              reason: "non_editable",
              reasonDetail: s.bounced ? "non_editable_after_bounce(settle_timeout)" : "non_editable_after_settle(timeout)",
              activationMs: activationMs,
              reply: reply
            )
          }
        }
        return
      }
      if !s.bounced, remaining > 0.35 {
        s.hadNonEditableResult = true
        s.clearBinding()
        s.switched = true
        s.tookFastPath = false
        s.settledAfterNonEditable = false
        bounce(s, request: request, socket: socket, reply: reply)
        return
      }
    }

    let detail: String? = ok ? nil : (
      isNotificationCenter
        ? "notification_center_rejected"
        : (s.bounced
            ? "non_editable_after_bounce(b=\(result.rangeBefore.location),a=\(result.rangeAfter.location),c=\(result.hasCaretGeometry),d=\(result.lengthDelta))"
            : "non_editable(b=\(result.rangeBefore.location),a=\(result.rangeAfter.location),c=\(result.hasCaretGeometry),d=\(result.lengthDelta))")
    )
    completeCommitReply(
      s,
      ok: ok,
      reason: ok ? "inserted" : "non_editable",
      reasonDetail: detail,
      activationMs: activationMs,
      reply: reply
    )
  }

  private func waitForFollowUpActivation(
    duration: TimeInterval,
    rejectedClientID: ObjectIdentifier?,
    completion: @escaping (SquirrelInputController?) -> Void
  ) {
    settleRejectedClientID = rejectedClientID
    settleAllowSameAfterUptime = ProcessInfo.processInfo.systemUptime + 0.04
    activationSettleDelay = 0
    activationCallback = completion
    let timer = DispatchWorkItem { [weak self] in
      self?.completeActivation(nil)
    }
    activationTimer?.cancel()
    activationTimer = timer
    DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: timer)
  }

  private func bounce(_ s: Session, request: IMKRequest, socket: IMKSocket, reply: @escaping Reply) {
    guard focusFailure(s) == nil, request.valid, socket.connected else {
      finishAcquire(s, controller: nil, request: request, socket: socket, reply: reply)
      return
    }
    s.clearBinding()
    s.bounced = true
    s.tookFastPath = false
    s.bounceCount += 1
    isBouncing = true
    extendTransitionGrace(0.20)
    let bounceStartedUptime = ProcessInfo.processInfo.systemUptime

    guard let target = selectNonMomongaInputSource(preferred: s.previousSource) else {
      // Momonga-only user (no other enabled input source): if Momonga already has a matching
      // live controller, re-enter finishAcquire directly so empty-bundle or unverified-before-insert
      // fields run their final attempt instead of timing out on a no-op TIS select.
      if currentInputSourceID()?.hasPrefix(Self.momongaPrefix) == true,
         focusFailure(s) == nil,
         let live = activeController,
         live.hasActiveClient,
         clientBundleMatchesRequest(
           live.activeClientBundleID,
           expected: s.expectedClientBundle,
           expectedPID: s.request.pid,
           freshActivation: true
         ) {
        s.bounced = true
        s.tookFastPath = false
        finishAcquire(s, controller: live, request: request, socket: socket, reply: reply)
        return
      }
      // Otherwise still try selecting Momonga and fall back to lastDeactivatedController if TSM
      // does not fire activateServer.
      selectAndWait(0.70, session: s, request: request, bounceStartedUptime: bounceStartedUptime) { [weak self] controller, _ in
        guard let self, self.session === s else { return }
        if let controller {
          self.finishAcquire(s, controller: controller, request: request, socket: socket, reply: reply)
        } else if let rebound = self.tryRebindLastDeactivatedController(for: s) {
          self.finishAcquire(s, controller: rebound, request: request, socket: socket, reply: reply)
        } else {
          self.finishAcquire(s, controller: nil, request: request, socket: socket, reply: reply)
        }
      }
      return
    }

    s.bounceSourceID = target
    scheduleBouncePoll(
      s,
      target: target,
      bounceStartedUptime: bounceStartedUptime,
      request: request,
      socket: socket,
      reply: reply
    )
  }

  private func scheduleBouncePoll(
    _ s: Session,
    target: String,
    bounceStartedUptime: TimeInterval,
    request: IMKRequest,
    socket: IMKSocket,
    reply: @escaping Reply
  ) {
    #if IMK_BRIDGE_TESTS
    let minWait: TimeInterval = 0.02
    let maxWait: TimeInterval = 0.06
    #else
    let minWait: TimeInterval = 0.06
    let maxWait: TimeInterval = 0.22
    #endif
    let pollInterval: TimeInterval = 0.02

    let work = DispatchWorkItem { [weak self] in
      guard let self, self.session === s else { return }
      guard self.focusFailure(s) == nil, request.valid, socket.connected else {
        self.isBouncing = false
        self.finishAcquire(s, controller: nil, request: request, socket: socket, reply: reply)
        return
      }
      let elapsed = ProcessInfo.processInfo.systemUptime - bounceStartedUptime
      if (elapsed >= minWait && self.currentInputSourceID() == target) || elapsed >= maxWait {
        self.selectAndWait(0.90, session: s, request: request, bounceStartedUptime: bounceStartedUptime) { [weak self] controller, selectionFailed in
          guard let self, self.session === s else { return }
          self.handlePostBounceResult(
            s,
            controller: controller,
            selectionFailed: selectionFailed,
            request: request,
            socket: socket,
            reply: reply
          )
        }
      } else {
        self.scheduleBouncePoll(
          s,
          target: target,
          bounceStartedUptime: bounceStartedUptime,
          request: request,
          socket: socket,
          reply: reply
        )
      }
    }
    activationTimer?.cancel()
    activationTimer = work
    DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval, execute: work)
  }

  private func handlePostBounceResult(
    _ s: Session,
    controller: SquirrelInputController?,
    selectionFailed: Bool,
    request: IMKRequest,
    socket: IMKSocket,
    reply: @escaping Reply
  ) {
    guard session === s else { return }
    if let controller {
      finishAcquire(s, controller: controller, request: request, socket: socket, reply: reply)
    } else if let rebound = tryRebindLastDeactivatedController(for: s) {
      finishAcquire(s, controller: rebound, request: request, socket: socket, reply: reply)
    } else if !selectionFailed,
              s.bounceCount < 2,
              focusFailure(s) == nil,
              request.valid, socket.connected,
              request.deadline - ProcessInfo.processInfo.systemUptime > 1.2 {
      bounce(s, request: request, socket: socket, reply: reply)
    } else {
      finishAcquire(s, controller: nil, request: request, socket: socket, reply: reply)
    }
  }

  private func selectAndWait(
    _ duration: TimeInterval,
    session s: Session,
    request: IMKRequest,
    bounceStartedUptime: TimeInterval?,
    completion: @escaping (SquirrelInputController?, Bool) -> Void
  ) {
    var selectionFailed = false
    settleRejectedClientID = nil
    settleAllowSameAfterUptime = 0
    pendingSettledController = nil
    activationSettleWork?.cancel()
    activationSettleWork = nil
    if request.operation == .commit || (request.operation == .prepare && request.switchNow) {
      #if IMK_BRIDGE_TESTS
      activationSettleDelay = 0.005
      #else
      activationSettleDelay = 0.028
      #endif
    } else {
      activationSettleDelay = 0
    }
    activationCallback = { controller in
      completion(controller, selectionFailed)
    }
    let timer = DispatchWorkItem { [weak self] in
      guard let self else { return }
      if let settled = self.pendingSettledController,
         settled.hasActiveClient,
         settled === self.activeController {
        self.completeActivation(settled)
        return
      }
      // On macOS 26 or when a delayed activateServer arrived during the bounce window,
      // accept that fresh controller instead of falsely timing out with no_client.
      if let bounceStartedUptime,
         self.session === s,
         self.focusFailure(s) == nil,
         let ctrl = self.activeController,
         ctrl.hasActiveClient,
         self.clientBundleMatchesRequest(
           ctrl.activeClientBundleID,
           expected: s.expectedClientBundle,
           expectedPID: s.request.pid,
           freshActivation: true
         ),
         self.lastActivationUptime >= bounceStartedUptime {
        self.completeActivation(ctrl)
        return
      }
      self.completeActivation(nil)
    }
    let hasDelayedBounceActivation: Bool = {
      guard let bounceStartedUptime,
            session === s,
            focusFailure(s) == nil,
            let ctrl = activeController,
            ctrl.hasActiveClient,
            let id = ctrl.dictationClientIdentity,
            !s.rejectedClientIDs.contains(id),
            clientBundleMatchesRequest(
              ctrl.activeClientBundleID,
              expected: s.expectedClientBundle,
              expectedPID: s.request.pid,
              freshActivation: true
            ),
            lastActivationUptime >= bounceStartedUptime else { return false }
      return true
    }()
    let effectiveDuration = hasDelayedBounceActivation ? min(duration, 0.20) : duration
    activationTimer?.cancel()
    activationTimer = timer
    DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDuration, execute: timer)
    extendTransitionGrace(0.20)
    if selectBestMomongaInputSource(preferred: s.previousSource) != noErr {
      selectionFailed = true
      completeActivation(nil)
    }
  }

  private func selectBestMomongaInputSource(preferred: String) -> OSStatus {
    // Acquisition may fall back to another enabled language. Restoration is exact.
    var modes = Self.momongaIDs
    if let preferredIndex = modes.firstIndex(of: preferred) { modes.swapAt(0, preferredIndex) }
    let result = selectEnabledSource(modes)
    #if IMK_BRIDGE_TESTS
    if result == noErr { IMKTestEnvironment.activate?() }
    #endif
    return result
  }

  private func selectInputSource(id: String) -> OSStatus {
    selectEnabledSource([id])
  }

  #if IMK_BRIDGE_TESTS
  func testAgeLastDeactivatedController(by seconds: TimeInterval) {
    if lastDeactivatedUptime > 0 {
      lastDeactivatedUptime = max(0.001, lastDeactivatedUptime - seconds)
    }
  }
  func testInjectRequest(_ request: IMKRequest, socket: IMKSocket, reply: @escaping (IMKReply) -> Void) {
    handle(request, socket: socket, reply: reply)
  }
  private func currentInputSourceID() -> String? { IMKTestEnvironment.currentSource }
  private func selectEnabledSource(_ ids: [String]) -> OSStatus {
    guard let id = ids.first(where: {
      !$0.hasPrefix(Self.momongaPrefix) || IMKTestEnvironment.enabledMomongaSources.contains($0)
    }) else { return OSStatus(paramErr) }
    IMKTestEnvironment.currentSource = id
    IMKTestEnvironment.onSelectSource?(id)
    return noErr
  }
  private func selectNonMomongaInputSource(preferred: String) -> String? {
    if IMKTestEnvironment.momongaOnly { return nil }
    let target = (!preferred.isEmpty && !preferred.hasPrefix(Self.momongaPrefix)) ? preferred : Self.abcID
    IMKTestEnvironment.currentSource = target
    IMKTestEnvironment.onSelectSource?(target)
    return target
  }
  #else
  private func selectNonMomongaInputSource(preferred: String) -> String? {
    if !preferred.isEmpty, !preferred.hasPrefix(Self.momongaPrefix), selectInputSource(id: preferred) == noErr {
      return preferred
    }
    if selectInputSource(id: Self.abcID) == noErr {
      return Self.abcID
    }
    let filters: [CFDictionary] = [
      [
        kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
        kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String,
        kTISPropertyInputSourceIsASCIICapable as String: true,
        kTISPropertyInputSourceIsSelectCapable as String: true,
      ] as CFDictionary,
      [
        kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
        kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String,
        kTISPropertyInputSourceIsSelectCapable as String: true,
      ] as CFDictionary,
      [
        kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
        kTISPropertyInputSourceIsSelectCapable as String: true,
      ] as CFDictionary,
    ]
    for filter in filters {
      guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else {
        continue
      }
      for src in list {
        guard let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { continue }
        let id = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
        if !id.hasPrefix(Self.momongaPrefix), TISSelectInputSource(src) == noErr {
          return id
        }
      }
    }
    return nil
  }

  private func selectEnabledSource(_ ids: [String]) -> OSStatus {
    var filter: [String: Any] = [kTISPropertyInputSourceIsSelectCapable as String: true]
    if ids.count == 1 { filter[kTISPropertyInputSourceID as String] = ids[0] }
    guard let list = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] else {
      return OSStatus(paramErr)
    }
    // Query only enabled sources. Selecting a keyboard never enables one.
    var sources: [String: TISInputSource] = [:]
    for src in list {
      guard let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { continue }
      let id = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
      if ids.contains(id) { sources[id] = src }
    }
    for id in ids {
      if let src = sources[id], TISSelectInputSource(src) == noErr { return noErr }
    }
    return OSStatus(paramErr)
  }

  // MARK: - Helpers

  private func currentInputSourceID() -> String? {
    guard let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let raw = TISGetInputSourceProperty(cur, kTISPropertyInputSourceID) else { return nil }
    return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
  }

  #endif
}
