import Carbon
import Foundation

// MARK: - Modifier keys

/// A modifier key on one side of the keyboard, or Fn. macOS reports each one in the modifier
/// flags it shares with every app, so they work as shortcuts without any permission. The raw
/// value is the key's virtual key code.
enum ModifierKey: UInt32, CaseIterable {
  // The order keycaps show them in: Fn, then ⌃⌥⇧⌘ as macOS menus do, left before right.
  case fn = 63
  case leftControl = 59, rightControl = 62
  case leftOption = 58, rightOption = 61
  case leftShift = 56, rightShift = 60
  case leftCommand = 55, rightCommand = 54

  /// The flag both sides share, and this side's own flag from IOLLEvent.h. Fn has only the shared one.
  var flags: (shared: CGEventFlags, side: UInt64) {
    switch self {
    case .fn: return (.maskSecondaryFn, 0)
    case .leftControl: return (.maskControl, 0x0001)
    case .rightControl: return (.maskControl, 0x2000)
    case .leftOption: return (.maskAlternate, 0x0020)
    case .rightOption: return (.maskAlternate, 0x0040)
    case .leftShift: return (.maskShift, 0x0002)
    case .rightShift: return (.maskShift, 0x0004)
    case .leftCommand: return (.maskCommand, 0x0008)
    case .rightCommand: return (.maskCommand, 0x0010)
    }
  }

  /// The same modifier on the other side. Fn has none.
  var otherSide: ModifierKey? { Self.allCases.first { $0 != self && $0.flags.shared == flags.shared } }

  /// The keys a flag sample shows down. A side's flag counts only together with the shared one.
  static func held(in flags: CGEventFlags) -> Set<ModifierKey> {
    Set(allCases.filter { key in
      flags.contains(key.flags.shared) && (key.flags.side == 0 || flags.rawValue & key.flags.side != 0)
    })
  }

  /// Keycap names: 左⌘ and 右⌥, or Fn.
  var name: String {
    switch self {
    case .fn: return "Fn"
    case .leftControl: return L("左⌃", "L⌃")
    case .rightControl: return L("右⌃", "R⌃")
    case .leftOption: return L("左⌥", "L⌥")
    case .rightOption: return L("右⌥", "R⌥")
    case .leftShift: return L("左⇧", "L⇧")
    case .rightShift: return L("右⇧", "R⇧")
    case .leftCommand: return L("左⌘", "L⌘")
    case .rightCommand: return L("右⌘", "R⌘")
    }
  }
}

// MARK: - Dictation shortcuts

/// A dictation shortcut: a key, modifier keys on their own, or a mouse button.
struct HotKeySpec: Hashable {
  enum Trigger: Hashable {
    /// A key by virtual key code. Carbon registers it, so the key stops doing anything else.
    case key(UInt32)
    /// Modifier keys held together with nothing else, side-specific. Watched, never consumed.
    case modifiers(Set<ModifierKey>)
    /// A mouse button other than the primary and secondary ones. Watched, never consumed.
    case mouse(Int)
  }

  var trigger: Trigger
  /// ⌃⌥⇧⌘ held with a key or mouse button, in Carbon's masks. Either side's key matches, as in menus.
  var carbonModifiers: UInt32 = 0
  /// Fn held with a key or mouse button.
  var fn = false

  init(_ trigger: Trigger, carbonModifiers: UInt32 = 0, fn: Bool = false) {
    self.trigger = trigger
    self.carbonModifiers = carbonModifiers
    self.fn = fn
  }

  /// The shape every version saves: a key code and Carbon modifiers. A modifier key with nothing
  /// else, such as Fn or right ⌥, is that key on its own.
  init(keyCode: UInt32, carbonModifiers: UInt32, fn: Bool = false) {
    if carbonModifiers == 0, !fn, let key = ModifierKey(rawValue: keyCode) {
      self.init(.modifiers([key]))
    } else {
      self.init(.key(keyCode), carbonModifiers: carbonModifiers, fn: fn)
    }
  }

  /// Fn on its own, as dictation apps do.
  static let defaultSpec = fnSpec
  /// The default until 2.0.2. Anyone who has it keeps it.
  static let controlOptionD = HotKeySpec(keyCode: UInt32(kVK_ANSI_D), carbonModifiers: UInt32(controlKey | optionKey))
  static let fnSpec = HotKeySpec(.modifiers([.fn]))
  static let rightOptionSpec = HotKeySpec(.modifiers([.rightOption]))
  static let rightCommandSpec = HotKeySpec(.modifiers([.rightCommand]))

  /// The key Carbon registers. Only key shortcuts have one.
  var keyCode: UInt32? {
    if case .key(let code) = trigger { return code }
    return nil
  }

  /// ⌃⌥⇧⌘ in modifier flags, in Carbon's masks.
  static func carbonModifiers(_ flags: CGEventFlags) -> UInt32 {
    let masks: [(CGEventFlags, Int)] = [(.maskControl, controlKey), (.maskAlternate, optionKey),
                                         (.maskShift, shiftKey), (.maskCommand, cmdKey)]
    return masks.reduce(0) { flags.contains($1.0) ? $0 | UInt32($1.1) : $0 }
  }

  /// A mouse shortcut matches the button with exactly its modifiers held.
  func matches(button: Int, flags: CGEventFlags) -> Bool {
    trigger == .mouse(button) && carbonModifiers == Self.carbonModifiers(flags)
      && fn == flags.contains(.maskSecondaryFn)
  }

  /// Every modifier key, Fn, the key and the mouse button count once.
  var keyCount: Int {
    if case .modifiers(let keys) = trigger { return keys.count }
    let modifiers = [controlKey, optionKey, shiftKey, cmdKey].filter { carbonModifiers & UInt32($0) != 0 }.count
    return modifiers + (fn ? 1 : 0) + 1
  }

  /// A shape a saved or imported shortcut may have. The recorder's rules in `refusal` are stricter
  /// and apply to new captures only, so a setup from an older version keeps working.
  var isWellFormed: Bool {
    guard carbonModifiers & ~UInt32(controlKey | optionKey | shiftKey | cmdKey) == 0 else { return false }
    switch trigger {
    case .key(let code):
      // Esc stays the key that cancels dictation. Fn + Esc would register plain Esc while Fn is held.
      let plainEscape = Int(code) == kVK_Escape && carbonModifiers == 0
      return code < 128 && ModifierKey(rawValue: code) == nil && Int(code) != kVK_CapsLock && !plainEscape
    case .modifiers(let keys): return (1...3).contains(keys.count) && carbonModifiers == 0 && !fn
    case .mouse(let button): return (2...31).contains(button)
    }
  }

  // MARK: What the recorder refuses

  /// Why the recorder turns a shortcut down: a key that types or that macOS needs on its own, a
  /// combination every app uses, or too many keys. Anything else is allowed, with a warning at most.
  enum Refusal: Equatable { case needsModifier, reserved, tooManyKeys }

  /// Keys that need a modifier: letters, digits and `, by ANSI key code.
  static let needsModifierKeys: Set<Int> = [
    kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I,
    kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
    kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z,
    kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8,
    kVK_ANSI_9, kVK_ANSI_Grave,
  ]
  /// Keys typing and macOS need when pressed alone.
  static let reservedAlone: Set<Int> = [
    kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter, kVK_Delete, kVK_Tab,
    kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
  ]
  /// Keys that are never part of a shortcut: Esc cancels, and Caps Lock reports no release.
  static let reservedAnywhere: Set<Int> = [kVK_Escape, kVK_CapsLock]
  /// Exact combinations apps and macOS use, by their ⌃⌥⇧⌘ modifiers. Either side's keys match.
  static let reservedCombinations: [UInt32: Set<Int>] = {
    let editing = [kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_A, kVK_ANSI_S, kVK_ANSI_Z, kVK_ANSI_Y,
                   kVK_ANSI_W, kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_F, kVK_ANSI_G]
    return [
      UInt32(cmdKey): Set(editing + [kVK_ANSI_H, kVK_Tab, kVK_Space, kVK_ANSI_Comma]),
      UInt32(cmdKey | shiftKey): [kVK_Tab],
      UInt32(controlKey): Set(editing + [kVK_Tab]),
      UInt32(controlKey | shiftKey): [kVK_Tab],
      UInt32(optionKey): [kVK_Tab, kVK_F4],
    ]
  }()

  var refusal: Refusal? {
    if case .key(let code) = trigger, Self.reservedAnywhere.contains(Int(code)) { return .reserved }
    if keyCount > 3 { return .tooManyKeys }
    guard case .key(let raw) = trigger, !fn else { return nil }
    let code = Int(raw)
    if carbonModifiers == 0 && Self.needsModifierKeys.contains(code) { return .needsModifier }
    if carbonModifiers == 0 && Self.reservedAlone.contains(code) { return .reserved }
    return Self.reservedCombinations[carbonModifiers]?.contains(code) == true ? .reserved : nil
  }

  /// The line the recorder shows for a refused shortcut.
  var refusalLine: String? {
    switch refusal {
    case .needsModifier: return L("\(displayString) 要配合修饰键", "\(displayString) needs a modifier key.")
    case .reserved: return L("这个快捷键系统要用，请换一个", "This shortcut is reserved. Try another.")
    case .tooManyKeys: return L("最多 3 个键", "Use 3 keys or fewer.")
    case nil: return nil
    }
  }

  /// The key does something by itself, so dictation takes that away: a key pressed alone or with
  /// only ⇧. The F-keys are quiet on their own and say nothing.
  var replacesKey: Bool {
    guard case .key(let code) = trigger, !fn, carbonModifiers & ~UInt32(shiftKey) == 0 else { return false }
    return !Self.functionKeys.keys.contains(Int(code))
  }

  // MARK: Names

  /// Keycaps from left to right: Fn and ⌃⌥⇧⌘ in the order macOS menus use, then the key or button.
  var keyParts: [String] {
    let modifiers = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
      .filter { carbonModifiers & UInt32($0.0) != 0 }.map(\.1)
    let prefix = (fn ? ["Fn"] : []) + modifiers
    switch trigger {
    case .key(let code): return prefix + [Self.keyName(for: code)]
    case .modifiers(let keys): return ModifierKey.allCases.filter(keys.contains).map(\.name)
    case .mouse(let button): return prefix + [Self.buttonName(button)]
    }
  }

  /// ⌃⌥D for a key with ⌃⌥⇧⌘, as macOS menus write it. Anything else joins with +, as in Fn+J and 左⌘+左⌥.
  var displayString: String {
    let parts = keyParts
    let menuStyle = keyCode != nil && parts.dropLast().allSatisfy { ["⌃", "⌥", "⇧", "⌘"].contains($0) }
    return parts.joined(separator: menuStyle ? "" : "+")
  }

  /// F-keys, arrows and the keys above them always carry the Fn flag, pressed with Fn or not.
  static let carriesFnFlag: Set<Int> = Set(functionKeys.keys).union([
    kVK_LeftArrow, kVK_RightArrow, kVK_DownArrow, kVK_UpArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
    kVK_ForwardDelete, kVK_Help,
  ])

  private static let functionKeys: [Int: String] = [
    kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
    kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13",
    kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
  ]

  private static let printedKeys: [Int: String] = [
    kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E", kVK_ANSI_F: "F",
    kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
    kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R",
    kVK_ANSI_S: "S", kVK_ANSI_T: "T", kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
    kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z", kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
    kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
    kVK_ANSI_Grave: "`", kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_LeftBracket: "[",
    kVK_ANSI_RightBracket: "]", kVK_ANSI_Backslash: "\\", kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'",
    kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/", kVK_ISO_Section: "§", kVK_JIS_Yen: "¥",
    kVK_JIS_Underscore: "_", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
    kVK_Escape: "Esc", kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "PgUp", kVK_PageDown: "PgDn",
    kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Help: "Help",
    kVK_JIS_Eisu: "英数", kVK_JIS_Kana: "かな",
  ]

  private static let keypadKeys: [Int: String] = [
    kVK_ANSI_Keypad0: "0", kVK_ANSI_Keypad1: "1", kVK_ANSI_Keypad2: "2", kVK_ANSI_Keypad3: "3",
    kVK_ANSI_Keypad4: "4", kVK_ANSI_Keypad5: "5", kVK_ANSI_Keypad6: "6", kVK_ANSI_Keypad7: "7",
    kVK_ANSI_Keypad8: "8", kVK_ANSI_Keypad9: "9", kVK_ANSI_KeypadDecimal: ".", kVK_ANSI_KeypadMultiply: "*",
    kVK_ANSI_KeypadPlus: "+", kVK_ANSI_KeypadMinus: "-", kVK_ANSI_KeypadDivide: "/", kVK_ANSI_KeypadEquals: "=",
    kVK_ANSI_KeypadClear: "Clear", kVK_ANSI_KeypadEnter: "Enter", kVK_JIS_KeypadComma: ",",
  ]

  /// A readable name for every key code. Letters keep their ANSI names whatever the layout.
  static func keyName(for code: UInt32) -> String {
    let code = Int(code)
    if let name = printedKeys[code] ?? functionKeys[code] { return name }
    if let key = keypadKeys[code] { return L("小键盘 \(key)", "Keypad \(key)") }
    if let modifier = ModifierKey(rawValue: UInt32(code)) { return modifier.name }
    switch code {
    case kVK_Space: return L("空格", "Space")
    case kVK_CapsLock: return "Caps Lock"
    case kVK_VolumeUp: return L("音量加", "Volume Up")
    case kVK_VolumeDown: return L("音量减", "Volume Down")
    case kVK_Mute: return L("静音", "Mute")
    case kVK_ContextualMenu: return L("菜单键", "Menu")
    default: return L("按键 \(code)", "Key \(code)")
    }
  }

  static func buttonName(_ button: Int) -> String {
    switch button {
    case 2: return L("鼠标中键", "Middle Button")
    case 3: return L("鼠标后退键", "Back Button")
    case 4: return L("鼠标前进键", "Forward Button")
    default: return L("鼠标键 \(button + 1)", "Mouse Button \(button + 1)")
    }
  }
}

// MARK: - Saved form

extension HotKeySpec: Codable {
  private enum CodingKeys: String, CodingKey { case keyCode, carbonModifiers, fn, modifierKeys, mouseButton }

  /// Settings from every version have keyCode and carbonModifiers. The other fields are optional.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let keyCode = try c.decode(UInt32.self, forKey: .keyCode)
    let modifiers = try c.decode(UInt32.self, forKey: .carbonModifiers)
    let fn = try c.decodeIfPresent(Bool.self, forKey: .fn) ?? false
    if let button = try c.decodeIfPresent(Int.self, forKey: .mouseButton) {
      self.init(.mouse(button), carbonModifiers: modifiers, fn: fn)
    } else if let codes = try c.decodeIfPresent([UInt32].self, forKey: .modifierKeys) {
      // A key this version doesn't know leaves an empty set, which the settings drop on their own.
      let keys = codes.compactMap(ModifierKey.init(rawValue:))
      self.init(.modifiers(keys.count == codes.count ? Set(keys) : []), carbonModifiers: modifiers, fn: fn)
    } else {
      self.init(keyCode: keyCode, carbonModifiers: modifiers, fn: fn)
    }
  }

  /// Writes keyCode and carbonModifiers for every shortcut, so older versions still read the file.
  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch trigger {
    case .key(let code):
      try c.encode(code, forKey: .keyCode)
    case .modifiers(let keys):
      let codes = ModifierKey.allCases.filter(keys.contains).map(\.rawValue)
      try c.encode(codes.first ?? 0, forKey: .keyCode)
      if codes.count > 1 { try c.encode(codes, forKey: .modifierKeys) }
    case .mouse(let button):
      // Not a key code, so older versions skip the shortcut instead of registering a key.
      try c.encode(UInt32(0xFFFF), forKey: .keyCode)
      try c.encode(button, forKey: .mouseButton)
    }
    try c.encode(carbonModifiers, forKey: .carbonModifiers)
    if fn { try c.encode(true, forKey: .fn) }
  }
}

// MARK: - Recorder

/// What the shortcut recorder makes of the keys and buttons pressed while it listens. Letting go
/// of modifier keys records the most that were held at once; a key or a side button records itself
/// with the modifiers held. Plain Esc cancels.
struct ShortcutCapture {
  enum Input {
    case flags(code: UInt16, flags: CGEventFlags)
    case key(code: UInt16, flags: CGEventFlags)
    case button(Int, flags: CGEventFlags)
  }
  enum Result: Equatable { case listening, record(HotKeySpec), refuse(HotKeySpec), cancel }

  /// The modifier keys held now, for live keycaps.
  private(set) var held: Set<ModifierKey> = []
  private var peak: Set<ModifierKey> = []
  /// A key or button went down while these modifiers were held, so they belonged to it.
  private var used = false

  mutating func handle(_ input: Input) -> Result {
    switch input {
    case .flags(let code, let flags):
      if Int(code) == kVK_CapsLock { return Self.check(HotKeySpec(.key(UInt32(code)))) }
      if held.isEmpty {
        peak = []
        used = false
      }
      held = ModifierKey.held(in: flags)
      if held.count > peak.count { peak = held }
      guard held.isEmpty, !peak.isEmpty, !used else { return .listening }
      return Self.check(HotKeySpec(.modifiers(peak)))
    case .key(let code, let flags):
      used = true
      // Fn+← arrives as Home, so a key that always carries the flag records without Fn.
      let fn = flags.contains(.maskSecondaryFn) && !HotKeySpec.carriesFnFlag.contains(Int(code))
      let spec = HotKeySpec(.key(UInt32(code)), carbonModifiers: HotKeySpec.carbonModifiers(flags), fn: fn)
      if Int(code) == kVK_Escape && spec.carbonModifiers == 0 && !fn { return .cancel }
      return Self.check(spec)
    case .button(let button, let flags):
      guard (2...4).contains(button) else { return .listening }
      used = true
      return Self.check(HotKeySpec(.mouse(button), carbonModifiers: HotKeySpec.carbonModifiers(flags),
                                   fn: flags.contains(.maskSecondaryFn)))
    }
  }

  /// A refusal says why. A shape no setting can hold, such as a key code past the keyboard's, is ignored.
  private static func check(_ spec: HotKeySpec) -> Result {
    if spec.refusal != nil { return .refuse(spec) }
    return spec.isWellFormed ? .record(spec) : .listening
  }
}
