//
//  InputSource.swift
//  Squirrel
//
//  Created by Leo Liu on 5/10/24.
//

import Foundation
import InputMethodKit

final class SquirrelInstaller {
  static let parentID = Bundle.main.bundleIdentifier ?? "app.momonga.inputmethod.Momonga"

  enum InputMode: String, CaseIterable {
    static let primary = Self.hans
    case hans = "app.momonga.inputmethod.Momonga.Hans"
    case hant = "app.momonga.inputmethod.Momonga.Hant"
  }
  private func fetchAllInputSources() -> [String: TISInputSource] {
    var result = [String: TISInputSource]()
    guard let sourceList = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource] else {
      return result
    }
    for inputSource in sourceList {
      guard let sourceIDRef = TISGetInputSourceProperty(inputSource, kTISPropertyInputSourceID) else { continue }
      let sourceID = Unmanaged<CFString>.fromOpaque(sourceIDRef).takeUnretainedValue() as String
      if let existing = result[sourceID], getBool(for: existing, key: kTISPropertyInputSourceIsEnabled) == true { continue }
      result[sourceID] = inputSource
    }
    return result
  }

  func enabledModes() -> [InputMode] {
    enabledModes(from: fetchAllInputSources())
  }

  private func enabledModes(from liveSources: [String: TISInputSource]) -> [InputMode] {
    guard let parent = liveSources[Self.parentID],
          getBool(for: parent, key: kTISPropertyInputSourceIsEnabled) == true else { return [] }
    return InputMode.allCases.filter { mode in
      guard let source = liveSources[mode.rawValue] else { return false }
      return getBool(for: source, key: kTISPropertyInputSourceIsEnabled) == true
    }
  }

  func register() {
    let liveSources = fetchAllInputSources()
    if liveSources[Self.parentID] != nil {
      let enabledInputModes = enabledModes(from: liveSources)
      print("Registered Momonga input sources: \(enabledInputModes.map { $0.rawValue })")
      return
    }
    TISRegisterInputSource(SquirrelApp.appDir as CFURL)
    print("Registered input source from \(SquirrelApp.appDir)")
  }

  func enable(modes: [InputMode] = []) {
    var liveSources = fetchAllInputSources()
    guard let parent = liveSources[Self.parentID] else { return }
    let parentWasEnabled = getBool(for: parent, key: kTISPropertyInputSourceIsEnabled) == true
    if !parentWasEnabled {
      let error = TISEnableInputSource(parent)
      print("Enable \(error == noErr ? "succeeds" : "fails") for input source: \(Self.parentID)")
      liveSources = fetchAllInputSources()
      guard let updated = liveSources[Self.parentID],
            getBool(for: updated, key: kTISPropertyInputSourceIsEnabled) == true else { return }
    }
    let enabledInputModes = enabledModes(from: liveSources)
    if !enabledInputModes.isEmpty && modes.isEmpty {
      print("Enabled Momonga input sources: \(enabledInputModes.map { $0.rawValue })")
      // Preserve manually enabled input modes.
      return
    }
    let modesToEnable = modes.isEmpty ? [.primary] : modes
    for mode in modesToEnable {
      if let inputSource = liveSources[mode.rawValue],
         getBool(for: inputSource, key: kTISPropertyInputSourceIsEnabled) != true {
        let error = TISEnableInputSource(inputSource)
        print("Enable \(error == noErr ? "succeeds" : "fails") for input source: \(mode.rawValue)")
      }
    }
  }

  func select(mode: InputMode? = nil) {
    var sources = fetchAllInputSources()
    var enabled = enabledModes(from: sources)
    if let mode, !enabled.contains(mode) {
      enable(modes: [mode])
      sources = fetchAllInputSources()
      enabled = enabledModes(from: sources)
    }
    let candidates = enabled.filter { mode == nil || mode == $0 }.compactMap { sources[$0.rawValue] }
    // An idempotent select must not change a user's active script.
    if candidates.contains(where: { getBool(for: $0, key: kTISPropertyInputSourceIsSelected) == true }) { return }
    for source in candidates where getBool(for: source, key: kTISPropertyInputSourceIsSelectCapable) == true {
      if TISSelectInputSource(source) == noErr { return }
    }
  }

  static func currentInputSourceID() -> String? {
    guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let idRef = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
    return Unmanaged<CFString>.fromOpaque(idRef).takeUnretainedValue() as String
  }

  func disable(modes: [InputMode] = []) {
    let liveSources = fetchAllInputSources()
    let modesToDisable = modes.isEmpty ? InputMode.allCases : modes
    for mode in modesToDisable {
      if let inputSource = liveSources[mode.rawValue],
         getBool(for: inputSource, key: kTISPropertyInputSourceIsEnabled) == true {
        let error = TISDisableInputSource(inputSource)
        print("Disable \(error == noErr ? "succeeds" : "fails") for input source: \(mode.rawValue)")
      }
    }
    if modes.isEmpty,
       let parent = liveSources[Self.parentID],
       getBool(for: parent, key: kTISPropertyInputSourceIsEnabled) == true {
      let error = TISDisableInputSource(parent)
      print("Disable \(error == noErr ? "succeeds" : "fails") for input source: \(Self.parentID)")
    }
  }

  private func getBool(for inputSource: TISInputSource, key: CFString!) -> Bool? {
    guard let enabledRef = TISGetInputSourceProperty(inputSource, key) else { return nil }
    let enabled = Unmanaged<CFBoolean>.fromOpaque(enabledRef).takeUnretainedValue()
    return CFBooleanGetValue(enabled)
  }
}
