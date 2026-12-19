import Foundation

/// The first press owns its release. Once locked, any configured shortcut can finish dictation.
enum DictationShortcutSession: Equatable {
  case idle
  case pressed(HotKeySpec, TriggerMode, TimeInterval)
  case locked

  enum Action: Equatable { case ignore, start, lock, finish, cancel }

  var handsFree: Bool {
    switch self {
    case .locked, .pressed(_, .toggle, _): return true
    default: return false
    }
  }

  mutating func press(_ key: HotKeySpec, mode: TriggerMode, now: TimeInterval) -> Action {
    switch self {
    case .idle:
      self = .pressed(key, mode, now)
      return .start
    case .pressed(let owner, _, let since) where owner == key && now - since >= 0.35:
      return .finish
    case .pressed: return .ignore
    case .locked: return .finish
    }
  }

  mutating func release(_ key: HotKeySpec, now: TimeInterval, hasText: Bool, cancelled: Bool) -> Action {
    guard case let .pressed(owner, mode, since) = self, owner == key else { return .ignore }
    if cancelled { return .cancel }
    let elapsed = now - since
    switch mode {
    case .hold: return (!owner.requiresHold && elapsed < 0.12 && !hasText) ? .cancel : .finish
    case .smart where elapsed >= 0.35: return .finish
    case .smart, .toggle:
      self = .locked
      return .lock
    }
  }
}
