import Foundation

/// Selecting a card can prepare packages. Only a confirmed deployment
/// makes that scheme current, even if a previous build is still on disk.
struct PinyinPlan {
  enum Action: Equatable { case download, activate, proceed }
  var choice: PinyinScheme?
  var includeGrammar = false

  func selected(active: PinyinScheme?) -> PinyinScheme {
    choice ?? active ?? .wanxiang
  }

  func action(active: PinyinScheme?, installed: Bool) -> Action {
    guard installed else { return .download }
    return selected(active: active) == active ? .proceed : .activate
  }

  @MainActor mutating func choose(_ scheme: PinyinScheme, updater: WanxiangUpdateManager) {
    if let pending = updater.pendingScheme, pending != scheme, !updater.cancelSetup(pending) { return }
    if let choice, choice != scheme, !updater.cancelSetup(choice) { return }
    choice = scheme
    if !updater.installed(scheme) { updater.preload(scheme) }
    updater.lastSchemeFeedback = nil
  }
}
