import AppKit
import AVFoundation
import Carbon
import Foundation

/// This Mac as the developer edition describes it: at launch in the log, and as environment.json in
/// an export. Settings come without keys; AppSettings holds none.
@MainActor
enum DeveloperEnvironment {
  static func snapshot(settings: AppSettings) -> [String: Any] {
    var json = DeveloperArchive.machine
    json["edition"] = DeveloperArchive.shared.edition.rawValue
    json["language"] = Locale.preferredLanguages.first ?? ""
    json["app_language"] = settings.appLanguage.rawValue
    json["microphone_permission"] = "\(AudioRecorder.authorizationStatus().rawValue)"
    json["input_sources"] = enabledInputSources()
    json["microphones"] = AudioRecorder.availableInputDevices().map {
      ["name": $0.name, "built_in": $0.isBuiltIn, "bluetooth": $0.isBluetooth, "virtual": $0.isVirtual]
    }
    json["displays"] = NSScreen.screens.map {
      ["name": $0.localizedName, "size": "\(Int($0.frame.width))x\(Int($0.frame.height))", "scale": Double($0.backingScaleFactor)]
    }
    json["scheme"] = WanxiangUpdateManager.shared.activeScheme?.rawValue ?? ""
    json["on_device_models"] = QwenModelOption.catalog.map(\.id).filter { QwenLocalModelManager.shared.isInstalled($0) }
    if let data = try? JSONEncoder().encode(settings), let object = try? JSONSerialization.jsonObject(with: data) {
      json["settings"] = object
    }
    return json
  }

  static func enabledInputSources() -> [String] {
    let filter = [kTISPropertyInputSourceIsEnabled as String: true] as CFDictionary
    let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] ?? []
    return list.compactMap { source in
      TISGetInputSourceProperty(source, kTISPropertyInputSourceID).map {
        Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String
      }
    }
  }

  /// One line for the log at launch.
  static func line(settings: AppSettings) -> String {
    var json = snapshot(settings: settings)
    json["settings"] = nil
    return String(decoding: (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
  }

  /// The names and new values of settings that changed.
  static func changes(from old: AppSettings, to new: AppSettings) -> String? {
    func fields(_ s: AppSettings) -> [String: Any] {
      (try? JSONEncoder().encode(s)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }
    let before = fields(old), after = fields(new)
    let changed = after.keys.sorted().filter { key in
      guard let a = after[key] else { return false }
      return before[key].map { !(($0 as AnyObject).isEqual(a)) } ?? true
    }
    guard !changed.isEmpty else { return nil }
    return changed.map { "\($0)=\(after[$0].map { "\($0)" } ?? "")" }.joined(separator: " ")
  }
}
