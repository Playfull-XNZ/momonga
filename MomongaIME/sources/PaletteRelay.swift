import Carbon
import Foundation
import os

/// Routes one dictation through the 小飞鼠听写 palette when another input source is selected.
/// Selecting a keyboard source from a process without key focus loses the race inside macOS
/// (the focused app sees the broadcast first and never activates 小飞鼠); a palette is synced
/// from that same broadcast, and the person's keyboard source never changes. This never
/// registers or enables a source: a palette that is not enabled is not used.
final class PaletteRelay {
  /// Same string as `PaletteSession.otherInputDetail`, which lives in the palette's process.
  static let otherInputDetail = "palette_other_input"
  private var dismiss: (() -> Void)?
  private(set) var ready = true
  /// Whether this macOS offers the palette. Tests replace it.
  static var supported: () -> Bool = { PaletteSupport.supported() }
  #if IMK_BRIDGE_TESTS
  static var testEnabled = false
  static var testSelected = false
  static var testSelections: [Bool] = []
  #endif

  /// Nil when the palette is not installed and enabled, or `source` is 小飞鼠 itself. Then the
  /// dictation takes the ordinary path.
  static func open(for source: String) -> PaletteRelay? {
    guard !source.isEmpty, !source.hasPrefix("app.momonga.inputmethod.Momonga.") else { return nil }
    // V2.1-PAL-39: below macOS 27.2 the ordinary path, also if the palette was somehow turned on.
    guard supported() else { return nil }
    #if IMK_BRIDGE_TESTS
    guard testEnabled else { return nil }
    let relay = PaletteRelay()
    testSelected = true
    testSelections.append(true)
    relay.dismiss = { testSelected = false; testSelections.append(false) }
    return relay
    #else
    let filter: [String: Any] = [
      kTISPropertyBundleID as String: IMKEndpoint.palette.identifier,
      kTISPropertyInputSourceCategory as String: kTISCategoryPaletteInputSource as String,
      kTISPropertyInputSourceIsEnabled as String: true
    ]
    guard let list = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource],
          list.count == 1, let panel = list.first,
          let selected = TISGetInputSourceProperty(panel, kTISPropertyInputSourceIsSelected) else { return nil }
    let relay = PaletteRelay()
    if !CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(selected).takeUnretainedValue()) {
      relay.ready = TISSelectInputSource(panel) == noErr
    }
    // Never left selected, also when an earlier session could not deselect it.
    if relay.ready { relay.dismiss = { _ = TISDeselectInputSource(panel) } }
    return relay
    #endif
  }

  func close() {
    let action = dismiss
    dismiss = nil
    action?()
  }

  // The next recording must not overtake cancellation of the preceding draft.
  private static let queue = DispatchQueue(label: "app.momonga.palette.relay", qos: .userInitiated)
  private let lock = NSLock()
  private var cancelled = false
  private var pending: IMKSocket?

  // A retired session keeps a single flag, never a socket, editor or text.
  struct Receipt {
    private let state = OSAllocatedUnfairLock(initialState: false)
    var needsConfirmation: Bool {
      get { state.withLock { $0 } }
      nonmutating set { state.withLock { $0 = newValue } }
    }
  }
  let receipt = Receipt()

  func forward(_ request: IMKRequest, caller: IMKSocket, reply: @escaping (IMKReply) -> Void) {
    Self.queue.async { [self] in
      let response = exchange(request, caller: caller)
      DispatchQueue.main.async { reply(response) }
    }
  }

  private func exchange(_ request: IMKRequest, caller: IMKSocket) -> IMKReply {
    guard request.valid, caller.connected else { return .failure("focus_changed", detail: "palette_cancelled") }
    var sent = false
    do {
      let peer = try IMKSocket()
      guard lock.withLock({
        if cancelled { return false }
        pending = peer
        return true
      }) else { return .failure("focus_changed", detail: "palette_cancelled") }
      let commit = request.operation == .commit
      let preview = request.operation == .preview || request.operation == .refreshPreview
      let watch = commit ? caller.cancelOnDisconnect(peer) : nil
      defer {
        watch?.cancel()
        lock.withLock { pending = nil }
      }
      let prior = receipt.needsConfirmation
      let result = try peer.exchange(request, endpoint: .palette) {
        sent = true
        // A lost receipt cannot rule out a draft or final text in the editor.
        if commit || (preview && !request.text.isEmpty) { receipt.needsConfirmation = true }
      }
      if preview && request.text.isEmpty && result.ok && result.reason.isEmpty {
        receipt.needsConfirmation = false
      } else if (commit && !result.ok && result.reason != "insert_unconfirmed") ||
                  (preview && result.reason == "preview_skipped") {
        receipt.needsConfirmation = prior
      }
      // The palette confirmed it took its live text back and wrote nothing since (V2.1-PAL-34).
      if !result.ok && result.reasonDetail == PaletteRelay.otherInputDetail { receipt.needsConfirmation = false }
      return result
    } catch {
      let ambiguous = sent && request.operation == .commit
      return .failure(ambiguous ? "insert_unconfirmed" : "focus_changed", detail: "palette_unavailable")
    }
  }

  /// After the session ended, the palette still answers whether it took its live text back.
  static func askAfterEnd(_ request: IMKRequest, _ reply: @escaping (IMKReply) -> Void) {
    queue.async {
      let result = (try? IMKSocket().exchange(request, endpoint: .palette, timeout: 0.5))
        ?? .failure("focus_changed", detail: "palette_unavailable")
      DispatchQueue.main.async { reply(result) }
    }
  }

  func cancel(_ id: UUID) {
    defer { close() }
    guard ready else { return }
    let peer = lock.withLock { cancelled = true; return pending }
    peer?.cancel()
    Self.queue.async {
      _ = try? IMKSocket().exchange(IMKRequest(operation: .restore, session: id), endpoint: .palette, timeout: 0.25)
    }
  }
}
