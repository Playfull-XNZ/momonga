import Darwin
import Foundation

// A dependency of the release preparation path, which this executable never runs.
func L(_ zh: String, _ en: String) -> String { en }

@main
struct InstanceProperties {
  static let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
  static func file(_ name: String) -> URL { root.appendingPathComponent(name) }

  static func waitFor(_ name: String) {
    let deadline = ProcessInfo.processInfo.systemUptime + 8
    while !FileManager.default.fileExists(atPath: file(name).path) {
      precondition(ProcessInfo.processInfo.systemUptime < deadline, "Timed out: \(name)")
      usleep(2_000)
    }
  }

  static func signalFile(_ name: String, _ text: String = "") throws {
    try Data(text.utf8).write(to: file(name), options: .atomic)
  }

  static func launch(_ arguments: [String]) throws -> Process {
    let p = Process()
    p.executableURL = Bundle.main.executableURL
    p.arguments = [root.path] + arguments
    try p.run()
    return p
  }

  static func contend(_ kind: String, _ index: Int) throws {
    let endpoint: IMKEndpoint = kind == "studio" ? .studio : .ime
    try signalFile("\(kind).ready.\(index)")
    waitFor("\(kind).go")
    let lock = endpoint.acquireInstanceLock(in: file(kind), temporary: root)
    switch lock {
    case .acquired(let files):
      defer { lock.release() }
      precondition(!files.isEmpty && files.allSatisfy { fcntl($0, F_GETFD) & FD_CLOEXEC != 0 })
      try signalFile("\(kind).result.\(index)", "owner")
      waitFor("\(kind).release")
      if endpoint == .studio {
        for peer in 0..<8 where peer != index {
          let event = try String(contentsOf: file("toggle.\(peer)"), encoding: .utf8)
          precondition(event == "MomongaControlNotification|\(token(peer))")
        }
        precondition(!FileManager.default.fileExists(atPath: file("toggle.\(index)").path))
      }
    case .alreadyLocked:
      if endpoint == .studio {
        // Write to the disposable owner's inbox, never the user's notification center.
        LaunchHandoff.forward(["--background", "--menu-toggle", token(index)], post: { name, id, info in
          precondition(info == nil)
          try! Data("\(name.rawValue)|\(id ?? "")".utf8).write(to: file("toggle.\(index)"), options: .withoutOverwriting)
        }, activate: { preconditionFailure("Background toggle activated the app") })
      }
      try signalFile("\(kind).result.\(index)", "busy")
    case .unavailable:
      preconditionFailure("Unexpected failure to open lock for \(kind)")
    }
  }

  static func token(_ index: Int) -> String {
    String(format: "12345678-1234-1234-1234-%012d", index)
  }

  static func checkRaces() throws {
    try signalFile("fallback") // A regular file prevents creating a cache directory.
    for kind in ["ime", "studio", "fallback"] {
      let peers = try (0..<8).map { try launch(["contend", kind, String($0)]) }
      for i in peers.indices { waitFor("\(kind).ready.\(i)") }
      try signalFile("\(kind).go")
      let results = try peers.indices.map { i -> String in
        let name = "\(kind).result.\(i)"
        waitFor(name)
        return try String(contentsOf: file(name), encoding: .utf8)
      }
      precondition(results.filter { $0 == "owner" }.count == 1)
      precondition(results.filter { $0 == "busy" }.count == peers.count - 1)
      let endpoint: IMKEndpoint = kind == "studio" ? .studio : .ime
      guard case .alreadyLocked = endpoint.acquireInstanceLock(in: file(kind), temporary: root) else {
        preconditionFailure("A late contender stole \(kind)")
      }
      if kind != "studio" {
        let other = kind == "ime" ? "fallback" : "ime"
        guard case .alreadyLocked = endpoint.acquireInstanceLock(in: file(other), temporary: root) else {
          preconditionFailure("A change in cache availability allowed two IME owners")
        }
      }
      try signalFile("\(kind).release")
      for p in peers { p.waitUntilExit(); precondition(p.terminationStatus == 0) }
      let next = endpoint.acquireInstanceLock(in: file(kind), temporary: root)
      guard case .acquired = next else {
        preconditionFailure("Owner failed to release \(kind)")
      }
      next.release()
    }
  }

  static func checkForwarding() {
    let launchModes = [([], true), (["--background"], false),
                       (["--momonga-update", UUID().uuidString], true),
                       (["--background", "--momonga-update", UUID().uuidString], false),
                       (["--momonga-update", "invalid"], true)]
    for token in [UUID().uuidString, "invalid", ""] {
      for page in ["appearance", "voice", ""] {
        for (flags, foreground) in launchModes {
          let args = flags + ["--tab", page, "--menu-toggle", token]
          var trace: [String] = []
          LaunchHandoff.forward(args, post: { name, object, info in
            trace.append([name.rawValue, object ?? "", info?["page"] as? String ?? ""].joined(separator: "|"))
          }, activate: { trace.append("activate") })
          var expected: [String] = []
          if UUID(uuidString: token) != nil { expected.append("MomongaControlNotification|\(token)|") }
          if foreground { expected += ["MomongaOpenWindowNotification||\(page)", "activate"] }
          precondition(trace == expected, "\(args) produced \(trace)")
        }
      }
    }
  }

  static func checkLockRecovery() throws {
    for endpoint in [IMKEndpoint.studio, .ime] {
      let cache = file("blocked-cache"), temp = file("blocked-temp")
      func acquire() -> IMKEndpoint.InstanceLock { endpoint.acquireInstanceLock(in: cache, temporary: temp) }
      try signalFile("blocked-cache")
      try signalFile("blocked-temp")
      guard case .unavailable = acquire() else { preconditionFailure("Opened blocked lock") }
      try FileManager.default.removeItem(at: temp)
      try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
      let fallback = acquire()
      if endpoint == .ime {
        guard case .acquired = fallback else { preconditionFailure("IME fallback failed") }
      } else {
        guard case .unavailable = fallback else { preconditionFailure("Unexpected studio fallback") }
      }
      try FileManager.default.removeItem(at: cache)
      if endpoint == .ime {
        guard case .alreadyLocked = acquire() else { preconditionFailure("Recovery admitted concurrent owners") }
      }
      fallback.release()
      let recovered = acquire()
      guard case .acquired(let files) = recovered else { preconditionFailure("Leaked lock on recovery") }
      precondition(files.count == (endpoint == .ime ? 2 : 1))
      recovered.release()
      for path in [cache, temp] { try FileManager.default.removeItem(at: path) }
    }
  }

  // The only group we ever signal is the disposable helper's own new group.
  static func terminateGroup(_ mode: String) throws {
    let pid = getpid()
    if getpgrp() != pid { precondition(setpgid(0, 0) == 0) }
    precondition(pid > 1 && getpgrp() == pid && getpgid(getppid()) != pid)
    let owner = IMKEndpoint.studio.acquireInstanceLock(in: file("studio"), temporary: root)
    guard case .acquired = owner else { preconditionFailure("Missing original owner") }
    let task = try TrustedUpdate.Swap.spawnDetachedShell(arguments: ["-c", """
      set -eu
      cd "$WORK"
      : > "$MODE.ready"
      i=0
      while [ ! -e "$MODE.release" ]; do
        i=$((i+1))
        [ "$i" -lt 500 ] || exit 1
        /bin/sleep 0.02
      done
      : > "$MODE.done"
      """], environment: ["WORK": root.path, "MODE": mode])
    waitFor("\(mode).ready")
    precondition(task != pid && getpgid(task) == task)
    let sig = mode == "term" ? SIGTERM : SIGKILL
    signal(SIGTERM, SIG_DFL)
    _ = killpg(pid, sig)
    preconditionFailure("Failed to terminate isolated group")
  }

  static func checkGroups() throws {
    for mode in ["term", "kill"] {
      let p = try launch(["teardown", mode])
      p.waitUntilExit()
      precondition(p.terminationReason == .uncaughtSignal)
      precondition(p.terminationStatus == (mode == "term" ? SIGTERM : SIGKILL))
      // A surviving updater must not inherit the dead owner's lock.
      let next = IMKEndpoint.studio.acquireInstanceLock(in: file("studio"), temporary: root)
      guard case .acquired = next else { preconditionFailure("Updater retained the studio lock") }
      guard case .alreadyLocked = IMKEndpoint.studio.acquireInstanceLock(in: file("studio"), temporary: root) else {
        preconditionFailure("Two successors admitted")
      }
      try signalFile("\(mode).release")
      waitFor("\(mode).done")
      next.release()
    }
  }

  /// V2-RM8-1: the app quits and opens again, with a stand-in for `open` and for the app.
  static func checkReopening() throws {
    let tools = root.appendingPathComponent("tools"), log = file("opened")
    try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: false)
    let open = tools.appendingPathComponent("open")
    // The first two calls fail, as they do while LaunchServices still counts the app as running.
    try Data("""
      #!/bin/sh
      if kill -0 "$(cat "\(root.path)/app.pid")" 2>/dev/null; then echo "too early" >> "\(log.path)"; fi
      printf '%s|' "$@" >> "\(log.path)"
      echo >> "\(log.path)"
      [ "$(wc -l < "\(log.path)")" -ge 3 ]

      """.utf8).write(to: open)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: open.path)
    let app = Process()
    app.executableURL = URL(fileURLWithPath: "/bin/sleep")
    app.arguments = ["0.6"]
    try app.run()
    try Data(String(app.processIdentifier).utf8).write(to: file("app.pid"))
    let bundle = URL(fileURLWithPath: "/Applications/小 飞鼠.app")
    let shell = try AppReopen.afterQuit(page: "input", app: bundle, id: "app.momonga.studio", pid: app.processIdentifier,
                                        path: tools.path + ":/usr/bin:/bin")
    precondition(getpgid(shell) == shell, "It must outlive the app's process group")
    var status: Int32 = 0
    precondition(waitpid(shell, &status, 0) == shell && status == 0)
    let calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
    let rest = "--args|\(AppReopen.argument)|--tab|input|"
    precondition(calls == ["\(bundle.path)|\(rest)", "-b|app.momonga.studio|\(rest)", "\(bundle.path)|\(rest)"], "\(calls)")
  }

  static func checkLaunchReceipts() throws {
    let id = UUID()
    let stage = TrustedUpdate.Swap.directory(for: Bundle.main.bundleURL, id: id)
    precondition(stage.path.hasPrefix(root.path + "/"))
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
    let receipt = stage.appendingPathComponent("ready")
    for state in ["prepared\n", "switching\n", "launching", "recovering\n", "rolled-back\n", "launching\n"] {
      try Data(state.utf8).write(to: stage.appendingPathComponent("state"))
      for token in ["invalid", UUID().uuidString, id.uuidString] {
        let p = try launch(["ack", "--background", "--momonga-update", token])
        p.waitUntilExit()
        precondition(p.terminationStatus == 0)
        if state == "launching\n" && token == id.uuidString {
          let pid = try String(contentsOf: receipt, encoding: .utf8)
          precondition(pid == String(p.processIdentifier))
        } else {
          precondition(!FileManager.default.fileExists(atPath: receipt.path))
        }
      }
    }
  }

  static func main() throws {
    let args = CommandLine.arguments
    precondition(root.path.hasPrefix("/private/tmp/momonga-instances."))
    if args.count > 2 {
      switch args[2] {
      case "contend": try contend(args[3], Int(args[4])!)
      case "teardown": try terminateGroup(args[3])
      case "ack": TrustedUpdate.acknowledgeLaunch()
      default: preconditionFailure()
      }
      return
    }
    try checkRaces()
    try checkLockRecovery()
    checkForwarding()
    try checkGroups()
    try checkReopening()
    try checkLaunchReceipts()
    print("Single-instance races, handoff and update process groups passed")
  }
}
