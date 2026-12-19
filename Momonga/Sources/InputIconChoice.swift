import Darwin
import Foundation

enum InputIconChoice: CaseIterable {
  case momonga, zhong

  var usesZhong: Bool { self == .zhong }

  static let zhongKey = "experiments.inputIconZhong"
  private static let pendingKey = "experiments.inputIconPendingBoot"

  // Persist only while a change is pending. Relaunching the companion in the
  // same boot must not clear the reminder. Never send this value to diagnostics.
  static let bootSession: String = {
    var size = 0
    if sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, (1...128).contains(size) {
      var bytes = [CChar](repeating: 0, count: size)
      if sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0,
         let id = UUID(uuidString: String(cString: bytes)) { return id.uuidString }
    }
    var time = timeval()
    size = MemoryLayout.size(ofValue: time)
    if sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0 { return String(time.tv_sec) }
    return UUID().uuidString
  }()

  static func savedZhong(in defaults: UserDefaults = .standard) -> Bool {
    defaults.bool(forKey: zhongKey)
  }

  func needsRestart(in defaults: UserDefaults = .standard, boot: String = bootSession) -> Bool {
    defaults.string(forKey: Self.pendingKey) == boot && Self.savedZhong(in: defaults) == usesZhong
  }

  // There are exactly two icons. A second change before reboot returns to
  // the original icon and clears the pending restart.
  @discardableResult
  func save(replacing old: Self, in defaults: UserDefaults = .standard, boot: String = bootSession) -> Bool {
    let atBoot = old.needsRestart(in: defaults, boot: boot) ? !old.usesZhong : old.usesZhong
    let pending = atBoot != usesZhong
    defaults.set(usesZhong, forKey: Self.zhongKey)
    if pending { defaults.set(boot, forKey: Self.pendingKey) }
    else { defaults.removeObject(forKey: Self.pendingKey) }
    return pending
  }

  static func load(installedZhong: Bool, in defaults: UserDefaults = .standard,
                   boot: String = bootSession) -> Self {
    let choice: Self = installedZhong ? .zhong : .momonga
    if !choice.needsRestart(in: defaults, boot: boot) { defaults.removeObject(forKey: pendingKey) }
    if installedZhong != savedZhong(in: defaults) { defaults.set(installedZhong, forKey: zhongKey) }
    return choice
  }
}
