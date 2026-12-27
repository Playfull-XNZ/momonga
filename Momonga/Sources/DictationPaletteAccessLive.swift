import Carbon
import Combine
import Foundation

extension DictationPaletteAccess {
  /// macOS's notice that the enabled input sources changed. The SDK has no notice for palette
  /// sources, and none was seen in the VM when the palette was turned on, so the row also looks
  /// again whenever the page appears and whenever 小飞鼠 becomes active. Observed so that it
  /// arrives while 小飞鼠 is in the background, each receipt logged (V2.1-PAL-42).
  static var sourcesChanged: AnyPublisher<Notification, Never> {
    notices(named: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String)) { devLog("palette", $0) }
      .receive(on: DispatchQueue.main)
      .eraseToAnyPublisher()
  }
}

extension DictationPaletteAccess.Catalog {
  /// The palette installed in ~/Library/Input Methods. Only `requestEnable` can make macOS
  /// show its sheet, and only the settings button calls it.
  static let live = Self(
    installed: {
      let palette = InputMethodInstaller().paletteURL
      return FileManager.default.isExecutableFile(atPath: palette.appendingPathComponent("Contents/MacOS/MomongaDictation").path)
    },
    enabled: {
      // On here is on. Off or unlisted may be this process's stale copy: a new process knows.
      // Only the wait for that process leaves the main thread.
      let here = enabledHere()
      devLog("palette", "this process: \(DictationPaletteAccess.describe(here))")
      if here == true { return true }
      return await InputMethodProbe.askPalette(fallback: here) { devLog("palette", "probe exit \($0.map(String.init) ?? "none")") }
    },
    register: {
      dispatchPrecondition(condition: .onQueue(.main))
      return TISRegisterInputSource(InputMethodInstaller().paletteURL as CFURL)
    },
    requestEnable: {
      devLog("palette", "sources for the bundle id: \(sourcesFound())")
      guard let source = palette() else { return Int32(paramErr) }
      return TISEnableInputSource(source)
    },
    log: { devLog("palette", $0) }
  )

  /// How many sources macOS lists for the palette's bundle id, and their categories.
  static func sourcesFound() -> String {
    dispatchPrecondition(condition: .onQueue(.main))
    let query = [kTISPropertyBundleID as String: ReleaseVerifier.paletteID] as CFDictionary
    let list = TISCreateInputSourceList(query, true)?.takeRetainedValue() as? [TISInputSource] ?? []
    let categories = list.map { source -> String in
      guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceCategory) else { return "none" }
      return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }
    return "\(list.count) [\(categories.joined(separator: ", "))]"
  }

  /// This process's view. Nil when the palette is not listed. Also the probe's answer.
  static func enabledHere() -> Bool? {
    guard let source = palette() else { return nil }
    guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsEnabled) else { return false }
    return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue())
  }

  private static func palette() -> TISInputSource? {
    // HIToolbox asserts the main queue; this names the caller instead (V2.1-PAL-17).
    dispatchPrecondition(condition: .onQueue(.main))
    let query = [kTISPropertyBundleID as String: ReleaseVerifier.paletteID] as CFDictionary
    guard let list = TISCreateInputSourceList(query, true)?.takeRetainedValue() as? [TISInputSource],
          list.count == 1, let source = list.first,
          let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceCategory),
          Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String == kTISCategoryPaletteInputSource as String
    else { return nil }
    return source
  }
}
