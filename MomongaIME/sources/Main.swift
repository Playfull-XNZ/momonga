//
//  Main.swift
//  Squirrel
//
//  Created by Leo Liu on 5/10/24.
//

import Darwin
import Foundation
import InputMethodKit

@main
struct SquirrelApp {
  private static let homeDir: URL = if let pwuid = getpwuid(getuid()) {
    URL(fileURLWithFileSystemRepresentation: pwuid.pointee.pw_dir, isDirectory: true, relativeTo: nil)
  } else {
    FileManager.default.homeDirectoryForCurrentUser
  }
  static let userDir = homeDir.appending(components: "Library", "Rime")
  static let cacheDir = homeDir.appending(components: "Library", "Caches", "app.momonga.inputmethod.Momonga")
  static let appDir: URL = {
    if Bundle.main.bundleURL.pathExtension == "app" {
      return Bundle.main.bundleURL
    }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Input Methods/Momonga.app", isDirectory: true)
  }()
  static let logDir = FileManager.default.temporaryDirectory.appending(component: "rime.momonga", directoryHint: .isDirectory)

  // swiftlint:disable:next cyclomatic_complexity
  static func main() {
    let rimeAPI: RimeApi_stdbool = sharedRimeAPI

    let handled = autoreleasepool {
      let installer = SquirrelInstaller()
      let args = CommandLine.arguments
      if args.count > 1 {
        switch args[1] {
        case "--quit":
          let bundleId = Bundle.main.bundleIdentifier!
          let runningInstances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
          runningInstances.forEach { $0.terminate() }
          return true
        case "--reload":
          // AppKit suspends normal notification delivery to inactive input methods.
          DistributedNotificationCenter.default().postNotificationName(.init("MomongaReloadNotification"), object: nil, userInfo: nil, deliverImmediately: true)
          return true
        case "--register-input-source", "--install":
          installer.register()
          return true
        case "--enable-input-source":
          if args.dropFirst(2).elementsEqual(["--parent-only"]) {
            guard installer.enable(parentOnly: true) else { exit(1) }
            return true
          }
          if args.count > 2 {
            let modes = args[2...].map { SquirrelInstaller.InputMode(rawValue: $0) }.compactMap { $0 }
            if !modes.isEmpty {
              installer.enable(modes: modes)
              return true
            }
          }
          guard installer.enable() else { exit(1) }
          return true
        case "--disable-input-source":
          if args.count > 2 {
            let modes = args[2...].map { SquirrelInstaller.InputMode(rawValue: $0) }.compactMap { $0 }
            if !modes.isEmpty {
              installer.disable(modes: modes)
              return true
            }
          }
          installer.disable()
          return true
        case "--select-input-source":
          if args.count > 2, let mode = SquirrelInstaller.InputMode(rawValue: args[2]) {
            installer.select(mode: mode)
          } else {
            installer.select()
          }
          return true
        case "--build":
          SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_update", comment: ""))
          var builderTraits = RimeTraits.rimeStructInit()
          builderTraits.setCString("rime.momonga-builder", to: \.app_name)
          rimeAPI.setup(&builderTraits)
          rimeAPI.deployer_initialize(nil)
          _ = rimeAPI.deploy()
          return true
        case "--sync":
          DistributedNotificationCenter.default().postNotificationName(.init("MomongaSyncNotification"), object: nil, userInfo: nil, deliverImmediately: true)
          return true
        case "--sync-quiet":
          DistributedNotificationCenter.default().postNotificationName(.init("MomongaSyncNotification"), object: "quiet", userInfo: nil, deliverImmediately: true)
          return true
        case "--ascii":
          DistributedNotificationCenter.default().postNotificationName(.init("MomongaToggleASCIIModeNotification"), object: "ascii", userInfo: nil, deliverImmediately: true)
          return true
        case "--nascii":
          DistributedNotificationCenter.default().postNotificationName(.init("MomongaToggleASCIIModeNotification"), object: "nascii", userInfo: nil, deliverImmediately: true)
          return true
        case "--validate-yaml":
          guard (3...4).contains(args.count), let data = try? Data(contentsOf: URL(fileURLWithPath: args[2])),
                let yaml = String(data: data, encoding: .utf8), !yaml.utf8.contains(0) else { exit(1) }
          var config = RimeConfig()
          guard rimeAPI.config_init(&config) else { exit(1) }
          defer { _ = rimeAPI.config_close(&config) }
          guard yaml.withCString({ rimeAPI.config_load_string(&config, $0) }) else { exit(1) }
          if args.count == 4 {
            if args[3] == "patch" {
              var iterator = RimeConfigIterator()
              guard rimeAPI.config_begin_map(&iterator, &config, "patch") else { exit(1) }
              rimeAPI.config_end(&iterator)
            } else {
              guard let name = rimeAPI.config_get_cstring(&config, "name"),
                    String(cString: name) == args[3] else { exit(1) }
            }
          }
          return true
        case "--health-check", "--getascii":
          let health = args[1] == "--health-check"
          let nonce = UUID().uuidString
          let expectedVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
          var responseReceived = false
          var asciiStatus = ""
          var healthExitCode: Int32 = 1
          let observer = DistributedNotificationCenter.default().addObserver(
            forName: .init(health ? "MomongaHealthReply" : "MomongaASCIIModeResponse"),
            object: nil,
            queue: .main
          ) { notification in
            if let status = notification.object as? String {
              if health {
                guard status == nonce,
                      notification.userInfo?["version"] as? String == expectedVersion else { return }
                let deploying = (notification.userInfo?["deploying"] as? Bool) == true
                let ok = (notification.userInfo?["ok"] as? Bool) ?? !deploying
                if deploying {
                  healthExitCode = 2
                } else if ok {
                  healthExitCode = 0
                } else {
                  healthExitCode = 1
                }
              }
              asciiStatus = status
              responseReceived = true
            }
          }
          DistributedNotificationCenter.default().postNotificationName(.init(health ? "MomongaHealthCheck" : "MomongaGetASCIIModeNotification"), object: health ? nonce : nil, userInfo: nil, deliverImmediately: true)
          let timeout = Date().addingTimeInterval(2.0)
          while !responseReceived && Date() < timeout {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
          }
          DistributedNotificationCenter.default().removeObserver(observer)
          if health {
            if !responseReceived || healthExitCode == 1 { exit(1) }
            if healthExitCode == 2 { exit(2) }
            print(asciiStatus)
            return true
          }
          if responseReceived {
            print(asciiStatus)
          } else {
            print("nascii")
          }
          return true
        case "--help":
          print(helpDoc)
          return true
        default:
          if args[1].hasPrefix("-") {
            fputs("MomongaIME: unrecognized option '\(args[1])'. Use --help for usage.\n", stderr)
            exit(1)
          }
          break
        }
      }
      return false
    }
    if handled {
      return
    }

    // An extra IMKServer overwrites the XPC endpoint, then removes it on exit.
    // A losing launcher may still appear in LaunchServices while it exits. Checking
    // the process list again here would let both contenders abandon startup.
    let lock = IMKEndpoint.ime.acquireInstanceLock(in: cacheDir)
    guard case .acquired = lock else { return }
    defer { lock.release() }

    autoreleasepool {
      let main = Bundle.main
      let connectionName = main.object(forInfoDictionaryKey: "InputMethodConnectionName") as! String
      let app = NSApplication.shared
      let delegate = SquirrelApplicationDelegate()
      app.delegate = delegate
      app.setActivationPolicy(.accessory)
      DeveloperFiles.start()
      let server = IMKServer(name: connectionName, bundleIdentifier: main.bundleIdentifier!)
      // InputMethodKit tells macOS where to reach this process from a timer that fires 10 ms
      // later. If the app is still launching, it waits for didFinishLaunching. A timer that first
      // fires just after that notification, while NSRunningApplication still says "launching",
      // waits for good: the process runs, but no key ever reaches it (V2.1-IK-1). Let the timer
      // fire here, before launching can end.
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))

      // Start the dictation bridge socket early before heavy Rime maintenance so v2.sock is
      // listening within ~20ms of launch.
      delegate.startDictationBridgeIfNeeded()

      // OpenCC uses relative dictionary paths from SharedSupport.
      FileManager.default.changeCurrentDirectoryPath(main.sharedSupportPath!)

      let problematic = delegate.problematicLaunchDetected()
      if problematic {
        print("Problematic launch detected — starting Rime without auto-maintenance.")
      }
      // Never skip setupRime()/initialize/loadSettings(): skipping Rime setup turns MomongaIME
      // into a permanent zombie where typing and Redeploy both fail.
      delegate.setupRime()
      delegate.startRime(fullCheck: false, skipMaintenance: problematic)
      delegate.loadSettings()
      print(problematic ? "Momonga input method started (safe mode)." : "Momonga input method started.")
      let version = main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
      let build = main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
      DeveloperLog.log("app", "start \(version) (\(build))\(problematic ? " in safe mode" : "")")

      withExtendedLifetime(server) {
        app.run()
      }
      print("Momonga input method stopped.")
      rimeAPI.finalize()
    }
    return
  }

  static let helpDoc = """
Supported arguments:
Perform actions:
  --quit                     quit the Momonga input method
  --reload                   deploy
  --sync                     sync user data
  --sync-quiet               sync user data without notification banners
  --build                    build all schemas in current directory
  --ascii                    turn on ASCII mode
  --nascii                   turn off ASCII mode
  --getascii                 get current ASCII mode status
Manage Momonga input sources:
  --install, --register-input-source    register input source
  --enable-input-source [source id...]  input source list optional
  --disable-input-source [source id...] input source list optional
  --select-input-source [source id]     input source optional
"""
}
