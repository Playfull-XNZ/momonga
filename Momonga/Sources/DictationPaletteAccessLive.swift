import Carbon
import Foundation

extension DictationPaletteAccess.Catalog {
  /// The palette installed in ~/Library/Input Methods. Only `requestEnable` can make macOS
  /// show its sheet, and only the settings button calls it.
  static let live = Self(
    installed: {
      let palette = InputMethodInstaller().paletteURL
      return FileManager.default.isExecutableFile(atPath: palette.appendingPathComponent("Contents/MacOS/MomongaDictation").path)
    },
    enabled: {
      guard let source = palette() else { return nil }
      guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsEnabled) else { return false }
      return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue())
    },
    register: { TISRegisterInputSource(InputMethodInstaller().paletteURL as CFURL) },
    requestEnable: {
      guard let source = palette() else { return Int32(paramErr) }
      return TISEnableInputSource(source)
    }
  )

  private static func palette() -> TISInputSource? {
    let query = [kTISPropertyBundleID as String: ReleaseVerifier.paletteID] as CFDictionary
    guard let list = TISCreateInputSourceList(query, true)?.takeRetainedValue() as? [TISInputSource],
          list.count == 1, let source = list.first,
          let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceCategory),
          Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String == kTISCategoryPaletteInputSource as String
    else { return nil }
    return source
  }
}
