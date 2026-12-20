
// These definitions are local to the isolated audio test executable.
enum AudioInputPreference { case systemDefault, specific, preferBuiltIn }
func L(_ chinese: String, _ english: String) -> String { english }

enum Device {
  static var rate = 48000.0
  static var nextRate: Double?
  static var output: AudioDeviceID = 5
  static var volume: Float = 1
  static var muted = false
  static var writable = true
  static var steps: Float = 8
  static var events: [String] = []
  static var writes = 0
  static var bound: [AudioDeviceID] = []
  static var inputs: [AudioDeviceID] = [9]
  static var defaultInput: AudioDeviceID = 4
  static var rejectBind = false
  static var wrongBinding = false
  static var reusedDeviceID = false
  static var failStart = false
  static var onPrepare: (() -> Void)?
  static var onInputNode: (() -> Void)?
}

func AudioObjectHasProperty(_ id: UInt32, _ address: UnsafePointer<AudioObjectPropertyAddress>) -> Bool {
  if address.pointee.mSelector == kAudioDevicePropertyDeviceIsAlive { return id != 9 }
  return address.pointee.mSelector != kAudioHardwareServiceDeviceProperty_VirtualMainVolume || Device.writable
}

func AudioObjectIsPropertySettable(_ id: UInt32, _ address: UnsafePointer<AudioObjectPropertyAddress>,
                                   _ writable: UnsafeMutablePointer<DarwinBoolean>) -> OSStatus {
  writable.pointee = DarwinBoolean(Device.writable)
  return noErr
}

func AudioObjectGetPropertyDataSize(_ id: UInt32, _ address: UnsafePointer<AudioObjectPropertyAddress>,
                                    _ n: UInt32, _ query: UnsafeRawPointer?, _ size: UnsafeMutablePointer<UInt32>) -> OSStatus {
  size.pointee = address.pointee.mSelector == kAudioHardwarePropertyDevices ? UInt32(4 * Device.inputs.count) : 4
  return noErr
}

func AudioObjectGetPropertyData(_ id: UInt32, _ address: UnsafePointer<AudioObjectPropertyAddress>,
                                _ n: UInt32, _ query: UnsafeRawPointer?, _ size: UnsafeMutablePointer<UInt32>,
                                _ data: UnsafeMutableRawPointer) -> OSStatus {
  switch address.pointee.mSelector {
  case kAudioHardwarePropertyDefaultOutputDevice: data.storeBytes(of: Device.output, as: UInt32.self)
  case kAudioHardwarePropertyDefaultInputDevice: data.storeBytes(of: Device.defaultInput, as: UInt32.self)
  case kAudioHardwarePropertyDevices:
    for (i, device) in Device.inputs.enumerated() { data.storeBytes(of: device, toByteOffset: i * 4, as: UInt32.self) }
  case kAudioDevicePropertyTransportType:
    let transport = id == 9 ? kAudioDeviceTransportTypeVirtual :
      id == 7 ? kAudioDeviceTransportTypeBuiltIn : kAudioDeviceTransportTypeUSB
    data.storeBytes(of: transport, as: UInt32.self)
  case kAudioDevicePropertyDeviceIsAlive: data.storeBytes(of: 1, as: UInt32.self)
  case kAudioDevicePropertyDeviceUID, kAudioDevicePropertyDeviceNameCFString:
    let uid = id == 9 && !Device.reusedDeviceID ? "fixture" : "input-\(id)"
    data.assumingMemoryBound(to: Unmanaged<CFString>?.self).pointee = .passRetained(uid as CFString)
  case kAudioDevicePropertyMute: data.storeBytes(of: Device.muted ? 1 : 0, as: UInt32.self)
  case kAudioHardwareServiceDeviceProperty_VirtualMainVolume: data.storeBytes(of: Device.volume, as: Float.self)
  default: preconditionFailure("Unexpected selector")
  }
  return noErr
}

func AudioObjectSetPropertyData(_ id: UInt32, _ address: UnsafePointer<AudioObjectPropertyAddress>,
                                _ n: UInt32, _ query: UnsafeRawPointer?, _ size: UInt32,
                                _ data: UnsafeRawPointer) -> OSStatus {
  precondition(id == 5 && !Device.muted && Device.writable)
  Device.volume = (data.load(as: Float.self) * Device.steps).rounded() / Device.steps
  Device.writes += 1
  return noErr
}

func AudioUnitSetProperty(_ unit: String, _ key: UInt32, _ scope: UInt32, _ bus: UInt32,
                          _ device: UnsafePointer<UInt32>, _ size: UInt32) -> OSStatus {
  Device.bound.append(device.pointee)
  Device.events.append("bind")
  return Device.rejectBind ? -1 : noErr
}

func AudioUnitGetProperty(_ unit: String, _ key: UInt32, _ scope: UInt32, _ bus: UInt32,
                          _ device: UnsafeMutablePointer<UInt32>, _ size: UnsafeMutablePointer<UInt32>) -> OSStatus {
  precondition(key == kAudioOutputUnitProperty_CurrentDevice)
  device.pointee = Device.wrongBinding ? 19 : (Device.bound.last ?? Device.defaultInput)
  return noErr
}

final class AVAudioInputNode {
  let audioUnit: String? = "fixture"
  private(set) var tapped = false
  func outputFormat(forBus: Int) -> AVAudioFormat {
    AVAudioFormat(standardFormatWithSampleRate: Device.rate, channels: 1)!
  }
  func installTap(onBus: Int, bufferSize: Int, format: AVAudioFormat?, block: (AVAudioPCMBuffer, AVAudioTime) -> Void) {
    precondition(format == nil && Device.rate > 0)
    precondition(!tapped, "Installed a second tap without removing the first")
    tapped = true
    Device.events.append("tap")
  }
  func removeTap(onBus: Int) {
    precondition(Device.events.last == "stop")
    precondition(tapped, "Removed a tap twice after a failed configuration change")
    tapped = false
    Device.events.append("remove")
  }
}

final class AVAudioEngine: NSObject {
  private let input = AVAudioInputNode()
  var inputNode: AVAudioInputNode {
    Device.onInputNode?()
    return input
  }
  var isRunning = false
  func prepare() { Device.events.append("prepare"); Device.onPrepare?() }
  func start() throws {
    if Device.failStart { throw CancellationError() }
    Device.events.append("start")
    isRunning = true
  }
  func stop() {
    if let next = Device.nextRate { Device.rate = next }
    Device.events.append("stop")
    isRunning = false
  }
}

enum DispatchSource {
  static func makeTimerSource(queue: DispatchQueue) -> DispatchSourceTimer { DispatchSourceTimer() }
}

final class DispatchSourceTimer {
  private var tick: (() -> Void)?
  func schedule(deadline: DispatchTime, repeating: DispatchTimeInterval, leeway: DispatchTimeInterval) {}
  func setEventHandler(handler: @escaping () -> Void) { tick = handler }
  func cancel() { tick = nil }
  func resume() {}
  func fire() { tick?() }
}

extension AudioRecorder {
  @MainActor static func checkSelectionOwnership() async throws {
    let probe = AudioRecorder()
    var failures: [String] = []
    for inputs: [AudioDeviceID] in [[9], [4], [4, 7], [9, 7], [7, 4, 9]] {
      Device.inputs = inputs
      Device.defaultInput = inputs[0]
      for failure in 0...2 {
        Device.rejectBind = failure == 1
        Device.wrongBinding = failure == 2
        for preference in [AudioInputPreference.specific, .preferBuiltIn, .systemDefault] {
          for uid in ["", "input-4", "missing", "fixture"] {
            let requested: AudioDeviceID?
            switch preference {
            case .preferBuiltIn: requested = inputs.contains(7) ? 7 : (inputs[0] == 4 ? 4 : nil)
            case .specific: requested = inputs.first { ($0 == 9 ? "fixture" : "input-\($0)") == uid }
            case .systemDefault: requested = nil
            }
            Device.events = []
            Device.bound = []
            let mayStart = preference == .systemDefault || (requested != nil && failure == 0)
            do {
              try await probe.start(preference: preference, preferredUID: uid)
              if !mayStart || probe.boundDevice?.deviceID != requested || probe.activeDeviceID != (requested ?? inputs[0]) {
                failures.append("\(preference) \(uid) \(inputs) failure=\(failure)")
              }
              probe.stop()
            } catch {
              precondition(!mayStart && !Device.events.contains("tap") && !Device.events.contains("start"))
              precondition(probe.engine == nil && !error.localizedDescription.isEmpty)
            }
          }
        }
      }
    }
    Device.inputs = [9]
    Device.defaultInput = 4
    Device.rejectBind = false
    Device.wrongBinding = false
    precondition(failures.isEmpty, "Unexpected microphone selection in \(failures.count) cases: \(failures.prefix(3))")
    for failure in 0..<3 {
      var errors = 0
      probe.onDeviceError = { _, _ in errors += 1 }
      Device.rate = 48000
      try await probe.start(preference: .specific, preferredUID: "fixture")
      let engine = probe.engine!
      Device.rate = 16000
      Device.rejectBind = failure == 0
      Device.wrongBinding = failure == 1
      Device.reusedDeviceID = failure == 2
      NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
      precondition(errors == 1 && !engine.isRunning && probe.engine == nil && !engine.inputNode.tapped)
      Device.rejectBind = false
      Device.wrongBinding = false
      Device.reusedDeviceID = false
    }
    print("Microphone selection: missing UID, virtual default, built-in priority, failed bind, readback and recovery passed")
  }

  @MainActor static func checkStartup() async throws {
    // Some devices can stall in AVAudioEngine.inputNode before tap installation.
    // The main queue must keep handling shortcut releases during that call.
    let probe = AudioRecorder()
    Device.onInputNode = {
      let released = DispatchSemaphore(value: 0)
      DispatchQueue.main.async { released.signal() }
      precondition(released.wait(timeout: .now() + 1) == .success, "Input discovery blocked the main queue")
    }
    try await probe.start(preference: .systemDefault)
    Device.onInputNode = nil
    probe.stop()

    enum Outcome: CaseIterable { case timeout, cancel, release, stale }
    for outcome in Outcome.allCases {
      Device.events = []
      let release = DispatchSemaphore(value: 0)
      var attempt: Task<Void, Error>!
      await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
        Device.onInputNode = {
          started.resume()
          precondition(release.wait(timeout: .now() + 2) == .success, "Startup waited for the stuck device")
        }
        attempt = Task {
          try await probe.start(preference: .systemDefault, timeout: outcome == .timeout ? 0.1 : 3) {
            outcome != .stale
          }
        }
      }
      switch outcome {
      case .timeout: break
      case .cancel: attempt.cancel()
      case .release: _ = probe.stopAndFlushRemaining()
      case .stale: release.signal()
      }
      do { try await attempt.value; preconditionFailure("Unexpected microphone start") }
      catch {
        precondition(outcome == .timeout ? (error as NSError).code == -3 : error is CancellationError)
      }
      if outcome != .stale {
        // No queue of additional probes while the first HAL call is still stuck.
        do { try await probe.start(preference: .systemDefault); preconditionFailure() }
        catch { precondition((error as NSError).code == -3) }
        release.signal()
      }
      await withCheckedContinuation { drained in
        discoveryQueue.async { DispatchQueue.main.async { drained.resume() } }
      }
      Device.onInputNode = nil
      precondition(Device.events.isEmpty && probe.engine == nil && probe.configChangeObserver == nil)
      try await probe.start(preference: .systemDefault)
      precondition(Device.events == ["tap", "prepare", "start"])
      probe.stop()
    }
    print("Audio startup: main queue responsive, timeout, cancellation, key release, stale result and recovery passed")
  }

  @MainActor static func checkDevices() async throws {
    for explicit in [false, true] {
      for nextRate in [0.0, 16000, 44100, 48000] {
        for failure in [false, true] {
          let recorder = AudioRecorder()
          var errors = 0
          recorder.onDeviceError = { _, _ in errors += 1 }
          Device.rate = 48000
          Device.nextRate = nil
          Device.failStart = false
          Device.events = []
          Device.bound = []
          Device.onPrepare = { [weak recorder] in precondition(recorder?.configChangeObserver != nil) }
          try await recorder.start(preference: explicit ? .specific : .systemDefault, preferredUID: "fixture")
          guard let engine = recorder.engine else { preconditionFailure() }
          let before = Device.events
          NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
          precondition(Device.events == before)
          Device.failStart = failure
          Device.rate = 8000
          Device.nextRate = nextRate
          NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
          let ready = nextRate > 0 && !failure
          precondition(errors == (ready ? 0 : 1) && (recorder.engine != nil) == ready)
          precondition(Device.bound == (explicit ? [9, 9] : []))
          if ready { precondition(recorder.configuredInputFormat?.sampleRate == nextRate) }
          precondition(Device.events.filter { $0 == "tap" }.count == (nextRate > 0 ? 2 : 1))
          recorder.stop()
          precondition(!engine.inputNode.tapped)
          let events = Device.events
          NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
          precondition(events == Device.events && recorder.configChangeObserver == nil)
          // Restart on the other route. Delayed notifications from the previous
          // engine must not rebind the new device or consume its format change.
          Device.failStart = false
          Device.rate = 48000
          Device.nextRate = nil
          Device.bound = []
          try await recorder.start(preference: explicit ? .systemDefault : .specific, preferredUID: "fixture")
          let fresh = recorder.engine!
          let resumed = Device.events
          Device.rate = 16000
          NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
          precondition(fresh !== engine && Device.events == resumed)
          for _ in 0..<3 {
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: fresh)
          }
          precondition(fresh.isRunning && recorder.configuredInputFormat?.sampleRate == 16000)
          precondition(Device.events.dropFirst(resumed.count).filter { $0 == "tap" }.count == 1)
          precondition(Device.bound == (explicit ? [] : [9, 9]) && errors == (ready ? 0 : 1))
          recorder.stop()
        }
      }
    }
    Device.onPrepare = nil
    Device.rate = 0
    Device.events = []
    do { try await AudioRecorder().start(preference: .systemDefault); preconditionFailure() }
    catch { precondition(Device.events.isEmpty && (error as NSError).code == -1) }
    var object: AudioRecorder? = AudioRecorder()
    let released = { [weak object] in object == nil }
    let queue = object!.queue
    queue.sync { object = nil }
    precondition(released())
  }
}

extension VolumeDucker {
  static func checkLevels() {
    for steps: Float in [4, 8, 16, 100] {
      for ticks in 0...6 {
        for mode in 0...4 {
          let duck = VolumeDucker()
          duck.queue.sync {
            Device.steps = steps
            Device.volume = 1
            Device.muted = mode == 0
            Device.output = 5
            Device.writable = true
            Device.writes = 0
            duck.duckLocked()
            for _ in 0..<ticks { duck.rampTimer?.fire() }
            precondition(Device.writes == (mode == 0 ? 0 : ticks))
            let ducked = Device.volume
            switch mode {
            case 1: Device.volume = 0
            case 2: Device.muted = true
            case 3:
              Device.output = 0
              Device.writable = false
              duck.restoreLocked()
              precondition(duck.pendingRestore?.deviceID == 5)
              Device.writable = true
              duck.retryWorkItem?.perform()
            default: break
            }
            duck.restoreImmediately()
            precondition(Device.volume == (mode == 1 ? 0 : mode == 2 ? ducked : 1))
          }
        }
      }
    }
    var object: VolumeDucker? = VolumeDucker()
    let released = { [weak object] in object == nil }
    let queue = object!.queue
    queue.sync {
      object!.duckLocked()
      object!.rampTimer?.fire()
      object = nil
    }
    precondition(released() && Device.volume == 1)
  }
}

@main enum AudioDevices {
  static func main() async throws {
    try await AudioRecorder.checkSelectionOwnership()
    try await AudioRecorder.checkStartup()
    try await AudioRecorder.checkDevices()
    VolumeDucker.checkLevels()
    print("Audio engine restart, device binding, volume quantization, mute, route retry and queue teardown passed")
  }
}
enum WAVEncoder { static func encode(pcm16Mono: Data, sampleRate: UInt32) -> Data { preconditionFailure("Unexpected audio feedback") } }
