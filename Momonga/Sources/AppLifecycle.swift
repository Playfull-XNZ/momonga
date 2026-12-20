import Foundation

/// What the settings window shows about the app's own lifecycle: the result of the last
/// update. Views observe this object and never touch the underlying system state.
@MainActor final class AppLifecycle: ObservableObject {
  static let shared = AppLifecycle()

  /// Shown once after an update or a rollback. Cleared when the window closes or the
  /// user checks for updates again.
  @Published private(set) var updateOutcome: AppUpdate.Outcome?

  func show(_ outcome: AppUpdate.Outcome) { updateOutcome = outcome }
  func dismissUpdateOutcome() { updateOutcome = nil }
}
