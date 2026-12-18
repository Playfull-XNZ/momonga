import AppKit
import Carbon
import InputMethodKit

final class SquirrelDictationBridge {
  private static let momongaPrefix = "app.momonga.inputmethod.Momonga."
  private static let squirrelHansID = "app.momonga.inputmethod.Momonga.Hans"
  private static let abcID = "com.apple.keylayout.ABC"
  private typealias Reply = (IMKReply) -> Void

  /// The main queue owns the previous input source and bound client identity.
  private final class Session {
    let request: IMKRequest
    let previousSource: String
    weak var controller: SquirrelInputController?
    var clientID: ObjectIdentifier?
    var switched = false
    var bounceSourceID: String?
    var prepared = false
    var committing = false
    var lastPreview: TimeInterval = 0
    var focusLost = false
    var expiry: DispatchWorkItem?
    var pendingReply: Reply?

    init(_ request: IMKRequest, previousSource: String) {
      self.request = request
      self.previousSource = previousSource
    }

    func bind(_ controller: SquirrelInputController) {
      self.controller = controller
      clientID = controller.dictationClientIdentity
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

  private var listener: DispatchSourceRead?
  private var activationObserver: NSObjectProtocol?
  private var latestPrepare: TimeInterval = 0
  private var session: Session?
  private(set) weak var activeController: SquirrelInputController?
  private var activationCallback: ((SquirrelInputController?) -> Void)?
  private var activationTimer: DispatchWorkItem?

  func start() {
    guard listener == nil else { return }
    IMKEndpoint.removeLegacyFiles()
    listener = try? IMKSocket.listenForRequests { [weak self] request, socket, reply in
      self?.handle(request, socket: socket, reply: reply)
    }
    #if !IMK_BRIDGE_TESTS
    activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] note in
      guard let s = self?.session,
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.processIdentifier != s.request.pid else { return }
      s.focusLost = true
    }
    #endif
  }

  func stop() {
    menuToggle = nil
    if let s = session { end(s) }
    if let observer = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    activationObserver = nil
    listener?.cancel()
    listener = nil
  }

  func controllerDidActivate(_ controller: SquirrelInputController, client: IMKTextInput?) {
    activeController = controller
    if let s = session, s.clientID != nil,
       s.controller !== controller || s.clientID != controller.dictationClientIdentity {
      s.focusLost = true
    }
    if controller.hasActiveClient { completeActivation(controller) }
  }

  func controllerDidDeactivate(_ controller: SquirrelInputController) {
    if session?.controller === controller { session?.focusLost = true }
    if activeController === controller { activeController = nil }
  }

  private func completeActivation(_ controller: SquirrelInputController?) {
    let callback = activationCallback
    activationCallback = nil
    activationTimer?.cancel()
    activationTimer = nil
    callback?(controller)
  }

  func controllerDidLoseFocus(_ controller: SquirrelInputController) {
    if session?.controller === controller { session?.focusLost = true }
  }

  private func end(_ s: Session) {
    guard session === s else { return }
    session = nil
    s.expiry?.cancel()
    activationCallback = nil
    activationTimer?.cancel()
    activationTimer = nil
    if let pending = s.pendingReply {
      s.pendingReply = nil
      pending(.failure("focus_changed"))
    }
    if let ctrl = s.controller, ctrl.dictationClientIdentity == s.clientID {
      ctrl.clearDictationMarkedText()
    }
    let current = currentInputSourceID() ?? ""
    if s.switched, !s.previousSource.isEmpty, current != s.previousSource,
       current.hasPrefix(Self.momongaPrefix) || current == Self.abcID || (s.bounceSourceID != nil && current == s.bounceSourceID) {
      _ = selectInputSource(id: s.previousSource)
    }
  }

  private func focusFailure(_ s: Session, _ controller: SquirrelInputController? = nil) -> String? {
    if let controller {
      guard controller.activeClientBundleID == s.request.bundle, controller === activeController,
            let id = controller.dictationClientIdentity else { return "focus_changed" }
      if let bound = s.clientID, bound != id || controller !== s.controller { return "focus_changed" }
    }
    guard session === s, !s.focusLost else { return "focus_changed" }
    #if IMK_BRIDGE_TESTS
    let target = IMKTestEnvironment.target
    let secure = IMKTestEnvironment.secure
    #else
    let app = NSWorkspace.shared.frontmostApplication
    let target = (app?.processIdentifier ?? 0, app?.bundleIdentifier ?? "")
    let secure = IsSecureEventInputEnabled()
    #endif
    if secure { return "secure_input" }
    guard target.0 > 0, target.0 == s.request.pid, !target.1.isEmpty, target.1 == s.request.bundle
    else { return "focus_changed" }
    return nil
  }

  private func handle(_ req: IMKRequest, socket: IMKSocket, reply: @escaping Reply) {
    guard listener != nil, req.valid, socket.connected else { return }
    if req.operation == .claimMenuToggle {
      guard let action = menuToggle, action.id == req.session,
            ProcessInfo.processInfo.systemUptime < action.deadline else {
        reply(.failure("invalid_action"))
        return
      }
      menuToggle = nil
      reply(IMKReply())
      return
    }
    if req.operation == .prepare {
      guard req.issued > latestPrepare else { reply(.failure("focus_changed")); return }
      latestPrepare = req.issued
      if let old = session { end(old) }
      let s = Session(req, previousSource: currentInputSourceID() ?? "")
      session = s
      let expiry = DispatchWorkItem { [weak self, weak s] in
        if let s { self?.end(s) }
      }
      s.expiry = expiry
      DispatchQueue.main.asyncAfter(deadline: .now() + 300, execute: expiry)
      if let failure = focusFailure(s) { end(s); reply(.failure(failure)); return }
      if !req.switchNow {
        if s.previousSource.hasPrefix(Self.momongaPrefix),
           let ctrl = activeController, ctrl.hasActiveClient, ctrl.activeClientBundleID == s.request.bundle {
          if let failure = focusFailure(s, ctrl) { end(s); reply(.failure(failure)); return }
          s.bind(ctrl)
          _ = ctrl.prepareForDictation()
        }
        s.prepared = true
        reply(IMKReply(previousInputSource: s.previousSource))
        return
      }
      acquire(s, request: req, socket: socket, reply: reply)
      return
    }

    guard let s = session, s.request.session == req.session else { reply(.failure("focus_changed")); return }
    if req.operation == .restore {
      end(s)
      reply(IMKReply())
      return
    }
    guard s.prepared, !s.committing else { reply(.failure("focus_changed")); return }
    if let failure = focusFailure(s) { end(s); reply(.failure(failure)); return }
    if req.operation == .preview {
      guard s.request.switchNow, req.issued > s.lastPreview, let controller = s.controller,
            focusFailure(s, controller) == nil, socket.connected, req.valid
      else { reply(.failure("focus_changed")); return }
      s.lastPreview = req.issued
      let updated = controller.updateDictationMarkedText(req.text) {
        self.focusFailure(s, controller) == nil && socket.connected && req.valid && !s.committing
      }
      reply(updated ? IMKReply() : .failure("focus_changed"))
      return
    }

    s.committing = true
    acquire(s, request: req, socket: socket, reply: reply)
  }

  private func acquire(_ s: Session, request: IMKRequest, socket: IMKSocket, reply: @escaping Reply) {
    s.pendingReply = reply
    let sendReply: Reply = { response in
      if s.pendingReply != nil {
        s.pendingReply = nil
        reply(response)
      }
    }
    let fail: (String) -> Void = { [weak self] reason in
      s.pendingReply = nil
      self?.end(s)
      reply(.failure(reason))
    }
    let finish: (SquirrelInputController?) -> Void = { [weak self] controller in
      guard let self, self.session === s else { return }
      guard request.valid, socket.connected else { s.pendingReply = nil; self.end(s); return }
      guard let controller else { fail("no_client"); return }
      if let failure = self.focusFailure(s, controller) { fail(failure); return }
      if s.clientID == nil {
        s.bind(controller)
        _ = controller.prepareForDictation()
      }
      let activationMs = Int((ProcessInfo.processInfo.systemUptime - request.issued) * 1000)
      if request.operation == .prepare {
        s.prepared = true
        sendReply(IMKReply(previousInputSource: s.previousSource, activationMs: activationMs))
        return
      }
      // Preparing composition and selecting a source can both re-enter IMK.
      // Check again immediately before submitting the dictated text.
      if let failure = self.focusFailure(s, controller) { fail(failure); return }
      guard request.valid, socket.connected else { s.pendingReply = nil; self.end(s); return }
      var failure: String?
      let result = controller.insertDictationText(request.text) {
        failure = self.focusFailure(s, controller)
        return failure == nil && request.valid && socket.connected
      }
      if let failure { fail(failure); return }
      let editable = result.rangeBefore.location != NSNotFound || result.rangeAfter.location != NSNotFound
      let ok = result.inserted && editable && result.clientBundleID != "com.apple.UserNotificationCenter"
      // Clear marked text and close the session synchronously before replying, then restore
      // the previous input source after a brief delay so the target app finishes committing.
      let restoreSource: String? = (s.switched && !s.previousSource.isEmpty) ? s.previousSource : nil
      let bounceSource = s.bounceSourceID
      s.switched = false
      s.pendingReply = nil
      self.end(s)
      reply(IMKReply(ok: ok, reason: ok ? "inserted" : "non_editable", activationMs: activationMs))
      if let previous = restoreSource {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
          guard let self, self.session == nil else { return }
          let current = self.currentInputSourceID() ?? ""
          if current != previous,
             current.hasPrefix(Self.momongaPrefix) || current == Self.abcID || (bounceSource != nil && current == bounceSource) {
            _ = self.selectInputSource(id: previous)
          }
        }
      }
    }
    if s.clientID != nil || (activeController?.hasActiveClient == true && activeController?.activeClientBundleID == s.request.bundle) {
      finish(activeController)
      return
    }

    let alreadySelected = currentInputSourceID()?.hasPrefix(Self.momongaPrefix) == true
    s.switched = true
    if alreadySelected {
      bounce(s, request: request, socket: socket, finish: finish)
    } else {
      selectAndWait(0.38) { [weak self] controller in
        if let controller { finish(controller) }
        else { self?.bounce(s, request: request, socket: socket, finish: finish) }
      }
    }
  }

  private func bounce(_ s: Session, request: IMKRequest, socket: IMKSocket,
                      finish: @escaping (SquirrelInputController?) -> Void) {
    guard focusFailure(s) == nil, request.valid, socket.connected else { finish(nil); return }
    if let target = selectNonMomongaInputSource(preferred: s.previousSource) {
      s.bounceSourceID = target
    }
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.session === s else { return }
      guard self.focusFailure(s) == nil, request.valid, socket.connected else { finish(nil); return }
      self.selectAndWait(0.90, completion: finish)
    }
    activationTimer = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
  }

  private func selectAndWait(_ duration: TimeInterval, completion: @escaping (SquirrelInputController?) -> Void) {
    activationCallback = completion
    let timer = DispatchWorkItem { [weak self] in self?.completeActivation(nil) }
    activationTimer = timer
    DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: timer)
    if selectBestMomongaInputSource() != noErr { completeActivation(nil) }
  }

  #if IMK_BRIDGE_TESTS
  private func currentInputSourceID() -> String? { Self.abcID }
  private func selectInputSource(id: String) -> OSStatus { noErr }
  private func selectNonMomongaInputSource(preferred: String) -> String? { Self.abcID }
  private func selectBestMomongaInputSource() -> OSStatus {
    IMKTestEnvironment.activate?()
    return noErr
  }
  #else
  private func selectNonMomongaInputSource(preferred: String) -> String? {
    if !preferred.isEmpty, !preferred.hasPrefix(Self.momongaPrefix), selectInputSource(id: preferred) == noErr {
      return preferred
    }
    if selectInputSource(id: Self.abcID) == noErr {
      return Self.abcID
    }
    let filter = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource] as CFDictionary
    guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else {
      return nil
    }
    for src in list {
      guard let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { continue }
      let id = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
      if !id.hasPrefix(Self.momongaPrefix), TISSelectInputSource(src) == noErr {
        return id
      }
    }
    return nil
  }

  private func selectBestMomongaInputSource() -> OSStatus {
    // Prefer enabled Hans mode, but fall back cleanly to any enabled Momonga mode (e.g. Hant-only users).
    if selectInputSource(id: Self.squirrelHansID) == noErr {
      return noErr
    }
    guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] else {
      return OSStatus(paramErr)
    }
    for src in list {
      guard let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { continue }
      let id = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
      if id.hasPrefix(Self.momongaPrefix) {
        let rc = TISSelectInputSource(src)
        if rc == noErr { return noErr }
      }
    }
    return OSStatus(paramErr)
  }

  // MARK: - Helpers

  private func currentInputSourceID() -> String? {
    guard let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let raw = TISGetInputSourceProperty(cur, kTISPropertyInputSourceID) else { return nil }
    return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
  }

  private func selectInputSource(id: String) -> OSStatus {
    let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
    guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource],
          let source = list.first else { return OSStatus(paramErr) }
    return TISSelectInputSource(source)
  }

  #endif
}
