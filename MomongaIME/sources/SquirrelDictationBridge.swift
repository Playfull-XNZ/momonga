import AppKit
import Carbon
import InputMethodKit

final class SquirrelDictationBridge {
  private static let momongaPrefix = "app.momonga.inputmethod.Momonga."
  private static let squirrelHansID = momongaPrefix + "Hans"
  private static let momongaIDs = [squirrelHansID, momongaPrefix + "Hant"]
  private static let listenerRetryDelays: [TimeInterval] = [0.1, 0.25, 0.5, 1.0, 2.0]
  private typealias Reply = (IMKReply) -> Void

  /// Reaching the field after selecting 小飞鼠 from another input source. macOS either activates
  /// us within milliseconds or not at all for that selection (measured on macOS 27: median 3.6 ms,
  /// 95% within 6.7 ms, the longest 159 ms, the first after an app restart; nothing came later), so
  /// several short tries replace one long wait: without an activation the person's source is
  /// selected again and, after a short gap, 小飞鼠. Four tries take at most 4 × 250 + 3 × 40 ms,
  /// less than the two 700 ms waits they replace.
  enum SelectionTries {
    static let wait: TimeInterval = 0.25
    static let gap: TimeInterval = 0.04
    static let shipped = 4
    #if IMK_BRIDGE_TESTS
    // Most tests force the single timer; tries tests set `shipped`.
    static var count = 1
    #else
    static let count = shipped
    #endif
  }

  /// The main queue owns the previous input source and bound client identity.
  private final class Session {
    let request: IMKRequest
    let previousSource: String
    var switchBack: Bool { request.switchBack ?? true }
    var expectedClientBundle: String { initialPanelBundle ?? request.bundle }
    let initialSource: String
    var ownedSource: String?
    // A transient activation during a source switch never owned our text.
    // Once bound, losing the editor cannot authorize a fresh automatic retry.
    enum EditorHistory { case none, transient, established }
    var history = EditorHistory.none
    var initialPanelBundle: String?
    // Set when the user leaves the app. Afterwards only the field where the
    // dictation started may receive the text.
    var leftDetail: String?
    private weak var origin: SquirrelInputController?
    private var originClientID: ObjectIdentifier?
    // Another app may hold Secure Input for minutes. Cleared once the flag is
    // seen off, so a later change counts as the target's own.
    var secureBeforeStart = false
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
    /// Set when this dictation goes through the 小飞鼠听写 palette (`PaletteRelay`).
    var palette: PaletteRelay?
    var prepared = false
    var controllerPrepared = false
    var previewing = false
    var committing = false
    var inserting = false
    // A dictation calls insertText at most once, by whichever path gets there first.
    var insertCalled = false
    // V2.1-PAL-53: the deactivation wrote the text; the ordinary path stops without answering.
    var insertedAtDeactivation = false
    // V2.1-PAL-53: the deactivation is reading the field before its write. Those reads can run nested
    // events; meanwhile the ordinary path must not write into the field being let go.
    var readingAtDeactivation = false
    // The ordinary path reached its write meanwhile and stopped; the deactivation resumes it if it doesn't write.
    var yieldedToDeactivation = false
    /// The commit has selected 小飞鼠 at least once (V2.1-PAL-45).
    var commitSelected = false
    /// The first client other than the dictation's target that got an activation since then.
    var otherClient: String?
    var lastPreview: TimeInterval = 0
    /// When the companion last asked anything about this session.
    var lastRequest = ProcessInfo.processInfo.systemUptime
    var visiblePreviewID: IMKRequest.PreviewID?
    #if IMK_BRIDGE_TESTS
    var lostPreviewIDs: [IMKRequest.PreviewID] = []
    #endif
    var focusLostDetail: String?
    var focusLost: Bool { focusLostDetail != nil }
    var expectedSource: String { ownedSource ?? initialSource }
    var expiry: DispatchWorkItem?
    /// The selection try under way (0 before any) and whether its gap, with the person's source
    /// selected again, is running.
    var selectionTry = 0
    var selectionGap = false
    /// The person's source as a gap selected it, and that selection's place among this bridge's
    /// selections; cleared once its change notice has come (V2.1-PAL-44).
    var gapSelection: (source: String, order: Int)?
    /// The place of the current try's selection of 小飞鼠 among this bridge's selections.
    var trySelectionOrder = 0
    var selectionStarted: TimeInterval = 0
    var pendingReply: Reply?
    var deferredCommit: (() -> Void)?

    init(_ request: IMKRequest, previousSource: String, initialSource: String) {
      self.initialSource = initialSource
      self.request = request
      self.previousSource = previousSource
    }

    func isBound(to candidate: SquirrelInputController) -> Bool {
      controller === candidate && clientID == candidate.dictationClientIdentity
    }

    func remember(_ controller: SquirrelInputController) {
      origin = controller
      originClientID = controller.dictationClientIdentity
    }

    func isOrigin(_ candidate: SquirrelInputController) -> Bool {
      originClientID != nil && origin === candidate && originClientID == candidate.dictationClientIdentity
    }

    func leave(_ detail: String) -> String {
      if leftDetail == nil { leftDetail = detail }
      return leftDetail ?? detail
    }

    func bind(_ controller: SquirrelInputController, freshActivation: Bool = false) {
      history = .established
      self.controller = controller
      clientID = controller.dictationClientIdentity
      boundFromFreshActivation = freshActivation
      controllerPrepared = false
      remember(controller)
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
  private var latestPrepare: TimeInterval = 0
  // Palette dictations by session: one prepare each, and a lost receipt stays uncertain.
  private var paletteSessions: [UUID: (expires: TimeInterval, receipt: PaletteRelay.Receipt)] = [:]
  private var session: Session?
  // A lost editor must remain distinguishable from a cold helper restart:
  // the companion may automatically retry an unknown session.
  private var lastLostSession: UUID?
  private(set) weak var activeController: SquirrelInputController? {
    didSet { activatedClientID = activeController?.dictationClientIdentity }
  }
  private var activatedClientID: ObjectIdentifier?
  private var lastAppActivationUptime: TimeInterval = 0
  private var transitionGraceUntil: TimeInterval = 0
  private var lastActivationUptime: TimeInterval = 0
  private var activationCallback: ((SquirrelInputController?) -> Void)?
  // What completed the latest activation wait, for the developer log.
  private var activationVia = ""
  /// Developer log: when the wait was completed, for the delay before its callback ran.
  private var activationCompleted: TimeInterval = 0
  private var activationTimer: DispatchWorkItem?
  private var activationSettleWork: DispatchWorkItem?
  private weak var pendingSettledController: SquirrelInputController?
  private var activationSettleDelay: TimeInterval = 0
  private var settleRejectedClientID: ObjectIdentifier?
  private var settleAllowSameAfterUptime: TimeInterval = 0
  private var pendingRestore: Session?
  /// A commit waiting for the field after selecting 小飞鼠, and the activation it is settling.
  private struct Handover {
    let session: Session
    let request: IMKRequest
    let socket: IMKSocket
    let reply: Reply
    let selected = ProcessInfo.processInfo.systemUptime
    weak var controller: SquirrelInputController?
    var clientID: ObjectIdentifier?
    var bundle = ""
    var activated: TimeInterval = 0
    // Where the ordinary path is, for the developer log.
    var step = "settling"
    func ms(_ from: TimeInterval, _ to: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String {
      String(format: "%.1f ms", (to - from) * 1000)
    }
    /// A wait can end on a bound or held client without an activation of its own.
    func since(_ from: TimeInterval) -> String { from > 0 ? ms(from) : "no activation in this wait" }
  }
  private var handover: Handover?
  #if IMK_BRIDGE_TESTS
  // Called at each step of the ordinary path while a handover is open, and before the insert claim.
  var testStep: ((String) -> Void)?
  #endif
  private var returningSource: (borrowed: String, target: String, issued: TimeInterval)?

  var isTransitioningInputSource: Bool {
    activationCallback != nil || ProcessInfo.processInfo.systemUptime < transitionGraceUntil
  }

  var hasActiveSession: Bool {
    session != nil
  }

  var maintenanceBlocked: () -> Bool = { false }
  /// Lists or deletes the words the user dictionary learned (`LearnedWords`). The app delegate
  /// sets it; requests the delegate can't answer fail.
  var learnedWords: (IMKRequest, @escaping (IMKReply) -> Void) -> Void = { _, reply in reply(.failure("input_busy")) }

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

  /// The text before the cursor in the field a dictation goes to. Nothing while secure input is
  /// on, unless it belongs to another app.
  private func context(of controller: SquirrelInputController?, _ s: Session) -> String? {
    guard let controller, !isSecureInput(for: s) else { return nil }
    return controller.textBeforeCursor
  }

  /// Corrections made after earlier dictations, whichever field they were in. Nothing while secure input is on.
  private func corrections(_ controller: SquirrelInputController?, _ s: Session) -> [IMKCorrection]? {
    guard let controller, !isSecureInput(for: s) else { return nil }
    let pieces = controller.takeDictationCorrections()
    // How many, never the words.
    if !pieces.isEmpty { DeveloperLog.log("dictation", "corrections \(pieces.count)") }
    return pieces.isEmpty ? nil : pieces
  }

  // macOS never lets an input method serve a secure field. A flag that was
  // already on while this input method serves the target belongs to another
  // app. Without a served client, or after any change, the flag decides.
  private func isSecureInput(for s: Session) -> Bool {
    guard isSecureInput() else {
      s.secureBeforeStart = false
      return false
    }
    guard s.secureBeforeStart, let live = activeController, live.hasActiveClient,
          s.controller == nil || s.isBound(to: live),
          currentInputSourceID()?.hasPrefix(Self.momongaPrefix) == true else { return true }
    return false
  }

  private func accepts(_ controller: SquirrelInputController, for s: Session, freshActivation: Bool) -> Bool {
    (s.leftDetail == nil || s.isOrigin(controller))
      && matchesClient(controller.activeClientBundleID, for: s, freshActivation: freshActivation)
  }

  private func matchesClient(_ bundle: String, for s: Session, freshActivation: Bool) -> Bool {
    if let panel = s.initialPanelBundle {
      return bundle == panel && s.controller === activeController && s.clientID != nil
        && s.clientID == activeController?.dictationClientIdentity
    }
    if s.hostPolicy == .webKit { return s.isTargetEditor(bundle) }
    return clientBundleMatchesRequest(bundle, for: s, freshActivation: freshActivation)
  }

  private func clientBundleMatchesRequest(_ clientBundle: String, for s: Session, freshActivation: Bool) -> Bool {
    let expected = s.expectedClientBundle
    guard !expected.isEmpty else { return false }

    if clientBundle == "com.apple.UserNotificationCenter" || clientBundle == "com.apple.controlcenter" {
      return false
    }
    if clientBundle == expected {
      return true
    }

    if clientBundle.isEmpty {
      guard freshActivation, !isSecureInput(for: s), let front = frontmostTarget(), front.pid == s.request.pid else {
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

  func start() {
    guard !started else {
      if listener == nil && listenerRetryWork == nil {
        startListener(attempt: 0)
      }
      return
    }
    started = true
    #if !IMK_BRIDGE_TESTS
    if activationObserver == nil {
      activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
      ) { [weak self] note in
        guard let self,
              let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        self.appDidActivate(pid: app.processIdentifier, bundle: app.bundleIdentifier, active: app.isActive)
      }
    }
    #endif
    startListener(attempt: 0)
  }

  // Counted from the session's latest request, so live text keeps a long recording's session
  // while one the companion forgot still ends. Recordings may run 30 minutes.
  #if IMK_BRIDGE_TESTS
  static var sessionLifetime: TimeInterval = 600
  #else
  private static let sessionLifetime: TimeInterval = 600
  #endif

  private func scheduleExpiry(_ s: Session) {
    s.lastRequest = ProcessInfo.processInfo.systemUptime
    s.expiry?.cancel()
    let expiry = DispatchWorkItem { [weak self, weak s] in
      if let s { self?.end(s) }
    }
    s.expiry = expiry
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.sessionLifetime, execute: expiry)
  }

  // A notification queued before prepare can arrive after the session starts.
  // The user may come back to the same field before the text is ready.
  private func appDidActivate(pid: pid_t, bundle: String?, active: Bool,
                              now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    lastAppActivationUptime = now
    guard let s = session, pid != s.request.pid else { return }
    if now - s.request.issued < 0.12, !active, frontmostTarget()?.pid == s.request.pid { return }
    _ = s.leave("focus_lost_workspace(\(bundle ?? "pid_\(pid)"))")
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
    activeController = controller
    lastActivationUptime = ProcessInfo.processInfo.systemUptime
    if session?.palette != nil { return activeController === controller }
    if let s = session, !s.inserting, focusFailure(s) == nil,
       let id = controller.dictationClientIdentity,
       accepts(controller, for: s, freshActivation: true),
       session === s, activeController === controller, controller.dictationClientIdentity == id {
      if !s.isBound(to: controller) {
        s.handOff(to: controller)
      }
      // A replacement editor can receive the shortcut's modifier release
      // without another activateServer. Use the same wait as an activation.
      if modifierEvent, s.clientID == id, s.isBound(to: controller) {
        scheduleSettledActivation(controller, for: s)
      }
    }
    // Clearing the previous mark can synchronously activate another controller.
    return activeController === controller
  }

  /// V2.1-PAL-44: while a dictation looks for its field, the text before the cursor is read only
  /// from that field's app. Reading asks the client synchronously; a client that doesn't answer,
  /// such as System Settings' Keyboard pane in the background (27.0.1: 0.34 s, once ~1.5 s), held
  /// up the main queue and the tries' timers with it. Judged by the bundle already known, never by
  /// asking the client again.
  ///
  /// V2.1-PAL-50: from the commit on, no field is read until the commit has its answer. The write waits
  /// for its field on the main queue, and a read of the field macOS is handing over can hold that queue
  /// until macOS takes the field back (test MacBook, 2.1.0 (58), trial 141: the 28 ms settle fired 50 ms
  /// late, the field was gone before the write). The read is optional; the write schedules a new one.
  func allowsContextRead(_ controller: SquirrelInputController) -> Bool {
    guard let s = session, s.palette == nil else { return true }
    if s.committing { return false }
    guard let bundle = controller.cachedClientBundleID, !bundle.isEmpty else { return false }
    return matchesClient(bundle, for: s, freshActivation: false)
  }

  /// V2.1-PAL-52, developer log only: whether a dictation is committing, for the client-call lines.
  var isCommitting: Bool { session?.committing == true }

  /// V2.1-PAL-54: work that reads the field after a dictation's write, such as the typing record's
  /// or the corrections', waits until the commit has its answer. A read into the app while it handles the write holds the
  /// answer back (飞书, RM42). Without a commit waiting, it runs on the next turn of the main queue.
  private var afterReply: [() -> Void] = []
  func afterCommitReply(_ work: @escaping () -> Void) {
    guard session?.committing == true else {
      DispatchQueue.main.async(execute: work)
      return
    }
    afterReply.append(work)
  }

  /// V2.1-PAL-52, developer log only: from the commit until its session ends, a 10 ms beat on the main
  /// thread. A gap over 40 ms means this process did not get back to its run loop, whatever held it. A
  /// beat inside a nested run loop (an answer awaited from another process) is counted apart.
  private var heartbeat: Timer?

  private func startHeartbeat(for s: Session) {
    guard DeveloperLog.enabled else { return }
    heartbeat?.invalidate()
    var last = ProcessInfo.processInfo.systemUptime
    var nested: (mode: String, since: TimeInterval)?
    let timer = Timer(timeInterval: 0.01, repeats: true) { [weak self] timer in
      let now = ProcessInfo.processInfo.systemUptime
      let gap = now - last
      last = now
      if gap > 0.04 {
        DeveloperLog.log("bridge", String(format: "main thread stalled %.1f ms from %@; %@", gap * 1000,
                                          DeveloperLog.wallTime(secondsAgo: gap),
                                          DeveloperLog.stallEntries(began: now - gap, ended: now)))
      }
      let mode = RunLoop.current.currentMode.map { $0.rawValue } ?? ""
      let inNested = mode != RunLoop.Mode.default.rawValue && mode != RunLoop.Mode.common.rawValue
      if inNested, nested == nil { nested = (mode, now - min(gap, 0.01)) }
      if !inNested || nested?.mode != mode, let n = nested {
        let held = now - n.since
        if held > 0.04 {
          DeveloperLog.log("bridge", String(format: "main thread in run loop mode %@ for %.1f ms from %@; %@", n.mode,
                                            held * 1000, DeveloperLog.wallTime(secondsAgo: held),
                                            DeveloperLog.stallEntries(began: n.since, ended: now)))
        }
        nested = inNested ? (mode, now) : nil
      }
      guard let self, self.session === s else {
        timer.invalidate()
        if self?.heartbeat === timer { self?.heartbeat = nil }
        return
      }
    }
    timer.tolerance = 0
    RunLoop.main.add(timer, forMode: .common)
    RunLoop.main.add(timer, forMode: RunLoop.Mode("NSConnectionReplyMode"))
    heartbeat = timer
  }

  func controllerDidActivate(_ controller: SquirrelInputController, client: IMKTextInput?) {
    guard controller.hasActiveClient else { return }
    activeController = controller
    lastActivationUptime = ProcessInfo.processInfo.systemUptime

    if session?.palette != nil { return }
    if let s = session {
      // V2.1-PAL-45: from here on this commit writes only where a receipt can confirm it.
      if s.commitSelected, s.otherClient == nil, case let bundle = controller.activeClientBundleID,
         !matchesClient(bundle, for: s, freshActivation: true) {
        s.otherClient = bundle.isEmpty ? "unknown" : bundle
        DeveloperLog.log("bridge", "another client activated during the commit: \(s.otherClient ?? "")")
      }
      let replaced = s.clientID != nil && !s.isBound(to: controller)
      if s.inserting {
        if replaced { s.focusLostDetail = "focus_lost_inserting" }
      } else if replaced {
        if focusFailure(s) == nil, accepts(controller, for: s, freshActivation: true) {
          s.handOff(to: controller)
        } else {
          s.handOff(to: nil)
          guard session === s else { return }
          recordBindingLoss(s)
        }
      } else if s.clientID == nil, (s.request.switchNow || s.committing), activationCallback == nil,
                focusFailure(s) == nil, accepts(controller, for: s, freshActivation: true) {
        s.bind(controller, freshActivation: true)
      }

      guard session === s else { return }
      if activationCallback != nil {
        if focusFailure(s) != nil {
          completeActivation(nil, via: "focus_failure")
        } else if accepts(controller, for: s, freshActivation: true) {
          scheduleSettledActivation(controller, for: s)
        }
      }
    }
  }

  // Losing the editor proxy alone is recoverable. A lost session or Secure
  // Input prevents a new binding. After leaving the app, only the original
  // field may be bound again.
  private func recordBindingLoss(_ s: Session) {
    guard s.focusLostDetail == nil, let failure = localFocusFailure(s), failure.detail != s.leftDetail else { return }
    s.focusLostDetail = failure.detail
  }

  func controllerDidDeactivate(_ controller: SquirrelInputController) {
    if let h = handover, isHandoverClient(h, controller) { insertAtDeactivation(h, controller) }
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
        s.focusLostDetail = "focus_lost_inserting"
      } else {
        s.clearBinding()
        recordBindingLoss(s)
      }
    }
    if activeController === controller { activeController = nil }
  }

  /// Return, the navigation and the function keys belong to live text only while its dictation is still being
  /// worked on: the session holds the preview, nothing took the field, and the companion asked
  /// something within the last minute. A stuck recognition so keeps no key for longer.
  #if IMK_BRIDGE_TESTS
  static var liveTextHold: TimeInterval = 60
  #else
  private static let liveTextHold: TimeInterval = 60
  #endif

  func holdsLiveText(_ controller: SquirrelInputController) -> Bool {
    guard let s = session, s.controller === controller, s.visiblePreviewID != nil, !s.focusLost,
          controller.dictationClientIdentity == s.clientID else { return false }
    return ProcessInfo.processInfo.systemUptime - s.lastRequest < Self.liveTextHold
  }

  /// Developer log only: a key while live text shows, by class, and what the field reports.
  func logLiveTextKey(_ controller: SquirrelInputController, _ key: LiveTextKey, _ outcome: String) {
    guard DeveloperLog.enabled else { return }
    DeveloperLog.log("bridge", "live text key \(key.rawValue) \(outcome): \(liveTextState(controller))")
  }

  private func liveTextState(_ controller: SquirrelInputController) -> String {
    let changed = session.map { $0.clientID != nil && controller.dictationClientIdentity != $0.clientID } ?? false
    return controller.liveTextReport() + ", client \(changed ? "changed" : "same")"
  }

  func controllerDidInterruptDictation(_ controller: SquirrelInputController, detail: String = "focus_lost_key_interrupt") {
    guard let s = session else { return }
    if s.controller === controller || (s.controller == nil && activeController === controller) {
      s.focusLostDetail = detail
      s.losePreview()
    }
  }

  func controllerDidClearPreview(_ controller: SquirrelInputController) {
    guard let s = session, s.isBound(to: controller) else { return }
    s.losePreview()
  }

  private func scheduleSettledActivation(_ controller: SquirrelInputController, for s: Session) {
    guard activationCallback != nil, session === s, activeController === controller, controller.hasActiveClient else { return }
    if let rejected = settleRejectedClientID, controller.dictationClientIdentity == rejected,
       ProcessInfo.processInfo.systemUptime < settleAllowSameAfterUptime { return }
    if activationSettleDelay <= 0 {
      completeActivation(controller, via: "activation")
      return
    }
    pendingSettledController = controller
    if handover?.session === s {
      handover?.controller = controller
      handover?.clientID = controller.dictationClientIdentity
      handover?.bundle = controller.cachedClientBundleID ?? ""
      handover?.activated = ProcessInfo.processInfo.systemUptime
      if let h = handover { DeveloperLog.log("bridge", "activation \(h.ms(h.selected)) after selecting") }
    }
    activationSettleWork?.cancel()
    let delay = activationSettleDelay
    let due = ProcessInfo.processInfo.systemUptime + delay
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.activationCallback != nil else { return }
      self.activationSettleWork = nil
      if DeveloperLog.enabled {
        DeveloperLog.log("bridge", String(format: "settle wait of %.1f ms ran %.1f ms late", delay * 1000,
                                          (ProcessInfo.processInfo.systemUptime - due) * 1000))
      }
      if let ctrl = self.pendingSettledController,
         ctrl.hasActiveClient,
         ctrl === self.activeController {
        self.handoverStep("settled")
        self.completeActivation(ctrl, via: "settled")
      } else {
        self.pendingSettledController = nil
      }
    }
    activationSettleWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  /// Never invokes `activationCallback` synchronously on `activateServer(_:)`'s call stack;
  /// always hops to the next main-queue turn so remote IMK XPC cannot re-enter activation.
  private func completeActivation(_ controller: SquirrelInputController?, via: String = "selection_failed") {
    guard let callback = activationCallback else { return }
    clearActivationWait()
    activationCompleted = ProcessInfo.processInfo.systemUptime
    DispatchQueue.main.async { [weak self] in
      self?.activationVia = via
      callback(controller)
    }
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
    s.palette?.cancel(s.request.session)
    if handover?.session === s { handover = nil }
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
      if isSecureInput(for: s) {
        pending(.failure("secure_input", detail: "secure_input_os"))
      } else if s.inserting {
        pending(.failure("insert_unconfirmed", detail: "session_ended_after_write"))
      } else {
        var failure = IMKReply.failure("focus_changed", detail: s.focusLostDetail ?? "session_ended")
        failure.otherClient = s.otherClient
        pending(failure)
      }
    }
    if let ctrl = s.controller, ctrl.dictationClientIdentity == s.clientID {
      ctrl.clearDictationMarkedText()
    }
    if !deferRestore, pendingRestore === s { restorePendingSource() }
    // After the reply the caller sends next (V2.1-PAL-54).
    if !afterReply.isEmpty {
      let work = afterReply
      afterReply = []
      DispatchQueue.main.async { work.forEach { $0() } }
    }
  }

  private func restorePendingSource() {
    guard session == nil, let pending = pendingRestore else { return }
    pendingRestore = nil
    guard let owned = pending.ownedSource else { return }
    // With switching back off, 小飞鼠 stays selected, so the next dictation finds the field. Not
    // when macOS took the field away again: 小飞鼠 would be shown, but every key would come out as
    // a plain letter (V2.1-ST-3, test Mac 15 of 15). The source the field really uses is shown instead.
    guard pending.switchBack || pending.insertedAtDeactivation
      || pending.previousSource.hasPrefix(Self.momongaPrefix) else { return }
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
    if isSecureInput(for: s) { return ("secure_input", "secure_input_os") }
    if let detail = s.focusLostDetail { return ("focus_changed", detail) }
    guard let target = frontmostTarget(), target.pid > 0, target.pid == s.request.pid else {
      return ("focus_changed", s.leave("front_pid_mismatch"))
    }
    guard !target.bundle.isEmpty, target.bundle == s.request.bundle else {
      return ("focus_changed", s.leave("front_bundle_mismatch"))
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
      guard let id = controller.dictationClientIdentity else { return ("focus_changed", "controller_no_client") }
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
      if let left = s.leftDetail, !s.isOrigin(controller) { return ("focus_changed", left) }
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


  // A stale commit can arrive after an earlier focus failure retired the
  // session. Preserve uncertainty across that boundary without retaining text.
  private func paletteReply(_ request: IMKRequest, _ reply: @escaping Reply) -> Reply {
    guard request.operation == .commit, let record = paletteSessions[request.session] else { return reply }
    return { [weak self] result in
      if !result.ok && (result.reason == "secure_input" || self?.isSecureInput() == true) {
        reply(.failure("secure_input", detail: "secure_input_os"))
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
    // A restore only takes the palette's own live text back, wherever focus went and even under
    // secure input: the palette writes nothing but the removal of its verified draft.
    if req.operation == .restore {
      s.committing = true
      s.palette = nil
      var forwarded = req
      forwarded.paletteSource = s.initialSource
      palette.forward(forwarded, caller: socket) { [weak self] response in
        palette.close()
        self?.end(s)
        if req.valid && socket.connected { reply(response) }
      }
      return
    }
    if let failure = focusFailureWithDetail(s) {
      end(s)
      reply(.failure(failure.reason, detail: failure.detail))
      return
    }
    guard currentInputSourceID() == s.initialSource else {
      end(s)
      reply(.failure("focus_changed", detail: "input_source_changed"))
      return
    }
    var forwarded = req
    forwarded.paletteSource = s.initialSource
    if req.operation == .commit {
      s.committing = true
      s.inserting = true
      startHeartbeat(for: s)
    }
    palette.forward(forwarded, caller: socket) { [weak self] response in
      guard let self else { return }
      let commit = req.operation == .commit
      guard self.session === s, self.focusFailure(s) == nil, self.currentInputSourceID() == s.initialSource,
            req.valid, socket.connected else {
        // The companion cancels outstanding preview reads when it submits
        // the final. That cancellation must not terminate the new commit.
        if req.operation != .preview && req.operation != .refreshPreview { self.end(s) }
        let secure = self.isSecureInput()
        let reason = secure ? "secure_input" : (commit ? "insert_unconfirmed" : "focus_changed")
        reply(.failure(reason, detail: secure ? "secure_input_os" : "palette_target_changed"))
        return
      }
      if req.operation == .prepare {
        guard response.ok, response.previousInputSource == s.initialSource else {
          self.end(s)
          reply(response.ok ? .failure("focus_changed", detail: "palette_source") : response)
          return
        }
        s.prepared = true
      } else if commit {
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

  private func handle(_ req: IMKRequest, socket: IMKSocket, reply respond: @escaping Reply) {
    guard listener != nil, req.valid, socket.connected else { return }
    // The developer edition logs every request with its result and time, never its text.
    let started = ProcessInfo.processInfo.systemUptime
    var reply: Reply = { result in
      #if IMK_BRIDGE_TESTS
      dispatchPrecondition(condition: .onQueue(.main))
      #endif
      let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
      DeveloperLog.log("bridge", "\(req.operation) \(result.ok ? "ok" : "failed") \(result.reason) \(ms) ms")
      respond(result)
    }
    if req.operation == .canInterrupt {
      // No client calls, input text or session mutations in a maintenance probe.
      reply(maintenanceBlocked() || hasPendingInput ? .failure("input_busy") : IMKReply())
      return
    }
    if req.operation == .learnedWords || req.operation == .forgetLearned {
      learnedWords(req, reply)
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
      paletteSessions = paletteSessions.filter { $0.value.expires > ProcessInfo.processInfo.systemUptime }
      guard paletteSessions[req.session] == nil else {
        reply(.failure("focus_changed", detail: "palette_session_used"))
        return
      }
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
      s.secureBeforeStart = isSecureInput()
      session = s
      scheduleExpiry(s)
      if let failure = focusFailureWithDetail(s) {
        end(s)
        reply(.failure(failure.reason, detail: failure.detail))
        return
      }
      // From another input source the dictation goes through the palette when it is enabled
      // and the person's switch allows it (V2.1-PAL-43). The keyboard source stays selected.
      // A palette macOS refuses to select leaves the ordinary path.
      if s.ownedSource == nil, req.usePalette ?? true, let palette = PaletteRelay.open(for: currentSource),
         palette.ready || { palette.close(); return false }() {
        guard session === s else {
          palette.close()
          if req.valid && socket.connected { reply(.failure("focus_changed", detail: "session_replaced")) }
          return
        }
        paletteSessions[req.session] = (req.issued + Self.sessionLifetime + 5, palette.receipt)
        s.palette = palette
        relay(req, for: s, socket: socket, reply: reply)
        return
      }
      // Spotlight, Raycast, sheets and other panels leave another app frontmost.
      // Bind only the exact client that this input method served before the
      // microphone started, and after the frontmost app became active.
      if currentSource.hasPrefix(Self.momongaPrefix), s.ownedSource == nil,
         let ctrl = activeController, ctrl.hasActiveClient,
         case let bundle = ctrl.activeClientBundleID, !bundle.isEmpty,
         !matchesClient(bundle, for: s, freshActivation: false) {
        if let start = req.recordingStarted, start <= req.issued, lastActivationUptime <= start,
           lastActivationUptime >= lastAppActivationUptime,
           let activatedClientID, ctrl.dictationClientIdentity == activatedClientID {
          s.initialPanelBundle = bundle
          s.bind(ctrl)
        } else if req.switchNow {
          // Live text needs the field now; with another client active there is none to show it in.
          end(s)
          DeveloperLog.log("bridge", "prepare: another client is active: \(bundle)")
          reply(.failure("focus_changed", detail: "other_client_active(\(bundle))"))
          return
        } else {
          // V2.1-PAL-47: any other client, a panel opened later or System Settings › 键盘 behind,
          // whose pane takes an activation at every source selection and refused 26 of 30 first
          // 重新填入 (test MacBook, 2.1.0 (57)). It is never bound. The dictation waits for its own
          // field as a commit from another source does: only a held field of the target gets the
          // text, and after this client a write nothing confirms is not delivered (V2.1-PAL-45).
          s.otherClient = bundle
          DeveloperLog.log("bridge", "prepare: another client is active: \(bundle); waiting for the target's field")
        }
      }
      if !req.switchNow {
        if s.previousSource.hasPrefix(Self.momongaPrefix),
           recentRestore == nil,
           let ctrl = activeController, ctrl.hasActiveClient,
           accepts(ctrl, for: s, freshActivation: false) {
          if let failure = focusFailureWithDetail(s, ctrl, freshActivation: false) {
            end(s)
            reply(.failure(failure.reason, detail: failure.detail))
            return
          }
          // Clear any active Rime preedit, but keep client binding deferred until commit so
          // transient IMK client re-activations in Safari WebKit or Electron do not drop focus.
          // Remember the field in case the user leaves and comes back.
          s.history = .established
          s.remember(ctrl)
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
        reply(IMKReply(previousInputSource: s.previousSource, context: context(of: s.history == .established ? activeController : nil, s),
                       corrections: corrections(activeController, s)))
        return
      }
      acquire(s, request: req, socket: socket, reply: reply)
      return
    }

    reply = paletteReply(req, reply)
    guard let s = session else {
      if paletteSessions[req.session] != nil {
        // The palette remembers whether it took its live text back from the field.
        if req.operation == .restore {
          PaletteRelay.askAfterEnd(req) { result in if req.valid && socket.connected { reply(result) } }
          return
        }
        reply(.failure("focus_changed", detail: "palette_session_used"))
        return
      }
      reply(.failure("focus_changed", detail: lastLostSession == req.session ? "target_retired" : "session_unknown"))
      return
    }
    guard s.request.session == req.session else {
      reply(.failure("focus_changed", detail: "session_mismatch"))
      return
    }
    scheduleExpiry(s)
    if s.palette != nil {
      relay(req, for: s, socket: socket, reply: reply)
      return
    }
    if req.operation == .restore {
      // Esc after live text over a selection puts the selected text back; when the field could
      // not confirm that, the app says it may be gone (V2.1-PAL-28).
      let controller = s.controller ?? activeController
      end(s)
      if controller?.takeDictationSelectionLeft() == true {
        DeveloperLog.log("bridge", "restore: the selected text may not be back")
        reply(.failure("draft_left", detail: "selection_left"))
      } else {
        reply(IMKReply())
      }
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
    let previewing = req.operation == .preview || req.operation == .refreshPreview
    if let failure = focusFailureWithDetail(s) {
      // Only the final commit decides whether the original field gets the text.
      if previewing, failure.detail == s.leftDetail {
        reply(IMKReply(reason: "preview_deferred"))
        return
      }
      end(s)
      reply(.failure(failure.reason, detail: failure.detail))
      return
    }
    if previewing {
      preview(req, for: s, socket: socket, reply: reply)
      return
    }

    s.committing = true
    s.preInsertRebinds = 0
    startHeartbeat(for: s)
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

  private func preview(_ req: IMKRequest, for s: Session, socket: IMKSocket, reply: Reply) {
    // An IMK call can replace the editor without changing the app. Keep the
    // session for a final commit unless focus itself was lost.
    func deferPreview() {
      if let failure = localFocusFailure(s), failure.detail != s.leftDetail {
        end(s)
        reply(.failure(failure.reason, detail: failure.detail))
      } else {
        reply(IMKReply(ok: true, reason: "preview_deferred"))
      }
    }

    // Preparation and marked-text writes both reenter IMK. A nested commit
    // must run exactly once, after we release ownership of the preview.
    func superseded() -> Bool {
      guard session !== s || s.committing else { return false }
      s.previewing = false
      let deferred = session === s ? s.deferredCommit : nil
      s.deferredCommit = nil
      reply(.failure("focus_changed", detail: "preview_superseded_by_commit"))
      deferred?()
      return true
    }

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
       accepts(ctrl, for: s, freshActivation: false),
       focusFailure(s, ctrl, freshActivation: false) == nil {
      s.bind(ctrl, freshActivation: false)
    }
    guard let controller = s.controller, focusFailure(s, controller) == nil else {
      deferPreview()
      return
    }
    s.lastPreview = req.issued
    s.previewing = true
    if !s.controllerPrepared {
      controller.prepareForDictation()
      if session === s, s.controller === controller { s.controllerPrepared = true }
      if superseded() { return }
      guard socket.connected, req.valid else {
        s.previewing = false
        return
      }
      guard focusFailure(s, controller) == nil else {
        s.previewing = false
        deferPreview()
        return
      }
    }
    let updated = controller.updateDictationMarkedText(req.text, policy: s.hostPolicy, canConfirmWebDraft: {
      // A cancelled preview can still own the mark that the final must replace.
      self.currentInputSourceID() == s.expectedSource
        && self.focusFailure(s, controller) == nil && s.isBound(to: controller)
    }) {
      self.focusFailure(s, controller) == nil && socket.connected && req.valid && !s.committing
    }
    s.previewing = false
    if superseded() { return }
    guard updated, !s.focusLost, s.isBound(to: controller) else {
      deferPreview()
      return
    }
    s.visiblePreviewID = req.text.isEmpty ? nil : req.previewID
    reply(IMKReply())
  }

  // A manual switch may bypass deactivateServer. Observe changes without
  // polling TIS for every partial, and check once at the write boundary.
  /// Counts this bridge's own selections, to order a gap's selection against the next try's.
  private var selections = 0

  func inputSourceDidChange() {
    guard session != nil || pendingRestore != nil || returningSource != nil,
          let source = currentInputSourceID() else { return }
    if pendingRestore?.ownedSource != source { pendingRestore = nil }
    if returningSource?.borrowed != source { returningSource = nil }
    guard let s = session else { return }
    // V2.1-PAL-44: the notice of a gap's own selection, in the gap where it is expected.
    if s.selectionGap, let gap = s.gapSelection, source == gap.source { s.gapSelection = nil }
    guard source != s.expectedSource else { return }
    // The same notice delivered only after the next try selected 小飞鼠 again (the main queue was
    // held up), while the switch to 小飞鼠 hasn't shown yet: ours, not the person's. Taken once;
    // every write still checks the current source against the expected one before it happens.
    if !s.selectionGap, let gap = s.gapSelection, source == gap.source, s.trySelectionOrder > gap.order {
      s.gapSelection = nil
      DeveloperLog.log("bridge", "selection try \(s.selectionTry): the gap's own selection notice came late")
      return
    }
    s.ownedSource = nil
    guard !s.focusLost else { return }
    s.focusLostDetail = "input_source_changed"
    if !s.inserting { s.handOff(to: nil) }
  }

  private func acquire(_ s: Session, request: IMKRequest, socket: IMKSocket, reply: @escaping Reply) {
    s.pendingReply = reply
    guard canContinue(s, request, socket, reply) else { return }
    guard let source = currentInputSourceID(), !source.isEmpty,
          source == s.expectedSource else {
      failAcquire(s, reason: "focus_changed", detail: "input_source_changed", reply: reply)
      return
    }
    // After the user left the app, write only into the field where the
    // dictation started. Never wait for, or switch to, another field.
    if let left = s.leftDetail, !(activeController.map(s.isOrigin) ?? false) {
      failAcquire(s, reason: "focus_changed", detail: left, reply: reply)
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
    s.selectionTry = 0
    selectionTry(s, request, socket, reply)
  }

  /// One try: select 小飞鼠 and wait up to `SelectionTries.wait` for its activation.
  private func selectionTry(_ s: Session, _ request: IMKRequest, _ socket: IMKSocket, _ reply: @escaping Reply) {
    s.selectionTry += 1
    s.selectionGap = false
    s.selectionStarted = ProcessInfo.processInfo.systemUptime
    if request.operation == .commit { s.commitSelected = true }
    selections += 1
    s.trySelectionOrder = selections
    // Register the wait first: TIS can deliver activateServer synchronously.
    s.clearBinding()
    waitForClient(s, request, socket, reply, reason: .selecting)
    guard session === s, activationCallback != nil else { return }
    extendTransitionGrace()
    if selectBestMomongaInputSource(preferred: s.previousSource, borrowingFor: s) != noErr,
       session === s {
      s.ownedSource = nil
      s.selectionTry = SelectionTries.count
      completeActivation(nil)
    }
  }

  /// Between tries the person's source is selected again for `SelectionTries.gap`. An activation
  /// that still comes, then, is taken like any other and ends the tries.
  private func selectionGap(_ s: Session, _ request: IMKRequest, _ socket: IMKSocket, _ reply: @escaping Reply) {
    guard let owned = s.ownedSource, currentInputSourceID() == owned,
          !s.previousSource.isEmpty, !s.previousSource.hasPrefix(Self.momongaPrefix),
          s.previousSource == s.initialSource else {
      s.selectionTry = SelectionTries.count
      completeActivation(nil)
      return
    }
    s.selectionGap = true
    waitForClient(s, request, socket, reply, reason: .selecting, duration: SelectionTries.gap)
    guard session === s, activationCallback != nil else { return }
    // The person's source is expected now, so its change notification is ours.
    s.ownedSource = nil
    selections += 1
    s.gapSelection = (s.previousSource, selections)
    extendTransitionGrace()
    if selectInputSource(id: s.previousSource) != noErr, session === s {
      s.selectionTry = SelectionTries.count
      completeActivation(nil)
    }
  }

  /// After a switch from another input source, macOS often hands 小飞鼠 the field for a
  /// millisecond and takes it back before the activation settles (V2.1-PAL-53). While deactivateServer
  /// still holds that client, the caret is read, the text written and the receipt taken on the same
  /// client, as the ordinary path does on a settled one. Only a receipt that shows the text arrived
  /// counts as delivered; any other answer ends the commit with the card that can't confirm and keeps
  /// the text, and no later try writes again. Counting such a write delivered without a receipt was
  /// what failed (TextEdit's save sheet: VM, 2.1.0 (55); test MacBook, 2.1.0 (57), trial 162). Never
  /// in a selection gap, after another client's activation, under secure input, or when the caret
  /// can't be read: then nothing is written and the tries go on.
  private func insertAtDeactivation(_ h: Handover, _ controller: SquirrelInputController) {
    let s = h.session
    func refused(_ why: String) {
      DeveloperLog.log("bridge", "deactivation \(h.ms(h.selected)) after selecting, held \(h.since(h.activated)), "
                       + "\(h.step), not written: \(why)")
    }
    // Every check of the ordinary path, again after the reads, which call the app and may run nested events.
    func refusal() -> String? {
      guard session === s, s.committing, !s.insertCalled, !s.inserting, s.pendingReply != nil else { return "session_changed" }
      // V2.1-PAL-41: in a selection gap the person's source is being selected again, so this activation
      // is a late one macOS is already ending for that source; Safari dropped such a write unseen.
      guard !s.selectionGap else { return "selection_gap" }
      // V2.1-PAL-45: after another client's activation during the commit, the app may show a sheet or panel.
      if let other = s.otherClient { return "other_client(\(other))" }
      guard h.request.valid, h.socket.connected else { return "request_gone" }
      guard controller.hasActiveClient, controller.dictationClientIdentity == (s.clientID ?? h.clientID) else {
        return "client_changed"
      }
      // Secure Input, a lost session, and the app in front; leaving marks the session.
      if let failure = localFocusFailure(s) { return failure.detail }
      guard s.leftDetail == nil || s.isOrigin(controller) else { return "left_app" }
      guard currentInputSourceID() == s.expectedSource else { return "input_source_changed" }
      let bundle = controller.cachedClientBundleID.flatMap { $0.isEmpty ? nil : $0 } ?? h.bundle
      guard matchesClient(bundle, for: s, freshActivation: true) else { return "client_bundle" }
      guard !isSecureInput(for: s) else { return "secure_input_os" }
      return nil
    }
    if let why = refusal() { return refused(why) }
    s.readingAtDeactivation = true
    let anchor = controller.deactivationAnchor(for: h.request.text)
    s.readingAtDeactivation = false
    // An ordinary path that stopped for these reads goes on, on the next turn, unless this writes.
    func resumeOrdinary() {
      guard s.yieldedToDeactivation else { return }
      s.yieldedToDeactivation = false
      DispatchQueue.main.async { [weak self] in self?.recoverLostController(s, h.request, h.socket, h.reply) }
    }
    guard let anchor else { resumeOrdinary(); return refused("caret_unreadable") }
    if let why = refusal() { resumeOrdinary(); return refused(why) }
    s.yieldedToDeactivation = false
    // Claimed before the write: no try, deactivation or retry of this commit writes again.
    s.insertCalled = true
    s.insertedAtDeactivation = true
    s.inserting = true
    handover = nil
    clearActivationWait()
    let receipt = controller.writeAtDeactivation(h.request.text, anchor: anchor, policy: s.hostPolicy)
    DeveloperLog.log("bridge", "written at deactivation \(h.ms(h.selected)) after selecting, held \(h.since(h.activated)), "
                     + "\(h.step): receipt \(receipt)")
    let reply = h.reply
    // Answer on the next turn, off the IMK call stack. A session ended meanwhile answers
    // insert_unconfirmed from `end`.
    DispatchQueue.main.async { [weak self] in
      guard let self, self.session === s, s.pendingReply != nil else { return }
      s.inserting = false
      if receipt == .arrived {
        self.completeCommitReply(s, ok: true, reason: "inserted", reasonDetail: nil, reply: reply)
      } else {
        self.completeCommitReply(s, ok: false, reason: "insert_unconfirmed",
                                 reasonDetail: "deactivation_\(receipt.detail ?? "unverified")", reply: reply)
      }
    }
  }

  /// The activation being settled, or, once settled, the client the ordinary path works with.
  private func isHandoverClient(_ h: Handover, _ controller: SquirrelInputController) -> Bool {
    guard session === h.session else { return false }
    if pendingSettledController === controller { return h.controller === controller }
    if let bound = h.session.controller { return bound === controller }
    return h.controller === controller && activationSettleWork == nil
  }

  private func handoverStep(_ step: String) {
    guard handover != nil else { return }
    handover?.step = step
    #if IMK_BRIDGE_TESTS
    testStep?(step)
    #endif
    if let h = handover { DeveloperLog.log("bridge", "\(step) \(h.since(h.activated)) after activation") }
  }

  private func matchingClient(_ s: Session) -> SquirrelInputController? {
    guard let live = activeController, live.hasActiveClient,
          accepts(live, for: s, freshActivation: lastActivationUptime >= s.request.issued),
          live === activeController, session === s else { return nil }
    return live
  }

  /// The transport may go away while an IMK call runs the event loop. A stale
  /// callback must never end the replacement session or answer a second time.
  private func canContinue(_ s: Session, _ request: IMKRequest, _ socket: IMKSocket, _ reply: @escaping Reply) -> Bool {
    guard session === s, s.pendingReply != nil, !s.insertedAtDeactivation else { return false }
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
    _ s: Session, _ request: IMKRequest, _ socket: IMKSocket, _ reply: @escaping Reply, reason: WaitReason,
    duration wanted: TimeInterval? = nil
  ) {
    guard canContinue(s, request, socket, reply) else { return }
    let rejected = reason == .editable ? s.clientID : nil
    let remaining = request.deadline - ProcessInfo.processInfo.systemUptime
    let duration = min(wanted ?? (reason == .selecting ? SelectionTries.wait : 0.18), remaining - 0.05)
    guard duration > 0 else {
      failAcquire(s, reason: "non_editable", detail: "activation_deadline", reply: reply)
      return
    }
    if reason == .selecting {
      // A source change may briefly activate an outer view before the editor.
      activationSettleDelay = 0.028
    }
    // Only the final text can go in when macOS takes the field back before the insert. A later
    // wait of the same commit keeps it.
    if reason == .selecting && request.operation == .commit {
      handover = Handover(session: s, request: request, socket: socket, reply: reply)
    } else if handover?.session !== s {
      handover = nil
    }
    settleRejectedClientID = rejected
    settleAllowSameAfterUptime = ProcessInfo.processInfo.systemUptime + 0.04
    let existing = reason == .selecting ? activeController : nil
    let existingID = existing?.dictationClientIdentity
    let activation = lastActivationUptime
    activationCallback = { [weak self, weak existing] activated in
      guard let self else { return }
      let entered = ProcessInfo.processInfo.systemUptime
      guard self.canContinue(s, request, socket, reply) else { return }
      let checking = ProcessInfo.processInfo.systemUptime
      let currentSource = self.currentInputSourceID()
      let checked = ProcessInfo.processInfo.systemUptime
      guard let source = currentSource, source == s.expectedSource else {
        self.failAcquire(s, reason: "focus_changed", detail: "input_source_changed", reply: reply)
        return
      }
      var live = activated
      var via = activated == nil ? "none" : self.activationVia
      // Only the last selection try may end without an activation of its own.
      let lastTry = reason != .selecting || (!s.selectionGap && s.selectionTry >= SelectionTries.count)
      // An app can keep its current editor across a layout switch. Never
      // revive a deactivated proxy or infer focus from a cached range.
      if live == nil, lastTry, let existing, let existingID, s.ownedSource == source,
         existing === self.activeController, existing.dictationClientIdentity == existingID,
         self.lastActivationUptime == activation, s.history == .none,
         s.isTargetEditor(existing.cachedClientBundleID ?? ""),
         existing.hasLiveDictationCaret(allowed: {
           self.lastActivationUptime == activation && s.history == .none && self.focusFailure(s, existing) == nil
             && request.valid && socket.connected && self.currentInputSourceID() == source
         }) {
        live = existing
        via = "existing"
      }
      // Activation may arrive after the timer or reenter either caret query.
      // Only the fresh binding can supersede a discarded query result.
      if live == nil, let bound = s.controller, s.boundFromFreshActivation,
         self.focusFailure(s, bound) == nil, self.currentInputSourceID() == source {
        live = bound
        via = "bound"
      }
      if live == nil && reason == .editable {
        live = self.activeController
        via = "active"
      }
      guard self.canContinue(s, request, socket, reply) else { return }
      if reason == .selecting, s.selectionTry > 0 {
        let ms = String(format: "%.1f ms", (ProcessInfo.processInfo.systemUptime - s.selectionStarted) * 1000)
        DeveloperLog.log("bridge", "selection try \(s.selectionTry)\(s.selectionGap ? " gap" : ""): "
                         + (live == nil ? "no activation" : "activation within \(ms)")
                         + " (via \(via), client \(live?.cachedClientBundleID ?? "-"))"
                         + String(format: "; callback %.1f ms after the wait ended, focus check %.1f ms, source check %.1f ms",
                                  (entered - self.activationCompleted) * 1000, (checking - entered) * 1000,
                                  (checked - checking) * 1000))
      }
      if live == nil, !lastTry {
        if s.selectionGap { self.selectionTry(s, request, socket, reply) }
        else { self.selectionGap(s, request, socket, reply) }
        return
      }
      guard let live else {
        // Preparation owns the source, not an editor. Until an editor arrives
        // the HUD owns the preview. Only a confirmed commit reports delivery.
        if reason == .selecting, request.operation == .prepare, s.history != .established,
           s.ownedSource == source, s.controller == nil, self.activeController == nil {
          s.prepared = true
          self.sendPendingReply(s, IMKReply(previousInputSource: s.previousSource), reply: reply)
          return
        }
        // Another client holding this input method is a change of target, not a missing editor.
        let lost = s.history == .established || self.activeController?.hasActiveClient == true
        let failure = reason == .editable ? "non_editable" : lost ? "focus_changed" : "no_client"
        // After several tries the companion does not try again itself.
        let detail = reason == .selecting && s.selectionTry > 1 ? "activation_tries" : "activation_timeout"
        self.failAcquire(s, reason: failure, detail: detail, reply: reply)
        return
      }
      self.finishAcquire(s, controller: live, request: request, socket: socket, reply: reply)
    }
    let timer = DispatchWorkItem { [weak self] in
      guard let self, self.session === s else { return }
      self.completeActivation(self.pendingSettledController, via: "timer")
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
    // Tells the app the dictation started from another input source.
    var failure = IMKReply.failure(reason, detail: detail)
    failure.previousInputSource = s.previousSource
    failure.otherClient = s.otherClient
    reply(failure)
  }

  private func completeCommitReply(_ s: Session, ok: Bool, reason: String, reasonDetail: String?, reply: @escaping Reply) {
    s.pendingReply = nil
    end(s, deferRestore: true)
    reply(IMKReply(ok: ok, reason: reason, reasonDetail: ok ? nil : reasonDetail, otherClient: ok ? nil : s.otherClient))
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
      if !s.isBound(to: live) {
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
    guard canContinue(s, request, socket, reply), !s.insertCalled else { return }
    handoverStep("acquiring")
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
    if request.operation == .prepare {
      s.prepared = true
      sendPendingReply(s, IMKReply(previousInputSource: s.previousSource, context: context(of: controller, s),
                                         corrections: corrections(controller, s)), reply: reply)
      return
    }

    let policy = s.hostPolicy
    handoverStep("reading")
    let result = controller.insertDictationText(request.text, policy: policy, beginWrite: { phase in
      #if IMK_BRIDGE_TESTS
      if phase == .insert { self.testStep?("write") }
      #endif
      // V2.1-PAL-53: the field is being let go and the deactivation decides about the write.
      guard !s.readingAtDeactivation else {
        s.yieldedToDeactivation = true
        return false
      }
      guard self.currentInputSourceID() == s.expectedSource else {
        s.focusLostDetail = "input_source_changed"
        s.ownedSource = nil
        return false
      }
      if phase == .insert {
        // Claim before anything else runs, so no deactivation can write as well.
        guard !s.insertCalled else { return false }
        s.insertCalled = true
        s.inserting = true
        self.handoverStep("insert")
        if self.handover?.session === s { self.handover = nil }
      }
      return true
    }) {
      self.focusFailure(s, controller) == nil && request.valid && socket.connected
    }
    guard session === s, !s.insertedAtDeactivation else { return }
    // Stopped for a deactivation that is reading the field: it writes, or resumes this path.
    if case .interrupted = result, s.yieldedToDeactivation { return }
    switch result {
    case .interrupted:
      recoverLostController(s, request, socket, reply)
    case .notEditable:
      if DeveloperLog.enabled {
        DeveloperLog.log("bridge", "not editable, round \(s.checkedEditability ? 2 : 1): \(liveTextState(controller))")
      }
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
        self?.acknowledge(s, request, socket, reply, controller, anchor, allowNextTurn: policy == .standard)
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
    _ controller: SquirrelInputController, _ anchor: DictationWrite.Anchor, allowNextTurn: Bool
  ) {
    guard session === s else { return }
    let policy = s.hostPolicy
    let source = s.expectedSource
    let receipt = anchor.receipt(by: controller, text: request.text, policy: policy) {
      // A manual source switch can precede its notification, even during
      // the synchronous calls to the editor. Never query a retired client.
      request.valid && socket.connected && self.focusFailure(s, controller) == nil
        && (policy != .webKit || self.currentInputSourceID() == source)
    }
    guard session === s else { return }
    if allowNextTurn && receipt != .arrived && request.valid && socket.connected && focusFailure(s, controller) == nil {
      // Chromium and Electron publish the new selection only after their page
      // handled the write. Re-read only the evidence, once, without blocking
      // or repeating the write.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
        self?.acknowledge(s, request, socket, reply, controller, anchor, allowNextTurn: false)
      }
      return
    }
    s.inserting = false
    guard request.valid, socket.connected else {
      s.pendingReply = nil
      end(s)
      return
    }
    // Only an answer that shows the text is missing warns the user.
    let secure = isSecureInput(for: s)
    // V2.1-PAL-45: after another client's activation during this commit, a write nothing confirms may
    // have gone into a sheet's or panel's client; the card says it can't confirm and keeps the text.
    if !secure, receipt == .unverified, let other = s.otherClient {
      completeCommitReply(s, ok: false, reason: "insert_unconfirmed",
                          reasonDetail: "other_client_unverified(\(other))", reply: reply)
      return
    }
    let ok = !secure && (receipt == .arrived || receipt == .unverified)
    completeCommitReply(s, ok: ok,
      reason: secure ? "secure_input" : receipt == .arrived ? "inserted" : ok ? "inserted_unverified" : "insert_unconfirmed",
      reasonDetail: secure ? "secure_input_os" : receipt.detail, reply: reply)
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
  func testAppDidActivate(pid: pid_t, bundle: String) {
    appDidActivate(pid: pid, bundle: bundle, active: true)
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
