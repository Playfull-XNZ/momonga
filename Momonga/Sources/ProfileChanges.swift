import Foundation

// Changes to the whole profile: applying settings synced from another Mac,
// resetting everything to defaults and importing a backup.
extension DictationCoordinator {
  var readyForProfile: Bool {
    !isBusyForRestart && rimeDraft == rimeSnapshot && setupUpdates?.isBusy != true &&
      !changingIcon && !applyingConfiguration && store.settingsLoadError == nil
  }

  /// Returns what this Mac holds after applying the plan, or nil to try again later.
  /// A value this Mac cannot hold is reported back instead of being retried forever.
  func applyProfile(_ plan: ProfileSync.Plan, original: RimeSettingsSnapshot, terms: [String],
                    state: RimeConfigManager.SyncState) async -> (snapshot: RimeSettingsSnapshot, terms: [String])? {
    var next = plan.snapshot
    next.canEditWordGuard = original.canEditWordGuard
    var typing = next
    typing.appearance = original.appearance
    if typing != original || terms != plan.terms {
      if let setupUpdates, !(await setupUpdates.mayRestartNow()) { return nil }
    }
    let current = await Task.detached(priority: .utility) { [rimeConfig] in
      rimeConfig.syncState() == state && rimeConfig.loadSnapshot() == original
    }.value
    guard current, readyForProfile, rimeSnapshot == original, settings.personalTerms == terms else { return nil }
    if typing != original {
      applyingConfiguration = true
      let saved = await rimeConfig.saveAndReload(typing)
      applyingConfiguration = false
      guard saved else { return nil }
      let fresh = rimeConfig.loadSnapshot()
      rimeSnapshot = fresh
      guard rimeDraft == original else { return nil }
      rimeDraft = fresh
      guard readyForProfile, settings.personalTerms == terms else { return nil }
    }
    if original.appearance != next.appearance {
      rimeDraft.appearance = next.appearance
      guard flushAppearance() else { return nil }
    }
    if terms != plan.terms {
      updateSettings { $0.personalTerms = plan.terms }
      guard settings.personalTerms != terms else { return nil }
    }
    var applied = rimeSnapshot
    applied.canEditWordGuard = plan.snapshot.canEditWordGuard
    return (applied, settings.personalTerms)
  }

  enum ResetOutcome { case complete, failed, iconUnchanged }

  /// By default the reset stays on this Mac. `.allMacs` lets the next sync share it.
  func resetAllSettingsToDefaults(scope: ProfileScope = .thisMac) async -> ResetOutcome {
    guard !applyingConfiguration, !changingIcon, flushAppearance() else { return .failed }
    refreshInputIcon()
    return await Self.resetSettings(restore: { await self.restoreDefaultPreferences(scope: scope) }) {
      guard self.inputIcon == .zhong else { return true }
      return await self.setInputIcon(.momonga)
    }
  }

  // A signed component swap is separate from the backed-up settings transaction.
  static func resetSettings(restore: () async -> Bool, resetIcon: () async -> Bool) async -> ResetOutcome {
    guard await restore() else { return .failed }
    return await resetIcon() ? .complete : .iconUnchanged
  }

  private func restoreDefaultPreferences(scope: ProfileScope) async -> Bool {
    applyingConfiguration = true
    defer { applyingConfiguration = false }
    // Marked before any file changes, and still marked if the reset fails halfway.
    await profileSync.keepLocal(scope == .thisMac)
    cancelActiveSession()
    await termWriter?.value
    var fresh = AppSettings()
    fresh.hasCompletedOnboarding = settings.hasCompletedOnboarding
    fresh.onboardingStep = settings.onboardingStep
    fresh.personalTerms = settings.personalTerms
    fresh.momongaReleaseRepo = settings.momongaReleaseRepo
    fresh.persistHistoryToDisk = settings.persistHistoryToDisk
    var defaults = rimeConfig.inputDefaults(for: rimeSnapshot.target)
    // The all-schemes writer restores Ice emoji independently of Wanxiang.
    defaults.emojiEnabled = false
    guard await rimeConfig.saveAndReload(defaults, replacing: fresh, resetting: .all) else { return false }
    supersedePendingTyping()
    updateSettings { $0 = fresh }
    rimeSnapshot = rimeConfig.loadSnapshot()
    rimeDraft = rimeSnapshot
    // Again afterwards: a sync that was already running may have used the first mark.
    await profileSync.keepLocal(scope == .thisMac)
    return true
  }

  /// By default the imported settings and words stay on this Mac. `.allMacs` lets the next sync share them.
  func importConfiguration(_ preview: RimeConfigManager.BackupPreview,
                           scope: ProfileScope = .thisMac) async -> Result<Int, Error> {
    guard !applyingConfiguration else { return .failure(CocoaError(.userCancelled)) }
    guard flushAppearance() else { return .failure(CocoaError(.fileWriteUnknown)) }
    applyingConfiguration = true
    defer { applyingConfiguration = false }
    await profileSync.keepLocal(scope == .thisMac)
    cancelActiveSession()
    await termWriter?.value
    switch await rimeConfig.restoreBackup(preview) {
    case .failure(let error): return .failure(error)
    case .success(let result):
      supersedePendingTyping()
      if result.restoredAppSettings { reloadSettingsFromDisk() }
      else {
        rimeSnapshot = rimeConfig.loadSnapshot()
        rimeDraft = rimeSnapshot
      }
      await profileSync.keepLocal(scope == .thisMac)
      return .success(result.filesRestored)
    }
  }
}
