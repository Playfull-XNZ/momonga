import AppKit
import CryptoKit

enum TrustedUpdate {
  // 1.2.1 passes the transaction ID without the background flag.
  static func launchesInBackground(_ arguments: [String]) -> Bool {
    arguments.contains("--background") || transactionID(arguments) != nil
  }

  private static func transactionID(_ arguments: [String]) -> UUID? {
    guard let i = arguments.firstIndex(of: "--momonga-update"), i + 1 < arguments.count else { return nil }
    return UUID(uuidString: arguments[i + 1])
  }

  static func canSelfUpdate() async -> Bool {
    let fm = FileManager.default
    let app = Bundle.main.bundleURL
    let ime = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods/Momonga.app")
    guard fm.isWritableFile(atPath: app.deletingLastPathComponent().path),
          fm.isWritableFile(atPath: ime.deletingLastPathComponent().path) else {
      return false
    }
    return (try? ReleaseVerifier.publicKey(in: app)) != nil
      && (try? ReleaseVerifier.verify(app, ime: false, assess: false)) != nil
      && (try? ReleaseVerifier.verify(ime, ime: true, assess: false)) != nil
  }

  static func extractEmbeddedIME(to directory: URL) throws -> URL {
    let app = Bundle.main.bundleURL
    let identity = try ReleaseVerifier.verify(app, ime: false, allowDevelopment: true, assess: false)
    return try ReleaseVerifier.extractIME(from: app, identity: identity, to: directory, assess: false)
  }

  static func extractUpdate(_ archive: URL, to directory: URL, release: CoreReleaseInfo,
                            signature: Data, key: Curve25519.Signing.PublicKey) throws {
    let version = String(release.latestTag.dropFirst())
    let digest = try UpdateArchive.sha256(archive)
    guard release.digest == digest,
          key.isValidSignature(signature, for: ReleaseVerifier.manifest(version: version, digest: digest)) else {
      throw ReleaseVerifier.rejected(L("更新签名无效", "Invalid update signature"))
    }
    try Task.checkCancellation()
    try ReleaseVerifier.extractRelease(archive, to: directory)
  }

  static func prepare(archive: URL, signature: URL, release: CoreReleaseInfo, stage: URL) async throws -> Swap {
    let fm = FileManager.default
    let app = Bundle.main.bundleURL
    let ime = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods/Momonga.app")
    let current = try ReleaseVerifier.verify(app, ime: false)
    let currentIME = try ReleaseVerifier.verify(ime, ime: true)
    let key = try ReleaseVerifier.publicKey(in: app)
    let version = String(release.latestTag.dropFirst())
    guard current.team == currentIME.team else {
      throw ReleaseVerifier.rejected(L("已安装的应用与输入法发布者不匹配", "Installed app and input method publishers differ"))
    }
    let extracted = stage.appendingPathComponent("extracted")
    try extractUpdate(archive, to: extracted, release: release, signature: Data(contentsOf: signature), key: key)
    let identity = try ReleaseVerifier.verifyPair(at: extracted, scratch: stage.appendingPathComponent("embedded"))
    let newApp = extracted.appendingPathComponent("小飞鼠.app")
    let newIME = extracted.appendingPathComponent("Momonga.app")
    guard identity.team == current.team, identity.version == version,
          identity.build > max(current.build, currentIME.build),
          version.compare(current.version, options: .numeric) == .orderedDescending,
          version.compare(currentIME.version, options: .numeric) == .orderedDescending,
          try ReleaseVerifier.publicKey(in: newApp).rawRepresentation == key.rawRepresentation else {
      throw ReleaseVerifier.rejected(L("更新版本或发布者与已安装版本不匹配", "Release version or publisher mismatch"))
    }
    try Task.checkCancellation()
    let swap = Swap(app: app, ime: ime)
    try fm.createDirectory(at: swap.appStage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    do {
      try fm.createDirectory(at: swap.imeStage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let nextApp = swap.appStage.appendingPathComponent("next.app")
      let nextIME = swap.imeStage.appendingPathComponent("next.app")
      try fm.copyItem(at: newApp, to: nextApp)
      try fm.copyItem(at: newIME, to: nextIME)
      guard try ReleaseVerifier.verify(nextApp, ime: false) == identity,
            try ReleaseVerifier.verify(nextIME, ime: true) == identity else {
        throw ReleaseVerifier.rejected(L("暂存安装包校验失败", "Staged application verification failed"))
      }
      try Task.checkCancellation()
      return swap
    } catch {
      swap.discard()
      throw error
    }
  }

  // Only acknowledge the transaction that launched this process. A flag
  // supplies a UUID, never an arbitrary file name.
  static func acknowledgeLaunch() {
    guard let id = transactionID(CommandLine.arguments) else { return }
    let stage = Swap.directory(for: Bundle.main.bundleURL, id: id)
    let receipt = stage.appendingPathComponent("ready")
    guard let marker = try? String(contentsOf: stage.appendingPathComponent("state"), encoding: .utf8),
          marker == "launching\n" else { return }
    try? String(getpid()).write(to: receipt, atomically: true, encoding: .utf8)
  }

  struct Swap: Sendable {
    let app: URL
    let ime: URL
    let id = UUID()
    var appStage: URL { Self.directory(for: app, id: id) }
    var imeStage: URL { Self.directory(for: ime, id: id) }

    static func directory(for target: URL, id: UUID) -> URL {
      target.deletingLastPathComponent().appendingPathComponent(".momonga-update-" + id.uuidString)
    }

    func discard() {
      try? FileManager.default.removeItem(at: appStage)
      try? FileManager.default.removeItem(at: imeStage)
    }

    @MainActor func start() throws {
      let pid = NSRunningApplication.runningApplications(withBundleIdentifier: ReleaseVerifier.imeID)
        .first(where: { $0.bundleURL?.standardizedFileURL.path == ime.standardizedFileURL.path })?.processIdentifier ?? 0
      let journal = appStage.appendingPathComponent("transaction.plist")
      let record = ["application": app.path, "inputMethod": ime.path, "inputMethodStage": imeStage.path]
      try PropertyListEncoder().encode(record).write(to: journal, options: .atomic)
      // Clear any pre-update IME crash-loop marker so the updated bundle starts cleanly.
      try? FileManager.default.removeItem(
        at: FileManager.default.temporaryDirectory.appendingPathComponent("momonga_ime_launch.json")
      )
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/sh")
      process.environment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
        "TMPDIR": NSTemporaryDirectory(),
      ]
      process.arguments = ["-c", Self.script, "momonga-swap", app.path, ime.path, appStage.path,
                           imeStage.path, id.uuidString, String(getpid()), String(pid)]
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
    }

    // Stage each bundle on its own volume. A short-lived external process
    // waits for the current app to exit, then replaces both or restores both.
    // The state log and previous bundles remain available on failed recovery.
    static let script = #"""
    set -eu
    app=$1 ime=$2 a=$3 i=$4 id=$5 parent=$6 oldime=$7
    state() { echo "$1" > "$a/state.pending" && mv -f "$a/state.pending" "$a/state"; }
    wait_exit() {
      n=0
      while kill -0 "$1" 2>/dev/null; do
        n=$((n+1))
        [ "$n" -le 80 ] || return 1
        sleep 0.25
      done
    }
    restore() {
      target=$1 slot=$2
      if [ -d "$slot/previous.app" ]; then
        if [ -e "$target" ]; then mv "$target" "$slot/failed.app" || return 1; fi
        mv "$slot/previous.app" "$target"
      fi
    }
    rollback() {
      trap - EXIT INT TERM HUP
      set +e
      state recovering
      if [ -f "$a/ready" ]; then
        newpid=$(cat "$a/ready")
        case "$newpid" in ''|*[!0-9]*) ;; *) if [ "$newpid" -gt 1 ]; then kill "$newpid" && wait_exit "$newpid"; fi ;; esac
      fi
      if [ -d "$i/previous.app" ] && [ -x "$ime/Contents/MacOS/MomongaIME" ]; then
        "$ime/Contents/MacOS/MomongaIME" --quit
      fi
      ok=1
      restore "$app" "$a" || ok=0
      restore "$ime" "$i" || ok=0
      if [ "$ok" = 1 ]; then
        state rolled-back
        open -g "$ime"
        open -g "$app" --args --background
      else
        state recovery-required
      fi
      exit 1
    }
    state prepared
    trap 'rm -rf "$i" "$a"' EXIT
    trap 'exit 1' INT TERM HUP
    wait_exit "$parent"
    trap rollback EXIT
    if [ "$oldime" -gt 1 ] && kill -0 "$oldime" 2>/dev/null; then
      kill "$oldime"
      wait_exit "$oldime"
    fi
    state switching
    mv "$app" "$a/previous.app"
    mv "$a/next.app" "$app"
    mv "$ime" "$i/previous.app"
    mv "$i/next.app" "$ime"
    state launching
    bin="$ime/Contents/MacOS/MomongaIME"
    "$bin" --register-input-source
    open -g "$ime"
    n=0
    until "$bin" --health-check; do
      n=$((n+1))
      [ "$n" -le 8 ] || exit 1
      sleep 0.5
    done
    open -g "$app" --args --background --momonga-update "$id"
    n=0
    until [ -s "$a/ready" ]; do
      n=$((n+1))
      [ "$n" -le 120 ] || exit 1
      sleep 0.25
    done
    sleep 1
    kill -0 "$(cat "$a/ready")"
    "$bin" --health-check
    state committed
    trap - EXIT INT TERM HUP
    rm -rf "$i" "$a"
    """#
  }
}
