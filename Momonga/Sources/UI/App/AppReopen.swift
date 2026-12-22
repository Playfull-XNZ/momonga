import Foundation

/// Opens the app again once it has quit. Setup needs this when macOS already has 小飞鼠 enabled and
/// only a new process can see that (`InputMethodProbe`). It follows a click, never by itself.
enum AppReopen {
  /// Tells the new launch to finish what the click started.
  static let argument = "--reopened"

  /// Starts a shell that outlives the app. It waits up to ten seconds for `pid` to quit, then
  /// opens the app on `page`.
  @discardableResult
  static func afterQuit(page: String, app: URL = Bundle.main.bundleURL, id: String = ReleaseVerifier.studioID,
                        pid: pid_t = getpid(), path: String = "/usr/bin:/bin") throws -> pid_t {
    try TrustedUpdate.Swap.spawnDetachedShell(
      arguments: ["-c", script, "momonga-reopen", String(pid), app.path, id, argument, "--tab", page],
      environment: ["PATH": path])
  }

  // LaunchServices can take a moment to notice that the app has gone. A copy that macOS ran from a
  // temporary place goes with it, and the identifier then finds the original.
  private static let script = #"""
    pid=$1 app=$2 id=$3
    shift 3
    n=0
    while kill -0 "$pid" 2>/dev/null; do
      n=$((n+1))
      [ "$n" -le 100 ] || exit 1
      sleep 0.1
    done
    for n in 1 2 3 4 5; do
      open "$app" --args "$@" && exit 0
      open -b "$id" --args "$@" && exit 0
      sleep 0.5
    done
    exit 1
    """#
}
