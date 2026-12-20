import AppKit
import Carbon
import InputMethodKit

final class SquirrelDictationBridge {
  private static let momongaPrefix = "app.momonga.inputmethod.Momonga."
  private static let squirrelHansID = momongaPrefix + "Hans"
  private static let momongaIDs = [squirrelHansID, momongaPrefix + "Hant"]
  private static let listenerRetryDelays: [TimeInterval] = [0.1, 0.25, 0.5, 1.0, 2.0]
  private typealias Reply = (IMKReply) -> Void

  /// The main queue owns the previous input source and bound client identity.
  private final class Session {
    let request: IMKRequest
    let previousSource: String
    var expectedClientBundle: String { initialPanelBundle ?? request.bundle }
    let initialSource: String
    var ownedSource: String?
    // A transient activation during a source switch never owned our text.
    // Once bound, losing the editor cannot authorize a fresh automatic retry.
    enum EditorHistory { case none, transient, established }
    var history = EditorHistory.none
    var initialPanelBundle: String?
    func isTargetEditor(_ bundle: String) -> Bool {
      bundle == expectedClientBundle || bundle == "com.apple.WebKit.WebContent"
    }
    var hostPolicy: DictationHostPolicy {
      DictationHostPolicy(target: expectedClientBundle, client: controller?.cachedClientBundleID)
    }
    weak var controller: SquirrelInputController?
    var clientID: ObjectIdentifier?
    var boundFromFreshActivation = false
    var checkedEditability = false
    var preInsertRebinds = 0
    #if MOMONGA_PALETTE_PILOT
    var palette: PaletteRelay?
    #endif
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

    init(_ request: IMKRequest, previousSource: String, initialSource: String) {
      self.initialSource = initialSource
      self.request = request
      self.previousSource = previousSource
    }

    func bind(_ controller: SquirrelInputController, freshActivation: Bool = false) {
      history = .established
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
  #if MOMONGA_PALETTE_PILOT
  private var paletteSessions: [UUID: (expires: TimeInterval, receipt: PaletteRelay.Receipt)] = [:]
  #endif
  private var latestPrepare: TimeInterval = 0
  private var session: Session?
  // A lost editor must remain distinguishable from a cold helper restart:
  // the companion may automatically retry an unknown session.
  private var lastLostSession: UUID?
  private(set) weak var activeController: SquirrelInputController? {
    didSet { activatedClientID = activeController?.dictationClientIdentity }
  }
  private var activatedClientID: ObjectIdentifier?
  private var transitionGraceUntil: TimeInterval = 0
  private var lastActivationUptime: TimeInterval = 0
  private var activationCallback: ((SquirrelInputController?) -> Void)?
  private var activationTimer: DispatchWorkItem?
  private var activationSettleWork: DispatchWorkItem?
  private weak var pendingSettledController: SquirrelInputController?
  private var activationSettleDelay: TimeInterval = 0
  private var settleRejectedClientID: ObjectIdentifier?
  private var settleAllowSameAfterUptime: TimeInterval = 0
  private var pendingRestore: Session?
  private var returningSource: (borrowed: String, target: String, issued: TimeInterval)?

  var isTransitioningInputSource: Bool {
    activationCallback != nil || ProcessInfo.processInfo.systemUptime < transitionGraceUntil
  }

  var hasActiveSession: Bool {
    session != nil
  }

  var maintenanceBlocked: () -> Bool = { false }

  var hasPendingInput: Bool {
    hasActiveSession || pendingRestore != nil || isTransitioningInputSource
      || activeController?.hasActiveComposition == true
  }

  // TIS may still report the borrowed mode just after selection. Once we
  // observe a different source or a fresh activation, user choice wins.
  private func returnTarget(from source: String) -> String? {
    guard let pending = returningSource else { return nil }
    guard source == pending.borrowed, lastActivationUptime <= pending.issued,
          ProcessInfo.processInfo.systemUptime - pending.issued < 0.25 else {
      returningSource = nil
      return nil
    }
    return pending.target
  }

  private func extendTransitionGrace(_ seconds: TimeInterval = 0.20) {
    let target = ProcessInfo.processInfo.systemUptime + seconds
    if target > transitionGraceUntil {
      transitionGraceUntil = target
    }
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

  private func matchesClient(_ bundle: String, for s: Session, freshActivation: Bool) -> Bool {
    if let panel = s.initialPanelBundle {
      return bundle == panel && s.controller === activeController && s.clientID != nil
        && s.clientID == activeController?.dictationClientIdentity
    }
    if Self.isPanel(bundle) { return false }
    if s.hostPolicy == .webKit { return s.isTargetEditor(bundle) }
    return clientBundleMatchesRequest(bundle, expected: s.expectedClientBundle,
                                      expectedPID: s.request.pid, freshActivation: freshActivation)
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

    if clientBundle == "com.apple.WebKit.WebContent" || clientBundle.hasPrefix("com.apple.WebKit.") {
      return true
    }

    if (expected == "com.apple.systempreferences" || expected == "com.apple.SystemSettings")
      && (clientBundle.hasSuffix(".extension") || clientBundle.hasPrefix("com.apple.SystemSettings")) {
      return true
    }

    return false
  }

  private static func isPanel(_ bundle: String) -> Bool {
    bundle == "com.apple.appkit.xpc.openAndSavePanelService" || bundle == "com.apple.ViewBridgeAuxiliary"
      || bundle == "com.apple.Spotlight"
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
    menuToggle = nil
    if let s = session { end(s) }
    restorePendingSource()
    returningSource = nil
    transitionGraceUntil = 0
    clearActivationWait()
    if let observer = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    activationObserver = nil
    listener?.cancel()
    listener = nil
  }

  func syncActiveController(_ controller: SquirrelInputController, modifierEvent: Bool = false) -> Bool {
    guard controller.hasActiveClient else { return false }
    if diagnostics != nil && activeController !== controller {
      recordTrace(.clientChange, bundle: controller.cachedClientBundleID)
    }
    activeController = controller
    lastActivationUptime = ProcessInfo.processInfo.systemUptime
    #if MOMONGA_PALETTE_PILOT
    if session?.palette != nil { return activeController === controller }
    #endif
    if let s = session, !s.inserting, focusFailure(s) == nil,
       let id = controller.dictationClientIdentity,
       matchesClient(controller.activeClientBundleID, for: s, freshActivation: true),
       session === s, activeController === controller, controller.dictationClientIdentity == id {
      if s.controller !== controller || s.clientID != id {
        s.handOff(to: controller)
      }
      // A replacement editor can receive the shortcut's modifier release
      // without another activateServer. Use the same wait as an activation.
      if modifierEvent, s.controller === controller, s.clientID == id, controller.dictationClientIdentity == id {
        scheduleSettledActivation(controller, for: s)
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

    #if MOMONGA_PALETTE_PILOT
    if session?.palette != nil { return }
    #endif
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
             matchesClient(controller.activeClientBundleID, for: s, freshActivation: true) {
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
             matchesClient(controller.activeClientBundleID, for: s, freshActivation: true) {
            s.bind(controller, freshActivation: true)
          }
        }
      }

      guard session === s else { return }
      if activationCallback != nil {
        if focusFailure(s) != nil {
          completeActivation(nil)
        } else if matchesClient(controller.activeClientBundleID, for: s, freshActivation: true) {
          scheduleSettledActivation(controller, for: s)
        }
      }
    }
  }

  func controllerDidDeactivate(_ controller: SquirrelInputController) {
    if controller.hasActiveClient && (activeController === controller || session?.controller === controller) {
      recordTrace(.imeLeave, bundle: controller.cachedClientBundleID)
    }
    if pendingSettledController === controller {
      pendingSettledController = nil
      activationSettleWork?.cancel()
      activationSettleWork = nil
    }
    if activeController === controller, let s = session, s.history != .established {
      let interim = s.ownedSource != nil && activationCallback != nil &&
        lastActivationUptime >= s.request.issued && s.isTargetEditor(controller.cachedClientBundleID ?? "")
      s.history = interim ? .transient : .established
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

  func controllerDidInterruptDictation(_ controller: SquirrelInputController, detail: String = "focus_lost_key_interrupt") {
    guard let s = session else { return }
    if s.controller === controller || (s.controller == nil && activeController === controller) {
      s.focusLost = true
      s.focusLostDetail = detail
      s.losePreview()
    }
  }

  func controllerDidClearPreview(_ controller: SquirrelInputController) {
    guard let s = session, s.controller === controller, s.clientID == controller.dictationClientIdentity else { return }
    s.losePreview()
  }

  private func scheduleSettledActivation(_ controller: SquirrelInputController, for s: Session) {
    guard activationCallback != nil, session === s, activeController === controller, controller.hasActiveClient else { return }
    if let rejected = settleRejectedClientID, controller.dictationClientIdentity == rejected,
       ProcessInfo.processInfo.systemUptime < settleAllowSameAfterUptime { return }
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
    guard let callback = activationCallback else { return }
    clearActivationWait()
    DispatchQueue.main.async { callback(controller) }
  }

  private func clearActivationWait() {
    activationCallback = nil
    activationTimer?.cancel()
    activationTimer = nil
    activationSettleWork?.cancel()
    activationSettleWork = nil
    pendingSettledController = nil
    activationSettleDelay = 0
    settleRejectedClientID = nil
    settleAllowSameAfterUptime = 0
  }

  private func end(_ s: Session, deferRestore: Bool = false) {
    guard session === s else { return }
    if s.focusLost { lastLostSession = s.request.session }
    session = nil
    #if MOMONGA_PALETTE_PILOT
    s.palette?.cancel(s.request.session)
    #endif
    // A reply or setMarkedText can synchronously prepare another session.
    // Publish the return source before either callback can take ownership.
    if s.ownedSource != nil, !s.previousSource.isEmpty { pendingRestore = s }
    s.visiblePreviewID = nil
    s.expiry?.cancel()
    s.expiry = nil
    clearActivationWait()
    s.deferredCommit = nil
    if let pending = s.pendingReply {
      s.pendingReply = nil
      if isSecureInput() {
        pending(.failure("secure_input", detail: "secure_input_os"))
      } else if s.inserting {
        pending(.failure("insert_unconfirmed", detail: "session_ended_after_write"))
      } else {
        pending(.failure("focus_changed", detail: s.focusLostDetail ?? "session_ended"))
      }
    }
    if let ctrl = s.controller, ctrl.dictationClientIdentity == s.clientID {
      ctrl.clearDictationMarkedText()
    }
    if !deferRestore, pendingRestore === s { restorePendingSource() }
  }

  private func restorePendingSource() {
    guard session == nil, let pending = pendingRestore else { return }
    pendingRestore = nil
    guard let owned = pending.ownedSource else { return }
    performRestore(to: pending.previousSource, from: owned)
  }

  // Only return a source borrowed by this session. ABC or the other Chinese
  // mode may now be the user's deliberate selection.
  private func performRestore(to previous: String, from owned: String) {
    guard previous != owned, !previous.isEmpty, currentInputSourceID() == owned else { return }
    returningSource = nil
    let issued = ProcessInfo.processInfo.systemUptime
    if selectInputSource(id: previous) == noErr {
      extendTransitionGrace()
      if !previous.hasPrefix(Self.momongaPrefix) {
        returningSource = (owned, previous, issued)
      }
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
      let allowFresh = freshActivation || s.boundFromFreshActivation
      guard matchesClient(clientBundle, for: s, freshActivation: allowFresh) else {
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

  #if MOMONGA_PALETTE_PILOT
  // A stale commit can arrive after an earlier focus failure retired the
  // session. Preserve uncertainty across that boundary without retaining text.
  private func paletteReply(_ request: IMKRequest, _ reply: @escaping Reply) -> Reply {
    guard request.operation == .commit, let record = paletteSessions[request.session] else { return reply }
    return { [weak self] result in
      if !result.ok && (result.reason == "secure_input" || self?.isSecureInput() == true) {
        reply(.failure("secure_input"))
      } else if !result.ok && result.reason != "insert_unconfirmed" && record.receipt.needsConfirmation {
        reply(.failure("insert_unconfirmed", detail: "palette_draft_interrupted"))
      } else {
        reply(result)
      }
    }
  }

  // Select the writer once. A connection loss after a possible write
  // cannot be recovered by switching keyboards and trying again.
  private func relay(_ req: IMKRequest, for s: Session, socket: IMKSocket, reply: @escaping Reply) {
    if req.operation == .restore && s.inserting {
      // The matching session still owns the in-flight hop. Shut it down
      // before acknowledging cancellation, even while the palette is busy.
      end(s)
      reply(IMKReply())
      return
    }
    guard let palette = s.palette, session === s, !s.committing,
          s.prepared || req.operation == .prepare || req.operation == .restore else {
      reply(.failure("focus_changed", detail: "palette_session"))
      return
    }
    guard focusFailure(s) == nil, currentInputSourceID() == s.initialSource else {
      let reason = isSecureInput() ? "secure_input" : "focus_changed"
      end(s)
      reply(.failure(reason, detail: "palette_target_changed"))
      return
    }
    var forwarded = req
    forwarded.paletteSource = s.initialSource
    if req.operation == .commit || req.operation == .restore {
      s.committing = true
      s.inserting = req.operation == .commit
    }
    palette.forward(forwarded, caller: socket) { [weak self] response in
      guard let self else { return }
      let commit = req.operation == .commit
      guard self.session === s, self.focusFailure(s) == nil, self.currentInputSourceID() == s.initialSource,
            req.valid, socket.connected else {
        // The companion cancels outstanding preview reads when it submits
        // the final. That cancellation must not terminate the new commit.
        if req.operation != .preview && req.operation != .refreshPreview { self.end(s) }
        let reason = self.isSecureInput() ? "secure_input" : (commit ? "insert_unconfirmed" : "focus_changed")
        reply(.failure(reason, detail: "palette_target_changed"))
        return
      }
      if req.operation == .prepare {
        guard response.ok, response.previousInputSource == s.initialSource else {
          self.end(s)
          reply(response.ok ? .failure("focus_changed", detail: "palette_source") : response)
          return
        }
        s.prepared = true
      } else if commit || req.operation == .restore {
        if response.ok || response.reason == "insert_unconfirmed" {
          s.palette = nil
          palette.close()
        }
        self.end(s)
        if commit && response.ok && response.reason != "inserted" {
          reply(.failure("insert_unconfirmed", detail: "palette_receipt"))
          return
        }
      }
      reply(response)
    }
  }
  #endif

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
      #if MOMONGA_PALETTE_PILOT
      paletteSessions = paletteSessions.filter { $0.value.expires > ProcessInfo.processInfo.systemUptime }
      guard paletteSessions[req.session] == nil else {
        reply(.failure("focus_changed", detail: "palette_session_used"))
        return
      }
      #endif
      guard req.issued > latestPrepare else {
        reply(.failure("focus_changed", detail: "prepare_stale"))
        return
      }
      latestPrepare = req.issued

      if let old = session {
        end(old, deferRestore: true)
        guard listener != nil else { return }
        guard req.issued == latestPrepare else {
          if req.valid && socket.connected {
            reply(.failure("focus_changed", detail: "session_replaced"))
          }
          return
        }
        guard req.valid, socket.connected else {
          restorePendingSource()
          return
        }
      }

      let currentSource = currentInputSourceID() ?? ""
      let recentRestore = returnTarget(from: currentSource)
      let inherited = pendingRestore?.ownedSource == currentSource ? pendingRestore : nil
      pendingRestore = nil
      var inheritedSource = inherited?.previousSource ?? recentRestore
      if inheritedSource == nil,
         let fallback = req.fallbackPreviousSource,
         !fallback.isEmpty,
         fallback != currentSource,
         currentSource.hasPrefix(Self.momongaPrefix) {
        inheritedSource = fallback
      }

      let s = Session(req, previousSource: inheritedSource ?? currentSource, initialSource: currentSource)
      if inheritedSource != nil { s.ownedSource = currentSource }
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
      #if MOMONGA_PALETTE_PILOT
      if req.useDictationPanel == true, s.ownedSource == nil, !currentSource.hasPrefix(Self.momongaPrefix),
         let palette = PaletteRelay.open(for: currentSource) {
        guard session === s, palette.ready else {
          palette.close()
          end(s)
          reply(.failure("focus_changed", detail: "palette_inactive"))
          return
        }
        paletteSessions[req.session] = (req.issued + Self.sessionLifetime + 5, palette.receipt)
        s.palette = palette
        relay(req, for: s, socket: socket, reply: reply)
        return
      }
      #endif
      // Sheets and Spotlight can leave the original app frontmost. Bind only
      // the exact panel that was active before the microphone started.
      if currentSource.hasPrefix(Self.momongaPrefix), s.ownedSource == nil,
         let ctrl = activeController, ctrl.hasActiveClient,
         let bundle = ctrl.cachedClientBundleID, Self.isPanel(bundle) {
        guard let start = req.recordingStarted, start <= req.issued, lastActivationUptime <= start,
              let activatedClientID, ctrl.dictationClientIdentity == activatedClientID else {
          end(s)
          reply(.failure("focus_changed", detail: "panel_changed"))
          return
        }
        s.initialPanelBundle = bundle
        s.bind(ctrl)
      }
      if !req.switchNow {
        if s.previousSource.hasPrefix(Self.momongaPrefix),
           recentRestore == nil,
           let ctrl = activeController, ctrl.hasActiveClient,
           matchesClient(ctrl.activeClientBundleID, for: s, freshActivation: false) {
          if let failure = focusFailureWithDetail(s, ctrl, freshActivation: false) {
            end(s)
            reply(.failure(failure.reason, detail: failure.detail))
            return
          }
          // Clear any active Rime preedit, but keep client binding deferred until commit so
          // transient IMK client re-activations in Safari WebKit or Electron do not drop focus.
          s.history = .established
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

    #if MOMONGA_PALETTE_PILOT
    let reply = paletteReply(req, reply)
    #endif
    guard let s = session else {
      #if MOMONGA_PALETTE_PILOT
      if paletteSessions[req.session] != nil {
        reply(.failure("focus_changed", detail: "palette_session_used"))
        return
      }
      #endif
      reply(.failure("focus_changed", detail: lastLostSession == req.session ? "target_retired" : "session_unknown"))
      return
    }
    guard s.request.session == req.session else {
      reply(.failure("focus_changed", detail: "session_mismatch"))
      return
    }
    #if MOMONGA_PALETTE_PILOT
    if s.palette != nil {
      relay(req, for: s, socket: socket, reply: reply)
      return
    }
    #endif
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
         matchesClient(ctrl.activeClientBundleID, for: s, freshActivation: false),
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
      let updated = controller.updateDictationMarkedText(req.text, policy: s.hostPolicy, canConfirmWebDraft: {
        // A cancelled preview can still own the mark that the final must replace.
        self.currentInputSourceID() == (s.ownedSource ?? s.initialSource)
          && self.focusFailure(s, controller) == nil && s.controller === controller
          && s.clientID == controller.dictationClientIdentity
      }) {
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

  // A manual switch may bypass deactivateServer. Observe changes without
  // polling TIS for every partial, and check once at the write boundary.
  func inputSourceDidChange() {
    guard session != nil || pendingRestore != nil || returningSource != nil,
          let source = currentInputSourceID() else { return }
    if pendingRestore?.ownedSource != source { pendingRestore = nil }
    if returningSource?.borrowed != source { returningSource = nil }
    guard let s = session, source != (s.ownedSource ?? s.initialSource) else { return }
    s.ownedSource = nil
    guard !s.focusLost else { return }
    s.focusLost = true
    s.focusLostDetail = "input_source_changed"
    if !s.inserting { s.handOff(to: nil) }
  }

  private func acquire(_ s: Session, request: IMKRequest, socket: IMKSocket, reply: @escaping Reply) {
    s.pendingReply = reply
    guard canContinue(s, request, socket, reply) else { return }
    guard let source = currentInputSourceID(), !source.isEmpty,
          source == (s.ownedSource ?? s.initialSource) else {
      failAcquire(s, reason: "focus_changed", detail: "input_source_changed", reply: reply)
      return
    }

    if source.hasPrefix(Self.momongaPrefix) {
      if returnTarget(from: source) == nil, let live = matchingClient(s) {
        finishAcquire(s, controller: live, request: request, socket: socket, reply: reply)
      } else {
        waitForClient(s, request, socket, reply, reason: .missing)
      }
      return
    }

    // Selecting a source is necessary only when starting from another IME.
    // Register the wait first: TIS can deliver activateServer synchronously.
    s.clearBinding()
    waitForClient(s, request, socket, reply, reason: .selecting)
    guard session === s, activationCallback != nil else { return }
    extendTransitionGrace()
    if selectBestMomongaInputSource(preferred: s.previousSource, borrowingFor: s) != noErr,
       session === s {
      s.ownedSource = nil
      completeActivation(nil)
    }
  }

  private func matchingClient(_ s: Session) -> SquirrelInputController? {
    guard let live = activeController, live.hasActiveClient,
          matchesClient(live.activeClientBundleID, for: s, freshActivation: lastActivationUptime >= s.request.issued),
          live === activeController, session === s else { return nil }
    return live
  }

  /// The transport may go away while an IMK call runs the event loop. A stale
  /// callback must never end the replacement session or answer a second time.
  private func canContinue(_ s: Session, _ request: IMKRequest, _ socket: IMKSocket, _ reply: @escaping Reply) -> Bool {
    guard session === s, s.pendingReply != nil else { return false }
    guard request.valid, socket.connected else {
      s.pendingReply = nil
      end(s)
      return false
    }
    if let failure = localFocusFailure(s) {
      failAcquire(s, reason: failure.reason, detail: failure.detail, reply: reply)
      return false
    }
    return true
  }

  private enum WaitReason { case selecting, missing, editable }

  private func waitForClient(
    _ s: Session, _ request: IMKRequest, _ socket: IMKSocket, _ reply: @escaping Reply, reason: WaitReason
  ) {
    guard canContinue(s, request, socket, reply) else { return }
    let rejected = reason == .editable ? s.clientID : nil
    let remaining = request.deadline - ProcessInfo.processInfo.systemUptime
    let duration = min(reason == .selecting ? 0.70 : 0.18, remaining - 0.05)
    guard duration > 0 else {
      failAcquire(s, reason: "non_editable", detail: "activation_deadline", reply: reply)
      return
    }
    if reason == .selecting {
      // A source change may briefly activate an outer view before the editor.
      activationSettleDelay = 0.028
    }
    settleRejectedClientID = rejected
    settleAllowSameAfterUptime = ProcessInfo.processInfo.systemUptime + 0.04
    let existing = reason == .selecting ? activeController : nil
    let existingID = existing?.dictationClientIdentity
    let activation = lastActivationUptime
    activationCallback = { [weak self, weak existing] activated in
      guard let self, self.canContinue(s, request, socket, reply) else { return }
      guard let source = self.currentInputSourceID(), source == (s.ownedSource ?? s.initialSource) else {
        self.failAcquire(s, reason: "focus_changed", detail: "input_source_changed", reply: reply)
        return
      }
      var live = activated
      // An app can keep its current editor across a layout switch. Never
      // revive a deactivated proxy or infer focus from a cached range.
      if live == nil, let existing, let existingID, s.ownedSource == source,
         existing === self.activeController, existing.dictationClientIdentity == existingID,
         self.lastActivationUptime == activation, s.history == .none,
         s.isTargetEditor(existing.cachedClientBundleID ?? ""),
         existing.hasLiveDictationCaret(allowed: {
           self.lastActivationUptime == activation && s.history == .none && self.focusFailure(s, existing) == nil
             && request.valid && socket.connected && self.currentInputSourceID() == source
         }) {
        live = existing
      }
      // Activation may arrive after the timer or reenter either caret query.
      // Only the fresh binding can supersede a discarded query result.
      if live == nil, let bound = s.controller, s.boundFromFreshActivation,
         self.focusFailure(s, bound) == nil, self.currentInputSourceID() == source {
        live = bound
      }
      if live == nil && reason == .editable { live = self.activeController }
      guard self.canContinue(s, request, socket, reply) else { return }
      guard let live else {
        // Preparation owns the source, not an editor. Until an editor arrives
        // the HUD owns the preview. Only a confirmed commit reports delivery.
        if reason == .selecting, request.operation == .prepare, s.history != .established,
           s.ownedSource == source, s.controller == nil, self.activeController == nil {
          s.prepared = true
          self.sendPendingReply(s, IMKReply(previousInputSource: s.previousSource), reply: reply)
          return
        }
        let lost = s.history == .established || Self.isPanel(self.activeController?.cachedClientBundleID ?? "")
        let failure = reason == .editable ? "non_editable" : lost ? "focus_changed" : "no_client"
        self.failAcquire(s, reason: failure, detail: "activation_timeout", reply: reply)
        return
      }
      self.finishAcquire(s, controller: live, request: request, socket: socket, reply: reply)
    }
    let timer = DispatchWorkItem { [weak self] in
      guard let self, self.session === s else { return }
      self.completeActivation(self.pendingSettledController)
    }
    activationTimer = timer
    DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: timer)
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
    s.pendingReply = nil
    end(s, deferRestore: true)
    reply(IMKReply(ok: ok, reason: reason, reasonDetail: ok ? nil : reasonDetail, activationMs: activationMs))
    guard pendingRestore === s else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self, weak s] in
      guard let self, let s, self.pendingRestore === s else { return }
      self.restorePendingSource()
    }
  }

  /// Only a request that has not written anything can follow a replacement
  /// client. Bound the number of nested activations from a misbehaving host.
  private func recoverLostController(
    _ s: Session, _ request: IMKRequest, _ socket: IMKSocket, _ reply: @escaping Reply
  ) {
    guard canContinue(s, request, socket, reply) else { return }
    guard s.preInsertRebinds < 2 else {
      failAcquire(s, reason: "focus_changed", detail: "unstable_client", reply: reply)
      return
    }
    s.preInsertRebinds += 1
    // A nested callback may have already reactivated the very same proxy.
    // Recheck its live range instead of waiting for another notification.
    if let live = matchingClient(s) {
      if live !== s.controller || live.dictationClientIdentity != s.clientID {
        s.handOff(to: live)
      }
      finishAcquire(s, controller: live, request: request, socket: socket, reply: reply)
    } else {
      waitForClient(s, request, socket, reply, reason: .missing)
    }
  }

  private func finishAcquire(
    _ s: Session,
    controller candidate: SquirrelInputController,
    request: IMKRequest,
    socket: IMKSocket,
    reply: @escaping Reply
  ) {
    guard canContinue(s, request, socket, reply) else { return }
    // A second activation may win between the callback and this main-queue turn.
    let controller = activeController ?? candidate
    let fresh = s.boundFromFreshActivation || lastActivationUptime >= s.request.issued
    guard focusFailure(s, controller, freshActivation: fresh) == nil else {
      recoverLostController(s, request, socket, reply)
      return
    }
    if s.clientID == nil { s.bind(controller, freshActivation: fresh) }
    if !s.controllerPrepared {
      let identity = s.clientID
      controller.prepareForDictation()
      guard canContinue(s, request, socket, reply) else { return }
      guard s.controller === controller, s.clientID == identity,
            focusFailure(s, controller) == nil else {
        recoverLostController(s, request, socket, reply)
        return
      }
      s.controllerPrepared = true
    }
    let activationMs = Int((ProcessInfo.processInfo.systemUptime - request.issued) * 1000)
    if request.operation == .prepare {
      s.prepared = true
      sendPendingReply(s, IMKReply(previousInputSource: s.previousSource, activationMs: activationMs), reply: reply)
      return
    }

    let policy = s.hostPolicy
    let result = controller.insertDictationText(request.text, policy: policy, beginWrite: { phase in
      guard self.currentInputSourceID() == (s.ownedSource ?? s.initialSource) else {
        s.focusLost = true
        s.focusLostDetail = "input_source_changed"
        s.ownedSource = nil
        return false
      }
      if phase == .insert { s.inserting = true }
      return true
    }) {
      self.focusFailure(s, controller) == nil && request.valid && socket.connected
    }
    guard session === s else { return }
    switch result {
    case .interrupted:
      recoverLostController(s, request, socket, reply)
    case .notEditable:
      guard canContinue(s, request, socket, reply) else { return }
      if s.checkedEditability {
        failAcquire(s, reason: "non_editable", detail: "no_editable_range", reply: reply)
      } else {
        s.checkedEditability = true
        waitForClient(s, request, socket, reply, reason: .editable)
      }
    case .sent(let anchor):
      // No transition from here can invoke insertText again.
      let acknowledge: () -> Void = { [weak self] in
        self?.acknowledge(s, request, socket, reply, controller, anchor, activationMs: activationMs,
                          allowNextTurn: policy == .standard)
      }
      if policy.acknowledgementDelay > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + policy.acknowledgementDelay, execute: acknowledge)
      } else {
        acknowledge()
      }
    }
  }

  private func acknowledge(
    _ s: Session, _ request: IMKRequest, _ socket: IMKSocket, _ reply: @escaping Reply,
    _ controller: SquirrelInputController, _ anchor: DictationWrite.Anchor, activationMs: Int, allowNextTurn: Bool
  ) {
    guard session === s else { return }
    let policy = s.hostPolicy
    let source = s.ownedSource ?? s.initialSource
    let confirmed = anchor.confirmed(by: controller, text: request.text, policy: policy) {
      // A manual source switch can precede its notification, even during
      // the synchronous calls to the editor. Never query a retired client.
      request.valid && socket.connected && self.focusFailure(s, controller) == nil
        && (policy != .webKit || self.currentInputSourceID() == source)
    }
    guard session === s else { return }
    if allowNextTurn && !confirmed && request.valid && socket.connected && focusFailure(s, controller) == nil {
      // Some clients publish the new selection after returning from insertText.
      // Re-read only the evidence, once, without blocking or repeating the write.
      DispatchQueue.main.async { [weak self] in
        self?.acknowledge(s, request, socket, reply, controller, anchor, activationMs: activationMs,
                          allowNextTurn: false)
      }
      return
    }
    s.inserting = false
    guard request.valid, socket.connected else {
      s.pendingReply = nil
      end(s)
      return
    }
    let secure = isSecureInput()
    completeCommitReply(s, ok: confirmed && !secure,
      reason: secure ? "secure_input" : confirmed ? "inserted" : "insert_unconfirmed",
      reasonDetail: secure ? "secure_input_os" : "no_commit_evidence",
      activationMs: activationMs, reply: reply)
  }

  private func selectBestMomongaInputSource(preferred: String, borrowingFor s: Session? = nil) -> OSStatus {
    // Acquisition may fall back to another enabled language. Restoration is exact.
    var modes = Self.momongaIDs
    if let preferredIndex = modes.firstIndex(of: preferred) { modes.swapAt(0, preferredIndex) }
    let result = selectEnabledSource(modes, borrowingFor: s)
    #if IMK_BRIDGE_TESTS
    if result == noErr { IMKTestEnvironment.activate?() }
    #endif
    return result
  }

  private func selectInputSource(id: String) -> OSStatus {
    selectEnabledSource([id])
  }

  #if IMK_BRIDGE_TESTS
  func testInjectRequest(_ request: IMKRequest, socket: IMKSocket, reply: @escaping (IMKReply) -> Void) {
    handle(request, socket: socket, reply: reply)
  }
  private func currentInputSourceID() -> String? { IMKTestEnvironment.currentSource }
  private func selectEnabledSource(_ ids: [String], borrowingFor s: Session? = nil) -> OSStatus {
    guard let id = ids.first(where: {
      !$0.hasPrefix(Self.momongaPrefix) || IMKTestEnvironment.enabledMomongaSources.contains($0)
    }) else { return OSStatus(paramErr) }
    s?.ownedSource = id
    IMKTestEnvironment.currentSource = id
    IMKTestEnvironment.onSelectSource?(id)
    return noErr
  }
  #else
  private func selectEnabledSource(_ ids: [String], borrowingFor s: Session? = nil) -> OSStatus {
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
      guard let src = sources[id] else { continue }
      s?.ownedSource = id
      if TISSelectInputSource(src) == noErr { return noErr }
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
