import Carbon
import Foundation

/// All catalog reads are scoped to Momonga. A mode can be "enabled" in an
/// otherwise disabled installation (notably Hans on macOS 27).
enum InputMethodActivation {
  static let bundleID = "app.momonga.inputmethod.Momonga"
  static let modeIDs = [bundleID + ".Hans", bundleID + ".Hant"]
  static let confirmationLimit: TimeInterval = 120

  enum Outcome {
    case enabled, cancelled, pending, notRegistered, rejected
    /// Enabled, but only a new process sees it there (`InputMethodProbe`).
    case outdated
  }

  private static func flag(_ source: TISInputSource, _ key: CFString) -> Bool? {
    guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
    return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue())
  }

  private struct Catalog {
    private var sources: [String: TISInputSource] = [:]

    init(includeDisabled: Bool) {
      let query = [kTISPropertyBundleID as String: bundleID]
      guard let rows = TISCreateInputSourceList(query as CFDictionary, includeDisabled)?
        .takeRetainedValue() as? [TISInputSource] else { return }
      for row in rows {
        guard let raw = TISGetInputSourceProperty(row, kTISPropertyInputSourceID) else { continue }
        let id = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
        guard id == bundleID || modeIDs.contains(id) else { continue }
        // During an upgrade both old and new records may be returned.
        if let previous = sources[id], flag(previous, kTISPropertyInputSourceIsEnabled) == true { continue }
        sources[id] = row
      }
    }

    var parent: TISInputSource? { sources[bundleID] }
    var primary: TISInputSource? { sources[modeIDs[0]] }
    var modes: [TISInputSource] { modeIDs.compactMap { sources[$0] } }
    var hasEnabledMode: Bool { modes.contains { flag($0, kTISPropertyInputSourceIsEnabled) == true } }
    var allModesDisabled: Bool {
      modeIDs.allSatisfy { id in
        sources[id].flatMap { flag($0, kTISPropertyInputSourceIsEnabled) } == false
      }
    }
    var parentEnabled: Bool? { parent.flatMap { flag($0, kTISPropertyInputSourceIsEnabled) } }
  }

  static var isRegistered: Bool {
    let catalog = Catalog(includeDisabled: true)
    return catalog.parent != nil && !catalog.modes.isEmpty
  }

  static var isEnabled: Bool {
    let catalog = Catalog(includeDisabled: false)
    return catalog.parentEnabled == true && catalog.hasEnabledMode
  }

  /// One of 小飞鼠's modes is the current input source.
  static var modeSelected: Bool {
    Catalog(includeDisabled: false).modes.contains { flag($0, kTISPropertyInputSourceIsSelected) == true }
  }

  /// Right after the user enabled 小飞鼠, make it the current input source so they can type
  /// at once. A mode that is already selected stays, so the user's own choice of script is
  /// kept. Nothing is selected while the parent is off. Returns whether a mode is current.
  @discardableResult
  static func selectAfterEnabling() -> Bool {
    let catalog = Catalog(includeDisabled: false)
    guard catalog.parentEnabled == true else { return false }
    let modes = catalog.modes.filter { flag($0, kTISPropertyInputSourceIsEnabled) == true }
    if modes.contains(where: { flag($0, kTISPropertyInputSourceIsSelected) == true }) { return true }
    for mode in modes where flag(mode, kTISPropertyInputSourceIsSelectCapable) == true {
      if TISSelectInputSource(mode) == noErr { return true }
    }
    return false
  }

  /// One instance per click. Retain no TIS references between observations.
  /// A return value of nil means wait for a notification or the next poll.
  struct Attempt {
    private let url: URL
    private var deadline: TimeInterval
    private var mayRegister = true
    private var lastParentEnabled: Bool?
    private enum Request { case parent, primary }
    private var requested: Request?

    init(at url: URL, now: TimeInterval) {
      self.url = url
      deadline = now + 5
    }

    mutating func advance(now: TimeInterval, onRequest: () -> Void = {},
                          requestParent: (TISInputSource) -> OSStatus) -> Outcome? {
      // Check before the deadline, including confirmation on the last tick.
      if isEnabled { return .enabled }
      if now >= deadline { return requested == nil ? .notRegistered : .pending }
      let catalog = Catalog(includeDisabled: true)
      guard let parent = catalog.parent else {
        // Do not register a second time if the catalog temporarily empties.
        if mayRegister {
          mayRegister = false
          if TISRegisterInputSource(url as CFURL) != noErr && !isRegistered { return .notRegistered }
        }
        return nil
      }
      mayRegister = false
      // Once enabled, removing the parent takes precedence over this attempt.
      guard let parentEnabled = catalog.parentEnabled else { return nil }
      if lastParentEnabled == true && !parentEnabled { return .pending }
      lastParentEnabled = parentEnabled
      guard !catalog.modes.isEmpty else { return nil }
      if !parentEnabled {
        guard requested == nil else { return nil }
        guard flag(parent, kTISPropertyInputSourceIsEnableCapable) == true else { return .rejected }
        requested = .parent
        deadline = now + confirmationLimit
        onRequest()
        return requestParent(parent) == noErr ? nil : .rejected
      }
      // A missing Hant row or flag can hide an existing Traditional selection.
      if requested != .primary, catalog.allModesDisabled, let primary = catalog.primary {
        guard flag(primary, kTISPropertyInputSourceIsEnableCapable) == true else { return .rejected }
        // The parent and its first mode share a single confirmation window.
        if requested == nil {
          deadline = now + confirmationLimit
          onRequest()
        }
        requested = .primary
        return TISEnableInputSource(primary) == noErr ? nil : .rejected
      }
      return nil
    }
  }
}
