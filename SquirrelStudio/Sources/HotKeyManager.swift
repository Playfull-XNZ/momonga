import AppKit
import Carbon
import Foundation

// Global HotKey manager (ZERO Input Monitoring, ZERO Accessibility permissions required).
// - Standard modifier+key combos and F-keys use Carbon RegisterEventHotKey.
// - Standalone modifiers (Fn / Globe, Right Option, Right Command) use NSEvent flagsChanged
//   monitors + an adaptive CGEventSource.flagsState(.combinedSessionState) fallback
//   (same zero-privilege API Squirrel uses).
final class HotKeyManager {
  private static let signature: OSType = 0x4D4D4741 // 'MMGA'
  private static let mainHotKeyID: UInt32 = 1
  private static let escapeHotKeyID: UInt32 = 2

  private static let modifierComboGuardDelay: TimeInterval = 0.045

  // Device-dependent lower-16-bit modifier masks from IOKit/hidsystem/IOLLEvent.h
  // Present in both CGEventFlags.rawValue and NSEvent.ModifierFlags.rawValue.
  private static let deviceLeftCommandMask: UInt64 = 0x0000_0008  // NX_DEVICELCMDKEYMASK
  private static let deviceRightCommandMask: UInt64 = 0x0000_0010 // NX_DEVICERCMDKEYMASK
  private static let deviceLeftOptionMask: UInt64 = 0x0000_0020   // NX_DEVICELALTKEYMASK
  private static let deviceRightOptionMask: UInt64 = 0x0000_0040  // NX_DEVICERALTKEYMASK

  private static let fnOtherCGFlags: CGEventFlags = [
    .maskCommand, .maskAlternate, .maskControl, .maskShift, .maskNumericPad
  ]
  private static let fnOtherNSFlags: NSEvent.ModifierFlags = [
    .command, .option, .control, .shift, .numericPad
  ]

  private static let rightOptionOtherCGFlags: CGEventFlags = [
    .maskCommand, .maskControl, .maskShift, .maskSecondaryFn, .maskNumericPad
  ]
  private static let rightOptionOtherNSFlags: NSEvent.ModifierFlags = [
    .command, .control, .shift, .function, .numericPad
  ]

  private static let rightCommandOtherCGFlags: CGEventFlags = [
    .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn, .maskNumericPad
  ]
  private static let rightCommandOtherNSFlags: NSEvent.ModifierFlags = [
    .option, .control, .shift, .function, .numericPad
  ]

  private enum ModifierSource {
    case localEvent
    case globalEvent
    case poll
  }

  private struct ModifierFlagState {
    let isTargetDown: Bool
    let otherFlagsDown: Bool
  }

  var onMainPressed: (() -> Void)?
  var onMainReleased: (() -> Void)?
  var onEscapePressed: (() -> Void)?

  private var handlerRef: EventHandlerRef?
  private var mainRef: EventHotKeyRef?
  private var escapeRef: EventHotKeyRef?
  private(set) var lastRegisterStatus: OSStatus = noErr

  // Standalone modifier tracking state (always mutated on main thread)
  private var activeStandaloneModifier: StandaloneModifierKind = .none
  private var localModifierMonitor: Any?
  private var globalModifierMonitor: Any?
  private var resignActiveObserver: NSObjectProtocol?
  private var modifierPollTimer: DispatchSourceTimer?
  private var modifierGraceWorkItem: DispatchWorkItem?
  private var verifiedGlobalModifiers: [StandaloneModifierKind] = []
  private var rawModifierDown = false
  private var modifierDownSource: ModifierSource?
  private var modifierPendingPress = false
  private var modifierActivePressed = false
  private var modifierSuppressedForCombo = false

  init() {
    installHandler()
  }

  deinit {
    unregisterMain()
    unregisterEscape()
    if let h = handlerRef {
      RemoveEventHandler(h)
      handlerRef = nil
    }
  }

  @discardableResult
  func registerMain(_ spec: HotKeySpec) -> OSStatus {
    unregisterMain()
    let modifierKind = spec.standaloneModifierKind
    if modifierKind != .none {
      startStandaloneModifierMonitors(for: modifierKind)
      lastRegisterStatus = noErr
      return noErr
    }
    let id = EventHotKeyID(signature: Self.signature, id: Self.mainHotKeyID)
    lastRegisterStatus = RegisterEventHotKey(
      spec.keyCode,
      spec.carbonModifiers,
      id,
      GetApplicationEventTarget(),
      0,
      &mainRef
    )
    return lastRegisterStatus
  }

  func unregisterMain() {
    stopStandaloneModifierMonitors()
    if let ref = mainRef {
      UnregisterEventHotKey(ref)
      mainRef = nil
    }
  }

  // Temporarily captures Escape ONLY while recording is active, then immediately unregisters.
  func registerTemporaryEscape() {
    guard escapeRef == nil else { return }
    let id = EventHotKeyID(signature: Self.signature, id: Self.escapeHotKeyID)
    _ = RegisterEventHotKey(
      UInt32(kVK_Escape),
      0,
      id,
      GetApplicationEventTarget(),
      0,
      &escapeRef
    )
  }

  func unregisterEscape() {
    if let ref = escapeRef {
      UnregisterEventHotKey(ref)
      escapeRef = nil
    }
  }

  // MARK: - Standalone Modifier Zero-Privilege Detector (Fn / Right Option / Right Command)

  private static func keyCode(for kind: StandaloneModifierKind) -> UInt16 {
    switch kind {
    case .fn: return UInt16(kVK_Function)
    case .rightOption: return UInt16(kVK_RightOption)
    case .rightCommand: return UInt16(kVK_RightCommand)
    case .none: return 0
    }
  }

  private static func evaluateCGFlags(
    _ flags: CGEventFlags,
    for kind: StandaloneModifierKind
  ) -> ModifierFlagState {
    let raw = flags.rawValue
    switch kind {
    case .fn:
      return ModifierFlagState(
        isTargetDown: flags.contains(.maskSecondaryFn),
        otherFlagsDown: !flags.intersection(fnOtherCGFlags).isEmpty
      )
    case .rightOption:
      let targetDown = (raw & deviceRightOptionMask) != 0
      let otherDown = (raw & deviceLeftOptionMask) != 0
        || !flags.intersection(rightOptionOtherCGFlags).isEmpty
      return ModifierFlagState(isTargetDown: targetDown, otherFlagsDown: otherDown)
    case .rightCommand:
      let targetDown = (raw & deviceRightCommandMask) != 0
      let otherDown = (raw & deviceLeftCommandMask) != 0
        || !flags.intersection(rightCommandOtherCGFlags).isEmpty
      return ModifierFlagState(isTargetDown: targetDown, otherFlagsDown: otherDown)
    case .none:
      return ModifierFlagState(isTargetDown: false, otherFlagsDown: false)
    }
  }

  private static func evaluateNSFlags(
    _ flags: NSEvent.ModifierFlags,
    for kind: StandaloneModifierKind
  ) -> ModifierFlagState {
    let raw = UInt64(flags.rawValue)
    switch kind {
    case .fn:
      return ModifierFlagState(
        isTargetDown: flags.contains(.function),
        otherFlagsDown: !flags.intersection(fnOtherNSFlags).isEmpty
      )
    case .rightOption:
      let targetDown = (raw & deviceRightOptionMask) != 0
      let otherDown = (raw & deviceLeftOptionMask) != 0
        || !flags.intersection(rightOptionOtherNSFlags).isEmpty
      return ModifierFlagState(isTargetDown: targetDown, otherFlagsDown: otherDown)
    case .rightCommand:
      let targetDown = (raw & deviceRightCommandMask) != 0
      let otherDown = (raw & deviceLeftCommandMask) != 0
        || !flags.intersection(rightCommandOtherNSFlags).isEmpty
      return ModifierFlagState(isTargetDown: targetDown, otherFlagsDown: otherDown)
    case .none:
      return ModifierFlagState(isTargetDown: false, otherFlagsDown: false)
    }
  }

  private func startStandaloneModifierMonitors(for kind: StandaloneModifierKind) {
    resetModifierState()
    activeStandaloneModifier = kind

    // Seed if the target modifier is already held when registering so we don't misfire.
    let initialFlags = CGEventSource.flagsState(.combinedSessionState)
    if Self.evaluateCGFlags(initialFlags, for: kind).isTargetDown {
      rawModifierDown = true
      modifierDownSource = .poll
      modifierSuppressedForCombo = true
    }

    localModifierMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
      guard let self = self, self.activeStandaloneModifier == kind else { return event }
      if event.type == .keyDown {
        if self.rawModifierDown {
          self.suppressPendingModifierForCombo()
        }
        return event
      }
      self.handleFlagsChanged(keyCode: event.keyCode, modifierFlags: event.modifierFlags, source: .localEvent)
      return event
    }

    let targetKeyCode = Self.keyCode(for: kind)
    globalModifierMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
      let eventKeyCode = event.keyCode
      let eventFlags = event.modifierFlags
      DispatchQueue.main.async {
        guard let self = self, self.activeStandaloneModifier == kind else { return }
        if eventKeyCode == targetKeyCode && !self.verifiedGlobalModifiers.contains(kind) {
          self.verifiedGlobalModifiers.append(kind)
          self.stopModifierPollTimer()
        }
        self.handleFlagsChanged(keyCode: eventKeyCode, modifierFlags: eventFlags, source: .globalEvent)
      }
    }

    resignActiveObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didResignActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self = self,
            self.activeStandaloneModifier == kind,
            self.modifierDownSource == .localEvent else { return }
      let cgFlags = CGEventSource.flagsState(.combinedSessionState)
      if !Self.evaluateCGFlags(cgFlags, for: kind).isTargetDown {
        self.processModifierState(rawDown: false, otherFlagsDown: false, source: .localEvent)
      } else {
        self.modifierDownSource = .poll
        self.startModifierPollTimer()
      }
    }

    if !verifiedGlobalModifiers.contains(kind) {
      startModifierPollTimer()
    }
  }

  private func stopStandaloneModifierMonitors() {
    activeStandaloneModifier = .none
    stopModifierPollTimer()
    if let m = localModifierMonitor {
      NSEvent.removeMonitor(m)
      localModifierMonitor = nil
    }
    if let m = globalModifierMonitor {
      NSEvent.removeMonitor(m)
      globalModifierMonitor = nil
    }
    if let obs = resignActiveObserver {
      NotificationCenter.default.removeObserver(obs)
      resignActiveObserver = nil
    }
    resetModifierState()
  }

  private func startModifierPollTimer() {
    stopModifierPollTimer()
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25), leeway: .milliseconds(10))
    timer.setEventHandler { [weak self] in
      self?.pollCGModifierFlags()
    }
    timer.resume()
    modifierPollTimer = timer
  }

  private func stopModifierPollTimer() {
    modifierPollTimer?.cancel()
    modifierPollTimer = nil
  }

  private func resetModifierState() {
    modifierGraceWorkItem?.cancel()
    modifierGraceWorkItem = nil
    rawModifierDown = false
    modifierDownSource = nil
    modifierPendingPress = false
    modifierActivePressed = false
    modifierSuppressedForCombo = false
  }

  private func handleFlagsChanged(
    keyCode: UInt16,
    modifierFlags: NSEvent.ModifierFlags,
    source: ModifierSource
  ) {
    let kind = activeStandaloneModifier
    guard kind != .none else { return }
    let state = Self.evaluateNSFlags(modifierFlags, for: kind)
    let targetKeyCode = Self.keyCode(for: kind)

    // Ignore unrelated modifier events unless target modifier state changed or it is currently held.
    if keyCode != targetKeyCode && !rawModifierDown && !state.isTargetDown {
      return
    }
    processModifierState(rawDown: state.isTargetDown, otherFlagsDown: state.otherFlagsDown, source: source)
  }

  private func pollCGModifierFlags() {
    let kind = activeStandaloneModifier
    guard kind != .none else { return }
    // While an event monitor owns the active modifier hold, never let polling prematurely release it.
    if let src = modifierDownSource, src != .poll {
      return
    }
    let flags = CGEventSource.flagsState(.combinedSessionState)
    let state = Self.evaluateCGFlags(flags, for: kind)
    processModifierState(rawDown: state.isTargetDown, otherFlagsDown: state.otherFlagsDown, source: .poll)
  }

  private func suppressPendingModifierForCombo() {
    modifierSuppressedForCombo = true
    if modifierPendingPress {
      modifierPendingPress = false
      modifierGraceWorkItem?.cancel()
      modifierGraceWorkItem = nil
    }
  }

  private func processModifierState(rawDown newDown: Bool, otherFlagsDown: Bool, source: ModifierSource) {
    if newDown {
      if !rawModifierDown {
        // Transition: modifier up -> down
        rawModifierDown = true
        modifierDownSource = source
        if otherFlagsDown {
          modifierSuppressedForCombo = true
          return
        }
        modifierSuppressedForCombo = false
        modifierPendingPress = true
        modifierGraceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
          guard let self = self else { return }
          guard self.rawModifierDown, self.modifierPendingPress, !self.modifierSuppressedForCombo else { return }
          self.modifierPendingPress = false
          self.modifierActivePressed = true
          self.onMainPressed?()
        }
        modifierGraceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.modifierComboGuardDelay, execute: work)
      } else {
        // Still held: upgrade poll ownership if a real event monitor also reports it.
        if modifierDownSource == .poll && source != .poll {
          modifierDownSource = source
        }
        if otherFlagsDown {
          suppressPendingModifierForCombo()
        }
      }
    } else {
      guard rawModifierDown else { return }
      // Never let a fallback poll release an active event-monitor hold.
      if source == .poll && modifierDownSource != .poll {
        return
      }
      // Transition: modifier down -> up
      let wasActive = modifierActivePressed
      let wasCleanQuickTap = modifierPendingPress && !modifierSuppressedForCombo && !otherFlagsDown

      modifierGraceWorkItem?.cancel()
      modifierGraceWorkItem = nil
      rawModifierDown = false
      modifierDownSource = nil
      modifierPendingPress = false
      modifierActivePressed = false
      modifierSuppressedForCombo = false
      if verifiedGlobalModifiers.contains(activeStandaloneModifier) {
        stopModifierPollTimer()
      }

      if wasActive {
        onMainReleased?()
      } else if wasCleanQuickTap {
        onMainPressed?()
        onMainReleased?()
      }
    }
  }

  // MARK: - Carbon HotKey Handler

  private func installHandler() {
    var specs = [
      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
    ]
    let selfPtr = Unmanaged.passUnretained(self).toOpaque()
    InstallEventHandler(
      GetApplicationEventTarget(),
      { _, eventRef, userData -> OSStatus in
        guard let userData = userData, let eventRef = eventRef else {
          return OSStatus(eventNotHandledErr)
        }
        let mgr = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
        var hkID = EventHotKeyID()
        let err = GetEventParameter(
          eventRef,
          EventParamName(kEventParamDirectObject),
          EventParamType(typeEventHotKeyID),
          nil,
          MemoryLayout<EventHotKeyID>.size,
          nil,
          &hkID
        )
        guard err == noErr, hkID.signature == HotKeyManager.signature else {
          return OSStatus(eventNotHandledErr)
        }
        let kind = GetEventKind(eventRef)
        let hotKeyID = hkID.id
        DispatchQueue.main.async {
          if hotKeyID == HotKeyManager.mainHotKeyID {
            if kind == UInt32(kEventHotKeyPressed) {
              mgr.onMainPressed?()
            } else if kind == UInt32(kEventHotKeyReleased) {
              mgr.onMainReleased?()
            }
          } else if hotKeyID == HotKeyManager.escapeHotKeyID && kind == UInt32(kEventHotKeyPressed) {
            mgr.onEscapePressed?()
          }
        }
        return noErr
      },
      specs.count,
      &specs,
      selfPtr,
      &handlerRef
    )
  }
}
