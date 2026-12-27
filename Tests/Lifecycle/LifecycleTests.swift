import AppKit
import Darwin
import Foundation

func L(_ zh: String, _ en: String) -> String { en }

// Install, repair, update, login item, residency and uninstall rules, run against a
// temporary home folder. Every system call is replaced: nothing here registers, enables
// or selects an input source, or touches login items, the Keychain or a real app.
@main enum LifecycleTests {
  static func main() async throws {
    let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    precondition(home.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path),
                 "Run with HOME inside the test folder")
    try await InstallerChecks.run(root.appendingPathComponent("installer"))
    try await PaletteChecks.run(root.appendingPathComponent("palette"))
    try await UpdateChecks.run(root.appendingPathComponent("updates"))
    try LoginItemChecks.run(root.appendingPathComponent("login"))
    ResidencyChecks.run()
    try await UninstallChecks.run(root.appendingPathComponent("uninstall"))
    try SwitchShortcutChecks.run()
    print("Lifecycle checks passed")
  }
}

/// Bundles with just enough structure for the installer. The fake verifier reads their identity.
enum Fixture {
  static let team = "TESTTEAM"

  static func bundle(_ url: URL, version: String, build: Int, binary: String, team: String = team) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    let info: [String: Any] = ["CFBundleShortVersionString": version, "CFBundleVersion": String(build),
                               "CFBundleExecutable": binary, "TestTeam": team]
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
      .write(to: url.appendingPathComponent("Contents/Info.plist"))
    let executable = url.appendingPathComponent("Contents/MacOS/" + binary)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
  }

  static func info(_ bundle: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")) else { return nil }
    return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
  }

  static func version(_ bundle: URL) -> String? { info(bundle)?["CFBundleShortVersionString"] as? String }

  /// The 小飞鼠听写 palette, as a release carries it or the installer put it in Input Methods.
  static func palette(_ url: URL, id: String = ReleaseVerifier.paletteID, version: String = "1.4.1", build: Int = 17) throws {
    try bundle(url, version: version, build: build, binary: "MomongaDictation")
    var plist = info(url) ?? [:]
    plist["CFBundleIdentifier"] = id
    plist["InputMethodType"] = "palette"
    plist["InputMethodServerControllerClass"] = "MomongaPaletteController"
    plist["ComponentInvisibleInSystemUI"] = true
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
      .write(to: url.appendingPathComponent("Contents/Info.plist"))
  }

  /// Give a fake input method the icon layout of a release: the 中 or the flying-squirrel icon.
  static func icons(_ ime: URL, zhong: Bool) throws {
    let id = ReleaseVerifier.imeID, icon = zhong ? "rime-zhong.pdf" : "rime-momonga.pdf"
    let ids = ["Hans", "Hant"].map { id + "." + $0 }
    var modes: [String: Any] = [:]
    for mode in ids {
      let simplified = mode == ids[0]
      modes[mode] = ["TISInputSourceID": mode, "TISIntendedLanguage": simplified ? "zh-Hans" : "zh-Hant",
                     "tsInputModeCharacterRepertoireKey": simplified ? ["Hans", "Hant"] : ["Hant", "Hans"],
                     "tsInputModePrimaryInScriptKey": true, "tsInputModeDefaultStateKey": simplified,
                     "tsInputModeIsVisibleKey": true, "tsInputModeMenuIconFileKey": icon,
                     "tsInputModeAlternateMenuIconFileKey": icon, "tsInputModePaletteIconFileKey": icon]
    }
    var plist = info(ime) ?? [:]
    plist["CFBundleIdentifier"] = id
    plist["TISInputSourceID"] = id
    plist["ComponentInputModeDict"] = ["tsVisibleInputModeOrderedArrayKey": ids, "tsInputModeListKey": modes]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
      .write(to: ime.appendingPathComponent("Contents/Info.plist"))
    let resources = ime.appendingPathComponent("Contents/Resources")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    for name in [icon, "rime.pdf"] { try Data(icon.utf8).write(to: resources.appendingPathComponent(name)) }
  }

  /// A damaged signature is simulated with a marker file.
  static func identity(_ bundle: URL) throws -> ReleaseVerifier.Identity {
    guard !FileManager.default.fileExists(atPath: bundle.appendingPathComponent("Contents/damaged").path),
          let info = info(bundle), let team = info["TestTeam"] as? String,
          let version = info["CFBundleShortVersionString"] as? String,
          let build = (info["CFBundleVersion"] as? String).flatMap(Int.init) else {
      throw ReleaseVerifier.rejected("invalid signature")
    }
    return .init(team: team, version: version, build: build, development: false, architecture: .current,
                 edition: try Edition.named(in: info))
  }

  static func quarantine(_ url: URL) {
    let value = "0083;00000000;Safari;"
    precondition(setxattr(url.path, "com.apple.quarantine", value, value.utf8.count, 0, XATTR_NOFOLLOW) == 0)
  }

  static func isQuarantined(_ url: URL) -> Bool {
    getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
  }
}

enum InstallerChecks {
  final class Log: @unchecked Sendable {
    var stops = 0, registrations = 0, extracts = 0, launches = 0, idleChecks = 0
    /// For each quiet-moment check: whether the running copy had to answer the bridge.
    var bridges: [Bool] = []
    var running = false
    /// Where macOS reports the running copy, when not at the installed path.
    var runningFrom: URL?
    var savedZhong = false
    var zhong: Bool?
    var restartsAfterStop = false
    /// The palette: whether a copy runs and whether it quits when asked.
    var paletteRunning = false
    var stopWorks = true
    var paletteCalls: [String] = []
  }

  static func system(_ log: Log, newVersion: String = "2.0.0", build: Int = 18,
                     development: Bool = false, team: String = Fixture.team) -> InputMethodInstaller.System {
    InputMethodInstaller.System(
      verify: { bundle, _, allowDevelopment in
        let id = try Fixture.identity(bundle)
        // An ad-hoc signature has no team. Like ReleaseVerifier, only a development check accepts it.
        if id.team.isEmpty {
          guard allowDevelopment else { throw ReleaseVerifier.rejected("ad-hoc signature") }
          return .init(team: "", version: id.version, build: id.build, development: true, architecture: id.architecture)
        }
        return development && bundle.pathExtension == "app" && bundle.lastPathComponent == "小飞鼠.app"
          ? .init(team: id.team, version: id.version, build: id.build, development: true, architecture: id.architecture) : id
      },
      extract: { stage, zhong in
        log.extracts += 1
        log.zhong = zhong
        let ime = stage.appendingPathComponent("Momonga.app")
        try Fixture.bundle(ime, version: newVersion, build: build, binary: "MomongaIME", team: team)
        // Archives downloaded with a browser pass their quarantine on to extracted files.
        for path in ["", "Contents", "Contents/MacOS/MomongaIME", "Contents/Info.plist"] {
          Fixture.quarantine(ime.appendingPathComponent(path))
        }
        return ime
      },
      savedZhong: { log.savedZhong },
      isRunning: { ime in log.running && log.runningFrom.map { InputMethodInstaller.isInstalledCopy($0, of: ime) } != false },
      isTranslocated: { ime in log.running && log.runningFrom.map { InputMethodInstaller.isTranslocated($0, of: ime) } == true },
      stop: { _ in
        log.stops += 1
        log.running = log.restartsAfterStop && log.stops == 1
        log.runningFrom = nil
        return true
      },
      launch: { ime in
        // Gatekeeper would run a quarantined copy from App Translocation again.
        precondition(!Fixture.isQuarantined(ime), "Started a quarantined input method")
        log.launches += 1
        log.running = true
        log.runningFrom = nil
      },
      isRegistered: { true },
      register: { _ in log.registrations += 1; return true },
      verifyPalette: { bundle, allowDevelopment in
        let id = try Fixture.identity(bundle)
        if id.team.isEmpty {
          guard allowDevelopment else { throw ReleaseVerifier.rejected("ad-hoc signature") }
          return .init(team: "", version: id.version, build: id.build, development: true, architecture: id.architecture)
        }
        return id
      },
      isPaletteRunning: { _ in log.paletteRunning },
      stopPalette: { palette in
        // The bundle is still there while its process is asked to quit.
        precondition(FileManager.default.fileExists(atPath: palette.appendingPathComponent("Contents/Info.plist").path))
        log.paletteCalls.append("stop " + palette.lastPathComponent)
        if log.stopWorks { log.paletteRunning = false }
        return !log.paletteRunning
      }
    )
  }

  static func stages(_ home: URL) -> [String] {
    let support = home.appendingPathComponent("Library/Application Support/Momonga")
    return ((try? FileManager.default.contentsOfDirectory(atPath: support.path)) ?? []).filter { $0.hasPrefix(".install-") }
  }

  static func run(_ root: URL) async throws {
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let app = root.appendingPathComponent("小飞鼠.app")
    try Fixture.bundle(app, version: "2.0.0", build: 18, binary: "Momonga")

    // V2-T6-1: an install that started from 1.3.8, 1.3.9 or 1.4.1 keeps its old input method
    // when the new app is dragged over the old one. It must be replaced from the app.
    for old in [("1.3.8", 14), ("1.3.9", 15), ("1.4.1", 17)] {
      let home = root.appendingPathComponent("home-" + old.0)
      let log = Log()
      let installer = InputMethodInstaller(home: home, app: app, system: system(log))
      try Fixture.bundle(installer.imeURL, version: old.0, build: old.1, binary: "MomongaIME")
      log.running = true
      _ = try installer.prepare()
      precondition(Fixture.version(installer.imeURL) == "2.0.0", "Kept the \(old.0) input method")
      precondition(log.stops == 1 && log.extracts == 1 && log.launches == 1 && log.registrations == 1)
      precondition(!Fixture.isQuarantined(installer.imeURL)
                   && !Fixture.isQuarantined(installer.imeURL.appendingPathComponent("Contents/MacOS/MomongaIME")))
      precondition(stages(home).isEmpty)
      // A matching copy is left alone.
      _ = try installer.prepare()
      precondition(log.extracts == 1 && log.stops == 1)
    }

    // At launch: outdated, damaged and rebuilt copies are replaced; nothing else is touched.
    func launchCheck(_ name: String, installed: (version: String, build: Int)?, damaged: Bool = false,
                     running: Bool = false, idleAfter: Int = 0, development: Bool = false,
                     expected: InputMethodInstaller.Repair, replaced: Bool) async throws -> Log {
      let home = root.appendingPathComponent("launch-" + name)
      let log = Log()
      let installer = InputMethodInstaller(home: home, app: app, system: system(log, development: development))
      if let installed {
        try Fixture.bundle(installer.imeURL, version: installed.version, build: installed.build, binary: "MomongaIME")
        if damaged { try Data().write(to: installer.imeURL.appendingPathComponent("Contents/damaged")) }
      }
      log.running = running
      let result = await installer.repair(mayRestart: { _ in
        log.idleChecks += 1
        return log.idleChecks > idleAfter
      }, poll: .zero, attempts: 5)
      precondition(result == expected, "\(name): \(result)")
      precondition((Fixture.version(installer.imeURL) == "2.0.0" && log.extracts == 1) == replaced, name)
      precondition(stages(home).isEmpty, name)
      return log
    }
    _ = try await launchCheck("missing", installed: nil, expected: .notInstalled, replaced: false)
    _ = try await launchCheck("current", installed: ("2.0.0", 18), expected: .current, replaced: false)
    _ = try await launchCheck("old", installed: ("1.4.1", 17), expected: .replaced(previous: "1.4.1"), replaced: true)
    _ = try await launchCheck("1.3.9", installed: ("1.3.9", 15), expected: .replaced(previous: "1.3.9"), replaced: true)
    _ = try await launchCheck("newer", installed: ("2.1.0", 19), expected: .replaced(previous: "2.1.0"), replaced: true)
    _ = try await launchCheck("rebuilt", installed: ("2.0.0", 17), expected: .replaced(previous: "2.0.0"), replaced: true)
    _ = try await launchCheck("damaged", installed: ("2.0.0", 18), damaged: true,
                              expected: .replaced(previous: "2.0.0"), replaced: true)
    _ = try await launchCheck("development", installed: ("1.4.1", 17), development: true, expected: .skipped, replaced: false)
    // V2-W6-4: a signed app never takes an ad-hoc copy for its own. The launch check and the
    // guide both replace it, even at the same version.
    let adhocHome = root.appendingPathComponent("launch-adhoc")
    let adhocLog = Log()
    let signed = InputMethodInstaller(home: adhocHome, app: app, system: system(adhocLog))
    try Fixture.bundle(signed.imeURL, version: "2.0.0", build: 18, binary: "MomongaIME", team: "")
    func team(_ bundle: URL) -> String? { Fixture.info(bundle)?["TestTeam"] as? String }
    let foreign = await signed.repair(mayRestart: { _ in true })
    precondition(foreign == .replaced(previous: "2.0.0") && team(signed.imeURL) == Fixture.team)
    try Fixture.bundle(signed.imeURL, version: "2.0.0", build: 18, binary: "MomongaIME", team: "")
    _ = try signed.prepare()
    precondition(adhocLog.extracts == 2 && team(signed.imeURL) == Fixture.team)
    // The public and the developer build have the same version, but only the developer build's
    // input method can record. Moving from one to the other replaces it, in both directions.
    func mark(_ bundle: URL, _ edition: String?) throws {
      var info = Fixture.info(bundle) ?? [:]
      info["MomongaEdition"] = edition
      try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
    }
    let developerApp = root.appendingPathComponent("developer/小飞鼠.app")
    try Fixture.bundle(developerApp, version: "2.0.0", build: 18, binary: "Momonga")
    try mark(developerApp, "developer")
    for (name, companion, old, new) in [("to-developer", developerApp, nil, "developer"),
                                        ("to-public", app, "developer", nil)] as [(String, URL, String?, String?)] {
      let log = Log()
      var changed = system(log)
      let extract = changed.extract
      changed.extract = { stage, zhong in
        let ime = try extract(stage, zhong)
        try mark(ime, new)
        return ime
      }
      let installer = InputMethodInstaller(home: root.appendingPathComponent("launch-" + name), app: companion, system: changed)
      try Fixture.bundle(installer.imeURL, version: "2.0.0", build: 18, binary: "MomongaIME")
      try mark(installer.imeURL, old)
      let result = await installer.repair(mayRestart: { _ in true })
      precondition(result == .replaced(previous: "2.0.0") && log.extracts == 1, "\(name): \(result)")
      precondition(Fixture.info(installer.imeURL)?["MomongaEdition"] as? String == new, name)
      let again = await installer.repair(mayRestart: { _ in true })
      precondition(again == .current && log.extracts == 1, name)
    }
    // An ad-hoc build installs and accepts its own copy, and its launch check leaves it alone.
    let adhocApp = root.appendingPathComponent("adhoc/小飞鼠.app")
    try Fixture.bundle(adhocApp, version: "2.0.0", build: 18, binary: "Momonga", team: "")
    let local = InputMethodInstaller(home: root.appendingPathComponent("launch-adhoc-own"), app: adhocApp,
                                     system: system(Log(), team: ""))
    _ = try local.prepare()
    let own = await local.repair(mayRestart: { _ in true })
    precondition(own == .skipped && team(local.imeURL) == "")
    // A running copy is only quit at a quiet moment, then started again.
    let quiet = try await launchCheck("typing", installed: ("1.4.1", 17), running: true, idleAfter: 2,
                                      expected: .replaced(previous: "1.4.1"), replaced: true)
    precondition(quiet.idleChecks == 3 && quiet.stops == 1 && quiet.launches == 1 && quiet.running)
    let busy = try await launchCheck("busy", installed: ("1.4.1", 17), running: true, idleAfter: 99,
                                     expected: .busy, replaced: false)
    precondition(busy.stops == 0 && busy.launches == 0 && Fixture.version(root.appendingPathComponent(
      "launch-busy/Library/Input Methods/Momonga.app")) == "1.4.1")

    // V2-W12-1: 2.0.0 moved the bridge out of /tmp. A 1.x copy running from Input Methods
    // listens at the old path and never says it is idle, so after the app was replaced by hand
    // it was never replaced. Only a 2.x copy is asked; the others go once the keyboard is quiet.
    func bridgeCheck(_ name: String, version: String?, build: Int, attempts: Int) async throws -> (InputMethodInstaller.Repair, Log, URL) {
      let home = root.appendingPathComponent("launch-" + name)
      let log = Log()
      let installer = InputMethodInstaller(home: home, app: app, system: system(log))
      try Fixture.bundle(installer.imeURL, version: version ?? "", build: build, binary: "MomongaIME")
      if version == nil { try Data("unreadable".utf8).write(to: installer.imeURL.appendingPathComponent("Contents/Info.plist")) }
      log.running = true
      // A copy that never answers the bridge: the check passes only when it isn't asked.
      let result = await installer.repair(mayRestart: { bridge in
        log.bridges.append(bridge)
        return !bridge
      }, poll: .zero, attempts: attempts)
      precondition(stages(home).isEmpty, name)
      return (result, log, installer.imeURL)
    }
    for (name, version) in [("bridge-1.4.0", "1.4.0"), ("bridge-unreadable", nil)] as [(String, String?)] {
      let (result, log, ime) = try await bridgeCheck(name, version: version, build: 16, attempts: 1)
      precondition(result == .replaced(previous: version) && log.bridges == [false], "\(name): \(result)")
      precondition(log.stops == 1 && log.launches == 1 && log.running && Fixture.version(ime) == "2.0.0", name)
    }
    let (rebuilt, rebuiltLog, rebuiltIME) = try await bridgeCheck("bridge-2.0.0", version: "2.0.0", build: 17, attempts: 3)
    precondition(rebuilt == .busy && rebuiltLog.bridges == [true, true, true], "\(rebuilt)")
    precondition(rebuiltLog.stops == 0 && Fixture.info(rebuiltIME)?["CFBundleVersion"] as? String == "17")
    // Versions compare by number: 1.10 is older than 2.0, and 2.0 is 2.0.0.
    let versions: [(String?, Bool)] = [("1.3.8", false), ("1.4.1", false), ("1.10.0", false), ("1.99", false),
                                       ("2.0", true), ("2.0.0", true), ("2.0.1", true), ("2.1.0", true), ("10.0", true),
                                       ("", false), ("unknown", false), (nil, false)]
    for (version, answers) in versions {
      precondition(InputMethodInstaller.answersBridge(version) == answers, version ?? "nil")
    }

    // A quarantined copy that already matches only loses its quarantine.
    let home = root.appendingPathComponent("launch-quarantined")
    let log = Log()
    let installer = InputMethodInstaller(home: home, app: app, system: system(log))
    try Fixture.bundle(installer.imeURL, version: "2.0.0", build: 18, binary: "MomongaIME")
    Fixture.quarantine(installer.imeURL)
    let cleared = await installer.repair(mayRestart: { _ in true })
    precondition(cleared == .current && !Fixture.isQuarantined(installer.imeURL))
    precondition(log.extracts == 0 && log.stops == 0)

    // V2-W6-1: 1.4.0 extracted with its quarantine runs from App Translocation. That copy is the
    // installed one: it is quit at a quiet moment, replaced without quarantine and started from
    // Input Methods. A matching bundle that still runs translocated is restarted the same way.
    let translocated = URL(fileURLWithPath: "/private/var/folders/x1/abc123/T/AppTranslocation/\(UUID().uuidString)/d/Momonga.app")
    func translocatedCopy(_ name: String, version: String, build: Int) throws -> (InputMethodInstaller, Log) {
      let log = Log()
      let installer = InputMethodInstaller(home: root.appendingPathComponent(name), app: app, system: system(log))
      try Fixture.bundle(installer.imeURL, version: version, build: build, binary: "MomongaIME")
      Fixture.quarantine(installer.imeURL)
      log.running = true
      log.runningFrom = translocated
      return (installer, log)
    }
    for (name, version, build) in [("translocated-old", "1.4.0", 16), ("translocated-current", "2.0.0", 18)] {
      let (installer, log) = try translocatedCopy("launch-" + name, version: version, build: build)
      let result = await installer.repair(mayRestart: { _ in
        log.idleChecks += 1
        return log.idleChecks > 2
      }, poll: .zero, attempts: 5)
      precondition(result == .replaced(previous: version), "\(name): \(result)")
      precondition(log.idleChecks == 3 && log.stops == 1 && log.launches == 1 && log.running && log.runningFrom == nil, name)
      precondition(Fixture.version(installer.imeURL) == "2.0.0" && !Fixture.isQuarantined(installer.imeURL), name)
      let again = await installer.repair(mayRestart: { _ in true })
      precondition(again == .current && log.extracts == 1 && log.stops == 1, name)
    }
    // While typing goes on, the translocated copy keeps running untouched until a later try.
    let (typing, typingLog) = try translocatedCopy("launch-translocated-busy", version: "2.0.0", build: 18)
    let waiting = await typing.repair(mayRestart: { _ in false }, poll: .zero, attempts: 3)
    precondition(waiting == .busy && typingLog.stops == 0 && typingLog.runningFrom == translocated)
    // The guide and the input page restart it too.
    let (guide, guideLog) = try translocatedCopy("prepare-translocated", version: "2.0.0", build: 18)
    _ = try guide.prepare()
    precondition(guideLog.stops == 1 && guideLog.launches == 1 && guideLog.runningFrom == nil
                 && !Fixture.isQuarantined(guide.imeURL))

    // The rule: only Gatekeeper's mirror of this bundle, at any per-user temporary folder.
    let ime = root.appendingPathComponent("rule/Library/Input Methods/Momonga.app")
    let id = UUID().uuidString
    for path in ["/private/var/folders/x1/abc123/T/AppTranslocation/\(id)/d/Momonga.app",
                 "/var/folders/x1/abc123/T/AppTranslocation/\(id)/d/Momonga.app/"] {
      let url = URL(fileURLWithPath: path)
      precondition(InputMethodInstaller.isTranslocated(url, of: ime) && InputMethodInstaller.isInstalledCopy(url, of: ime), path)
    }
    precondition(InputMethodInstaller.isInstalledCopy(ime, of: ime) && !InputMethodInstaller.isTranslocated(ime, of: ime))
    for path in ["/private/var/folders/x1/abc123/T/AppTranslocation/\(id)/d/Other.app",
                 "/private/var/folders/x1/abc123/T/AppTranslocation/\(id)/d/MomongaDictation.app",
                 "/private/var/folders/x1/abc123/T/AppTranslocation/\(id)/d/Momonga.app/Contents",
                 "/private/var/folders/x1/abc123/T/AppTranslocation/not-a-uuid/d/Momonga.app",
                 "/private/var/folders/x1/abc123/T/AppTranslocation/\(id)/e/Momonga.app",
                 "/private/var/folders/x1/abc123/T/Downloads/\(id)/d/Momonga.app",
                 "/Users/test/AppTranslocation/\(id)/d/Momonga.app",
                 "/Applications/Momonga.app", "/Library/Input Methods/Momonga.app"] {
      let url = URL(fileURLWithPath: path)
      precondition(!InputMethodInstaller.isTranslocated(url, of: ime) && !InputMethodInstaller.isInstalledCopy(url, of: ime), path)
    }
    precondition(!InputMethodInstaller.isTranslocated(nil, of: ime) && !InputMethodInstaller.isInstalledCopy(nil, of: ime))
    precondition(!InputMethodInstaller.isTranslocated(URL(string: "https://example.com/var/folders/a/b/T/AppTranslocation/\(id)/d/Momonga.app"), of: ime))

    // Never replace something at that path that is not this user's folder.
    let linked = root.appendingPathComponent("launch-linked")
    let target = InputMethodInstaller(home: linked, app: app, system: system(Log()))
    try fm.createDirectory(at: target.imeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: target.imeURL, withDestinationURL: root.appendingPathComponent("launch-old"))
    if case .failed = await target.repair(mayRestart: { _ in true }) {} else { preconditionFailure("Followed a symlink") }
    precondition((try? target.prepare()) == nil)
    print("Installer: outdated, damaged, rebuilt and translocated input methods are replaced at a quiet moment, quarantine removed")

    // Both icons are one input source. A repair keeps the icon the installed copy shows;
    // only when it cannot be read does the saved choice decide.
    for (name, installed, saved) in [("zhong", Bool?.some(true), false), ("squirrel", .some(false), true),
                                     ("unreadable-zhong", nil, true), ("unreadable-squirrel", nil, false)] {
      let home = root.appendingPathComponent("icon-" + name)
      let log = Log()
      log.savedZhong = saved
      let installer = InputMethodInstaller(home: home, app: app, system: system(log))
      try Fixture.bundle(installer.imeURL, version: "1.4.1", build: 17, binary: "MomongaIME")
      if let installed { try Fixture.icons(installer.imeURL, zhong: installed) }
      let result = await installer.repair(mayRestart: { _ in true }, poll: .zero, attempts: 1)
      precondition(result == .replaced(previous: "1.4.1") && log.zhong == (installed ?? saved), name)
    }
    print("Installer: a repair keeps the installed 中 or flying-squirrel icon")
  }
}

enum PaletteChecks {
  static func exists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
  }

  static func run(_ root: URL) async throws {
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    // A release carries the palette next to the input method's archive.
    let app = root.appendingPathComponent("小飞鼠.app")
    try Fixture.bundle(app, version: "2.0.0", build: 18, binary: "Momonga")
    let embedded = app.appendingPathComponent("Contents/Resources/MomongaDictation.app")
    try Fixture.palette(embedded, version: "2.0.0", build: 18)
    func installed(_ installer: InputMethodInstaller) -> String? { Fixture.version(installer.paletteURL) }

    // V2.1-PAL-8, V2-T6-10: the guide's install puts the palette next to the input method, and
    // the launch repair brings an older copy to this version. Neither enables or selects it.
    let fresh = root.appendingPathComponent("fresh")
    let freshInstaller = InputMethodInstaller(home: fresh, app: app, system: InstallerChecks.system(InstallerChecks.Log()))
    _ = try freshInstaller.prepare()
    precondition(installed(freshInstaller) == "2.0.0" && exists(embedded))
    precondition(!Fixture.isQuarantined(freshInstaller.paletteURL) && InstallerChecks.stages(fresh).isEmpty)
    let inputMethods = try fm.contentsOfDirectory(atPath: freshInstaller.imeURL.deletingLastPathComponent().path).sorted()
    precondition(inputMethods == ["Momonga.app", "MomongaDictation.app"], "\(inputMethods)")

    for (name, ime) in [("1.4.1", ("1.4.1", 17)), ("current", ("2.0.0", 18))] {
      let home = root.appendingPathComponent("launch-" + name)
      let log = InstallerChecks.Log()
      let installer = InputMethodInstaller(home: home, app: app, system: InstallerChecks.system(log))
      try Fixture.bundle(installer.imeURL, version: ime.0, build: ime.1, binary: "MomongaIME")
      try Fixture.palette(installer.paletteURL)
      log.paletteRunning = true
      var quietChecks: [Bool] = []
      // Not a quiet moment: the running palette is left as it is for the next launch.
      let first = await installer.repair(mayRestart: { quietChecks.append($0); return false }, poll: .zero, attempts: 1)
      precondition(first == (name == "current" ? .current : .replaced(previous: "1.4.1")), "\(name): \(first)")
      precondition(installed(installer) == "1.4.1" && log.paletteCalls.isEmpty, "\(name): replaced a busy palette")
      precondition(quietChecks.first == true, "\(name): \(quietChecks)")
      let result = await installer.repair(mayRestart: { _ in true }, poll: .zero, attempts: 1)
      precondition(result == .current, "\(name): \(result)")
      precondition(installed(installer) == "2.0.0", "\(name): kept the old palette")
      precondition(log.paletteCalls == ["stop MomongaDictation.app"], "\(name): \(log.paletteCalls)")
      precondition(InstallerChecks.stages(home).isEmpty, name)
      // A current palette is left alone.
      log.paletteRunning = true
      do { let identity = try Fixture.identity(app); precondition(installer.installPalette(identity, mayStop: true) == .current) }
      precondition(log.paletteCalls.count == 1)
    }

    // V2.1-PAL-9: the palette is only asked to quit, never forced. One that keeps running stays
    // until a later launch; the bundle is not swapped under it.
    let stubborn = root.appendingPathComponent("stubborn")
    let stubbornLog = InstallerChecks.Log()
    let stubbornInstaller = InputMethodInstaller(home: stubborn, app: app, system: InstallerChecks.system(stubbornLog))
    try Fixture.bundle(stubbornInstaller.imeURL, version: "2.0.0", build: 18, binary: "MomongaIME")
    try Fixture.palette(stubbornInstaller.paletteURL)
    stubbornLog.paletteRunning = true
    stubbornLog.stopWorks = false
    do { let identity = try Fixture.identity(app); precondition(stubbornInstaller.installPalette(identity, mayStop: true) == .busy) }
    precondition(installed(stubbornInstaller) == "1.4.1" && stubbornLog.paletteRunning)
    stubbornLog.stopWorks = true
    do { let identity = try Fixture.identity(app); precondition(stubbornInstaller.installPalette(identity, mayStop: true) == .installed) }
    precondition(installed(stubbornInstaller) == "2.0.0")

    // A development build leaves the installed copies alone at launch.
    let dev = root.appendingPathComponent("development")
    let devLog = InstallerChecks.Log()
    let devInstaller = InputMethodInstaller(home: dev, app: app, system: InstallerChecks.system(devLog, development: true))
    try Fixture.palette(devInstaller.paletteURL)
    let devResult = await devInstaller.repair(mayRestart: { _ in true })
    precondition(devResult == .skipped && installed(devInstaller) == "1.4.1" && devLog.paletteCalls.isEmpty)

    // A damaged palette in the app is never installed.
    let damagedApp = root.appendingPathComponent("damaged/小飞鼠.app")
    try Fixture.bundle(damagedApp, version: "2.0.0", build: 18, binary: "Momonga")
    let damagedPalette = damagedApp.appendingPathComponent("Contents/Resources/MomongaDictation.app")
    try Fixture.palette(damagedPalette, version: "2.0.0", build: 18)
    try Data().write(to: damagedPalette.appendingPathComponent("Contents/damaged"))
    let damaged = InputMethodInstaller(home: root.appendingPathComponent("damaged-home"), app: damagedApp,
                                       system: InstallerChecks.system(InstallerChecks.Log()))
    guard case .failed = damaged.installPalette(try Fixture.identity(damagedApp), mayStop: true) else {
      fatalError("Installed a palette whose signature does not match the app")
    }
    precondition(!exists(damaged.paletteURL))

    // Only this user's folder with the palette's identifier is replaced.
    let foreign = InputMethodInstaller(home: root.appendingPathComponent("foreign"), app: app,
                                       system: InstallerChecks.system(InstallerChecks.Log()))
    try Fixture.palette(foreign.paletteURL, id: "com.example.palette")
    do { let identity = try Fixture.identity(app); precondition(foreign.installPalette(identity, mayStop: true) == .foreign) }
    precondition(Fixture.info(foreign.paletteURL)?["CFBundleIdentifier"] as? String == "com.example.palette")
    let linkLog = InstallerChecks.Log()
    let linked = InputMethodInstaller(home: root.appendingPathComponent("linked"), app: app, system: InstallerChecks.system(linkLog))
    let elsewhere = root.appendingPathComponent("elsewhere/MomongaDictation.app")
    try Fixture.palette(elsewhere)
    try fm.createDirectory(at: linked.paletteURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: linked.paletteURL, withDestinationURL: elsewhere)
    do { let identity = try Fixture.identity(app); precondition(linked.installPalette(identity, mayStop: true) == .foreign) }
    precondition(Fixture.version(elsewhere) == "1.4.1" && linkLog.paletteCalls.isEmpty, "Replaced a palette behind a link")
    print("Palette: installed and updated with the input method, only asked to quit, others' files left alone")
  }
}

enum UpdateChecks {
  static func run(_ root: URL) async throws {
    let fm = FileManager.default
    let app = root.appendingPathComponent("Applications/小飞鼠.app")
    let home = root.appendingPathComponent("home")
    let temporary = root.appendingPathComponent("tmp")
    for folder in [app, home.appendingPathComponent("Library/Application Support/Momonga"), temporary] {
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    func backdate(_ url: URL, _ age: TimeInterval) throws {
      try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }
    func stage(_ state: String?, failedAt: String? = nil, from: String? = "2.0.0", age: TimeInterval = 0) throws -> UUID {
      let id = UUID()
      let appStage = TrustedUpdate.Swap.directory(for: app, id: id)
      let imeStage = TrustedUpdate.Swap.imeStageDirectory(in: home, id: id)
      for folder in [appStage, imeStage] {
        try fm.createDirectory(at: folder.appendingPathComponent("failed.app/Contents"), withIntermediateDirectories: true)
      }
      if let state { try Data((state + "\n").utf8).write(to: appStage.appendingPathComponent("state")) }
      if let failedAt { try Data((failedAt + "\n").utf8).write(to: appStage.appendingPathComponent("failed-at")) }
      var record = ["application": app.path]
      if let from { record["fromVersion"] = from }
      try PropertyListEncoder().encode(record).write(to: appStage.appendingPathComponent("transaction.plist"))
      for folder in [appStage, imeStage] { try backdate(folder, age) }
      return id
    }
    func exists(_ id: UUID) -> (app: Bool, ime: Bool) {
      (fm.fileExists(atPath: TrustedUpdate.Swap.directory(for: app, id: id).path),
       fm.fileExists(atPath: TrustedUpdate.Swap.imeStageDirectory(in: home, id: id).path))
    }

    // V2-T6-3: after a rollback both stage folders, each holding a full copy, stayed behind
    // and the restored app said nothing about the failed update.
    let rolledBack = try stage("rolled-back", failedAt: "launching")
    let running = try stage("launching")
    let interrupted = try stage("switching", age: 3600)
    let older = try stage("rolled-back", failedAt: "switching", from: "1.4.1")
    let own = try stage("launching", age: 3600)
    let outcome = AppUpdate.sweep(app: app, home: home, temporary: temporary, except: own, version: "2.0.0")
    precondition(outcome == .restored(version: "2.0.0", reason: AppUpdate.reason(failedAt: "launching", restored: true)))
    precondition(outcome?.message.contains("2.0.0") == true && outcome?.succeeded == false)
    for id in [rolledBack, interrupted, older] { precondition(exists(id) == (false, false)) }
    for id in [running, own] { precondition(exists(id) == (true, true)) }

    let unrecovered = try stage("recovery-required", failedAt: "switching")
    let partial = AppUpdate.sweep(app: app, home: home, temporary: temporary, except: own, version: "2.0.0")
    precondition(partial == .restored(version: "2.0.0", reason: AppUpdate.reason(failedAt: "switching", restored: false)))
    precondition(exists(unrecovered) == (false, false))
    precondition(AppUpdate.sweep(app: app, home: home, temporary: temporary, except: own, version: "2.0.0") == nil)

    // Leftovers of interrupted downloads, installs and swaps go once they are clearly abandoned.
    let support = home.appendingPathComponent("Library/Application Support/Momonga")
    let orphan = TrustedUpdate.Swap.imeStageDirectory(in: home, id: UUID())
    let leftovers = [orphan, support.appendingPathComponent(".install-" + UUID().uuidString),
                     temporary.appendingPathComponent("momonga-update-" + UUID().uuidString)]
    let recent = [support.appendingPathComponent(".install-" + UUID().uuidString),
                  temporary.appendingPathComponent("momonga-update-" + UUID().uuidString)]
    for folder in leftovers + recent { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    for folder in leftovers { try backdate(folder, 3600) }
    let unrelated = support.appendingPathComponent("settings.json")
    try Data("{}".utf8).write(to: unrelated)
    try backdate(unrelated, 3600)
    _ = AppUpdate.sweep(app: app, home: home, temporary: temporary, except: own, version: "2.0.0")
    precondition(leftovers.allSatisfy { !fm.fileExists(atPath: $0.path) })
    precondition((recent + [unrelated]).allSatisfy { fm.fileExists(atPath: $0.path) } && exists(running) == (true, true))

    // The version the swapper launched reports success once the transaction commits.
    let committing = TrustedUpdate.Swap.directory(for: app, id: own)
    async let updated = AppUpdate.awaitTransaction(own, app: app, version: "2.0.1", poll: .milliseconds(10))
    try await Task.sleep(for: .milliseconds(50))
    try fm.removeItem(at: committing)
    let committed = await updated
    precondition(committed == .updated(version: "2.0.1"))
    precondition(AppUpdate.Outcome.updated(version: "2.0.1").message == "Updated to 2.0.1")
    try Data("recovering\n".utf8).write(to: TrustedUpdate.Swap.directory(for: app, id: running).appendingPathComponent("state"))
    let rolling = await AppUpdate.awaitTransaction(running, app: app, poll: .milliseconds(10))
    precondition(rolling == nil)
    print("Updates: rollbacks reported once, stage folders swept, unfinished swaps kept, commits reported")
    try blockers(root.appendingPathComponent("blockers"))
  }

  // V2-T6-4: a standard account, a copy run from a disk image and a development build all got
  // "Install a signed release". Each now gets a reason and what to do instead.
  static func blockers(_ root: URL) throws {
    let fm = FileManager.default
    let applications = root.appendingPathComponent("Applications")
    let app = applications.appendingPathComponent("小飞鼠.app")
    let home = root.appendingPathComponent("home")
    let inputMethods = home.appendingPathComponent("Library/Input Methods")
    for folder in [app, inputMethods] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    func blocker(_ app: URL = app, signed: Bool = true, ime: Bool = true) -> TrustedUpdate.Blocker? {
      TrustedUpdate.selfUpdateBlocker(app: app, home: home, signed: { _ in signed }, verifiedIME: { _ in ime })
    }
    precondition(blocker() == nil)
    precondition(blocker(signed: false) == .unsigned && blocker(ime: false) == .inputMethod)
    let translocated = root.appendingPathComponent("AppTranslocation/\(UUID().uuidString)/d/小飞鼠.app")
    try fm.createDirectory(at: translocated, withIntermediateDirectories: true)
    precondition(blocker(translocated) == .notInApplications)
    if getuid() != 0 {
      for (folder, expected) in [(applications, TrustedUpdate.Blocker.noPermission), (app, .noPermission),
                                 (inputMethods, .inputMethodFolder)] {
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        precondition(blocker() == expected, "\(folder.lastPathComponent)")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
      }
    }
    precondition(blocker() == nil)
    let cases: [TrustedUpdate.Blocker] = [.notInApplications, .noPermission, .inputMethodFolder, .unsigned, .inputMethod]
    precondition(Set(cases.map(\.message)).count == cases.count)
    precondition(TrustedUpdate.Blocker.noPermission.message.contains("administrator"))
    precondition(TrustedUpdate.Blocker.notInApplications.message.contains("Applications"))
    print("Updates: blocked installs say why and what to do instead")
  }
}

enum LoginItemChecks {
  /// The LaunchAgent that 1.3.9 to 1.4.1 wrote when launch at login was on.
  static func legacyAgent(abandon: Bool = true, label: String = LoginItem.legacyLabel) -> String {
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key>
      <string>\(label)</string>
      <key>ProgramArguments</key>
      <array>
        <string>/Applications/小飞鼠.app/Contents/MacOS/Momonga</string>
        <string>--background</string>
      </array>
      <key>RunAtLoad</key>
      <true/>
      <key>KeepAlive</key>
      <false/>
    \(abandon ? "  <key>AbandonProcessGroup</key>\n  <true/>\n" : "")  <key>ProcessType</key>
      <string>Interactive</string>
    </dict>
    </plist>
    """
  }

  /// A login item service whose state the test controls. Records every system call.
  final class FakeService: @unchecked Sendable {
    var status = LoginItem.Status.off
    var applied: Bool?
    var calls: [String] = []
    var failRegister = false

    var system: LoginItem.System {
      LoginItem.System(
        status: { self.status },
        register: {
          self.calls.append("register")
          if self.failRegister { throw CocoaError(.featureUnsupported) }
          self.status = .on
        },
        unregister: {
          self.calls.append("unregister")
          self.status = .off
        },
        applied: { self.applied },
        remember: { self.applied = $0 }
      )
    }
  }

  static func run(_ root: URL) throws {
    try migration(root.appendingPathComponent("migration"))
    try following(root.appendingPathComponent("following"))
  }

  // V2-T6-5: the LaunchAgent from 1.x stayed behind and kept starting the app at login,
  // whether or not dictation was on. 2.0 removes only the file 1.x wrote.
  static func migration(_ root: URL) throws {
    let fm = FileManager.default
    let service = FakeService()
    for (name, plist) in [("1.4.1", legacyAgent()), ("1.3.9", legacyAgent(abandon: false))] {
      let home = root.appendingPathComponent(name)
      let item = LoginItem(home: home, app: root.appendingPathComponent("小飞鼠.app"), system: service.system)
      try fm.createDirectory(at: item.legacyAgent.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(plist.utf8).write(to: item.legacyAgent)
      precondition(item.removeLegacyAgent(), name)
      precondition(!fm.fileExists(atPath: item.legacyAgent.path), name)
      precondition(!item.removeLegacyAgent(), "Nothing left to remove")
    }
    // Files we did not write stay: another label, an unreadable plist or a link.
    let home = root.appendingPathComponent("foreign")
    let item = LoginItem(home: home, app: root.appendingPathComponent("小飞鼠.app"), system: service.system)
    try fm.createDirectory(at: item.legacyAgent.deletingLastPathComponent(), withIntermediateDirectories: true)
    for foreign in [legacyAgent(label: "com.example.other"), "broken", "<plist/>"] {
      try Data(foreign.utf8).write(to: item.legacyAgent)
      precondition(!item.removeLegacyAgent())
      precondition((try? Data(contentsOf: item.legacyAgent)) == Data(foreign.utf8))
    }
    try fm.removeItem(at: item.legacyAgent)
    let outside = home.appendingPathComponent("outside.plist")
    try Data(legacyAgent().utf8).write(to: outside)
    try fm.createSymbolicLink(at: item.legacyAgent, withDestinationURL: outside)
    precondition(!item.removeLegacyAgent())
    precondition(fm.fileExists(atPath: outside.path))
    precondition((try? fm.destinationOfSymbolicLink(atPath: item.legacyAgent.path)) != nil)
    precondition(service.calls.isEmpty, "Removing the old agent never touches the login item")
    print("Login item: the 1.3.9 and 1.4.1 LaunchAgents are removed, other files are left alone")
  }

  static func following(_ root: URL) throws {
    let app = root.appendingPathComponent("Applications/小飞鼠.app")
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    let service = FakeService()
    let item = LoginItem(home: root, app: app, system: service.system)

    // Dictation on: registered once, then left alone at every later launch.
    precondition(item.follow(dictation: true) == .on && service.calls == ["register"] && service.applied == true)
    precondition(item.follow(dictation: true) == .on && service.calls == ["register"])
    // Removed in System Settings while dictation stays on: the choice stands.
    service.status = .off
    precondition(item.follow(dictation: true) == .off && service.calls == ["register"])
    // Turning dictation off and on again applies the switch again.
    precondition(item.follow(dictation: false) == .off && service.calls == ["register"] && service.applied == false)
    precondition(item.follow(dictation: true) == .on && service.calls == ["register", "register"])
    precondition(item.follow(dictation: false) == .off && service.calls.last == "unregister")
    // Added by hand while dictation is off: also left alone.
    service.status = .on
    precondition(item.follow(dictation: false) == .on && service.calls == ["register", "register", "unregister"])

    // FI-2: turned on in the guide, it waits for the guide to close, so macOS's 登录项已添加 notice
    // doesn't come with the microphone question. Off, and on outside the guide, apply at once.
    func targets(_ states: [(dictation: Bool, guideOpen: Bool)]) -> [Bool] {
      var applied: [Bool] = []
      for state in states {
        if let target = LoginItem.target(dictation: state.dictation, guideOpen: state.guideOpen), target != applied.last {
          applied.append(target)
        }
      }
      return applied
    }
    precondition(targets([(false, true), (true, true), (true, true), (true, false)]) == [false, true], "Registered at 完成")
    precondition(targets([(false, true), (true, true)]) == [false], "Not while the guide asks for the microphone")
    precondition(targets([(true, true), (false, true)]) == [false], "Off applies in the guide too")
    precondition(targets([(false, false), (true, false)]) == [false, true], "On in the settings applies at once")
    precondition(targets([(true, false)]) == [true], "A launch with dictation on follows it")

    // A failed registration is retried at the next launch.
    let failing = FakeService()
    failing.failRegister = true
    let retried = LoginItem(home: root, app: app, system: failing.system)
    precondition(retried.follow(dictation: true) == .off && failing.applied == nil)
    failing.failRegister = false
    precondition(retried.follow(dictation: true) == .on && failing.calls == ["register", "register"])

    // Waiting for approval counts as registered.
    let approval = FakeService()
    approval.status = .needsApproval
    precondition(LoginItem(home: root, app: app, system: approval.system).follow(dictation: true) == .needsApproval)
    precondition(approval.calls.isEmpty && approval.applied == true)

    // A copy that will move or vanish is never registered, and is tried again later.
    let translocated = root.appendingPathComponent("AppTranslocation/\(UUID().uuidString)/d/小飞鼠.app")
    try FileManager.default.createDirectory(at: translocated, withIntermediateDirectories: true)
    let moving = FakeService()
    precondition(LoginItem(home: root, app: translocated, system: moving.system).follow(dictation: true) == .off)
    precondition(moving.calls.isEmpty && moving.applied == nil)
    precondition(!LoginItem.isLasting(translocated) && LoginItem.isLasting(app))

    // Uninstalling removes it for good.
    let removed = FakeService()
    removed.status = .on
    removed.applied = true
    try LoginItem(home: root, app: app, system: removed.system).remove()
    precondition(removed.calls == ["unregister"] && removed.applied == nil && removed.status == .off)
    print("Login item: follows dictation, keeps a choice made in System Settings, retries failures")
  }
}

enum ResidencyChecks {
  // V2-T6-6: with dictation off, closing the window left 小飞鼠 running with no window and
  // no menu bar icon. Now only dictation keeps it in the background.
  @MainActor static func run() {
    for dictation in [false, true] {
      for window in [false, true] {
        for work in [false, true] {
          let next = Residency(dictation: dictation, windowOpen: window, unfinishedWork: work).next
          let expected: Residency.Next = dictation || window ? .stay : work ? .wait : .quit
          precondition(next == expected, "\(dictation) \(window) \(work)")
        }
      }
    }
    print("Residency: only dictation keeps 小飞鼠 in the background")
  }
}

enum UninstallChecks {
  final class Recorder: @unchecked Sendable {
    var calls: [String] = []
    var fail = false
    /// What a new process sees after the uninstall; nil answers fall back to `leaveInputSources`.
    var listed: (ime: Bool?, palette: Bool?) = (false, false)
    let login = LoginItemChecks.FakeService()

    func system(trashTo trash: URL) -> Uninstaller.System {
      login.status = .on
      login.applied = true
      return Uninstaller.System(
        leaveInputSources: { self.calls.append("sources"); return !self.fail },
        listedInputSources: { self.calls.append("listed"); return self.listed },
        stopProcesses: { self.calls.append("stop"); return !self.fail },
        loginItem: LoginItem.System(
          status: { self.login.status },
          register: { preconditionFailure("Uninstalling never registers") },
          unregister: {
            self.calls.append("login")
            if self.fail { throw CocoaError(.featureUnsupported) }
            self.login.status = .off
          },
          applied: { self.login.applied },
          remember: { self.login.applied = $0 }
        ),
        deleteKeychainItems: { self.calls.append("keychain"); return !self.fail },
        removeDefaults: { self.calls.append("defaults " + $0.joined(separator: ",")) },
        trash: { app in
          self.calls.append("trash")
          if self.fail { throw CocoaError(.fileWriteNoPermission) }
          try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
          try FileManager.default.moveItem(at: app, to: trash.appendingPathComponent(app.lastPathComponent))
        }
      )
    }
  }

  struct Install {
    let root: URL
    var home: URL { root.appendingPathComponent("home") }
    var app: URL { root.appendingPathComponent("Applications/小飞鼠.app") }
    var temporary: URL { root.appendingPathComponent("tmp") }
    var trash: URL { home.appendingPathComponent(".Trash") }

    /// What 1.3.9 and 1.4.1 leave on a Mac, plus files of other apps that must stay.
    static func make(_ root: URL, palette: Bool, legacyAgent: String) throws -> (Install, owned: [String], kept: [String]) {
      let install = Install(root: root)
      var owned = ["home/Library/Input Methods/Momonga.app/Contents/Info.plist",
                   "home/Library/Application Support/Momonga/settings.json",
                   "home/Library/Application Support/Momonga/Models/model.safetensors",
                   "home/Library/Application Support/.momonga-icon-\(UUID().uuidString)/Momonga.app/x",
                   "home/Library/Caches/app.momonga.studio/lock",
                   "home/Library/Caches/app.momonga.inputmethod.Momonga/x",
                   "home/Library/HTTPStorages/app.momonga.studio/x",
                   "home/Library/Saved Application State/app.momonga.studio.savedState/x",
                   "home/Library/LaunchAgents/app.momonga.studio.plist",
                   "home/Library/Rime/momonga_ice.schema.yaml",
                   "home/Library/Rime/momonga_ice/cn_dicts/base.dict.yaml",
                   "home/Library/Rime/momonga_ice.userdb/CURRENT",
                   "home/Library/Rime/.momonga-rime.lock",
                   "home/Library/Rime/.momonga-wanxiang-files.json",
                   "home/Library/Rime/build/momonga_ice.prism.bin",
                   "Applications/.momonga-update-\(UUID().uuidString)/state",
                   "tmp/momonga-update-\(UUID().uuidString)/x",
                   "tmp/momonga_ime_launch.json"]
      if palette { owned.append("home/Library/Input Methods/MomongaDictation.app/Contents/Info.plist") }
      let kept = ["home/Library/Application Support/Other/keep",
                  "home/Library/Caches/com.example.other/keep",
                  "home/Library/LaunchAgents/com.example.other.plist",
                  "home/Library/Input Methods/Other.app/keep",
                  "home/Library/Mobile Documents/com~apple~CloudDocs/Momonga/sync.yaml",
                  "home/Library/Rime/squirrel.custom.yaml",
                  "home/Library/Rime/default.custom.yaml",
                  "home/Library/Rime/wanxiang.dict.yaml",
                  "home/Library/Rime/build/wanxiang.prism.bin",
                  "Applications/Other.app/keep",
                  "tmp/other"]
      for path in owned + kept + ["Applications/小飞鼠.app/Contents/Info.plist"] {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(path.hasSuffix("app.momonga.studio.plist") ? legacyAgent.utf8 : path.utf8).write(to: url)
      }
      return (install, owned, kept)
    }

    func uninstaller(_ recorder: Recorder) -> Uninstaller {
      Uninstaller(home: home, app: app, temporary: temporary, system: recorder.system(trashTo: trash))
    }
  }

  static func exists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
  }

  static func run(_ root: URL) async throws {
    try everything(root)
    try failures(root.appendingPathComponent("failures"))
    try await lifecycle(root.appendingPathComponent("lifecycle"))
  }

  // V2-T6-7: there was no way to remove 小飞鼠. Uninstalling removes what 1.3.9 and 1.4.1
  // installed and leaves Squirrel's files, the iCloud folder and other apps alone.
  static func everything(_ root: URL) throws {
    let fm = FileManager.default
    for (name, palette, agent, rime) in [("1.4.1", true, LoginItemChecks.legacyAgent(), Uninstaller.Rime.ownFiles),
                                         ("1.3.9", false, LoginItemChecks.legacyAgent(abandon: false), .everything),
                                         ("keep", true, LoginItemChecks.legacyAgent(), .keep)] {
      let (install, owned, kept) = try Install.make(root.appendingPathComponent(name), palette: palette, legacyAgent: agent)
      let recorder = Recorder()
      let report = install.uninstaller(recorder).run(rime: rime)
      precondition(report.failures.isEmpty && report.trashedApp, "\(name): \(report.failures)")
      // The whole typing folder goes to the Trash before the app.
      precondition(recorder.calls == ["sources", "stop", "login", "keychain",
                                      "defaults app.momonga.studio,app.momonga.inputmethod.Momonga,app.momonga.inputmethod.DictationPalette"]
                   + (rime == .everything ? ["trash"] : []) + ["listed", "trash"], "\(name): \(recorder.calls)")
      // V2.1-PAL-29: a new process sees both gone, so the alert is the plain one.
      // V2.1-PAL-32: and the alert is just the title, with no text.
      let alert = Uninstaller.alert(report)
      precondition(report.notes.isEmpty && alert.title == "Momonga is uninstalled" && alert.text.isEmpty, "\(name): \(report.notes)")
      precondition(recorder.login.status == .off && recorder.login.applied == nil)
      precondition(exists(install.trash.appendingPathComponent("小飞鼠.app")) && !exists(install.app))
      for path in owned where !(rime == .keep && path.hasPrefix("home/Library/Rime/")) {
        precondition(!exists(install.root.appendingPathComponent(path)), "\(name) left \(path)")
      }
      for path in kept where !(rime == .everything && path.hasPrefix("home/Library/Rime/")) {
        precondition(exists(install.root.appendingPathComponent(path)), "\(name) removed \(path)")
      }
      switch rime {
      case .everything:
        precondition(!exists(install.home.appendingPathComponent("Library/Rime")))
        precondition(exists(install.trash.appendingPathComponent("Rime/momonga_ice.schema.yaml")))
      case .keep: precondition(exists(install.home.appendingPathComponent("Library/Rime/momonga_ice.schema.yaml")))
      case .ownFiles:
        let left = try fm.contentsOfDirectory(atPath: install.home.appendingPathComponent("Library/Rime").path)
        precondition(left.allSatisfy { !$0.lowercased().contains("momonga") }, "\(left)")
      }
    }
    // Squirrel shares the typing folder under any name: it is found by its bundle identifier in
    // the user's or the system's Input Methods folder. A test folder stands in for /Library.
    let system = root.appendingPathComponent("squirrel-system")
    func shared(_ home: URL) -> Bool {
      Uninstaller(home: home, app: root, temporary: root, system: Recorder().system(trashTo: root),
                  systemLibrary: system).squirrelInstalled
    }
    func app(_ library: URL, _ name: String, id: String) throws {
      let contents = library.appendingPathComponent("Input Methods/\(name)/Contents")
      try fm.createDirectory(at: contents, withIntermediateDirectories: true)
      try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
        .write(to: contents.appendingPathComponent("Info.plist"))
    }
    let home = root.appendingPathComponent("squirrel")
    precondition(!shared(home))
    try app(home.appendingPathComponent("Library"), "Squirrel.app", id: "com.example.other")
    precondition(!shared(home), "Another app named Squirrel.app counted as Squirrel")
    try app(home.appendingPathComponent("Library"), "鼠鬚管.app", id: "im.rime.inputmethod.Squirrel")
    precondition(shared(home), "Renamed Squirrel was not treated as sharing the typing folder")
    let other = root.appendingPathComponent("squirrel-other")
    precondition(!shared(other))
    try app(system, "Squirrel 1.0.app", id: "im.rime.inputmethod.Squirrel")
    precondition(shared(other), "Squirrel in the system folder was missed")
    // V2-E1-3: Momonga's filter in the typing folder stays while 万象's file, which stays,
    // lists it, and goes with Momonga's files otherwise.
    let filterRime = root.appendingPathComponent("filter/Library/Rime")
    try fm.createDirectory(at: filterRime.appendingPathComponent("lua"), withIntermediateDirectories: true)
    try Data(MomongaFilter.source.utf8).write(to: filterRime.appendingPathComponent(MomongaFilter.path))
    func removed() -> Bool {
      Uninstaller(home: root.appendingPathComponent("filter"), app: root, temporary: root,
                  system: Recorder().system(trashTo: root), systemLibrary: system)
        .rimeItems(.ownFiles).map(\.path).contains(filterRime.appendingPathComponent(MomongaFilter.path).path)
    }
    precondition(removed(), "The filter stayed without the line")
    try Data("patch:\n  'engine/filters/@before 0': lua_filter@*momonga_filter  # Momonga\n".utf8)
      .write(to: filterRime.appendingPathComponent("wanxiang.custom.yaml"))
    precondition(!removed(), "The filter went while 万象's file lists it")
    // V2-L1-1: the built-in pinyin's file lists it too, for the list of learned words.
    try fm.moveItem(at: filterRime.appendingPathComponent("wanxiang.custom.yaml"),
                    to: filterRime.appendingPathComponent("luna_pinyin_simp.custom.yaml"))
    precondition(!removed(), "The filter went while the built-in pinyin's file lists it")
    print("Uninstall: 1.3.9 and 1.4.1 installs removed; Squirrel, iCloud and other apps left alone")
  }

  /// Every step still runs when the others fail, and each failure says what to do.
  static func failures(_ root: URL) throws {
    let (install, owned, _) = try Install.make(root, palette: true, legacyAgent: LoginItemChecks.legacyAgent())
    let recorder = Recorder()
    recorder.fail = true
    let caches = install.home.appendingPathComponent("Library/Caches")
    let locked = getuid() != 0
    if locked { try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: caches.path) }
    let report = install.uninstaller(recorder).run(rime: .ownFiles)
    if locked { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: caches.path) }
    precondition(recorder.calls.count == 7 && !report.trashedApp)
    precondition(report.failures.count == (locked ? 5 : 4), "\(report.failures)")
    precondition(Set(report.failures).count == report.failures.count)
    precondition(report.failures.last!.contains("Trash"))
    // V2.1-PAL-29: this process said the sources stay on, but a new process sees them gone: no note.
    precondition(report.notes.isEmpty && !report.failures.contains { $0.contains("turned off") || $0.contains("turn off") })
    // V2.1-PAL-22, V2.1-PAL-29: what a new process still sees is a note, not a failure, and only
    // 小飞鼠's note names the Edit… list.
    let cases: [((ime: Bool?, palette: Bool?), [String])] = [
                            ((true, false), [Uninstaller.inputSourceNote]),
                            ((true, true), [Uninstaller.inputSourceNote, Uninstaller.paletteSourceNote]),
                            ((false, true), [Uninstaller.paletteSourceNote]),
                            // V2.1-PAL-33: no answer from the new process, while this process
                            // says the sources stay on: no note.
                            ((nil, nil), [])]
    for (index, (listed, notes)) in cases.enumerated() {
      let again = try Install.make(root.appendingPathComponent("listed-\(index)"), palette: true,
                                   legacyAgent: LoginItemChecks.legacyAgent()).0
      let probe = Recorder()
      probe.fail = listed.ime == nil
      probe.listed = listed
      let seen = again.uninstaller(probe).run(rime: .ownFiles)
      precondition(seen.notes == notes, "\(listed): \(seen.notes)")
    }
    precondition(Uninstaller.inputSourceNote.contains("Edit…") && !Uninstaller.paletteSourceNote.contains("Edit…"))
    precondition(!Uninstaller.inputSourceNote.contains("log out") && !Uninstaller.paletteSourceNote.contains("log out"))
    let both = Uninstaller.alert(report)
    precondition(both.title == "Momonga is uninstalled, but a few items are left" && both.text == report.failures.joined(separator: "\n"))
    let noteOnly = Uninstaller.alert(Uninstaller.Report(notes: [Uninstaller.inputSourceNote], trashedApp: true))
    precondition(noteOnly.title == "Momonga is uninstalled" && noteOnly.text == Uninstaller.inputSourceNote)
    let clean = Uninstaller.alert(Uninstaller.Report(trashedApp: true))
    precondition(clean.title == "Momonga is uninstalled" && clean.text.isEmpty)
    if locked {
      precondition(report.failures.contains { $0.contains("~/Library/Caches/app.momonga.studio") })
    }
    for path in owned where !path.contains("Library/Caches/") {
      precondition(!exists(install.root.appendingPathComponent(path)), "Left \(path)")
    }
    print("Uninstall: each failed step is reported with what to do, the rest still runs")
  }

  @MainActor static func lifecycle(_ root: URL) async throws {
    let (install, _, _) = try Install.make(root, palette: false, legacyAgent: LoginItemChecks.legacyAgent())
    let recorder = Recorder()
    let lifecycle = AppLifecycle.shared
    lifecycle.uninstaller = install.uninstaller(recorder)
    lifecycle.prepareUninstall = { "Busy" }
    precondition(lifecycle.uninstall() == "Busy" && !lifecycle.uninstalling && recorder.calls.isEmpty)
    var finished: Uninstaller.Report?
    lifecycle.prepareUninstall = { nil }
    lifecycle.finishUninstall = { finished = $0 }
    precondition(lifecycle.uninstall(rime: .keep) == nil && lifecycle.uninstalling)
    precondition(lifecycle.uninstall() == nil, "A second request is ignored")
    for _ in 0..<500 where finished == nil { try await Task.sleep(for: .milliseconds(10)) }
    precondition(finished?.trashedApp == true && recorder.calls.filter { $0 == "trash" }.count == 1)
    precondition(exists(install.home.appendingPathComponent("Library/Rime/momonga_ice.schema.yaml")))
    print("Uninstall: the model refuses while busy, runs once and hands the report back")

    // V2.1-PAL-11: after the report the app quits although the confirmation sheet is still open.
    // A window that prevents termination while modal makes NSApp.terminate return without quitting.
    _ = NSApplication.shared
    let windows = (0..<2).map { _ in
      NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: .titled, backing: .buffered, defer: true)
    }
    precondition(windows.allSatisfy(\.preventsApplicationTerminationWhenModal))
    var quits = 0
    AppQuit.now(windows) { quits += 1 }
    precondition(quits == 1 && !windows.contains(where: \.preventsApplicationTerminationWhenModal))
    print("Uninstall: quitting lifts the open sheet's hold on termination first")

    // V2.1-PAL-40: the alert after the uninstall stood on the confirmation sheet, which still said
    // 「正在卸载…」 with its spinner (VM, 27.3.1, builds 52 and 53). With a sheet attached the report
    // waits until AppKit has ended it; without one it is handed back at once, as above.
    let (confirmed, _, _) = try Install.make(root.appendingPathComponent("confirmed"), palette: true,
                                             legacyAgent: LoginItemChecks.legacyAgent())
    let shown = AppLifecycle()
    shown.uninstaller = confirmed.uninstaller(Recorder())
    let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: .titled, backing: .buffered, defer: false)
    let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .titled, backing: .buffered, defer: false)
    parent.beginSheet(sheet) { _ in }
    for _ in 0..<100 where parent.attachedSheet == nil { try await Task.sleep(for: .milliseconds(10)) }
    precondition(parent.attachedSheet === sheet, "The sheet must be attached for this check")
    shown.windows = { [parent] }
    var reports: [Uninstaller.Report] = []
    shown.prepareUninstall = { nil }
    shown.finishUninstall = { reports.append($0) }
    precondition(shown.uninstall(rime: .keep) == nil)
    for _ in 0..<500 where !shown.uninstallFinished { try await Task.sleep(for: .milliseconds(10)) }
    try await Task.sleep(for: .milliseconds(100))
    precondition(shown.uninstallFinished && reports.isEmpty, "The alert must wait for the sheet to end")
    parent.endSheet(sheet)
    for _ in 0..<200 where reports.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    precondition(reports.count == 1 && reports[0].trashedApp && parent.attachedSheet == nil)
    print("Uninstall: the closing alert waits until the confirmation has gone")
  }
}

enum SwitchShortcutChecks {
  /// AppleSymbolicHotKeys entries the way com.apple.symbolichotkeys stores them.
  static func table(_ entries: [String: String]) throws -> [String: Any] {
    let body = entries.map { "<key>\($0.key)</key>\($0.value)" }.joined()
    let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>\(body)</dict></plist>"
    return try PropertyListSerialization.propertyList(from: Data(xml.utf8), format: nil) as! [String: Any]
  }

  static func entry(enabled: Bool, _ character: Int, _ code: Int, _ flags: Int) -> String {
    "<dict><key>enabled</key><\(enabled)/><key>value</key><dict><key>parameters</key><array>"
      + "<integer>\(character)</integer><integer>\(code)</integer><integer>\(flags)</integer></array>"
      + "<key>type</key><string>standard</string></dict></dict>"
  }

  // The guide must teach the shortcut this Mac really uses, never send people to System Settings.
  @MainActor static func run() throws {
    // Nothing stored yet: the macOS defaults.
    let defaults = SwitchShortcut(hotKeys: nil, fnUsage: nil)
    precondition(defaults.keys == ["⌃Space", "⌃⌥Space"] && !defaults.globe)
    precondition(defaults.description == "Press ⌃Space to switch input methods.")
    // 🌐 only when it is set to change the input source; 2 is Emoji & Symbols.
    precondition(SwitchShortcut(hotKeys: nil, fnUsage: 1).description == "Press ⌃Space or 🌐 to switch input methods.")
    precondition(!SwitchShortcut(hotKeys: nil, fnUsage: 2).globe && !SwitchShortcut(hotKeys: nil, fnUsage: 0).globe)
    // The previous-source shortcut turned off: teach the next-source one.
    let next = SwitchShortcut(hotKeys: try table(["60": entry(enabled: false, 32, 49, 262_144),
                                                  "61": entry(enabled: true, 32, 49, 786_432)]), fnUsage: nil)
    precondition(next.keys == ["⌃⌥Space"] && next.description == "Press ⌃⌥Space to switch input methods.")
    // A changed shortcut is shown as set: ⌘⇧ and a letter, an F key with fn.
    let custom = SwitchShortcut(hotKeys: try table(["60": entry(enabled: true, 107, 40, 1_179_648),
                                                    "61": entry(enabled: true, 65_535, 122, 8_388_608)]), fnUsage: 1)
    precondition(custom.keys == ["⇧⌘K", "fnF1"] && custom.description == "Press ⇧⌘K or 🌐 to switch input methods.")
    // Both off and no 🌐: the input menu, which always works.
    let none = SwitchShortcut(hotKeys: try table(["60": entry(enabled: false, 32, 49, 262_144),
                                                  "61": entry(enabled: false, 32, 49, 786_432)]), fnUsage: 2)
    precondition(none.keys.isEmpty && none.description.contains("input menu") && !none.description.contains("Settings"))
    // A key that cannot be named is left out rather than shown wrong.
    let unnamed = SwitchShortcut(hotKeys: try table(["60": entry(enabled: true, 65_535, 200, 262_144)]), fnUsage: nil)
    precondition(unnamed.keys == ["⌃⌥Space"])

    let lifecycle = AppLifecycle.shared
    lifecycle.refreshSwitchShortcut { custom }
    precondition(lifecycle.switchShortcut == custom && lifecycle.switchShortcut.description == custom.description)
    lifecycle.refreshSwitchShortcut { defaults }
    print("Switch shortcut: follows this Mac's shortcuts and 🌐 key, falls back to the input menu")
    plainLine([defaults, SwitchShortcut(hotKeys: nil, fnUsage: 1), next, custom, none, unnamed])
  }

  // V2-W9-1: the line teaches switching right away and never asks for a restart. 2.0.0 said on
  // macOS 27 that a restart adds 小飞鼠 to the input menu and ⌃Space, which was never shown to be true.
  static func plainLine(_ shortcuts: [SwitchShortcut]) {
    for shortcut in shortcuts {
      let line = shortcut.description
      precondition(shortcut.keys.isEmpty && !shortcut.globe ? line.contains("input menu") : line.hasPrefix("Press "))
      precondition(!line.localizedCaseInsensitiveContains("restart") && !line.contains("Settings") && !line.contains("\n"))
    }
    print("Switch line: always the shortcut or the input menu, never a restart")
  }
}
