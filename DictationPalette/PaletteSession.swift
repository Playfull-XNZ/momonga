import Foundation

/// A single UI-thread attachment. A different activation cannot inherit a draft.
protocol PaletteEditor: AnyObject {
  var bundle: String { get }
  var selection: NSRange { get }
  var mark: NSRange { get }
  func matches(_ text: String, at range: NSRange) -> Bool
  func preview(_ text: String)
  func insert(_ text: String)
}

/// Why the palette may not touch the editor now: secure input, another app in front, another
/// keyboard source. `detail` names the cause for the companion's message.
struct PaletteFailure: Equatable {
  let reason: String
  var detail: String? = nil
}

final class PaletteSession {
  /// The lock screen and the screen saver can take a palette activation (seen in a VM: a select
  /// while the screen was locked inserted into loginwindow). Never a dictation target.
  static let systemClients: Set<String> = [
    "com.apple.loginwindow", "com.apple.ScreenSaver.Engine", "com.apple.screensaver"
  ]

  private final class Binding {
    let request: IMKRequest
    let editor: PaletteEditor
    let start: Int
    /// The editor's bundle when the dictation was bound. Checked again before the insert.
    let bundle: String
    var lastPreview: TimeInterval
    var draft = ""
    var visible: IMKRequest.PreviewID?
    var processing = false
    var writing = false
    var submitted = false

    init(_ request: IMKRequest, _ editor: PaletteEditor, _ start: Int, bundle: String) {
      self.request = request
      self.editor = editor
      self.start = start
      self.bundle = bundle
      lastPreview = request.issued
    }
  }

  private weak var active: PaletteEditor?
  var hasEditor: Bool { active != nil }
  // A resigning editor may retain its composition as ordinary text. Never
  // offer to append the complete sentence blindly on top of that prefix.
  private struct Recording {
    let expires: TimeInterval
    var mayHaveDraft = false
  }
  func lostReply(_ request: IMKRequest, reason: PaletteFailure? = nil) -> IMKReply {
    if reason?.reason == "secure_input" { return .failure("secure_input", detail: "secure_input_os") }
    if request.operation == .commit && accepted[request.session]?.mayHaveDraft == true {
      return .failure("insert_unconfirmed", detail: "palette_draft_interrupted")
    }
    return .failure(reason?.reason ?? "focus_changed", detail: reason?.detail ?? "palette_session")
  }
  private var binding: Binding?
  var prepared: IMKRequest? { binding?.request }
  // Keep only the recording ID, expiry and retry safety. Retrying prepare
  // must never obtain another editor after an accepted binding.
  private var accepted: [UUID: Recording] = [:]
  private var lastPrepare: TimeInterval = 0
  private var activation: UInt64 = 0
  var onLoss: (IMKRequest.PreviewID) -> Void = { _ in }

  /// The latest activation is the client: a save panel activates twice (the app, then its panel
  /// service). A dictation that has not written anything yet follows it, once the new client
  /// shows the same app and an empty caret; anything else ends the dictation.
  func activate(_ editor: PaletteEditor) {
    guard active !== editor else { return }
    if let b = binding, b.draft.isEmpty, b.visible == nil, !b.processing, !b.writing, !b.submitted {
      active = editor
      activation &+= 1
      let epoch = activation
      // Never query a client inside its own activation.
      DispatchQueue.main.async { [weak self, weak b] in
        guard let self, let b, self.binding === b, self.active === editor, self.activation == epoch else { return }
        let position = editor.selection
        let mark = editor.mark
        guard self.binding === b, self.active === editor, self.activation == epoch,
              Self.accepts(client: editor.bundle, for: b.request),
              position.length == 0, position.location >= 0, position.location < NSNotFound,
              mark.location == NSNotFound || mark.length == 0 else {
          if self.binding === b { self.invalidate() }
          return
        }
        let next = Binding(b.request, editor, position.location, bundle: editor.bundle)
        next.lastPreview = b.lastPreview
        self.binding = next
      }
      return
    }
    invalidate()
    active = editor
  }

  /// The client may serve the app the dictation started in (Safari's pages report WebKit), and
  /// never the lock screen or screen saver.
  static func accepts(client: String, for request: IMKRequest) -> Bool {
    guard !systemClients.contains(client), !systemClients.contains(request.bundle) else { return false }
    return client == request.bundle || (client == "com.apple.WebKit.WebContent"
      && ["com.apple.Safari", "com.apple.SafariTechnologyPreview"].contains(request.bundle))
  }

  func deactivate(_ editor: PaletteEditor) {
    guard active === editor else { return }
    invalidate()
    active = nil
  }

  func invalidate() {
    activation &+= 1
    let lost = binding?.visible
    binding = nil
    if let lost { onLoss(lost) }
  }

  // The system can end a composition without withdrawing the connection.
  func compositionEnded(_ editor: PaletteEditor) {
    guard let b = binding, b.editor === editor, !b.writing, !b.submitted else { return }
    invalidate()
  }

  private func owns(_ b: Binding, valid: () -> Bool) -> Bool {
    guard valid() else { return false }
    let mark = b.editor.mark
    guard valid() else { return false }
    let selection = b.editor.selection
    guard valid() else { return false }
    if b.draft.isEmpty {
      return (mark.location == NSNotFound || mark.length == 0)
        && selection == NSRange(location: b.start, length: 0)
    }
    let span = NSRange(location: b.start, length: b.draft.utf16.count)
    guard mark == span,
          selection == span || selection == NSRange(location: NSMaxRange(span), length: 0) else { return false }
    return b.editor.matches(b.draft, at: span) && valid()
  }

  func handle(_ req: IMKRequest, current: @escaping () -> PaletteFailure?, reply: @escaping (IMKReply) -> Void) {
    func failure(_ detail: String) -> IMKReply {
      guard let cause = current() else { return .failure("focus_changed", detail: detail) }
      return cause.reason == "secure_input" ? .failure("secure_input", detail: "secure_input_os")
        : .failure(cause.reason, detail: cause.detail ?? detail)
    }
    guard req.valid else {
      if req.operation == .commit { reply(lostReply(req, reason: current())) }
      else { reply(.failure("focus_changed", detail: "expired")) }
      return
    }
    if req.operation == .prepare {
      let now = ProcessInfo.processInfo.systemUptime
      accepted = accepted.filter { $0.value.expires > now }
      guard accepted[req.session] == nil, req.issued > lastPrepare, req.pid > 0, !req.bundle.isEmpty, req.paletteSource?.isEmpty == false,
            current() == nil, binding?.submitted != true, binding?.processing != true else {
        reply(failure("palette_prepare")); return
      }
      lastPrepare = req.issued
      invalidate()
      guard !Self.systemClients.contains(req.bundle) else {
        reply(.failure("focus_changed", detail: "locked_screen")); return
      }
      // macOS activated nothing within the wait (`ActivationWait`).
      guard let editor = active else {
        reply(current().map { _ in failure("palette_inactive") } ?? .failure("no_client", detail: "activation_tries"))
        return
      }
      let epoch = activation
      let bundle = editor.bundle
      guard !Self.systemClients.contains(bundle) else {
        reply(.failure("focus_changed", detail: "locked_screen")); return
      }
      guard Self.accepts(client: bundle, for: req), active === editor, epoch == activation, current() == nil else {
        reply(failure("palette_client")); return
      }
      let position = editor.selection
      guard active === editor, epoch == activation, current() == nil else {
        reply(failure("palette_selection")); return
      }
      // A page or window without a text field reports no location.
      guard position.location >= 0, position.location < NSNotFound else {
        reply(.failure("non_editable", detail: "no_editable_range")); return
      }
      guard position.length == 0 else { reply(failure("palette_selection")); return }
      let mark = editor.mark
      guard mark.location == NSNotFound || mark.length == 0,
            epoch == activation, active === editor, req.valid, req.issued == lastPrepare, current() == nil else {
        reply(failure("palette_busy")); return
      }
      let next = Binding(req, editor, position.location, bundle: bundle)
      accepted[req.session] = Recording(expires: req.issued + 605)
      binding = next
      DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self, weak next] in
        if let next, self?.binding === next { self?.invalidate() }
      }
      reply(IMKReply(previousInputSource: req.paletteSource ?? ""))
      return
    }

    guard let b = binding, req.session == b.request.session, req.issued > b.request.issued,
          !b.processing, !b.submitted else { reply(lostReply(req, reason: current())); return }
    let valid = { [weak self] in
      self?.binding === b && self?.active === b.editor && req.valid && current() == nil
    }
    guard [.preview, .refreshPreview, .restore, .commit].contains(req.operation) else {
      reply(.failure("invalid_action")); return
    }
    guard b.start < NSNotFound - req.text.utf16.count else { reply(failure("palette_offset")); return }
    b.processing = true
    defer { b.processing = false }
    func setPreview(_ text: String) {
      b.writing = true
      defer { b.writing = false }
      b.editor.preview(text)
    }
    guard owns(b, valid: valid) else {
      if binding === b { invalidate() }
      reply(lostReply(req, reason: current())); return
    }
    switch req.operation {
    case .restore:
      if !b.draft.isEmpty {
        setPreview("")
        b.draft = ""
        if owns(b, valid: valid) { accepted[req.session]?.mayHaveDraft = false }
      }
      if binding === b { binding = nil }
      reply(IMKReply())
    case .preview, .refreshPreview:
      guard b.request.switchNow, req.issued > b.lastPreview else {
        reply(IMKReply(reason: "preview_skipped")); return
      }
      guard req.operation != .refreshPreview || b.visible != nil else {
        reply(IMKReply(reason: "preview_deferred")); return
      }
      b.lastPreview = req.issued
      if req.text != b.draft {
        let previous = b.draft
        // The editor may keep plain text and synchronously deactivate us
        // inside setMarkedText, before it returns a verifiable mark.
        if previous.isEmpty { accepted[req.session]?.mayHaveDraft = true }
        setPreview(req.text)
        guard valid() else {
          if binding === b { invalidate() }
          reply(failure("palette_preview_changed")); return
        }
        b.draft = req.text
        // A mark of the expected length may still contain the preceding
        // hypothesis. Only acknowledge a verified update.
        guard owns(b, valid: valid) else {
          b.draft = previous
          if owns(b, valid: valid) {
            if previous.isEmpty { accepted[req.session]?.mayHaveDraft = false }
            b.visible = nil
            reply(IMKReply(reason: "preview_deferred"))
          } else {
            if binding === b { invalidate() }
            reply(failure("palette_preview_changed"))
          }
          return
        }
        if b.draft.isEmpty { accepted[req.session]?.mayHaveDraft = false }
      }
      guard !b.draft.isEmpty else { b.visible = nil; reply(IMKReply()); return }
      b.visible = req.previewID
      reply(IMKReply())
    case .commit:
      guard !req.text.isEmpty else { reply(.failure("invalid_action")); return }
      // The client still serves the app the dictation was bound to.
      guard b.editor.bundle == b.bundle, valid() else {
        if binding === b { invalidate() }
        reply(lostReply(req, reason: current() ?? PaletteFailure(reason: "focus_changed", detail: "app_switched")))
        return
      }
      b.submitted = true
      b.visible = nil
      b.editor.insert(req.text)
      // Dispatch has consumed the only write. Even a disconnect here is
      // ambiguous and cannot authorize another insertion.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [self] in
        let span = NSRange(location: b.start, length: req.text.utf16.count)
        let verified = valid() && {
          let mark = b.editor.mark
          return (mark.location == NSNotFound || mark.length == 0) && valid()
            && b.editor.selection == NSRange(location: NSMaxRange(span), length: 0)
            && valid() && b.editor.matches(req.text, at: span) && valid()
        }()
        if binding === b { binding = nil }
        if current()?.reason == "secure_input" { reply(.failure("secure_input", detail: "secure_input_os")); return }
        reply(verified ? IMKReply(reason: "inserted") : .failure("insert_unconfirmed", detail: "palette_receipt"))
      }
    default:
      reply(.failure("invalid_action"))
    }
  }
}

/// A prepare waiting for macOS to activate the palette after the input method selected it. It
/// runs once activations have stopped for `settle` (a save panel activates twice), or at the
/// timeout, never on an activation's own call stack and never by polling.
final class ActivationWait {
  /// Measured from select to activation: 372 ms the first time ever, 200–340 ms after a restart,
  /// 60–70 ms otherwise, once 580 ms.
  static let limit: TimeInterval = 1.5
  static let settle: TimeInterval = 0.03
  private var waiting: DispatchWorkItem?
  private var settling: DispatchWorkItem?
  var isWaiting: Bool { waiting != nil }

  /// False when another prepare already waits; then `task` is not taken.
  func begin(timeout: TimeInterval, _ task: @escaping () -> Void) -> Bool {
    guard waiting == nil else { return false }
    let item = DispatchWorkItem(block: task)
    waiting = item
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.run(item) }
    return true
  }

  func activated(settle: TimeInterval = ActivationWait.settle) {
    guard let item = waiting else { return }
    settling?.cancel()
    let next = DispatchWorkItem { [weak self] in self?.run(item) }
    settling = next
    DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: next)
  }

  private func run(_ item: DispatchWorkItem) {
    guard waiting === item else { return }
    waiting = nil
    settling?.cancel()
    settling = nil
    item.perform()
  }
}
