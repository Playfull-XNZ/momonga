import AppKit
import Carbon
import InputMethodKit

/// The panel never receives keyboard events, opens Rime, or accesses the clipboard.
@objc(MomongaPaletteController)
final class MomongaPaletteController: IMKInputController, PaletteEditor {
  private static let session = PaletteSession()
  private static var awaitingEditor: DispatchWorkItem?
  private var target: IMKTextInput?
  private static let missing = NSRange(location: NSNotFound, length: 0)

  override func recognizedEvents(_ sender: Any!) -> Int { 0 }

  override func activateServer(_ sender: Any!) {
    let current = client() ?? (sender as? IMKTextInput)
    if target !== current { Self.session.deactivate(self) }
    target = current
    if current != nil {
      Self.session.activate(self)
      if let waiting = Self.awaitingEditor {
        Self.awaitingEditor = nil
        DispatchQueue.main.async(execute: waiting)
      }
    }
  }

  override func deactivateServer(_ sender: Any!) {
    Self.session.deactivate(self)
    target = nil
  }

  override func inputControllerWillClose() {
    Self.session.deactivate(self)
    target = nil
    super.inputControllerWillClose()
  }

  override func commitComposition(_ sender: Any!) {
    Self.session.compositionEnded(self)
  }

  var bundle: String { target?.bundleIdentifier() ?? "" }
  var selection: NSRange { target?.selectedRange() ?? Self.missing }
  var mark: NSRange { target?.markedRange() ?? Self.missing }
  func matches(_ text: String, at range: NSRange) -> Bool {
    guard let value = target?.attributedSubstring(from: range) else { return false }
    return value.length == range.length && value.string == text
  }
  func preview(_ text: String) {
    target?.setMarkedText(text, selectionRange: NSRange(location: text.utf16.count, length: 0),
                          replacementRange: Self.missing)
  }
  func insert(_ text: String) {
    target?.insertText(text, replacementRange: Self.missing)
  }

  private static func source() -> String? {
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let p = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
    return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
  }

  static func serve() throws -> DispatchSourceRead {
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
      // IMK may connect the editor just after the socket becomes ready.
      // Wait for activation once, without polling or blocking the UI thread.
      if req.operation == .prepare, !session.hasEditor, awaitingEditor == nil {
        let task = DispatchWorkItem { handle(req, socket, reply) }
        awaitingEditor = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
          if awaitingEditor === task {
            awaitingEditor = nil
            task.perform()
          }
        }
        return
      }
      handle(req, socket, reply)
    }
  }

  private static func handle(_ req: IMKRequest, _ socket: IMKSocket, _ reply: @escaping (IMKReply) -> Void) {
    let target = req.operation == .prepare ? req : session.prepared
    guard let target, target.session == req.session, let expected = target.paletteSource else {
      reply(session.lostReply(req, reason: IsSecureEventInputEnabled() ? "secure_input" : nil)); return
    }
    session.handle(req, current: {
      if IsSecureEventInputEnabled() { return "secure_input" }
      guard req.valid, socket.connected else { return "cancelled" }
      guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == target.pid,
            app.bundleIdentifier == target.bundle, source() == expected else { return "focus_changed" }
      return nil
    }, reply: reply)
  }
}

@main
enum MomongaDictation {
  static func main() {
    let app = NSApplication.shared
    let endpoint = IMKEndpoint.palette
    let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(endpoint.identifier)
    let lock = endpoint.acquireInstanceLock(in: cache)
    guard case .acquired = lock else { return }
    defer { lock.release() }
    guard Bundle.main.bundleIdentifier == endpoint.identifier,
          let name = Bundle.main.object(forInfoDictionaryKey: "InputMethodConnectionName") as? String,
          let server = IMKServer(name: name, bundleIdentifier: endpoint.identifier),
          let listener = try? MomongaPaletteController.serve() else { return }
    withExtendedLifetime((server, listener)) { app.run() }
    listener.cancel()
  }
}
