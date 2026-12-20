import Foundation

func L(_ zh: String, _ en: String) -> String { en }

/// No real input sources or consent prompts. Exercise the real install and rollback on disk.
@main
enum PanelAccessTests {
  typealias Access = DictationPanelAccess
  typealias Identity = Access.Identity
  @MainActor final class Catalog: Access.Catalog {
    var status: Access.State = .absent
    var events: [String] = []
    var fail: String?
    var pending = 0
    var disappearing = false
    var disabling = false
    var afterPrompt: (() throws -> Void)?
    func event(_ name: String) throws {
      events.append(name)
      if fail == name { throw POSIXError(.EPERM) }
    }
    func state() throws -> Access.State {
      defer {
        if disabling { status = .disabled; disabling = false }
        if disappearing { status = .absent; disappearing = false }
      }
      if pending > 0 {
        pending -= 1
        if pending == 0 { status = .enabled }
      }
      return status
    }
    func register(_ url: URL) throws {
      try event("register")
      status = .disabled
    }
    func requestEnable() throws {
      try event("enable")
      try afterPrompt?()
      pending = 2
    }
    func stop(_ url: URL) async throws { try event("stop") }
    func disable() throws {
      try event("disable")
      disabling = true
    }
  }

  static func reject(_ action: () async throws -> Void) async {
    do { try await action(); fatalError("Unexpected change to panel access") }
    catch {}
  }

  @MainActor static func main() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let payload = root.appendingPathComponent("Embedded.app")
    let target = root.appendingPathComponent("TestSources/Installed.app")
    let marker = target.appendingPathComponent("identity")
    let catalog = Catalog()
    let current = Identity(team: "A", version: "1.0.2", build: 2, development: false, architecture: .current)
    let access = Access(payload: payload, destination: target, host: { current }, verify: { url in
      let value = try String(contentsOf: url.appendingPathComponent("identity"), encoding: .utf8)
      switch value {
      case "2": return current
      case "1", "3", "foreign", "dev":
        return Identity(team: value == "foreign" ? "B" : "A", version: "1.0.1",
                        build: Int(value) ?? 1, development: value == "dev", architecture: .current)
      default: throw POSIXError(.EPERM)
      }
    }, catalog: catalog)

    func write(_ value: String, to url: URL) throws {
      try fm.createDirectory(at: url, withIntermediateDirectories: true)
      try value.write(to: url.appendingPathComponent("identity"), atomically: true, encoding: .utf8)
    }
    func check(_ expected: String?) throws {
      if let expected {
        let actual = try String(contentsOf: marker, encoding: .utf8)
        precondition(expected == actual)
      } else {
        precondition(!fm.fileExists(atPath: target.path))
      }
      let leftovers = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".momonga-panel-") }
      precondition(leftovers.isEmpty)
    }
    func status(_ expected: Access.Status) async {
      let actual = await access.status()
      precondition(actual == expected)
      precondition(actual.canRelay == (expected == .ready) && actual.enabled == (expected != .off))
    }

    try write("2", to: payload)
    await status(.off)
    try await access.setEnabled(false)
    precondition(catalog.events.isEmpty)
    try check(nil)
    for fail in ["register", "enable"] {
      catalog.status = .absent
      catalog.fail = fail
      catalog.events = []
      await reject { try await access.setEnabled(true) }
      try check(nil)
      precondition(catalog.events == (fail == "register" ? ["register"] : ["register", "enable"]))
    }
    catalog.fail = nil
    catalog.events = []
    // A pre-existing catalog entry with no verified installation is not ours to adopt.
    catalog.status = .enabled
    await reject { try await access.setEnabled(true) }
    precondition(catalog.events.isEmpty)
    // The stale disabled entry from the denied install disappears a little later.
    catalog.status = .disabled
    catalog.disappearing = true
    try await access.setEnabled(true)
    try await access.setEnabled(true)
    await status(.ready)
    try check("2")
    precondition(catalog.events == ["register", "enable"])
    catalog.events = []
    catalog.status = .disabled
    await status(.off)
    try await access.setEnabled(true)
    precondition(catalog.events == ["enable"])

    for fault in ["stop", "disable"] {
      catalog.fail = fault
      await reject { try await access.setEnabled(false) }
      try check("2")
      await status(.ready)
    }
    catalog.fail = nil
    try await access.setEnabled(false)
    try check(nil)
    await status(.off)

    try write("1", to: target)
    catalog.status = .enabled
    await status(.updateRequired)
    catalog.fail = "stop"
    await reject { try await access.setEnabled(true) }
    try check("1")
    catalog.fail = "enable"
    catalog.status = .disabled
    await reject { try await access.setEnabled(true) }
    try check("1")
    catalog.status = .enabled
    catalog.events = []
    catalog.fail = nil
    try await access.setEnabled(true)
    try check("2")
    await status(.ready)
    precondition(catalog.events == ["stop"])
    catalog.events = []

    for value in ["foreign", "dev", "corrupt", "3"] {
      try write(value, to: target)
      await status(value == "3" ? .incompatible : .off)
      await reject { try await access.setEnabled(true) }
      if value != "3" { await reject { try await access.setEnabled(false) } }
      try check(value)
      precondition(catalog.events.isEmpty)
    }
    try fm.removeItem(at: target)
    try fm.createSymbolicLink(at: target, withDestinationURL: payload)
    await reject { try await access.setEnabled(true) }
    await reject { try await access.setEnabled(false) }
    try check("2")
    precondition(catalog.events.isEmpty)
    try fm.removeItem(at: target)
    try write("foreign", to: payload)
    await reject { try await access.setEnabled(true) }
    try check(nil)

    // While the consent sheet is open another party can replace the bundle.
    try write("2", to: payload)
    catalog.status = .absent
    catalog.afterPrompt = {
      try fm.moveItem(at: target, to: root.appendingPathComponent("moved"))
      try write("foreign", to: target)
      throw POSIXError(.EACCES)
    }
    await reject { try await access.setEnabled(true) }
    try check("foreign")
    print("Panel: opt-in, delayed consent, rollback, update, disable and ownership checks passed")
  }
}
