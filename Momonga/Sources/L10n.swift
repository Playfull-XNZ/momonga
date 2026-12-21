import Foundation
import Observation

enum AppLanguage: String, Codable, CaseIterable, Identifiable {
  case system = "system"
  case zhHans = "zh-Hans"
  case en = "en"

  var id: String { rawValue }
}

/// Lightweight, thread-safe, live-reactive bilingual localization engine (Chinese + English).
/// Follows macOS system language by default (`Bundle.main.preferredLocalizations`),
/// with optional CLI `--lang en|zh-Hans` override and in-app language switcher.
///
/// Every `L()` in a SwiftUI body is an observed read of `isEnglish`, so a switch redraws each view
/// that shows text, not only the ones that observe this object. AppKit menus follow `revision`.
final class L10n: ObservableObject, Observable, @unchecked Sendable {
  static let shared = L10n()

  private let lock = NSLock()
  private let registrar = ObservationRegistrar()
  private var _preference: AppLanguage = .system
  private var _isEnglish: Bool = false

  @Published private(set) var revision: Int = 0

  var isEnglish: Bool {
    registrar.access(self, keyPath: \.isEnglish)
    return lock.withLock { _isEnglish }
  }

  var locale: Locale {
    Locale(identifier: isEnglish ? "en_US" : "zh_Hans_CN")
  }

  private init() {
    _isEnglish = Self.resolveIsEnglish(preference: .system)
  }

  func apply(preference: AppLanguage) {
    let nextIsEnglish = Self.resolveIsEnglish(preference: preference)
    let changed: Bool = lock.withLock {
      let didChange = (_preference != preference) || (_isEnglish != nextIsEnglish)
      _preference = preference
      _isEnglish = nextIsEnglish
      return didChange
    }
    if changed {
      let notify = { self.registrar.withMutation(of: self, keyPath: \.isEnglish) { self.revision &+= 1 } }
      if Thread.isMainThread { notify() } else { DispatchQueue.main.async(execute: notify) }
    }
  }

  private static func resolveIsEnglish(preference: AppLanguage) -> Bool {
    let args = CommandLine.arguments
    if let i = args.firstIndex(of: "--lang"), i + 1 < args.count {
      let arg = args[i + 1].lowercased()
      if arg.hasPrefix("en") { return true }
      if arg.hasPrefix("zh") { return false }
    }
    switch preference {
    case .en:
      return true
    case .zhHans:
      return false
    case .system:
      if let preferred = Bundle.main.preferredLocalizations.first?.lowercased() {
        return !preferred.hasPrefix("zh")
      }
      if let lang = Locale.preferredLanguages.first?.lowercased() {
        return !lang.hasPrefix("zh")
      }
      return false
    }
  }
}

/// Returns the active localized string (Simplified Chinese or English).
@inline(__always)
func L(_ zh: String, _ en: String) -> String {
  L10n.shared.isEnglish ? en : zh
}
