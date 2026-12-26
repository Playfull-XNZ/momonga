import AppKit
import Carbon
import Foundation
import Security

extension Uninstaller {
  /// Everything this copy of 小飞鼠 installed for the current user.
  init() {
    self.init(home: FileManager.default.homeDirectoryForCurrentUser, app: Bundle.main.bundleURL,
              temporary: FileManager.default.temporaryDirectory, system: .live)
  }
}

extension Uninstaller.System {
  static let live = Uninstaller.System(
    leaveInputSources: { UninstallInputSources.leave() },
    listedInputSources: { InputMethodProbe.listedNow() },
    stopProcesses: { UninstallProcesses.stop([ReleaseVerifier.imeID, ReleaseVerifier.paletteID]) },
    loginItem: .live,
    deleteKeychainItems: {
      let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: Uninstaller.keychainService]
      for _ in 0..<100 {
        switch SecItemDelete(query as CFDictionary) {
        case errSecSuccess: continue
        case errSecItemNotFound: return true
        default: return false
        }
      }
      return false
    },
    removeDefaults: { domains in
      for domain in domains { UserDefaults.standard.removePersistentDomain(forName: domain) }
    },
    trash: { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
  )
}

/// Catalog reads stay scoped to Momonga's own bundles, as everywhere else in the app.
private enum UninstallInputSources {
  static func leave() -> Bool {
    InputMethodInstaller.onMain {
      let sources = ours()
      guard !sources.isEmpty else { return }
      // Never leave the user without a keyboard: move to their ASCII layout first.
      if let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
         let id = sourceID(current), sources.contains(where: { $0.id == id }),
         let fallback = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() {
        _ = TISSelectInputSource(fallback)
      }
      // The palette is put away first, as turning it off does.
      for entry in sources where entry.id == ReleaseVerifier.paletteID && flag(entry.source, kTISPropertyInputSourceIsSelected) {
        _ = TISDeselectInputSource(entry.source)
      }
      // Modes before their parent, as the input method does itself.
      for entry in sources.sorted(by: { $0.id.count > $1.id.count }) where enabled(entry.source) {
        _ = TISDisableInputSource(entry.source)
      }
    }
    // The catalog may confirm a little later.
    for _ in 0..<20 {
      if InputMethodInstaller.onMain({ !ours().contains { enabled($0.source) } }) { return true }
      usleep(100_000)
    }
    return false
  }

  private static func ours() -> [(id: String, source: TISInputSource)] {
    [ReleaseVerifier.imeID, ReleaseVerifier.paletteID].flatMap { bundle -> [(id: String, source: TISInputSource)] in
      let query = [kTISPropertyBundleID as String: bundle] as CFDictionary
      let rows = TISCreateInputSourceList(query, true)?.takeRetainedValue() as? [TISInputSource] ?? []
      return rows.compactMap { row in sourceID(row).map { (id: $0, source: row) } }
    }
  }

  private static func sourceID(_ source: TISInputSource) -> String? {
    guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
    return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
  }

  private static func enabled(_ source: TISInputSource) -> Bool { flag(source, kTISPropertyInputSourceIsEnabled) }

  private static func flag(_ source: TISInputSource, _ key: CFString) -> Bool {
    guard let raw = TISGetInputSourceProperty(source, key) else { return false }
    return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue())
  }
}

private enum UninstallProcesses {
  static func stop(_ bundleIDs: [String]) -> Bool {
    let apps = InputMethodInstaller.onMain { bundleIDs.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) } }
    let pids = apps.map(\.processIdentifier)
    func alive() -> [pid_t] { pids.filter { kill($0, 0) == 0 || errno != ESRCH } }
    InputMethodInstaller.onMain { apps.forEach { _ = $0.terminate() } }
    for _ in 0..<30 where !alive().isEmpty { usleep(100_000) }
    for pid in alive() { kill(pid, SIGKILL) }
    for _ in 0..<10 where !alive().isEmpty { usleep(100_000) }
    return alive().isEmpty
  }
}
