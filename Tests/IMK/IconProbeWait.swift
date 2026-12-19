import AppKit

// Used by the interactive icon probe while waiting for a source change or a
// helper. A nested RunLoop can fire timers without dispatching AppKit events.
@MainActor
enum IconProbeWait {
  static func pause(_ seconds: TimeInterval) async {
    try? await Task.sleep(for: .seconds(seconds))
  }

  static func finished(_ process: Process) async -> Bool {
    while process.isRunning { await pause(0.02) }
    return process.terminationStatus == 0
  }
}

#if CHECK_ICON_PROBE
@main
@MainActor
enum CheckIconProbe {
  static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    app.finishLaunching()
    Task { @MainActor in
      var received = 0
      let monitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined) { event in
        guard event.subtype.rawValue == 191 else { return event }
        received = event.data1
        return nil
      }
      @MainActor func post(_ id: Int) {
        let marker = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
          modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: 0, context: nil, subtype: 191, data1: id, data2: 0)!
        app.postEvent(marker, atStart: false)
      }
      post(1)
      await IconProbeWait.pause(0.34)
      guard received == 1 else { print("AppKit stalled while waiting for a source change"); exit(1) }
      let child = Process()
      child.executableURL = URL(fileURLWithPath: "/bin/sleep")
      child.arguments = ["0.25"]
      do { try child.run() } catch { print(error); exit(1) }
      post(2)
      let ok = await IconProbeWait.finished(child)
      guard ok && received == 2 else { print("AppKit stalled while waiting for a helper"); exit(1) }
      if let monitor { NSEvent.removeMonitor(monitor) }
      print("Icon probe: AppKit dispatched both markers during waits")
      exit(0)
    }
    app.run()
  }
}
#endif
