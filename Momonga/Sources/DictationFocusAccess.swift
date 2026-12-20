import AppKit
import ApplicationServices
import Carbon

/// Optional, read-only input focus hints. Only InputMethodKit owns the draft and final insertion.
enum DictationFocusAccess {
  enum Scope { case none, selected, all }
  enum Focus { case editor, outside, secure, unknown }

  static var supported: Bool {
    #if compiler(<6.4.4)
    if #available(macOS 27.3, *) { return false }
    #endif
    return true
  }

  static var permissionName: String {
    if #available(macOS 27.3, *) { return L("系统与 App 保护覆盖", "System & App Protection Override") }
    if #available(macOS 27, *) { return L("设备控制和数据访问", "Device Control and Data Access") }
    return L("辅助功能", "Accessibility")
  }

  // A general trust check can succeed for access to just one app on macOS 27.3.
  static func scope() -> Scope {
    guard AXIsProcessTrusted() else { return .none }
    if #available(macOS 27.3, *) { return trusted() ? .all : .selected }
    return .all
  }

  private static func trusted(target: String? = nil, prompt: Bool = false) -> Bool {
    var options: [String: Any] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt]
    if #available(macOS 27.3, *) {
      #if compiler(>=6.4.4)
      options[kAXTrustedCheckOptionTargetBundleIdentifier as String] =
        target.map { $0 as CFString } ?? kAXTrustedCheckTargetAllApplications
      #else
      // An older SDK cannot distinguish individual grants. Do not probe an unapproved app.
      return false
      #endif
    }
    return AXIsProcessTrustedWithOptions(options as CFDictionary)
  }

  @MainActor static func openSettings(requestAll: Bool = false) {
    if requestAll { _ = trusted(prompt: true) }
    let security = "x-apple.systempreferences:com.apple.preference.security"
    let pane: String
    if #available(macOS 27.3, *) { pane = security } else { pane = security + "?Privacy_Accessibility" }
    if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
  }

  static func classify(role: String?, subrole: String?, focused: Bool?) -> Focus {
    if subrole == kAXSecureTextFieldSubrole { return .secure }
    guard let role, let focused else { return .unknown }
    guard focused else { return .outside }
    switch role {
    case kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole: return .editor
    case "AXWebArea", kAXButtonRole, kAXWindowRole, "AXLink", kAXStaticTextRole: return .outside
    default: return .unknown
    }
  }

  /// Never read the value, title, selected text, document or URL.
  nonisolated static func check(_ pid: pid_t, _ bundle: String) async -> Focus {
    guard !Task.isCancelled, pid > 0, !bundle.isEmpty, !IsSecureEventInputEnabled(), trusted(target: bundle),
          let front = NSWorkspace.shared.frontmostApplication,
          front.processIdentifier == pid, front.bundleIdentifier == bundle else { return .unknown }
    let app = AXUIElementCreateApplication(pid)
    var object: CFTypeRef?
    guard !Task.isCancelled, AXUIElementSetMessagingTimeout(app, 0.08) == .success,
          AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &object) == .success,
          let object, CFGetTypeID(object) == AXUIElementGetTypeID() else { return .unknown }
    let field = object as! AXUIElement
    var values: CFArray?
    let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXFocusedAttribute]
    guard !Task.isCancelled, AXUIElementSetMessagingTimeout(field, 0.08) == .success,
          AXUIElementCopyMultipleAttributeValues(field, keys as CFArray, [], &values) == .success,
          let attributes = values as? [Any], attributes.count == keys.count,
          NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return .unknown }
    return classify(role: attributes[0] as? String, subrole: attributes[1] as? String, focused: attributes[2] as? Bool)
  }
}
