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

final class PaletteSession {
  private final class Binding {
    let request: IMKRequest
    let editor: PaletteEditor
    let start: Int
    var lastPreview: TimeInterval
    var draft = ""
    var visible: IMKRequest.PreviewID?
    var processing = false
    var writing = false
    var submitted = false

    init(_ request: IMKRequest, _ editor: PaletteEditor, _ start: Int) {
      self.request = request
      self.editor = editor
      self.start = start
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
  func lostReply(_ request: IMKRequest, reason: String? = nil) -> IMKReply {
    if reason == "secure_input" { return .failure("secure_input") }
    if request.operation == .commit && accepted[request.session]?.mayHaveDraft == true {
      return .failure("insert_unconfirmed", detail: "palette_draft_interrupted")
    }
    return .failure(reason ?? "focus_changed", detail: "palette_session")
  }
  private var binding: Binding?
  var prepared: IMKRequest? { binding?.request }
  // Keep only the recording ID, expiry and retry safety. Retrying prepare
  // must never obtain another editor after an accepted binding.
  private var accepted: [UUID: Recording] = [:]
  private var lastPrepare: TimeInterval = 0
  private var activation: UInt64 = 0
  var onLoss: (IMKRequest.PreviewID) -> Void = { _ in }

  func activate(_ editor: PaletteEditor) {
    if active !== editor { invalidate() }
    active = editor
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

  func handle(_ req: IMKRequest, current: @escaping () -> String?, reply: @escaping (IMKReply) -> Void) {
    func failure(_ detail: String) -> IMKReply { .failure(current() ?? "focus_changed", detail: detail) }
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
      guard let editor = active else { reply(failure("palette_inactive")); return }
      let epoch = activation
      let bundle = editor.bundle
      guard bundle == req.bundle || (bundle == "com.apple.WebKit.WebContent"
        && ["com.apple.Safari", "com.apple.SafariTechnologyPreview"].contains(req.bundle)),
        active === editor, epoch == activation, current() == nil else {
        reply(failure("palette_client")); return
      }
      let position = editor.selection
      guard position.length == 0, position.location >= 0, position.location < NSNotFound,
            active === editor, epoch == activation, current() == nil else {
        reply(failure("palette_selection")); return
      }
      let mark = editor.mark
      guard mark.location == NSNotFound || mark.length == 0,
            epoch == activation, active === editor, req.valid, req.issued == lastPrepare, current() == nil else {
        reply(failure("palette_busy")); return
      }
      let next = Binding(req, editor, position.location)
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
        if current() == "secure_input" { reply(.failure("secure_input")); return }
        reply(verified ? IMKReply(reason: "inserted") : .failure("insert_unconfirmed", detail: "palette_receipt"))
      }
    default:
      reply(.failure("invalid_action"))
    }
  }
}
