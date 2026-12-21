import Accelerate
import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import IOKit
import os

// MARK: - Audio Models

struct AudioInputDevice: Identifiable, Hashable {
  let id: String // CoreAudio device UID
  let deviceID: AudioDeviceID
  let name: String
  let isBuiltIn: Bool
  let isBluetooth: Bool
  let isVirtual: Bool
}

struct AudioStopResult {
  let remainingPCM: Data
  let totalPCMBytes: Int
  let audioDurationMs: Int
  let peakRMS: Float
  let containsSignal: Bool
  let activeVoiceFrames: Int
  let pauseCount: Int
  let pauseDurationMs: Int
}

// MARK: - Audio Recorder (Zero Accessibility / Zero Input Monitoring)

final class AudioRecorder {
  var onPCMChunk: ((Data) -> Void)?
  var onLevel: ((Float) -> Void)?
  var onDeviceError: ((String, Int) -> Void)?
  /// The microphone of the last recording, for the developer edition's record.
  private(set) var devDescription: [String: Any] = [:]

  struct VoiceActivity {
    // Count converted PCM bytes so route changes and variable tap sizes share one clock.
    private static let bytesPerMs = 32 // 16 kHz, 16-bit mono
    private var totalPCMBytes = 0
    private var peakRMS: Float = 0
    private var containsSignal = false
    private var activeVoiceFrames = 0
    private var pendingQuietBytes = 0
    private var pauseBytes = 0
    private var pauseCount = 0

    mutating func record(rms: Float, pcm: Data) {
      // The display meter clips very quiet input to zero. Check the samples
      // until the first signal so meter styling cannot discard a recording.
      if !containsSignal { containsSignal = pcm.contains(where: { $0 != 0 }) }
      record(rms: rms, pcmBytes: pcm.count)
    }

    mutating func record(rms: Float, pcmBytes: Int) {
      totalPCMBytes += pcmBytes
      if rms > peakRMS { peakRMS = rms }
      if rms > 0.08 {
        activeVoiceFrames += 1
        // Only speech resuming can turn a quiet interval into a completed pause.
        if pendingQuietBytes >= 500 * Self.bytesPerMs {
          pauseCount += 1
          pauseBytes += pendingQuietBytes
        }
        pendingQuietBytes = 0
      } else if activeVoiceFrames > 0 {
        pendingQuietBytes += pcmBytes
      }
    }

    func result(remainingPCM: Data) -> AudioStopResult {
      AudioStopResult(remainingPCM: remainingPCM, totalPCMBytes: totalPCMBytes,
                      audioDurationMs: totalPCMBytes / Self.bytesPerMs, peakRMS: peakRMS,
                      containsSignal: containsSignal || peakRMS > 0,
                      activeVoiceFrames: activeVoiceFrames, pauseCount: pauseCount,
                      pauseDurationMs: pauseBytes / Self.bytesPerMs)
    }
  }

  private final class ConverterPipeline {
    let targetFormat: AVAudioFormat
    private let lock = NSLock()
    private var cachedInputFormat: AVAudioFormat?
    private var monoFormat: AVAudioFormat?
    private var converter: AVAudioConverter?

    init(targetFormat: AVAudioFormat) {
      self.targetFormat = targetFormat
    }

    @discardableResult
    func prepare(for format: AVAudioFormat) -> Bool {
      guard format.sampleRate > 0 && format.channelCount > 0 else { return false }
      return lock.withLock {
        rebuildLocked(for: format)
        return converter != nil
      }
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
      guard buffer.frameLength > 0,
            buffer.format.sampleRate > 0,
            buffer.format.channelCount > 0 else {
        return nil
      }
      return lock.withLock {
        if cachedInputFormat == nil || cachedInputFormat != buffer.format {
          rebuildLocked(for: buffer.format)
        }
        guard let converter else { return nil }
        let sourceBuffer: AVAudioPCMBuffer
        if let monoFormat {
          guard let mixed = AudioRecorder.downmixToMonoFloat(buffer, targetFormat: monoFormat) else { return nil }
          sourceBuffer = mixed
        } else {
          sourceBuffer = buffer
        }
        guard sourceBuffer.frameLength > 0,
              sourceBuffer.format.sampleRate > 0,
              sourceBuffer.format.channelCount > 0 else {
          return nil
        }
        let ratio = targetFormat.sampleRate / sourceBuffer.format.sampleRate
        guard ratio.isFinite && ratio > 0 else { return nil }
        let estimatedFrames = Double(sourceBuffer.frameLength) * ratio + 64
        guard estimatedFrames.isFinite, estimatedFrames > 0, estimatedFrames < Double(UInt32.max) else {
          return nil
        }
        let capacity = max(256, AVAudioFrameCount(estimatedFrames))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }

        var provided = false
        var convErr: NSError?
        let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
          if provided {
            outStatus.pointee = .noDataNow
            return nil
          }
          provided = true
          outStatus.pointee = .haveData
          return sourceBuffer
        }
        guard status != .error, convErr == nil, outBuf.frameLength > 0,
              let int16Ptr = outBuf.int16ChannelData?[0] else {
          return nil
        }
        let byteCount = Int(outBuf.frameLength) * MemoryLayout<Int16>.size
        return Data(bytes: int16Ptr, count: byteCount)
      }
    }

    private func rebuildLocked(for format: AVAudioFormat) {
      cachedInputFormat = format
      if let direct = AVAudioConverter(from: format, to: targetFormat) {
        monoFormat = nil
        converter = direct
      } else if let mono = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: format.sampleRate,
        channels: 1,
        interleaved: false
      ), let monoConv = AVAudioConverter(from: mono, to: targetFormat) {
        // Multi-channel audio interfaces (>2 ch) without standard channel layouts may fail direct
        // conversion to mono; mix down to mono Float32 first, then resample to 16kHz Int16.
        monoFormat = mono
        converter = monoConv
      } else {
        monoFormat = nil
        converter = nil
      }
    }
  }

  private var engine: AVAudioEngine?
  private var boundDevice: AudioInputDevice?
  private var activeDeviceID: AudioDeviceID?
  private var activeTap: (node: AVAudioInputNode, format: AVAudioFormat)?
  private var configuredInputFormat: AVAudioFormat? { activeTap?.format }
  private var activePipeline: ConverterPipeline?
  private var configChangeObserver: NSObjectProtocol?
  private var isReconfiguring = false
  private var pcmBuffer = Data()
  private var activity = VoiceActivity()
  private let chunkByteSize = 6400 // 200ms @ 16kHz, 16-bit mono PCM
  private let queue = DispatchQueue(label: "app.momonga.studio.audio", qos: .userInitiated)
  private let queueKey = DispatchSpecificKey<UInt8>()
  private var isRecording = false

  init() {
    queue.setSpecific(key: queueKey, value: 1)
  }

  deinit {
    stop()
  }

  private func syncOnQueue<T>(_ body: () -> T) -> T {
    if DispatchQueue.getSpecific(key: queueKey) != nil {
      return body()
    }
    return queue.sync(execute: body)
  }

  // MARK: - Microphone Permission

  #if MOMONGA_TESTS
  /// Offscreen renders show this permission and these microphones instead of this Mac's.
  nonisolated(unsafe) static var testAuthorization: AVAuthorizationStatus?
  nonisolated(unsafe) static var testInputDevices: [AudioInputDevice]?
  #endif

  static func authorizationStatus() -> AVAuthorizationStatus {
    #if MOMONGA_TESTS
    if let testAuthorization { return testAuthorization }
    #endif
    return AVCaptureDevice.authorizationStatus(for: .audio)
  }

  static func requestPermission() async -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: return true
    case .notDetermined:
      return await withCheckedContinuation { cont in
        AVCaptureDevice.requestAccess(for: .audio) { granted in
          cont.resume(returning: granted)
        }
      }
    default: return false
    }
  }

  // MARK: - CoreAudio Device Discovery & Resolution

  static func availableInputDevices() -> [AudioInputDevice] {
    #if MOMONGA_TESTS
    if let testInputDevices { return testInputDevices }
    #endif
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var dataSize: UInt32 = 0
    let sizeStatus = AudioObjectGetPropertyDataSize(
      AudioObjectID(kAudioObjectSystemObject),
      &address,
      0,
      nil,
      &dataSize
    )
    guard sizeStatus == noErr, dataSize > 0 else { return [] }

    let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
    var deviceIDs = [AudioDeviceID](repeating: kAudioObjectUnknown, count: deviceCount)
    let dataStatus = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject),
      &address,
      0,
      nil,
      &dataSize,
      &deviceIDs
    )
    guard dataStatus == noErr else { return [] }

    var devices: [AudioInputDevice] = []
    devices.reserveCapacity(deviceCount)

    for devID in deviceIDs {
      guard devID != kAudioObjectUnknown else { continue }
      guard hasInputStreams(devID), isDeviceAlive(devID) else { continue }
      guard let uid = copyStringProperty(devID, selector: kAudioDevicePropertyDeviceUID), !uid.isEmpty else {
        continue
      }
      let name = copyStringProperty(devID, selector: kAudioDevicePropertyDeviceNameCFString) ?? uid
      let transport = transportType(of: devID)
      let isBuiltIn = (transport == kAudioDeviceTransportTypeBuiltIn)
      let isBluetooth = (
        transport == kAudioDeviceTransportTypeBluetooth ||
        transport == kAudioDeviceTransportTypeBluetoothLE
      )
      let isVirtual = (
        transport == kAudioDeviceTransportTypeVirtual ||
        transport == kAudioDeviceTransportTypeAggregate
      )
      devices.append(
        AudioInputDevice(
          id: uid,
          deviceID: devID,
          name: name,
          isBuiltIn: isBuiltIn,
          isBluetooth: isBluetooth,
          isVirtual: isVirtual
        )
      )
    }

    devices.sort { lhs, rhs in
      let lRank = lhs.isBuiltIn ? 0 : (lhs.isBluetooth ? 2 : (lhs.isVirtual ? 3 : 1))
      let rRank = rhs.isBuiltIn ? 0 : (rhs.isBluetooth ? 2 : (rhs.isVirtual ? 3 : 1))
      if lRank != rRank { return lRank < rRank }
      return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }
    return devices
  }

  static func defaultInputDeviceID() -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultInputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var deviceID: AudioDeviceID = kAudioObjectUnknown
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject),
      &address,
      0,
      nil,
      &size,
      &deviceID
    )
    guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
    return deviceID
  }

  private static var deviceUnavailable: NSError {
    NSError(domain: "AudioRecorder", code: -4, userInfo: [NSLocalizedDescriptionKey:
      L("所选麦克风不可用。请重新连接或在“设置 › 听写 › 麦克风”中选择其他麦克风。",
        "Microphone unavailable. Reconnect it or choose another in Settings › Dictation › Microphone.")])
  }

  private static var notResponding: NSError {
    NSError(domain: "AudioRecorder", code: -3, userInfo: [NSLocalizedDescriptionKey:
      L("麦克风暂未响应，请稍后重试。", "The microphone isn't responding. Try again shortly.")])
  }

  /// Device names, UIDs and formats of failed starts, for `log show --predicate 'subsystem == "app.momonga.studio"'`.
  /// Never audio or text.
  private static let log = Logger(subsystem: "app.momonga.studio", category: "audio")

  /// The inputs that can record now, and the system default among them.
  /// A closed lid disconnects the built-in mic, which can stay listed and even stay the default.
  private static func usableInputs() -> (devices: [AudioInputDevice], systemDefault: AudioInputDevice?) {
    let lidClosed = isLidClosed()
    let devices = availableInputDevices().filter { !($0.isBuiltIn && lidClosed) }
    let defaultID = defaultInputDeviceID()
    return (devices, devices.first { $0.deviceID == defaultID })
  }

  // Only “System Default” leaves device selection to the audio engine. When the chosen input is
  // missing, or there is no usable built-in mic, the system default stands in, so the caller can
  // name it. A built-in default is the built-in mic to prefer.
  private static func resolveTargetDevice(
    preference: AudioInputPreference, preferredUID: String
  ) throws -> (device: AudioInputDevice, standIn: Bool)? {
    if preference == .systemDefault { return nil }
    let (devices, systemDefault) = usableInputs()
    let chosen = preference == .specific ? devices.first { $0.id == preferredUID }
      : systemDefault?.isBuiltIn == true ? systemDefault : devices.first { $0.isBuiltIn }
    if let chosen { return (chosen, false) }
    guard let standIn = systemDefault ?? devices.first else { throw deviceUnavailable }
    return (standIn, true)
  }

  private static func isLidClosed() -> Bool {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    defer { IOObjectRelease(root) }
    let state = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
    return state?.takeRetainedValue() as? Bool ?? false
  }

  private static func matches(_ device: AudioInputDevice, on input: AVAudioInputNode) -> Bool {
    guard let unit = input.audioUnit, isDeviceAlive(device.deviceID),
          copyStringProperty(device.deviceID, selector: kAudioDevicePropertyDeviceUID) == device.id else { return false }
    var actual = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    return AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                0, &actual, &size) == noErr && actual == device.deviceID
  }

  private static func bind(_ device: AudioInputDevice, to input: AVAudioInputNode) -> Bool {
    guard let unit = input.audioUnit else { return false }
    var id = device.deviceID
    return AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                0, &id, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr &&
      matches(device, on: input)
  }

  // MARK: - Recording Lifecycle

  // Reading inputNode can block inside CoreAudio. Only the worker touches
  // this engine until discovery returns. It never starts capturing audio.
  private struct Input {
    let engine: AVAudioEngine
    let node: AVAudioInputNode
    let format: AVAudioFormat
    /// The chosen or stand-in input; nil for “System Default”.
    let device: AudioInputDevice?
    /// The device is not the system default, so it was bound to the engine.
    let bound: Bool
    let activeDevice: AudioDeviceID?
    let standIn: Bool
    var boundDevice: AudioInputDevice? { bound ? device : nil }
  }

  /// An input node does not convert. A bound device records in its own format, which the node's
  /// output side may not have taken yet; otherwise the node's output format is the recording format.
  private static func recordingFormat(of input: AVAudioInputNode, bound: Bool) -> AVAudioFormat {
    bound ? input.inputFormat(forBus: 0) : input.outputFormat(forBus: 0)
  }

  private static func discoverInput(preference: AudioInputPreference, preferredUID: String) throws -> Input {
    let target = try resolveTargetDevice(preference: preference, preferredUID: preferredUID)
    let engine = AVAudioEngine()
    let input = engine.inputNode
    // The engine already records from the system default input; binding it changes nothing and
    // can leave the engine unable to start. Bind any other device before requesting the format
    // to avoid activating a Bluetooth headset.
    let bound = target.map { $0.device.deviceID != defaultInputDeviceID() } ?? false
    if bound, let target, !bind(target.device, to: input) { throw deviceUnavailable }
    return Input(engine: engine, node: input, format: recordingFormat(of: input, bound: bound),
                 device: target?.device, bound: bound,
                 activeDevice: target?.device.deviceID ?? defaultInputDeviceID(), standIn: target?.standIn == true)
  }

  /// The system default input, for a bound device that failed to start. Never bound.
  private static func discoverDefault() throws -> Input {
    guard let device = usableInputs().systemDefault else { throw deviceUnavailable }
    let engine = AVAudioEngine()
    let input = engine.inputNode
    return Input(engine: engine, node: input, format: input.outputFormat(forBus: 0), device: device, bound: false,
                 activeDevice: device.deviceID, standIn: true)
  }

  // Completion, cancellation, stop and timeout all consume the same waiter
  // on the main queue. A timeout cannot cancel a synchronous HAL call.
  @MainActor private final class Startup {
    var waiter: CheckedContinuation<Input, Error>?
    func finish(_ result: Result<Input, Error>) {
      let pending = waiter
      waiter = nil
      pending?.resume(with: result)
    }
    nonisolated func cancel() {
      DispatchQueue.main.async { self.finish(.failure(CancellationError())) }
    }
  }
  private static let discoveryQueue = DispatchQueue(label: "app.momonga.studio.input", qos: .userInitiated)
  @MainActor private static var discovering = false
  private var startup: Startup?

  /// Returns the input that stands in for an unavailable choice, so the caller can name it.
  @discardableResult
  @MainActor func start(preference: AudioInputPreference = .preferBuiltIn, preferredUID: String = "",
                        timeout: TimeInterval = 3, isCurrent: () -> Bool = { true }) async throws -> AudioInputDevice? {
    try Task.checkCancellation()
    guard !Self.discovering, startup == nil else { throw Self.notResponding }
    stop()
    let setup = try await discover(timeout: timeout, isCurrent: isCurrent) {
      try Self.discoverInput(preference: preference, preferredUID: preferredUID)
    }
    do {
      try beginRecording(setup)
      return setup.standIn ? setup.device : nil
    } catch where setup.bound {
      // A bound device that cannot record falls back once to the system default, which the
      // notice names. The fallback is never bound, so it cannot fall back again.
      Self.log.notice("Trying the system default input: \(error.localizedDescription, privacy: .public)")
      do {
        let fallback = try await discover(timeout: timeout, isCurrent: isCurrent) { try Self.discoverDefault() }
        try beginRecording(fallback)
        Self.log.notice("Recording from the system default \(Self.identify(fallback.device, fallback.activeDevice).label, privacy: .public) instead")
        return fallback.device
      } catch let fallbackError {
        if fallbackError is CancellationError { throw fallbackError }
        Self.log.error("The system default input did not start either: \(fallbackError.localizedDescription, privacy: .public)")
        throw error
      }
    }
  }

  // No second probe starts while a HAL call is still stuck.
  @MainActor private func discover(timeout: TimeInterval, isCurrent: () -> Bool,
                                   _ body: @escaping @Sendable () throws -> Input) async throws -> Input {
    guard !Self.discovering, startup == nil else { throw Self.notResponding }
    Self.discovering = true
    let pending = Startup()
    startup = pending
    defer { if startup === pending { startup = nil } }
    let deadline = DispatchTime.now() + timeout
    let setup = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Input, Error>) in
        pending.waiter = waiter
        Self.discoveryQueue.async {
          let result = Result { try body() }
          DispatchQueue.main.async {
            Self.discovering = false
            pending.finish(result)
          }
        }
        DispatchQueue.main.asyncAfter(deadline: deadline) { pending.finish(.failure(Self.notResponding)) }
      }
    } onCancel: { pending.cancel() }
    guard !Task.isCancelled, startup === pending, isCurrent() else { throw CancellationError() }
    guard DispatchTime.now() < deadline else { throw Self.notResponding }
    return setup
  }

  /// The device's name, and its name and UID for the log.
  private static func identify(_ device: AudioInputDevice?, _ id: AudioDeviceID?) -> (name: String?, label: String) {
    let name = device?.name ?? id.flatMap { copyStringProperty($0, selector: kAudioDevicePropertyDeviceNameCFString) }
    let uid = device?.id ?? id.flatMap { copyStringProperty($0, selector: kAudioDevicePropertyDeviceUID) }
    return (name, "“\(name ?? "?")” [\(uid ?? "?")]")
  }

  private static func describe(_ format: AVAudioFormat) -> String {
    "\(Int(format.sampleRate)) Hz \(format.channelCount) ch"
  }

  /// Names the device on the card, and the device, its UID and the formats on both sides of the
  /// input node in the error and the system log, so a failure on another Mac can be explained.
  private static func startFailure(_ error: Error, _ setup: Input) -> NSError {
    let underlying = error as NSError
    let (name, label) = identify(setup.device, setup.activeDevice)
    let detail = "\(label) \(setup.bound ? "bound" : "system default"): "
      + "hardware \(describe(setup.node.inputFormat(forBus: 0))), node \(describe(setup.node.outputFormat(forBus: 0))), "
      + "\(underlying.domain) \(underlying.code)"
    log.error("Microphone did not start: \(detail, privacy: .public)")
    let next = L("请重试，或在“设置 › 听写 › 麦克风”中选择其他麦克风。",
                 "Try again, or choose another in Settings › Dictation › Microphone.")
    let message = name.map { L("“\($0)”无法开始录音（错误 \(underlying.code)）。", "\($0) couldn't start recording (error \(underlying.code)). ") }
      ?? L("麦克风无法开始录音（错误 \(underlying.code)）。", "The microphone couldn't start recording (error \(underlying.code)). ")
    return NSError(domain: "AudioRecorder", code: -5, userInfo: [
      NSLocalizedDescriptionKey: message + next, NSDebugDescriptionErrorKey: detail, NSUnderlyingErrorKey: underlying])
  }

  private func beginRecording(_ setup: Input) throws {
    let engine = setup.engine, input = setup.node, inputFormat = setup.format
    guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
      throw NSError(
        domain: "AudioRecorder",
        code: -1,
        userInfo: [NSLocalizedDescriptionKey: L("没有可用的麦克风。请连接麦克风后再试。", "No microphone available. Connect one and try again.")]
      )
    }
    guard let targetFormat = AVAudioFormat(
      commonFormat: .pcmFormatInt16,
      sampleRate: 16000,
      channels: 1,
      interleaved: true
    ) else {
      throw NSError(
        domain: "AudioRecorder",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: L("无法处理这个麦克风的声音。请换一个麦克风再试。", "Can't process sound from this microphone. Choose another and try again.")]
      )
    }
    let pipeline = ConverterPipeline(targetFormat: targetFormat)
    guard pipeline.prepare(for: inputFormat) else {
      throw NSError(
        domain: "AudioRecorder",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: L("无法处理这个麦克风的声音。请换一个麦克风再试。", "Can't process sound from this microphone. Choose another and try again.")]
      )
    }

    syncOnQueue {
      pcmBuffer.removeAll(keepingCapacity: true)
      activity = VoiceActivity()
      isRecording = true
    }

    self.engine = engine
    self.boundDevice = setup.boundDevice
    self.activeDeviceID = setup.activeDevice
    self.activePipeline = pipeline

    // Register configuration-change observer BEFORE engine.prepare()/start() so live
    // route or sample-rate changes during HAL wakeup are never missed.
    configChangeObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: engine,
      queue: .main
    ) { [weak self, weak engine] _ in
      guard let self = self, let engine = engine, self.engine === engine else { return }
      self.handleConfigurationChange(for: engine)
    }

    installInputTap(on: input, format: inputFormat, pipeline: pipeline)

    let hardware = input.inputFormat(forBus: 0)
    devDescription = ["name": Self.identify(setup.device, setup.activeDevice).name ?? "",
                      "kind": setup.device.map { $0.isBuiltIn ? "built-in" : $0.isBluetooth ? "bluetooth" : $0.isVirtual ? "virtual" : "external" } ?? "system default",
                      "sample_rate": Int(hardware.sampleRate), "channels": Int(hardware.channelCount),
                      "bound": setup.bound]
    devLog("audio", "microphone \(Self.identify(setup.device, setup.activeDevice).label) \(Self.describe(hardware)) \(setup.bound ? "bound" : "system default")")
    do {
      engine.prepare()
      try engine.start()
    } catch {
      let failure = Self.startFailure(error, setup)
      _ = releaseRecording()
      throw failure
    }
  }

  private func installInputTap(on input: AVAudioInputNode, format: AVAudioFormat, pipeline: ConverterPipeline) {
    // Unbound, pass format: nil so CoreAudio hardware format transitions or non-standard >2ch layouts
    // never throw an uncatchable Obj-C NSException; ConverterPipeline adapts dynamically. A bound
    // device's format may not have reached the node's output side, and the engine refuses to start
    // on a mismatch (-10868), so the tap names it. Read it right here: a tap rate that differs from
    // the hardware's raises too.
    let hardware = boundDevice == nil ? nil : input.inputFormat(forBus: 0)
    let requested = hardware.flatMap { $0.sampleRate > 0 && $0.channelCount > 0 ? $0 : nil }
    activeTap = (input, requested ?? format)
    let levelCallback = self.onLevel
    let chunkCallback = self.onPCMChunk
    input.installTap(onBus: 0, bufferSize: 2048, format: requested) { [weak self] buffer, _ in
      guard let self = self,
            buffer.frameLength > 0,
            buffer.format.sampleRate > 0,
            buffer.format.channelCount > 0 else { return }
      let rawRMS = Self.computeRMS(buffer: buffer)
      if let rawRMS {
        DispatchQueue.main.async { [weak self] in
          guard self != nil else { return }
          levelCallback?(rawRMS)
        }
      }

      guard let data = pipeline.convert(buffer), !data.isEmpty else { return }

      let rms: Float
      if let rawRMS {
        rms = rawRMS
      } else {
        rms = Self.computeInt16PCMRMS(data: data)
        DispatchQueue.main.async { [weak self] in
          guard self != nil else { return }
          levelCallback?(rms)
        }
      }

      self.queue.async { [weak self] in
        guard let self = self, self.isRecording else { return }
        self.activity.record(rms: rms, pcm: data)
        self.pcmBuffer.append(data)
        while self.pcmBuffer.count >= self.chunkByteSize {
          let chunk = self.pcmBuffer.prefix(self.chunkByteSize)
          self.pcmBuffer.removeFirst(self.chunkByteSize)
          chunkCallback?(Data(chunk))
        }
      }
    }
  }

  func stopAndFlushRemaining() -> AudioStopResult {
    startup?.cancel()
    startup = nil
    let result = releaseRecording()
    let callback = onLevel
    DispatchQueue.main.async { callback?(0) }
    return result
  }

  // A route change can fail between removing the old tap and installing its
  // replacement. Consume the installed tap once, before stopping the engine.
  private func detachInputTap() {
    guard let tap = activeTap else { return }
    activeTap = nil
    engine?.stop()
    tap.node.removeTap(onBus: 0)
  }

  private func releaseRecording() -> AudioStopResult {
    removeConfigChangeObserver()
    detachInputTap()
    engine = nil
    boundDevice = nil
    activeDeviceID = nil
    activePipeline = nil

    return syncOnQueue {
      isRecording = false
      let captured = activity.result(remainingPCM: pcmBuffer)
      pcmBuffer.removeAll(keepingCapacity: false)
      activity = VoiceActivity()
      return captured
    }
  }

  func stop() {
    _ = stopAndFlushRemaining()
  }

  // MARK: - Private Helpers

  private func removeConfigChangeObserver() {
    if let obs = configChangeObserver {
      NotificationCenter.default.removeObserver(obs)
      configChangeObserver = nil
    }
  }

  private static func formatsMatch(_ lhs: AVAudioFormat?, _ rhs: AVAudioFormat) -> Bool {
    guard let lhs else { return false }
    return lhs.sampleRate == rhs.sampleRate
      && lhs.channelCount == rhs.channelCount
      && lhs.commonFormat == rhs.commonFormat
      && lhs.isInterleaved == rhs.isInterleaved
  }

  private func handleConfigurationChange(for engine: AVAudioEngine) {
    guard !isReconfiguring else { return }
    devLog("audio", "route or format changed during recording")
    isReconfiguring = true
    defer { isReconfiguring = false }

    let currentFormat = Self.recordingFormat(of: engine.inputNode, bound: boundDevice != nil)
    let deviceStillMatches: Bool
    if let boundDevice {
      deviceStillMatches = Self.matches(boundDevice, on: engine.inputNode)
    } else if let currentDefault = Self.defaultInputDeviceID() {
      deviceStillMatches = (currentDefault == activeDeviceID && Self.isDeviceAlive(currentDefault))
    } else {
      deviceStillMatches = false
    }
    // Ignore benign notifications only if the engine is running on the same live device with an unchanged format.
    if engine.isRunning && deviceStillMatches && Self.formatsMatch(configuredInputFormat, currentFormat) {
      return
    }

    // Stop engine and remove tap FIRST so CoreAudio resets the graph before re-binding or querying format.
    detachInputTap()

    let deviceReady: Bool
    if let boundDevice {
      deviceReady = Self.isDeviceAlive(boundDevice.deviceID) && Self.bind(boundDevice, to: engine.inputNode)
    } else {
      let newDefault = Self.defaultInputDeviceID()
      activeDeviceID = newDefault
      deviceReady = newDefault.map { Self.isDeviceAlive($0) } ?? false
    }

    // Re-query the format AFTER stopping (and re-binding any explicit device) so the converter
    // adapts cleanly to the actual post-transition hardware format.
    let freshFormat = Self.recordingFormat(of: engine.inputNode, bound: boundDevice != nil)
    if deviceReady,
       freshFormat.sampleRate > 0,
       freshFormat.channelCount > 0,
       let pipeline = activePipeline,
       pipeline.prepare(for: freshFormat) {
      installInputTap(on: engine.inputNode, format: freshFormat, pipeline: pipeline)
      do {
        engine.prepare()
        try engine.start()
        return
      } catch {
        // Fall through to report device error cleanly.
      }
    }
    Self.log.error("""
      Microphone stopped after a route change: \(Self.identify(self.boundDevice, self.activeDeviceID).label, privacy: .public) \
      hardware \(Self.describe(engine.inputNode.inputFormat(forBus: 0)), privacy: .public), \
      node \(Self.describe(freshFormat), privacy: .public)
      """)
    let errorCallback = onDeviceError
    let stopped = stopAndFlushRemaining()
    errorCallback?(L("麦克风已断开，录音已停止。请重新连接或换一个麦克风再试。", "Microphone disconnected. Recording stopped. Reconnect it or choose another, then try again."),
                   stopped.audioDurationMs)
  }

  private static func hasInputStreams(_ deviceID: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreams,
      mScope: kAudioDevicePropertyScopeInput,
      mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    let status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size)
    return status == noErr && size > 0
  }

  private static func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyDeviceIsAlive,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    if !AudioObjectHasProperty(deviceID, &address) {
      // Virtual audio devices (BlackHole, Loopback, Continuity Camera, etc.) may not expose DeviceIsAlive.
      return hasInputStreams(deviceID)
    }
    var alive: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive)
    if status == noErr {
      return alive != 0
    }
    return status == kAudioHardwareUnknownPropertyError && hasInputStreams(deviceID)
  }

  private static func transportType(of deviceID: AudioDeviceID) -> UInt32 {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyTransportType,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var transport: UInt32 = kAudioDeviceTransportTypeUnknown
    var size = UInt32(MemoryLayout<UInt32>.size)
    let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
    return status == noErr ? transport : kAudioDeviceTransportTypeUnknown
  }

  private static func copyStringProperty(
    _ deviceID: AudioDeviceID,
    selector: AudioObjectPropertySelector
  ) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = withUnsafeMutablePointer(to: &value) { ptr in
      AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
    }
    guard status == noErr, let cfString = value?.takeRetainedValue() else {
      return nil
    }
    return cfString as String
  }

  private static func mapNormalizedRMS(_ bestRMS: Float) -> Float {
    // Map natural speech RMS (~0.005..0.15) smoothly to 0..1
    min(1.0, max(0.0, (bestRMS - 0.003) * 10.0))
  }

  @inline(__always)
  private static func decodeSigned24Bit(_ bytes: UnsafePointer<UInt8>, offset: Int, isBigEndian: Bool) -> Int32 {
    let b0 = bytes[offset]
    let b1 = bytes[offset + 1]
    let b2 = bytes[offset + 2]
    if isBigEndian {
      return (Int32(Int8(bitPattern: b0)) << 16) | (Int32(b1) << 8) | Int32(b2)
    }
    return (Int32(Int8(bitPattern: b2)) << 16) | (Int32(b1) << 8) | Int32(b0)
  }

  static func computeInt16PCMRMS(data: Data) -> Float {
    let sampleCount = data.count / MemoryLayout<Int16>.size
    guard sampleCount > 0 else { return 0 }
    let scale: Float = 1.0 / 32768.0
    var sum: Float = 0
    data.withUnsafeBytes { raw in
      guard raw.count >= sampleCount * MemoryLayout<Int16>.size else { return }
      var i = 0
      while i < sampleCount {
        let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
        let s = Float(sample) * scale
        sum += s * s
        i += 1
      }
    }
    return mapNormalizedRMS(sqrt(sum / Float(sampleCount)))
  }

  static func computeRMS(buffer: AVAudioPCMBuffer) -> Float? {
    let frames = Int(buffer.frameLength)
    guard frames > 0 else { return 0 }
    if let data = buffer.floatChannelData {
      var best: Float = 0
      let stride = vDSP_Stride(buffer.stride)
      for channel in 0..<Int(buffer.format.channelCount) {
        var rms: Float = 0
        vDSP_rmsqv(data[channel], stride, &rms, vDSP_Length(frames))
        best = max(best, rms)
      }
      return mapNormalizedRMS(best)
    }
    return readIntegerPCM(buffer, mono: nil).map { mapNormalizedRMS($0.peak) }
  }

  static func downmixToMonoFloat(_ buffer: AVAudioPCMBuffer, targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
    let frames = Int(buffer.frameLength)
    guard frames > 0, targetFormat.channelCount == 1,
          let mono = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: buffer.frameLength),
          let dst = mono.floatChannelData?[0] else { return nil }
    mono.frameLength = buffer.frameLength
    vDSP_vclr(dst, 1, vDSP_Length(frames))
    if let data = buffer.floatChannelData {
      let stride = vDSP_Stride(buffer.stride)
      var scale = 1 / Float(buffer.format.channelCount)
      for channel in 0..<Int(buffer.format.channelCount) {
        vDSP_vsma(data[channel], stride, &scale, dst, 1, dst, 1, vDSP_Length(frames))
      }
    } else {
      guard let result = readIntegerPCM(buffer, mono: dst) else { return nil }
      mono.frameLength = AVAudioFrameCount(result.frames)
    }
    return mono
  }

  // Integer PCM can be packed or padded, planar or interleaved. Decode the same
  // samples for the meter and the fallback mixer, even for non-native device formats.
  private static func readIntegerPCM(_ buffer: AVAudioPCMBuffer, mono: UnsafeMutablePointer<Float>?)
    -> (frames: Int, peak: Float)? {
    var peak: Float = 0
    let format = buffer.format.streamDescription.pointee
    let flags = format.mFormatFlags
    let channels = Int(format.mChannelsPerFrame)
    let stride = Int(format.mBytesPerFrame)
    let interleaved = buffer.format.isInterleaved
    let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
    guard format.mFormatID == kAudioFormatLinearPCM,
          flags & kAudioFormatFlagIsSignedInteger != 0, flags & kAudioFormatFlagIsFloat == 0,
          channels > 0, stride > 0, list.count >= (interleaved ? 1 : channels) else { return nil }

    let width = stride / (interleaved ? channels : 1)
    guard !interleaved || width * channels == stride else { return nil }
    let bigEndian = flags & kAudioFormatFlagIsBigEndian != 0
    let bits = format.mBitsPerChannel
    let frames = Int(buffer.frameLength)
    var validFrames = frames
    var validChannels = 0
    for channel in 0..<channels {
      let audio = list[interleaved ? 0 : channel]
      let count = min(frames, Int(audio.mDataByteSize) / stride)
      guard let data = audio.mData, count > 0 else { continue }
      validFrames = min(validFrames, count)
      validChannels += 1
      let start = UnsafeRawPointer(data).advanced(by: interleaved ? channel * width : 0)

      @inline(__always)
      func process(_ decode: (UnsafeRawPointer) -> Float) {
        if let mono {
          for i in 0..<count { mono[i] += decode(start.advanced(by: i * stride)) }
        } else {
          var sum: Float = 0
          for i in 0..<count {
            let value = decode(start.advanced(by: i * stride))
            sum += value * value
          }
          peak = max(peak, sqrt(sum / Float(count)))
        }
      }

      switch (width, bits) {
      case (2, 16):
        process {
          let raw = $0.loadUnaligned(as: Int16.self)
          return Float(bigEndian ? Int16(bigEndian: raw) : Int16(littleEndian: raw)) / 32768
        }
      case (3, 24) where flags & kAudioFormatFlagIsPacked != 0:
        process {
          let bytes = $0.assumingMemoryBound(to: UInt8.self)
          return Float(decodeSigned24Bit(bytes, offset: 0, isBigEndian: bigEndian)) / 8388608
        }
      case (4, 24), (4, 32):
        let low24 = bits == 24 && flags & kAudioFormatFlagIsAlignedHigh == 0
        process {
          let raw = $0.loadUnaligned(as: Int32.self)
          let sample = bigEndian ? Int32(bigEndian: raw) : Int32(littleEndian: raw)
          return Float(low24 ? sample << 8 : sample) / 2147483648
        }
      default: return nil
      }
    }
    guard validChannels > 0 else { return nil }
    if let mono {
      var scale = 1 / Float(validChannels)
      vDSP_vsmul(mono, 1, &scale, mono, 1, vDSP_Length(validFrames))
    }
    return (validFrames, peak)
  }
}

// MARK: - Subtle Audio & Haptic Feedback (Synthesized Soft Apple-Style Chimes)

enum AudioFeedback {
  private struct ToneSegment {
    let startSec: Double
    let durationSec: Double
    let frequencyHz: Double
    let peakGain: Double
  }

  private static let sampleRate: Double = 44_100
  private static let masterVolume: Float = 0.42

  // Warm ascending marimba-like two-note lift (C5 -> G5): unmistakably friendly "listening" cue, never an error beep
  private static let startChimeWAV: Data = synthesizeWAV(
    totalDurationSec: 0.145,
    tones: [
      ToneSegment(startSec: 0.000, durationSec: 0.068, frequencyHz: 523.25, peakGain: 0.24),
      ToneSegment(startSec: 0.044, durationSec: 0.095, frequencyHz: 783.99, peakGain: 0.30)
    ]
  )

  // Soft calm descending two-note resolution (E5 -> C5): gentle "finished" confirmation
  private static let stopChimeWAV: Data = synthesizeWAV(
    totalDurationSec: 0.125,
    tones: [
      ToneSegment(startSec: 0.000, durationSec: 0.052, frequencyHz: 659.25, peakGain: 0.20),
      ToneSegment(startSec: 0.036, durationSec: 0.085, frequencyHz: 523.25, peakGain: 0.22)
    ]
  )

  // Quiet muted downward tap (F4 -> D4): calm "cancelled" cue
  private static let cancelChimeWAV: Data = synthesizeWAV(
    totalDurationSec: 0.110,
    tones: [
      ToneSegment(startSec: 0.000, durationSec: 0.048, frequencyHz: 349.23, peakGain: 0.16),
      ToneSegment(startSec: 0.036, durationSec: 0.070, frequencyHz: 293.66, peakGain: 0.15)
    ]
  )

  @MainActor private static var activeSound: NSSound?

  static func playStart() {
    play(wavData: startChimeWAV, haptic: .generic)
  }

  static func playStop() {
    play(wavData: stopChimeWAV, haptic: .alignment)
  }

  static func playCancel() {
    play(wavData: cancelChimeWAV, haptic: .levelChange)
  }

  private static func play(wavData: Data, haptic: NSHapticFeedbackManager.FeedbackPattern) {
    if Thread.isMainThread {
      MainActor.assumeIsolated { playOnMain(wavData: wavData, haptic: haptic) }
    } else {
      DispatchQueue.main.async {
        MainActor.assumeIsolated { playOnMain(wavData: wavData, haptic: haptic) }
      }
    }
  }

  @MainActor private static func playOnMain(wavData: Data, haptic: NSHapticFeedbackManager.FeedbackPattern) {
    activeSound?.stop()
    if let sound = NSSound(data: wavData) {
      sound.volume = masterVolume
      activeSound = sound
      sound.play()
    }
    NSHapticFeedbackManager.defaultPerformer.perform(haptic, performanceTime: .now)
  }

  /// Generates a click-free 16-bit mono PCM WAV buffer with soft cosine attack and exponential decay.
  private static func synthesizeWAV(totalDurationSec: Double, tones: [ToneSegment]) -> Data {
    let sampleCount = max(1, Int((totalDurationSec * sampleRate).rounded()))
    var pcm = Data(capacity: sampleCount * 2)

    for i in 0..<sampleCount {
      let t = Double(i) / sampleRate
      var mixed = 0.0
      for tone in tones {
        let local = t - tone.startSec
        guard local >= 0 && local < tone.durationSec else { continue }
        let attackSec = min(0.007, tone.durationSec * 0.25)
        let releaseStart = max(attackSec, tone.durationSec - 0.016)

        let env: Double
        if local < attackSec {
          // Smooth raised-cosine fade-in (zero click)
          env = 0.5 * (1.0 - cos(.pi * local / attackSec))
        } else {
          // Natural acoustic decay + soft tail fade-out
          let decay = exp(-5.2 * (local - attackSec) / max(0.001, tone.durationSec - attackSec))
          if local > releaseStart {
            let tail = 0.5 * (1.0 + cos(.pi * (local - releaseStart) / max(0.001, tone.durationSec - releaseStart)))
            env = decay * tail
          } else {
            env = decay
          }
        }

        // Pure fundamental + subtle warm 2nd harmonic (marimba-like, soft & rounded)
        let phase = 2.0 * .pi * tone.frequencyHz * local
        let wave = 0.88 * sin(phase) + 0.12 * sin(2.0 * phase)
        mixed += wave * env * tone.peakGain
      }

      let clamped = max(-0.98, min(0.98, mixed))
      var sample = Int16((clamped * 32767.0).rounded()).littleEndian
      withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
    }

    return WAVEncoder.encode(pcm16Mono: pcm, sampleRate: UInt32(sampleRate))
  }
}
