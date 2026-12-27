import AppKit
import Carbon
import InputMethodKit

/// The panel never receives keyboard events, opens Rime, or accesses the clipboard.
@objc(MomongaPaletteController)
final class MomongaPaletteController: IMKInputController, PaletteEditor {
  private static let session = PaletteSession()
  private static let awaiting = ActivationWait()
  private static var lastActivation: TimeInterval = 0
  private var target: IMKTextInput?
  private static let missing = NSRange(location: NSNotFound, length: 0)

  override func recognizedEvents(_ sender: Any!) -> Int { 0 }

  override func activateServer(_ sender: Any!) {
    let current = client() ?? (sender as? IMKTextInput)
    if target !== current { Self.session.deactivate(self) }
    target = current
    if current != nil {
      Self.lastActivation = ProcessInfo.processInfo.systemUptime
      Self.session.activate(self)
      Self.awaiting.activated()
    }
  }

  // The field still holds the palette here, so the session can take its live text back.
  override func deactivateServer(_ sender: Any!) {
    Self.session.log("deactivate \(bundle)")
    Self.session.deactivate(self)
    target = nil
  }

  override func inputControllerWillClose() {
    Self.session.deactivate(self)
    target = nil
    super.inputControllerWillClose()
  }

  // The field asks to finish the composition: the live text is taken back, not committed.
  override func commitComposition(_ sender: Any!) {
    Self.session.log("commitComposition \(bundle)")
    Self.session.compositionEnded(self)
  }

  var bundle: String { target?.bundleIdentifier() ?? "" }
  var selection: NSRange { target?.selectedRange() ?? Self.missing }
  var mark: NSRange { target?.markedRange() ?? Self.missing }
  func matches(_ text: String, at range: NSRange) -> Bool {
    guard let value = target?.attributedSubstring(from: range) else { return false }
    return value.length == range.length && value.string == text
  }
  /// Nil only when the client refuses the read; a shorter or longer answer is returned as is.
  func text(at range: NSRange) -> String? {
    target?.attributedSubstring(from: range)?.string
  }
  func preview(_ text: String, replacing range: NSRange?) {
    target?.setMarkedText(text, selectionRange: NSRange(location: text.utf16.count, length: 0),
                          replacementRange: range ?? Self.missing)
  }
  func insert(_ text: String, replacing range: NSRange?) {
    target?.insertText(text, replacementRange: range ?? Self.missing)
  }

  static func source() -> String? {
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let p = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
    return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
  }

  static func serve() throws -> DispatchSourceRead {
    session.log = { line in DeveloperLog.log("palette", line) }
    session.secureInput = { IsSecureEventInputEnabled() }
    session.onLoss = { id in
      let token = id.lossToken
      DispatchQueue.global(qos: .userInitiated).async {
        DistributedNotificationCenter.default().postNotificationName(
          IMKRequest.previewLost, object: token, userInfo: nil, deliverImmediately: true)
      }
    }
    _ = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { note in
      guard let owner = session.prepared, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.processIdentifier != owner.pid else { return }
      session.invalidate()
    }
    _ = DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
    ) { _ in
      if let owner = session.prepared, owner.paletteSource != source() { session.invalidate() }
    }
    return try IMKSocket.listenForRequests(endpoint: .palette) { req, socket, reply in
      // The input method selects the palette just before it asks. Wait for the activation
      // itself, within the request's deadline.
      let now = ProcessInfo.processInfo.systemUptime
      let wait = min(ActivationWait.limit, req.deadline - now - 0.2)
      if req.operation == .prepare { DeveloperFiles.shared?.refresh() }
      if req.operation == .prepare, wait > 0 {
        // No activation yet: wait for it. Activations still arriving (a panel's second one): let
        // them settle, so the prepare sees every client.
        let settling = session.hasEditor && now - lastActivation < ActivationWait.settle
        if !session.hasEditor, awaiting.begin(timeout: wait, { handle(req, socket, reply) }) { return }
        if settling, awaiting.begin(timeout: wait, { handle(req, socket, reply) }) {
          awaiting.activated()
          return
        }
      }
      handle(req, socket, reply)
    }
  }

  private static func handle(_ req: IMKRequest, _ socket: IMKSocket, _ reply: @escaping (IMKReply) -> Void) {
    session.dispatch(req, secure: IsSecureEventInputEnabled(),
                     current: { target, expected in failure(target, expected, req, socket) }, reply: reply)
  }

  /// Checked before every call to the client: macOS lets a palette write into a password
  /// field, so secure input is refused here. The app and process of the dictation's start
  /// must still be in front, with the same keyboard source.
  static func failure(_ target: IMKRequest, _ expected: String, _ req: IMKRequest, _ socket: IMKSocket) -> PaletteFailure? {
    if IsSecureEventInputEnabled() { return PaletteFailure(reason: "secure_input", detail: "secure_input_os") }
    guard req.valid, socket.connected else { return PaletteFailure(reason: "cancelled") }
    guard let app = NSWorkspace.shared.frontmostApplication else {
      return PaletteFailure(reason: "focus_changed", detail: "front_pid_mismatch")
    }
    guard app.processIdentifier == target.pid else { return PaletteFailure(reason: "focus_changed", detail: "front_pid_mismatch") }
    guard app.bundleIdentifier == target.bundle else {
      return PaletteFailure(reason: "focus_changed", detail: "front_bundle_mismatch")
    }
    guard source() == expected else { return PaletteFailure(reason: "focus_changed", detail: "input_source_changed") }
    return nil
  }
}

@main
enum MomongaDictation {
  /// The name macOS 27 derives for a third-party input method, "<bundle id>.Connection": it
  /// refuses any InputMethodConnectionName that isn't Apple's own (InputMethodKit's
  /// `+[IMKServer connectionNameFor:]`, read from 27.2). Info.plist carries the same string, so a
  /// macOS that honours the key ends at the same name (V2.1-PAL-38).
  static func connectionName(for bundleIdentifier: String) -> String { bundleIdentifier + ".Connection" }

  static func main() {
    let app = NSApplication.shared
    let endpoint = IMKEndpoint.palette
    let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(endpoint.identifier)
    let lock = endpoint.acquireInstanceLock(in: cache)
    guard case .acquired = lock else { return }
    defer { lock.release() }
    guard Bundle.main.bundleIdentifier == endpoint.identifier,
          let server = IMKServer(name: connectionName(for: endpoint.identifier), bundleIdentifier: endpoint.identifier),
          let listener = try? MomongaPaletteController.serve() else { return }
    // The developer edition logs the palette's decisions in the input method's log, never text.
    if DeveloperFiles.isDeveloperEdition {
      DeveloperFiles.shared = DeveloperFiles(root: FileManager.default.homeDirectoryForCurrentUser
        .appending(components: "Library", "Application Support", "Momonga", "Developer"))
    }
    withExtendedLifetime((server, listener)) { app.run() }
    listener.cancel()
  }
}
