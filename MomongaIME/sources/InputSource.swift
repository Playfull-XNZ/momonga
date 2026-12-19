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
    var enabledModes = Set<InputMode>()
    for mode in InputMode.allCases {
      if let inputSource = liveSources[mode.rawValue],
         getBool(for: inputSource, key: kTISPropertyInputSourceIsEnabled) == true {
        enabledModes.insert(mode)
      }
      if enabledModes.count == InputMode.allCases.count {
        break
      }
    }
    return Array(enabledModes)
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
    if parentWasEnabled && !enabledInputModes.isEmpty && modes.isEmpty {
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
    let enabledInputModes = enabledModes()
    let modeToSelect = mode ?? .primary
    if !enabledInputModes.contains(modeToSelect) {
      if mode != nil {
        enable(modes: [modeToSelect])
        guard enabledModes().contains(modeToSelect) else { return }
      } else {
        print("Default method not enabled yet: \(modeToSelect.rawValue)")
        return
      }
    }
    for (mode, inputSource) in getInputSource(modes: [modeToSelect]) {
      if let enabled = getBool(for: inputSource, key: kTISPropertyInputSourceIsEnabled),
         let selectable = getBool(for: inputSource, key: kTISPropertyInputSourceIsSelectCapable),
         let selected = getBool(for: inputSource, key: kTISPropertyInputSourceIsSelected),
         enabled && selectable && !selected {
        let error = TISSelectInputSource(inputSource)
        print("Selection \(error == noErr ? "succeeds" : "fails") for input source: \(mode.rawValue)")
      } else {
        print("Failed to select \(mode.rawValue)")
      }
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

  private func getInputSource(modes: [InputMode]) -> [InputMode: TISInputSource] {
    let liveSources = fetchAllInputSources()
    var matchingSources = [InputMode: TISInputSource]()
    for mode in modes {
      if let inputSource = liveSources[mode.rawValue] {
        matchingSources[mode] = inputSource
      }
    }
    return matchingSources
  }

  private func getBool(for inputSource: TISInputSource, key: CFString!) -> Bool? {
    guard let enabledRef = TISGetInputSourceProperty(inputSource, key) else { return nil }
    let enabled = Unmanaged<CFBoolean>.fromOpaque(enabledRef).takeUnretainedValue()
    return CFBooleanGetValue(enabled)
  }
}
