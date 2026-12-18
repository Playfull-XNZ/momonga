import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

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
  let activeVoiceFrames: Int
}

// MARK: - Audio Recorder (Zero Accessibility / Zero Input Monitoring)

final class AudioRecorder {
  var onPCMChunk: ((Data) -> Void)?
  var onLevel: ((Float) -> Void)?
  var onDeviceError: ((String) -> Void)?

  private var engine: AVAudioEngine?
  private var activeDeviceID: AudioDeviceID?
  private var configChangeObserver: NSObjectProtocol?
  private var pcmBuffer = Data()
  private var totalPCMBytes = 0
  private var peakRMS: Float = 0
  private var activeVoiceFrames = 0
  private let chunkByteSize = 6400 // 200ms @ 16kHz, 16-bit mono PCM
  private let queue = DispatchQueue(label: "app.momonga.studio.audio")
  private var isRecording = false

  deinit {
    stop()
  }

  // MARK: - Microphone Permission

  static func authorizationStatus() -> AVAuthorizationStatus {
    AVCaptureDevice.authorizationStatus(for: .audio)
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

  static func resolveTargetDevice(
    preference: AudioInputPreference,
    preferredUID: String
  ) -> AudioInputDevice? {
    switch preference {
    case .systemDefault:
      return nil

    case .specific:
      let devices = availableInputDevices()
      if !preferredUID.isEmpty, let matched = devices.first(where: { $0.id == preferredUID }) {
        return matched
      }
      // Preferred device disconnected or unset: fall back to built-in or system default.
      if let builtIn = devices.first(where: { $0.isBuiltIn }) {
        return builtIn
      }
      if let defaultID = defaultInputDeviceID(),
         let defaultDev = devices.first(where: { $0.deviceID == defaultID }) {
        return defaultDev
      }
      return nil

    case .preferBuiltIn:
      let devices = availableInputDevices()
      let defaultDev = defaultInputDeviceID().flatMap { defID in
        devices.first(where: { $0.deviceID == defID })
      }
      if let defaultDev {
        if defaultDev.isBluetooth {
          // Keep AirPods / Bluetooth headphones in crisp A2DP mode by routing mic capture
          // to the built-in mic (or a physical non-Bluetooth desk mic, skipping virtual loopback devices).
          return devices.first(where: { $0.isBuiltIn })
            ?? devices.first(where: { !$0.isBluetooth && !$0.isVirtual })
            ?? devices.first(where: { !$0.isBluetooth })
            ?? defaultDev
        }
        return defaultDev
      }
      return devices.first(where: { $0.isBuiltIn })
    }
  }

  // MARK: - Recording Lifecycle

  func start(preference: AudioInputPreference = .preferBuiltIn, preferredUID: String = "") throws {
    stop()
    let engine = AVAudioEngine()
    let input = engine.inputNode

    // Bind target AudioDeviceID BEFORE querying outputFormat / prepare / start
    // so Bluetooth headsets never drop from A2DP to HFP.
    let targetDevice = Self.resolveTargetDevice(preference: preference, preferredUID: preferredUID)
    var boundDeviceID: AudioDeviceID?
    if let targetDevice, let audioUnit = input.audioUnit {
      var devID = targetDevice.deviceID
      let status = AudioUnitSetProperty(
        audioUnit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        0,
        &devID,
        UInt32(MemoryLayout<AudioDeviceID>.size)
      )
      if status == noErr {
        boundDeviceID = targetDevice.deviceID
      }
    }

    let inputFormat = input.outputFormat(forBus: 0)
    guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
      throw NSError(
        domain: "AudioRecorder",
        code: -1,
        userInfo: [NSLocalizedDescriptionKey: L("未检测到可用麦克风输入设备", "No microphone input device available")]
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
        userInfo: [NSLocalizedDescriptionKey: L("无法初始化 16kHz PCM 转换器", "Unable to initialize audio converter")]
      )
    }
    let directConverter = AVAudioConverter(from: inputFormat, to: targetFormat)
    let monoIntermediateFormat: AVAudioFormat?
    let converter: AVAudioConverter
    if let directConverter {
      monoIntermediateFormat = nil
      converter = directConverter
    } else if let mono = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: inputFormat.sampleRate,
      channels: 1,
      interleaved: false
    ), let monoConverter = AVAudioConverter(from: mono, to: targetFormat) {
      // Multi-channel audio interfaces (>2 ch) without standard channel layouts may fail direct
      // conversion to mono; mix down to mono Float32 first, then resample to 16kHz Int16.
      monoIntermediateFormat = mono
      converter = monoConverter
    } else {
      throw NSError(
        domain: "AudioRecorder",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: L("无法初始化 16kHz PCM 转换器", "Unable to initialize audio converter")]
      )
    }

    let levelCallback = self.onLevel
    let chunkCallback = self.onPCMChunk

    queue.sync {
      pcmBuffer.removeAll(keepingCapacity: true)
      totalPCMBytes = 0
      peakRMS = 0
      activeVoiceFrames = 0
      isRecording = true
    }

    input.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
      guard let self = self else { return }
      let rms = Self.computeRMS(buffer: buffer)
      DispatchQueue.main.async { [weak self] in
        guard self != nil else { return }
        levelCallback?(rms)
      }

      let sourceBuffer: AVAudioPCMBuffer
      if let monoFormat = monoIntermediateFormat {
        guard let mixed = Self.downmixToMonoFloat(buffer, targetFormat: monoFormat) else { return }
        sourceBuffer = mixed
      } else {
        sourceBuffer = buffer
      }

      let ratio = targetFormat.sampleRate / sourceBuffer.format.sampleRate
      let capacity = max(256, AVAudioFrameCount(Double(sourceBuffer.frameLength) * ratio) + 64)
      guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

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
      guard status != .error, outBuf.frameLength > 0, let int16Ptr = outBuf.int16ChannelData?[0] else { return }
      let byteCount = Int(outBuf.frameLength) * MemoryLayout<Int16>.size
      let data = Data(bytes: int16Ptr, count: byteCount)

      self.queue.async { [weak self] in
        guard let self = self, self.isRecording else { return }
        if rms > self.peakRMS {
          self.peakRMS = rms
        }
        if rms > 0.08 {
          self.activeVoiceFrames += 1
        }
        self.totalPCMBytes += data.count
        self.pcmBuffer.append(data)
        while self.pcmBuffer.count >= self.chunkByteSize {
          let chunk = self.pcmBuffer.prefix(self.chunkByteSize)
          self.pcmBuffer.removeFirst(self.chunkByteSize)
          chunkCallback?(Data(chunk))
        }
      }
    }

    do {
      engine.prepare()
      try engine.start()
    } catch {
      input.removeTap(onBus: 0)
      engine.stop()
      queue.sync {
        isRecording = false
        pcmBuffer.removeAll(keepingCapacity: false)
        totalPCMBytes = 0
        peakRMS = 0
        activeVoiceFrames = 0
      }
      throw error
    }

    self.engine = engine
    self.activeDeviceID = boundDeviceID ?? Self.defaultInputDeviceID()

    configChangeObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: engine,
      queue: .main
    ) { [weak self, weak engine] _ in
      guard let self = self, let engine = engine, self.engine === engine else { return }
      self.handleConfigurationChange(for: engine)
    }
  }

  func stopAndFlushRemaining() -> AudioStopResult {
    removeConfigChangeObserver()
    if let engine = engine {
      engine.inputNode.removeTap(onBus: 0)
      engine.stop()
      self.engine = nil
    }
    activeDeviceID = nil

    var result = AudioStopResult(
      remainingPCM: Data(),
      totalPCMBytes: 0,
      audioDurationMs: 0,
      peakRMS: 0,
      activeVoiceFrames: 0
    )
    queue.sync {
      isRecording = false
      let remaining = pcmBuffer
      pcmBuffer.removeAll(keepingCapacity: false)
      let totalBytes = totalPCMBytes
      let durationMs = totalBytes * 1000 / 32_000
      result = AudioStopResult(
        remainingPCM: remaining,
        totalPCMBytes: totalBytes,
        audioDurationMs: durationMs,
        peakRMS: peakRMS,
        activeVoiceFrames: activeVoiceFrames
      )
      totalPCMBytes = 0
      peakRMS = 0
      activeVoiceFrames = 0
    }
    DispatchQueue.main.async { [weak self] in
      self?.onLevel?(0)
    }
    return result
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

  private func handleConfigurationChange(for engine: AVAudioEngine) {
    let deviceGone: Bool
    if let devID = activeDeviceID {
      deviceGone = !Self.isDeviceAlive(devID)
    } else {
      deviceGone = false
    }
    // Ignore stale setup-time notifications if the engine is still running on a live device.
    if engine.isRunning && !deviceGone {
      return
    }
    let errorCallback = onDeviceError
    stop()
    errorCallback?(L("音频输入设备已断开或配置变更，录音已停止", "Audio input device disconnected. Recording stopped."))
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
    guard AudioObjectHasProperty(deviceID, &address) else { return false }
    var alive: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &alive)
    if status == noErr {
      return alive != 0
    }
    // Virtual audio devices that don't expose DeviceIsAlive return UnknownProperty;
    // BadObject / BadDevice / HardwareNotRunning mean the device is gone.
    return status == kAudioHardwareUnknownPropertyError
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

  private static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
    let frameCount = Int(buffer.frameLength)
    guard frameCount > 0 else { return 0 }
    let channelCount = max(1, Int(buffer.format.channelCount))

    var bestRMS: Float = 0
    if let floatData = buffer.floatChannelData {
      if buffer.format.isInterleaved {
        let ptr = floatData[0]
        let totalSamples = frameCount * channelCount
        var sum: Float = 0
        var i = 0
        while i < totalSamples {
          let s = ptr[i]
          sum += s * s
          i += 1
        }
        bestRMS = sqrt(sum / Float(totalSamples))
      } else {
        let channelsToInspect = min(channelCount, 4)
        for ch in 0..<channelsToInspect {
          let ptr = floatData[ch]
          var sum: Float = 0
          var i = 0
          while i < frameCount {
            let s = ptr[i]
            sum += s * s
            i += 1
          }
          let chRMS = sqrt(sum / Float(frameCount))
          if chRMS > bestRMS {
            bestRMS = chRMS
          }
        }
      }
    } else if let int16Data = buffer.int16ChannelData {
      let scale: Float = 1.0 / 32768.0
      if buffer.format.isInterleaved {
        let ptr = int16Data[0]
        let totalSamples = frameCount * channelCount
        var sum: Float = 0
        var i = 0
        while i < totalSamples {
          let s = Float(ptr[i]) * scale
          sum += s * s
          i += 1
        }
        bestRMS = sqrt(sum / Float(totalSamples))
      } else {
        let channelsToInspect = min(channelCount, 4)
        for ch in 0..<channelsToInspect {
          let ptr = int16Data[ch]
          var sum: Float = 0
          var i = 0
          while i < frameCount {
            let s = Float(ptr[i]) * scale
            sum += s * s
            i += 1
          }
          let chRMS = sqrt(sum / Float(frameCount))
          if chRMS > bestRMS { bestRMS = chRMS }
        }
      }
    } else if let int32Data = buffer.int32ChannelData {
      let scale: Float = 1.0 / 2147483648.0
      if buffer.format.isInterleaved {
        let ptr = int32Data[0]
        let totalSamples = frameCount * channelCount
        var sum: Float = 0
        var i = 0
        while i < totalSamples {
          let s = Float(ptr[i]) * scale
          sum += s * s
          i += 1
        }
        bestRMS = sqrt(sum / Float(totalSamples))
      } else {
        let channelsToInspect = min(channelCount, 4)
        for ch in 0..<channelsToInspect {
          let ptr = int32Data[ch]
          var sum: Float = 0
          var i = 0
          while i < frameCount {
            let s = Float(ptr[i]) * scale
            sum += s * s
            i += 1
          }
          let chRMS = sqrt(sum / Float(frameCount))
          if chRMS > bestRMS { bestRMS = chRMS }
        }
      }
    }

    // Map natural speech RMS (~0.005..0.15) smoothly to 0..1
    return min(1.0, max(0.0, (bestRMS - 0.003) * 10.0))
  }

  private static func downmixToMonoFloat(_ buffer: AVAudioPCMBuffer, targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
    let frameCount = Int(buffer.frameLength)
    guard frameCount > 0,
          let mono = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: buffer.frameLength),
          let dst = mono.floatChannelData?[0] else {
      return nil
    }
    mono.frameLength = buffer.frameLength
    let chCount = max(1, Int(buffer.format.channelCount))
    let invCh = 1.0 / Float(chCount)
    if let floatData = buffer.floatChannelData {
      if buffer.format.isInterleaved {
        let src = floatData[0]
        for f in 0..<frameCount {
          var sum: Float = 0
          let base = f * chCount
          for c in 0..<chCount { sum += src[base + c] }
          dst[f] = sum * invCh
        }
      } else {
        for f in 0..<frameCount { dst[f] = 0 }
        for c in 0..<chCount {
          let src = floatData[c]
          for f in 0..<frameCount { dst[f] += src[f] * invCh }
        }
      }
      return mono
    }
    if let int16Data = buffer.int16ChannelData {
      let scale = invCh / 32768.0
      if buffer.format.isInterleaved {
        let src = int16Data[0]
        for f in 0..<frameCount {
          var sum: Float = 0
          let base = f * chCount
          for c in 0..<chCount { sum += Float(src[base + c]) }
          dst[f] = sum * scale
        }
      } else {
        for f in 0..<frameCount { dst[f] = 0 }
        for c in 0..<chCount {
          let src = int16Data[c]
          for f in 0..<frameCount { dst[f] += Float(src[f]) * scale }
        }
      }
      return mono
    }
    return nil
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

    // Standard 44-byte RIFF/WAVE header (16-bit mono 44.1kHz)
    let dataSize = UInt32(pcm.count)
    let riffSize = UInt32(36) + dataSize
    var header = Data(capacity: 44 + pcm.count)
    header.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
    appendLE(riffSize, to: &header)
    header.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
    header.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
    appendLE(UInt32(16), to: &header)                   // PCM chunk size
    appendLE(UInt16(1), to: &header)                    // PCM format
    appendLE(UInt16(1), to: &header)                    // 1 channel (mono)
    appendLE(UInt32(44_100), to: &header)               // sample rate
    appendLE(UInt32(44_100 * 2), to: &header)           // byte rate
    appendLE(UInt16(2), to: &header)                    // block align
    appendLE(UInt16(16), to: &header)                   // bits per sample
    header.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
    appendLE(dataSize, to: &header)
    header.append(pcm)
    return header
  }

  private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
    var le = value.littleEndian
    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
  }
}

// MARK: - Output Volume Ducker (Safe No-Op on Non-Settable Hardware like HDMI/DP)

final class VolumeDucker {
  private let queue = DispatchQueue(label: "app.momonga.studio.volumeDucker")
  private var isDucked = false
  private var duckedDeviceID: AudioDeviceID = kAudioObjectUnknown
  private var originalVolume: Float32 = 0
  private var pendingRestore: (deviceID: AudioDeviceID, volume: Float32)?
  private var rampTimer: DispatchSourceTimer?

  deinit {
    queue.sync {
      cancelRampLocked()
      if isDucked && duckedDeviceID != kAudioObjectUnknown {
        _ = Self.setOutputVolume(originalVolume, on: duckedDeviceID)
        isDucked = false
        duckedDeviceID = kAudioObjectUnknown
      } else if let pending = pendingRestore {
        _ = Self.setOutputVolume(pending.volume, on: pending.deviceID)
        pendingRestore = nil
      }
    }
  }

  func duck() {
    queue.async { [weak self] in
      self?.duckLocked()
    }
  }

  func restore() {
    queue.async { [weak self] in
      self?.restoreLocked()
    }
  }

  /// Synchronously snaps any ducked or mid-ramp volume back to its pre-duck level (used on app termination).
  func restoreImmediately() {
    queue.sync {
      cancelRampLocked()
      if isDucked && duckedDeviceID != kAudioObjectUnknown {
        _ = Self.setOutputVolume(originalVolume, on: duckedDeviceID)
        isDucked = false
        duckedDeviceID = kAudioObjectUnknown
      }
      if let pending = pendingRestore {
        _ = Self.setOutputVolume(pending.volume, on: pending.deviceID)
        pendingRestore = nil
      }
    }
  }

  private func duckLocked() {
    guard !isDucked else { return }
    guard let deviceID = Self.defaultOutputDeviceID(),
          let current = Self.outputVolume(on: deviceID) else {
      return
    }

    // If a previous restore ramp is still mid-flight:
    // - same device: preserve the true pre-duck volume instead of capturing a mid-ramp value.
    // - different device: finish restoring the previous output device immediately so it is not stranded ducked.
    let baseline: Float32
    if let pending = pendingRestore {
      if pending.deviceID == deviceID {
        baseline = pending.volume
      } else {
        cancelRampLocked()
        _ = Self.setOutputVolume(pending.volume, on: pending.deviceID)
        baseline = current
      }
      pendingRestore = nil
    } else {
      baseline = current
    }

    let target = max(Float32(0.05), baseline * Float32(0.22))
    guard baseline > target + 0.005 else { return }

    originalVolume = baseline
    duckedDeviceID = deviceID
    isDucked = true
    startRampLocked(deviceID: deviceID, from: current, to: target, clearingPendingRestore: false)
  }

  private func restoreLocked() {
    guard isDucked else { return }
    let deviceID = duckedDeviceID
    let target = originalVolume
    isDucked = false
    duckedDeviceID = kAudioObjectUnknown

    guard deviceID != kAudioObjectUnknown,
          let current = Self.outputVolume(on: deviceID) else {
      cancelRampLocked()
      pendingRestore = nil
      return
    }
    pendingRestore = (deviceID: deviceID, volume: target)
    startRampLocked(deviceID: deviceID, from: current, to: target, clearingPendingRestore: true)
  }

  private func startRampLocked(
    deviceID: AudioDeviceID,
    from startVol: Float32,
    to endVol: Float32,
    clearingPendingRestore: Bool
  ) {
    cancelRampLocked()
    let totalSteps = 6
    var step = 0
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: .milliseconds(12), leeway: .milliseconds(4))
    timer.setEventHandler { [weak self] in
      guard let self = self else { return }
      step += 1
      let progress = Float32(step) / Float32(totalSteps)
      let nextVol = startVol + (endVol - startVol) * progress
      _ = Self.setOutputVolume(nextVol, on: deviceID)
      if step >= totalSteps {
        if clearingPendingRestore {
          self.pendingRestore = nil
        }
        self.cancelRampLocked()
      }
    }
    rampTimer = timer
    timer.resume()
  }

  private func cancelRampLocked() {
    rampTimer?.cancel()
    rampTimer = nil
  }

  private static func defaultOutputDeviceID() -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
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

  private static func virtualVolumeAddress() -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
      mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
      mScope: kAudioDevicePropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain
    )
  }

  private static func supportsWritableVolume(on deviceID: AudioDeviceID) -> Bool {
    var address = virtualVolumeAddress()
    guard AudioObjectHasProperty(deviceID, &address) else { return false }
    var isSettable: DarwinBoolean = false
    let status = AudioObjectIsPropertySettable(deviceID, &address, &isSettable)
    return status == noErr && isSettable.boolValue
  }

  private static func outputVolume(on deviceID: AudioDeviceID) -> Float32? {
    guard supportsWritableVolume(on: deviceID) else { return nil }
    var address = virtualVolumeAddress()
    var volume: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
    let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &volume)
    guard status == noErr else { return nil }
    return volume
  }

  @discardableResult
  private static func setOutputVolume(_ volume: Float32, on deviceID: AudioDeviceID) -> Bool {
    guard supportsWritableVolume(on: deviceID) else { return false }
    var address = virtualVolumeAddress()
    var clamped = min(Float32(1.0), max(Float32(0.0), volume))
    let size = UInt32(MemoryLayout<Float32>.size)
    let status = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &clamped)
    return status == noErr
  }
}
