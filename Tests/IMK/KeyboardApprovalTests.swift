import AppKit
import Carbon

/// Inspects the actual descriptor through a recording launch closure. No app
/// or URL opens, no source is registered and no Apple event is delivered.
@main enum KeyboardApprovalTests {
  static func main() throws {
    let settings = URL(fileURLWithPath: "/System/Applications/System Settings.app")
    for version in [15, 26, 27, 28] {
      for minor in [0, 1, 2] {
        let system = OperatingSystemVersion(majorVersion: version, minorVersion: minor, patchVersion: 1)
        precondition(KeyboardApproval.usesSettings(on: system) == (version == 27))
      }
    }
    for name in ["小飞鼠安装器", "小飞鼠", "Momonga", "A & B"] {
      var launches = 0
      let result = try KeyboardApproval.withLaunchSpec(settings: settings, caller: name) { spec -> OSStatus in
        launches += 1
        precondition(spec.appURL!.takeUnretainedValue() as URL == settings)
        precondition(spec.itemURLs == nil, "A document changes the request into an open-file event")
        precondition(spec.launchFlags == .defaults && spec.asyncRefCon == nil)
        var copy = AEDesc()
        precondition(AEDuplicateDesc(spec.passThruParams, &copy) == noErr)
        let params = NSAppleEventDescriptor(aeDescNoCopy: &copy)
        precondition(params.numberOfItems == 2)
        let pane = params.atIndex(1)!
        let payload = params.atIndex(2)!
        precondition(pane.descriptorType == 0x70726566 && payload.descriptorType == 0x70747275)
        precondition(pane.data == Data("com.apple.Keyboard-Settings.extension".utf8) + [0])
        let parsed = try! PropertyListSerialization.propertyList(from: payload.data, format: nil) as! [String: Any]
        precondition(parsed.count == 3 && parsed["localizedSenderName"] as? String == name)
        precondition(parsed["tabID"] as? String == "inputSourcesTabIdentifier")
        let source = parsed["inputSourceToBeEnabled"] as! [String: String]
        precondition(source == ["Bundle ID": "app.momonga.inputmethod.Momonga",
                                "InputSourceKind": "Keyboard Input Method"])
        return -50
      }
      precondition(result == -50 && launches == 1)
    }
    do {
      _ = try KeyboardApproval.withLaunchSpec(settings: settings, caller: "") { _ -> Void in
        preconditionFailure("Cannot request consent for an unnamed caller")
      }
      preconditionFailure("Empty name accepted")
    } catch {}
    print("macOS 27 approval: application only, caller name, Momonga parent ID, no document, one launch passed")
  }
}
