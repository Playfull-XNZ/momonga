import Foundation

/// A single UI-thread attachment. A different activation cannot inherit a draft.
protocol PaletteEditor: AnyObject {
  var bundle: String { get }
  var selection: NSRange { get }
  var mark: NSRange { get }
  func matches(_ text: String, at range: NSRange) -> Bool
  /// The field's text in `range`, or nil when it can't be read.
  func text(at range: NSRange) -> String?
  /// `replacing` nil: the field's own choice (its mark, else its selection). TextEdit then puts
  /// the first mark after a selection instead of over it (VM, 2.0.27, G5 5/5), so the first write
  /// over a selection names it (V2.1-PAL-20).
  func preview(_ text: String, replacing range: NSRange?)
  func insert(_ text: String, replacing range: NSRange?)
}

extension PaletteEditor {
  func preview(_ text: String) { preview(text, replacing: nil) }
  func insert(_ text: String) { insert(text, replacing: nil) }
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
  /// AppKit's open and save panels run in this service (its own process). With a panel open,
  /// macOS activates the palette for the app and for the panel within milliseconds, in either
  /// order (VM, 2.0.25: TextEdit pid 400 and the service pid 599).
  static let panelService = "com.apple.appkit.xpc.openAndSavePanelService"
  /// Clients the ordinary path never binds either.
  static let neverClients: Set<String> = ["com.apple.UserNotificationCenter", "com.apple.controlcenter"]

  private final class Binding {
    let request: IMKRequest
    let editor: PaletteEditor
    let start: Int
    /// The length of the selection the dictation replaces, as the ordinary path does. Zero once
    /// live text has replaced it.
    var selected: Int
    /// The selected text the dictation replaces, kept in memory only (never logged) so a cancelled
    /// dictation can put it back (V2.1-PAL-21). Nil without a selection or when it can't be read.
    var original: String?
    /// The range the next write replaces when the field still shows the selection, else nil.
    var replacing: NSRange? { draft.isEmpty && selected > 0 ? NSRange(location: start, length: selected) : nil }
    /// The selection's length at prepare, kept after live text replaced it.
    let selectedAtStart: Int
    /// The editor's bundle when the dictation was bound. Checked again before the insert.
    let bundle: String
    var lastPreview: TimeInterval
    var draft = ""
    var visible: IMKRequest.PreviewID?
    var processing = false
    var writing = false
    var submitted = false

    init(_ request: IMKRequest, _ editor: PaletteEditor, _ start: Int, selected: Int = 0, bundle: String) {
      self.request = request
      self.editor = editor
      self.start = start
      self.selected = selected
      self.selectedAtStart = selected
      self.bundle = bundle
      lastPreview = request.issued
    }
  }

  private weak var active: PaletteEditor?
  var hasEditor: Bool { active != nil }
  /// Editors activated and not deactivated, oldest first. A prepare picks among them.
  private var activeEditors: [WeakEditor] = []
  private struct WeakEditor { weak var editor: PaletteEditor? }
  /// One line per decision for the developer edition's log. Never text: lengths and bundles.
  var log: (String) -> Void = { _ in }
  /// What became of a dictation's live text when the palette lost its field.
  enum DraftFate: Equatable { case removed, left }
  // A resigning editor may retain its composition as ordinary text. Never
  // offer to append the complete sentence blindly on top of that prefix.
  private struct Recording {
    let expires: TimeInterval
    var mayHaveDraft = false
    var draft: DraftFate?
    /// The field stopped answering for our live text while it was still the palette's field, and
    /// the live text was then verifiably removed (V2.1-PAL-34).
    var otherInput = false
  }
  /// The reply detail for that case. The input method's relay and the app trust it: nothing of
  /// this dictation is in the field.
  static let otherInputDetail = "palette_other_input"
  func draftFate(_ session: UUID) -> DraftFate? { accepted[session]?.draft }
  func lostReply(_ request: IMKRequest, reason: PaletteFailure? = nil) -> IMKReply {
    if reason?.reason == "secure_input" { return .failure("secure_input", detail: "secure_input_os") }
    if reason == nil, let record = accepted[request.session], record.otherInput, record.draft == .removed {
      return .failure("focus_changed", detail: Self.otherInputDetail)
    }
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
  /// Secure input: the palette writes no text then, so a replaced selection is not put back.
  var secureInput: () -> Bool = { false }

  /// The latest activation is the client: a save panel activates twice (the app, then its panel
  /// service). A dictation that has not written anything yet follows it, once the new client
  /// shows the same app and an empty caret; anything else ends the dictation.
  func activate(_ editor: PaletteEditor) {
    activeEditors.removeAll { $0.editor == nil || $0.editor === editor }
    activeEditors.append(WeakEditor(editor: editor))
    log("activate \(editor.bundle.isEmpty ? "no bundle" : editor.bundle)")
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
              Self.accepts(client: editor.bundle, for: b.request), Self.isField(position),
              mark.location == NSNotFound || mark.length == 0 else {
          self.log("activation ended the dictation: \(editor.bundle), \(Self.describe(position))")
          if self.binding === b { self.invalidate() }
          return
        }
        self.log("followed the latest activation: \(editor.bundle), \(Self.describe(position))")
        let next = Binding(b.request, editor, position.location, selected: position.length, bundle: editor.bundle)
        next.lastPreview = b.lastPreview
        next.original = position.length > 0 ? editor.text(at: position).flatMap { $0.utf16.count == position.length ? $0 : nil } : nil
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
    guard !systemClients.contains(client), !systemClients.contains(request.bundle),
          !neverClients.contains(client) else { return false }
    return client == request.bundle || client == panelService || (client == "com.apple.WebKit.WebContent"
      && ["com.apple.Safari", "com.apple.SafariTechnologyPreview"].contains(request.bundle))
  }

  /// A caret or a selection the dictation can replace. A window without a field reports none.
  static func isField(_ range: NSRange) -> Bool {
    range.location >= 0 && range.location < NSNotFound && range.length >= 0 && range.length < NSNotFound - range.location
  }

  static func describe(_ range: NSRange) -> String {
    guard range.location != NSNotFound else { return "no location" }
    return range.length == 0 ? "caret" : "selection \(range.length)"
  }

  /// Location and length only, never text: enough to tell a removed mark from one the field kept.
  static func position(_ range: NSRange) -> String {
    range.location == NSNotFound ? "none" : "\(range.location)+\(range.length)"
  }

  func deactivate(_ editor: PaletteEditor) {
    activeEditors.removeAll { $0.editor == nil || $0.editor === editor }
    // The field may lose the palette while a later activation is already the active one.
    if binding?.editor === editor || active === editor { invalidate() }
    if active === editor { active = nil }
  }

  /// Ends the dictation's hold on its field. Live text still in the field is taken back first,
  /// while the field still holds the palette (deactivateServer, commitComposition): left there,
  /// an editor keeps it as typed text or as a mark the next key loses.
  func invalidate() {
    activation &+= 1
    let b = binding
    binding = nil
    if let b { takeBack(b) }
    if let lost = b?.visible { onLoss(lost) }
  }

  /// Removes this dictation's live text, and only a mark that is verifiably that text, so nothing
  /// else in any field is touched. Without a replaced selection it writes no text, so secure input
  /// doesn't stop it: a password field never holds this mark. Over a selection, the selected text
  /// is put back in its place (V2.1-PAL-21); that is a write, so not under secure input. Records
  /// whether the field shows it as it was. The log has positions and lengths only, never text.
  private func takeBack(_ b: Binding) {
    guard !b.draft.isEmpty, !b.submitted else { return }
    let span = NSRange(location: b.start, length: b.draft.utf16.count)
    var removed = false
    if b.writing {
      log("live text: field went away inside a write, left")
    } else {
      let mark = b.editor.mark
      // V2.1-PAL-30: TextEdit puts the first mark after a selection it keeps (VM, 2.0.28 and
      // 2.0.29). Our mark there, with the selected text still in front of it, is ours too.
      let selectedSpan = NSRange(location: b.start, length: b.selectedAtStart)
      let beside = b.selectedAtStart > 0 && b.original != nil
        && mark == NSRange(location: NSMaxRange(selectedSpan), length: span.length)
        && b.editor.text(at: selectedSpan) == b.original
      let placed = mark == span || beside
      let at = beside ? mark : span
      // V2.1-PAL-24: a refused read (nil) of a mark exactly at our span is still ours: marked
      // text is the uncommitted composition of the active input source, and that is the palette.
      // A read that answers with other text or another length is not.
      let read = placed ? b.editor.text(at: at) : nil
      let ours = placed && (read == nil || read == b.draft)
      if !ours {
        let why = !placed ? "mark not at the expected span"
          : read!.utf16.count != span.length ? "read back \(read!.utf16.count) characters, a different length"
          : "same length, different text"
        log("live text \(b.draft.utf16.count) expected at \(Self.position(span)): the field no longer holds it as ours, left; "
            + "mark \(Self.position(mark)), selection \(Self.position(b.editor.selection)), \(why)")
      } else {
        if read == nil {
          log("live text \(b.draft.utf16.count) at \(Self.position(at)): text read refused, mark exactly at our span, treated as ours")
        }
        if beside {
          // Only our mark goes; the selected text was never replaced.
          b.writing = true
          b.editor.preview("")
          b.writing = false
          let after = b.editor.mark
          let secure = secureInput()
          removed = !secure && (after.location == NSNotFound || after.length == 0) && b.editor.text(at: selectedSpan) == b.original
          log("live text \(b.draft.utf16.count) at \(Self.position(at)) beside the selection of \(b.selectedAtStart) it didn't replace: "
              + "\(removed ? "removed, selection intact" : "not confirmed"), mark \(Self.position(after)), selection \(Self.position(b.editor.selection))"
              + (secure ? ", secure input" : ""))
        } else if let original = b.original, !original.isEmpty {
          if secureInput() {
            log("live text \(b.draft.utf16.count) at \(b.start) over a selection of \(original.utf16.count): secure input, left")
          } else {
            b.writing = true
            b.editor.insert(original, replacing: span)
            b.writing = false
            let after = b.editor.mark
            let back = NSRange(location: b.start, length: original.utf16.count)
            removed = (after.location == NSNotFound || after.length == 0) && b.editor.matches(original, at: back)
            log("live text \(b.draft.utf16.count) at \(b.start) replaced by the selection of \(original.utf16.count): "
                + "\(removed ? "put back" : "not confirmed"), mark \(Self.position(after)), selection \(Self.position(b.editor.selection))")
          }
        } else {
          b.writing = true
          b.editor.preview("")
          b.writing = false
          let after = b.editor.mark
          let selection = b.editor.selection
          // V2.1-PAL-31: under secure input the removal is still issued (it writes no text), but what
          // the field answers is no evidence: Safari, focus in a password field, answered mark 0+0
          // and selection 0+0 while our text stayed (VM, 2.0.29, G1b 5/5). Not confirmed.
          let secure = secureInput()
          // A selection that couldn't be read can't be put back: the field is not as it was.
          removed = !secure && (after.location == NSNotFound || after.length == 0) && selection == NSRange(location: b.start, length: 0)
            && b.selectedAtStart == 0
          // V2.1-PAL-35: TextEdit refuses the read and answers a caret one too far (1+0 in an empty
          // field, VM 2.0.30-2.0.32, 20 of 20 with no live text left). With the read refused, our
          // mark exactly at our span before the removal and an empty mark at its start right after
          // it prove the removal, unless the caret sits where a field that kept our text would put
          // it. No answer at all (none) proves nothing: TextEdit kept the text then (p229, p230).
          var byMark = false
          if !removed, read == nil, !secure, b.selectedAtStart == 0, after == NSRange(location: b.start, length: 0),
             selection.location != NSNotFound, selection.location != NSMaxRange(span) {
            removed = true
            byMark = true
          }
          log("live text \(b.draft.utf16.count) at \(b.start) taken back: \(removed ? "removed" : "not confirmed"), "
              + "mark \(Self.position(after)), selection \(Self.position(selection))"
              + (byMark ? ", read refused, confirmed by the mark" : "")
              + (b.selectedAtStart > 0 ? ", replaced selection unreadable" : "") + (secure ? ", secure input" : ""))
        }
      }
    }
    b.draft = ""
    accepted[b.request.session]?.draft = removed ? .removed : .left
    if removed { accepted[b.request.session]?.mayHaveDraft = false }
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
        && selection == NSRange(location: b.start, length: b.selected)
    }
    let span = NSRange(location: b.start, length: b.draft.utf16.count)
    guard mark == span,
          selection == span || selection == NSRange(location: NSMaxRange(span), length: 0) else { return false }
    return b.editor.matches(b.draft, at: span) && valid()
  }

  private func choose(_ latest: PaletteEditor, for req: IMKRequest) -> PaletteEditor {
    let editors = activeEditors.compactMap(\.editor)
    guard editors.count > 1 else { return latest }
    for editor in editors.reversed() where Self.accepts(client: editor.bundle, for: req) {
      let position = editor.selection
      log("candidate \(editor.bundle), \(Self.describe(position))")
      if Self.isField(position) { return editor }
    }
    return latest
  }

  /// Routes a request from the input method: a prepare, a call for the bound dictation, or a
  /// restore for a dictation whose field was already lost. That last one has no binding any more,
  /// only the record of its live text (V2.1-PAL-18: 2.0.26 answered it `palette_session`).
  func dispatch(_ req: IMKRequest, secure: @autoclosure () -> Bool,
                current: @escaping (_ target: IMKRequest, _ expected: String) -> PaletteFailure?,
                reply: @escaping (IMKReply) -> Void) {
    if req.operation == .restore, req.valid, binding?.request.session != req.session, accepted[req.session] != nil {
      handle(req, current: { nil }, reply: reply)
      return
    }
    let target = req.operation == .prepare ? req : prepared
    guard let target, target.session == req.session, let expected = target.paletteSource else {
      reply(lostReply(req, reason: secure() ? PaletteFailure(reason: "secure_input") : nil)); return
    }
    handle(req, current: { current(target, expected) }, reply: reply)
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
      guard let latest = active else {
        log("prepare: no activation")
        reply(current().map { _ in failure("palette_inactive") } ?? .failure("no_client", detail: "activation_tries"))
        return
      }
      // With a panel open, the app and the panel both activate the palette, in either order.
      // The client with a field is the one the person sees; the latest wins a tie.
      let editor = choose(latest, for: req)
      if editor !== latest { active = editor }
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
      guard Self.isField(position) else {
        log("prepare: \(bundle) has no field")
        reply(.failure("non_editable", detail: "no_editable_range")); return
      }
      let mark = editor.mark
      guard mark.location == NSNotFound || mark.length == 0,
            epoch == activation, active === editor, req.valid, req.issued == lastPrepare, current() == nil else {
        reply(failure("palette_busy")); return
      }
      let next = Binding(req, editor, position.location, selected: position.length, bundle: bundle)
      if position.length > 0, let text = editor.text(at: position), text.utf16.count == position.length { next.original = text }
      log("prepare: \(bundle), \(Self.describe(position))")
      accepted[req.session] = Recording(expires: req.issued + 605)
      binding = next
      DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self, weak next] in
        if let next, self?.binding === next { self?.invalidate() }
      }
      reply(IMKReply(previousInputSource: req.paletteSource ?? ""))
      return
    }

    // A restore takes the live text back wherever focus went, then says what became of it.
    if req.operation == .restore {
      if let b = binding, req.session == b.request.session {
        guard !b.processing, !b.submitted else { reply(lostReply(req, reason: current())); return }
        activation &+= 1
        binding = nil
        takeBack(b)
      }
      switch accepted[req.session]?.draft {
      case .left?: reply(.failure("draft_left", detail: "palette_draft_left"))
      default: reply(IMKReply(reason: "draft_cleared"))
      }
      log("restore: \(accepted[req.session]?.draft == .left ? "live text left" : "no live text left")")
      return
    }
    guard let b = binding, req.session == b.request.session, req.issued > b.request.issued,
          !b.processing, !b.submitted else { reply(lostReply(req, reason: current())); return }
    let valid = { [weak self] in
      self?.binding === b && self?.active === b.editor && req.valid && current() == nil
    }
    guard [.preview, .refreshPreview, .commit].contains(req.operation) else {
      reply(.failure("invalid_action")); return
    }
    guard b.start < NSNotFound - req.text.utf16.count else { reply(failure("palette_offset")); return }
    b.processing = true
    defer { b.processing = false }
    func setPreview(_ text: String) {
      b.writing = true
      defer { b.writing = false }
      b.editor.preview(text, replacing: b.replacing)
    }
    guard owns(b, valid: valid) else {
      // Still the palette's field, but no longer answering for our live text: other input took it
      // (Apple Pinyin composing, VM 2.0.32, 3/3). Only a confirmed removal says so.
      let stillOurs = valid()
      if binding === b { invalidate() }
      if stillOurs, accepted[req.session]?.draft == .removed { accepted[req.session]?.otherInput = true }
      reply(lostReply(req, reason: current())); return
    }
    switch req.operation {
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
        if previous.isEmpty {
          // V2.1-PAL-30: where the first mark landed, from one trial. Positions only.
          log("first live text \(req.text.utf16.count) expected at \(Self.position(NSRange(location: b.start, length: req.text.utf16.count))): "
              + "mark \(Self.position(b.editor.mark)), selection \(Self.position(b.editor.selection))")
        }
        guard valid() else {
          // The write was issued: take back what the field may now show.
          b.draft = req.text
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
            // V2.1-PAL-25: the write was issued and neither text verifies: what the field shows is
            // unknown, so the loss is judged against the new text (2.0.28: a mark after a TextEdit
            // selection was never looked at, and the card said nothing was inserted).
            b.draft = req.text
            if binding === b { invalidate() }
            reply(failure("palette_preview_changed"))
          }
          return
        }
        if b.draft.isEmpty { accepted[req.session]?.mayHaveDraft = false }
        // Verified live text replaced the selection, as the ordinary path's does.
        b.selected = 0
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
      b.editor.insert(req.text, replacing: b.replacing)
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
