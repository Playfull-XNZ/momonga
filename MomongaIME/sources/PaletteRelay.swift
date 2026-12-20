#if MOMONGA_PALETTE_PILOT
import Carbon
import Foundation
import os

/// Scope an already authorized character palette to one recording. This
/// doesn't register or enable a source, or change the current keyboard.
final class PaletteRelay {
  private var dismiss: (() -> Void)?
  private(set) var ready = true
  #if IMK_BRIDGE_TESTS
  static var testEnabled = false
  static var testSelected = false
  static var testSelections: [Bool] = []
  #endif

  static func open(for source: String) -> PaletteRelay? {
    #if IMK_BRIDGE_TESTS
    guard testEnabled, source == "com.apple.keylayout.ABC" else { return nil }
    let relay = PaletteRelay()
    if !testSelected {
      testSelected = true
      testSelections.append(true)
      relay.dismiss = { testSelected = false; testSelections.append(false) }
    }
    return relay
    #else
    guard !source.isEmpty, let keyboard = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let value = TISGetInputSourceProperty(keyboard, kTISPropertyInputSourceType),
          Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String == kTISTypeKeyboardLayout as String
    else { return nil }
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
      if relay.ready { relay.dismiss = { _ = TISDeselectInputSource(panel) } }
    }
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
      return result
    } catch {
      let ambiguous = sent && request.operation == .commit
      return .failure(ambiguous ? "insert_unconfirmed" : "focus_changed", detail: "palette_unavailable")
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
#endif
