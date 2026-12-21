import AppKit
import CryptoKit
import Darwin

/// The latest app release as GitHub lists it. Persisted in update_state.json.
struct CoreReleaseInfo: Equatable, Codable {
  let latestTag: String
  let publishedAt: Date?
  let releaseURL: URL?
  var downloadURL: URL? = nil
  var assetSizeBytes: Int64? = nil
  var digest: String?
  var signatureURL: URL?
  var signatureSize: Int64?
  var signatureDigest: String?
}

enum TrustedUpdate {
  static func launchesInBackground(_ arguments: [String]) -> Bool {
    arguments.contains("--background")
  }

  /// The update transaction that launched this process, if any.
  static func transactionID(_ arguments: [String]) -> UUID? {
    guard let i = arguments.firstIndex(of: "--momonga-update"), i + 1 < arguments.count else { return nil }
    return UUID(uuidString: arguments[i + 1])
  }

  /// Why this copy cannot replace itself. Each case says what to do instead.
  enum Blocker: Equatable {
    /// Opened from a disk image, or from Downloads without being moved (translocated).
    case notInApplications
    /// A standard account, or a copy that another user installed.
    case noPermission
    case inputMethodFolder
    /// A development or unsigned build.
    case unsigned
    /// The installed input method does not verify. Launch-time repair replaces it.
    case inputMethod

    var message: String {
      switch self {
      case .notInApplications:
        return L("请先把小飞鼠拖到“应用程序”文件夹，从那里打开后再更新。",
                 "Move Momonga to the Applications folder, open it from there, then update.")
      case .noPermission:
        return L("当前账户不能替换“应用程序”里的小飞鼠。请用管理员账户更新，或下载新版安装包替换。",
                 "This account can’t replace Momonga in Applications. Update from an administrator account, or download the new version and replace it.")
      case .inputMethodFolder:
        return L("无法写入“输入法”文件夹，请检查它的权限后再试。",
                 "Momonga can’t write to the Input Methods folder. Check its permissions and try again.")
      case .unsigned:
        return L("这个版本不能自动更新，请下载正式版。", "This build can’t update itself. Download the release version.")
      case .inputMethod:
        return L("输入法组件需要修复，请重新打开小飞鼠后再试。", "The input method needs repair. Reopen Momonga and try again.")
      }
    }
  }

  /// Nil when an in-app update can replace both bundles. The swap renames the app out of its
  /// folder, so both the folder and the bundle must be writable by this user.
  static func selfUpdateBlocker(app: URL = Bundle.main.bundleURL,
                                home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                signed: (URL) -> Bool = {
                                  (try? ReleaseVerifier.publicKey(in: $0)) != nil
                                    && (try? ReleaseVerifier.verify($0, ime: false, assess: false)) != nil
                                },
                                verifiedIME: (URL) -> Bool = { (try? ReleaseVerifier.verify($0, ime: true, assess: false)) != nil })
    -> Blocker? {
    let fm = FileManager.default
    let ime = home.appendingPathComponent("Library/Input Methods/Momonga.app")
    let readOnly = (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    if readOnly || app.resolvingSymlinksInPath().path.contains("/AppTranslocation/") { return .notInApplications }
    guard fm.isWritableFile(atPath: app.deletingLastPathComponent().path), fm.isWritableFile(atPath: app.path) else {
      return .noPermission
    }
    guard fm.isWritableFile(atPath: ime.deletingLastPathComponent().path) else { return .inputMethodFolder }
    guard signed(app) else { return .unsigned }
    guard verifiedIME(ime) else { return .inputMethod }
    return nil
  }

  static func extractEmbeddedIME(to directory: URL, zhong: Bool) throws -> URL {
    let app = Bundle.main.bundleURL
    let identity = try ReleaseVerifier.verify(app, ime: false, allowDevelopment: true, assess: false)
    // Single-artwork development builds always install their bundled IME.
    if zhong && (!identity.development || ReleaseVerifier.hasIconVariants(in: app, development: true)) {
      return try ReleaseVerifier.extractIconIME(from: app, identity: identity, to: directory,
                                                zhong: true, assess: !identity.development)
    }
    return try ReleaseVerifier.extractIME(from: app, identity: identity, to: directory, assess: false)
  }

  // The installed bundle already reflects a choice pending reboot. The menu
  // and cursor may still show the old icon until the next reboot.
  static func imeForUpdate(replacing current: URL, standard: URL, alternate: () throws -> URL) throws -> URL {
    let zhong = try ReleaseVerifier.usesZhongIcon(in: current)
    let next = try zhong ? alternate() : standard
    guard try ReleaseVerifier.usesZhongIcon(in: next) == zhong else {
      throw ReleaseVerifier.rejected(L("更新包中的输入法图标不匹配", "The update has a different input method icon."))
    }
    return next
  }

  static func extractUpdate(_ archive: URL, to directory: URL, release: CoreReleaseInfo, signature: Data,
                            key: Curve25519.Signing.PublicKey, edition: Edition = .current) throws {
    let version = String(release.latestTag.dropFirst())
    let digest = try UpdateArchive.sha256(archive)
    guard release.digest == digest,
          key.isValidSignature(signature, for: ReleaseVerifier.manifest(version: version, digest: digest, edition: edition)) else {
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
    let (identity, standardIME) = try ReleaseVerifier.verifyRelease(
      at: extracted, extractingIMETo: stage.appendingPathComponent("embedded"))
    let newApp = extracted.appendingPathComponent("小飞鼠.app")
    guard identity.team == current.team, identity.version == version,
          identity.build > max(current.build, currentIME.build),
          version.compare(current.version, options: .numeric) == .orderedDescending,
          version.compare(currentIME.version, options: .numeric) == .orderedDescending,
          try ReleaseVerifier.edition(of: newApp) == .current,
          try ReleaseVerifier.publicKey(in: newApp).rawRepresentation == key.rawRepresentation else {
      throw ReleaseVerifier.rejected(L("更新版本或发布者与已安装版本不匹配", "Release version or publisher mismatch"))
    }
    try Task.checkCancellation()
    let newIME = try imeForUpdate(replacing: ime, standard: standardIME) {
      try ReleaseVerifier.extractIconIME(from: newApp, identity: identity,
                                         to: stage.appendingPathComponent("zhong"), zhong: true)
    }
    try Task.checkCancellation()
    let swap = Swap(app: app, ime: ime)
    try fm.createDirectory(at: swap.appStage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    do {
      try fm.createDirectory(
        at: swap.imeStage.deletingLastPathComponent(),
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      try fm.createDirectory(at: swap.imeStage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let nextApp = swap.appStage.appendingPathComponent("next.app")
      let nextIME = swap.imeStage.appendingPathComponent("next.app")
      try fm.copyItem(at: newApp, to: nextApp)
      try fm.copyItem(at: newIME, to: nextIME)
      guard try ReleaseVerifier.verify(nextApp, ime: false) == identity,
            try ReleaseVerifier.verify(nextIME, ime: true) == identity,
            try ReleaseVerifier.usesZhongIcon(in: nextIME) == ReleaseVerifier.usesZhongIcon(in: ime) else {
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
    guard launchesInBackground(CommandLine.arguments), let id = transactionID(CommandLine.arguments) else { return }
    let stage = Swap.directory(for: Bundle.main.bundleURL, id: id)
    let receipt = stage.appendingPathComponent("ready")
    guard let marker = try? String(contentsOf: stage.appendingPathComponent("state"), encoding: .utf8),
          marker == "launching\n" else { return }
    try? String(getpid()).write(to: receipt, atomically: true, encoding: .utf8)
  }

  struct Swap: Sendable {
    let app: URL
    let ime: URL
    let home: URL
    let id = UUID()

    init(app: URL, ime: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
      self.app = app
      self.ime = ime
      self.home = home
    }

    var appStage: URL { Self.directory(for: app, id: id) }
    /// Stage outside `~/Library/Input Methods/` so `imklaunchagent` never discovers duplicate
    /// `.app` bundles, while staying on the APFS Data volume for atomic same-volume `rename(2)`.
    var imeStage: URL { Self.imeStageDirectory(in: home, id: id) }

    static func directory(for target: URL, id: UUID) -> URL {
      target.deletingLastPathComponent().appendingPathComponent(".momonga-update-" + id.uuidString)
    }

    static func imeStageDirectory(in home: URL = FileManager.default.homeDirectoryForCurrentUser, id: UUID) -> URL {
      home
        .appendingPathComponent("Library/Application Support/Momonga", isDirectory: true)
        .appendingPathComponent(".update-" + id.uuidString)
    }

    func discard() {
      try? FileManager.default.removeItem(at: appStage)
      try? FileManager.default.removeItem(at: imeStage)
    }

    static func checkPOSIXSpawnResult(_ rc: Int32, fallback: POSIXErrorCode = .EIO) throws {
      guard rc == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: rc) ?? fallback)
      }
    }

    /// Spawns `/bin/sh` into its own process group (`POSIX_SPAWN_SETPGROUP`, `pgroup = 0`)
    /// so `launchd` does not SIGTERM/SIGKILL `momonga-swap` when `Momonga` exits to update,
    /// even if the user's LaunchAgent plist has not reloaded yet.
    @discardableResult
    static func spawnDetachedShell(
      executable execPath: String = "/bin/sh",
      arguments: [String],
      environment: [String: String]
    ) throws -> pid_t {
      let argvStrings = [execPath] + arguments
      let envpStrings = environment.map { "\($0.key)=\($0.value)" }

      var cArgv = argvStrings.map { strdup($0) }
      guard !cArgv.contains(where: { $0 == nil }) else {
        cArgv.forEach { if let ptr = $0 { free(ptr) } }
        throw POSIXError(.ENOMEM)
      }
      cArgv.append(nil)
      defer { cArgv.forEach { if let ptr = $0 { free(ptr) } } }

      var cEnvp = envpStrings.map { strdup($0) }
      guard !cEnvp.contains(where: { $0 == nil }) else {
        cEnvp.forEach { if let ptr = $0 { free(ptr) } }
        throw POSIXError(.ENOMEM)
      }
      cEnvp.append(nil)
      defer { cEnvp.forEach { if let ptr = $0 { free(ptr) } } }

      var fileActions: posix_spawn_file_actions_t?
      try checkPOSIXSpawnResult(posix_spawn_file_actions_init(&fileActions), fallback: .ENOMEM)
      defer { posix_spawn_file_actions_destroy(&fileActions) }
      try checkPOSIXSpawnResult(posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0), fallback: .EIO)
      try checkPOSIXSpawnResult(posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0), fallback: .EIO)
      try checkPOSIXSpawnResult(posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0), fallback: .EIO)

      var attr: posix_spawnattr_t?
      try checkPOSIXSpawnResult(posix_spawnattr_init(&attr), fallback: .ENOMEM)
      defer { posix_spawnattr_destroy(&attr) }

      let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
      try checkPOSIXSpawnResult(posix_spawnattr_setflags(&attr, flags), fallback: .EINVAL)
      try checkPOSIXSpawnResult(posix_spawnattr_setpgroup(&attr, 0), fallback: .EINVAL)

      var childPID: pid_t = 0
      try checkPOSIXSpawnResult(posix_spawn(&childPID, execPath, &fileActions, &attr, &cArgv, &cEnvp), fallback: .EIO)
      return childPID
    }

    @discardableResult
    @MainActor func start() throws -> pid_t {
      let expectedIMEPath = ime.standardizedFileURL.path
      let pid = NSRunningApplication.runningApplications(withBundleIdentifier: ReleaseVerifier.imeID)
        .first(where: { !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == expectedIMEPath })?.processIdentifier ?? 0
      let journal = appStage.appendingPathComponent("transaction.plist")
      // The version lets a restored app recognise its own rollback at the next launch.
      let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
      let record = ["application": app.path, "inputMethod": ime.path, "inputMethodStage": imeStage.path,
                    "fromVersion": version]
      try PropertyListEncoder().encode(record).write(to: journal, options: .atomic)
      // Clear any pre-update IME crash-loop marker so the updated bundle starts cleanly.
      try? FileManager.default.removeItem(
        at: FileManager.default.temporaryDirectory.appendingPathComponent("momonga_ime_launch.json")
      )
      return try Self.spawnDetachedShell(
        arguments: [
          "-c", Self.script, "momonga-swap", app.path, ime.path, appStage.path,
          imeStage.path, id.uuidString, String(getpid()), String(pid),
        ],
        environment: [
          "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
          "HOME": home.path,
          "TMPDIR": NSTemporaryDirectory(),
        ]
      )
    }

    // Stage each bundle on its own volume (IME outside ~/Library/Input Methods/).
    // A detached external process waits for the current app to exit, stops all
    // running IME instances, swaps both bundles, refreshes LaunchServices, verifies
    // health (tolerating active Rime deployment), or rolls back cleanly.
    static let script = #"""
    set -eu
    app=$1 ime=$2 a=$3 i=$4 id=$5 parent=$6 oldime=$7
    ime_bin="$ime/Contents/MacOS/MomongaIME"
    LSREGISTER=${LSREGISTER:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}
    state() { echo "$1" > "$a/state.pending" && mv -f "$a/state.pending" "$a/state"; }
    wait_exit() {
      n=0
      while kill -0 "$1" 2>/dev/null; do
        n=$((n+1))
        [ "$n" -le 80 ] || return 1
        sleep 0.25
      done
    }
    clear_ime_launch_guard() {
      if [ -n "${TMPDIR:-}" ]; then
        rm -f "${TMPDIR%/}/momonga_ime_launch.json"
      fi
    }
    ime_pids() {
      ps -axo pid=,comm= 2>/dev/null | awk -v target="$ime_bin" -v self="$$" '{
        pid = $1
        sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
        if (pid > 1 && pid != self && $0 == target) print pid
      }'
    }
    stop_ime() {
      extra=${1:-0}
      case "$extra" in
        ''|*[!0-9]*) ;;
        *)
          if [ "$extra" -gt 1 ] && kill -0 "$extra" 2>/dev/null; then
            kill "$extra" 2>/dev/null || true
            wait_exit "$extra" || return 1
          fi
          ;;
      esac
      tries=0
      while [ "$tries" -lt 4 ]; do
        pids=$(ime_pids)
        if [ -z "$pids" ]; then
          return 0
        fi
        for p in $pids; do
          kill "$p" 2>/dev/null || true
        done
        for p in $pids; do
          wait_exit "$p" || return 1
        done
        tries=$((tries+1))
      done
      [ -z "$(ime_pids)" ]
    }
    register_ime_bundle() {
      if [ -x "$LSREGISTER" ]; then
        "$LSREGISTER" -f "$ime" >/dev/null 2>&1 || true
      fi
    }
    wait_ime_healthy() {
      unhealthy=0
      deploying=0
      while true; do
        rc=0
        "$ime_bin" --health-check >/dev/null 2>&1 || rc=$?
        if [ "$rc" -eq 0 ]; then
          return 0
        elif [ "$rc" -eq 2 ]; then
          deploying=$((deploying+1))
          [ "$deploying" -le 150 ] || return 1
        else
          unhealthy=$((unhealthy+1))
          [ "$unhealthy" -le 8 ] || return 1
        fi
        sleep 0.5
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
      cp -f "$a/state" "$a/failed-at" 2>/dev/null
      state recovering
      if [ -f "$a/ready" ]; then
        newpid=$(cat "$a/ready")
        case "$newpid" in ''|*[!0-9]*) ;; *) if [ "$newpid" -gt 1 ]; then kill "$newpid" && wait_exit "$newpid"; fi ;; esac
      fi
      if [ -d "$i/previous.app" ]; then
        if [ -x "$ime_bin" ]; then
          "$ime_bin" --quit 2>/dev/null || true
        fi
        for p in $(ime_pids); do
          if ! wait_exit "$p"; then
            kill "$p" 2>/dev/null || true
            wait_exit "$p" || { kill -9 "$p" 2>/dev/null || true; wait_exit "$p" || true; }
          fi
        done
        for p in $(ime_pids); do
          kill "$p" 2>/dev/null || true
          wait_exit "$p" || { kill -9 "$p" 2>/dev/null || true; wait_exit "$p" || true; }
        done
      fi
      clear_ime_launch_guard
      ok=1
      restore "$app" "$a" || ok=0
      restore "$ime" "$i" || ok=0
      stop_ime 0
      if [ "$ok" = 1 ]; then
        register_ime_bundle
        state rolled-back
        sleep 0.25
        if [ -z "$(ime_pids)" ]; then
          clear_ime_launch_guard
          open -g "$ime"
        fi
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
    stop_ime "$oldime"
    clear_ime_launch_guard
    state switching
    mv "$app" "$a/previous.app"
    mv "$a/next.app" "$app"
    mv "$ime" "$i/previous.app"
    mv "$i/next.app" "$ime"
    stop_ime 0
    clear_ime_launch_guard
    state launching
    register_ime_bundle
    "$ime_bin" --register-input-source
    sleep 0.25
    if [ -z "$(ime_pids)" ]; then
      clear_ime_launch_guard
      open -g "$ime"
    fi
    wait_ime_healthy
    open -g "$app" --args --background --momonga-update "$id"
    n=0
    until [ -s "$a/ready" ]; do
      n=$((n+1))
      [ "$n" -le 120 ] || exit 1
      sleep 0.25
    done
    sleep 1
    kill -0 "$(cat "$a/ready")"
    wait_ime_healthy
    state committed
    trap - EXIT INT TERM HUP
    rm -rf "$i" "$a"
    """#
  }
}
