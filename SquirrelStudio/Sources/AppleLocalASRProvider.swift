import AVFoundation
import Foundation
import Speech

// MARK: - Apple On-Device Dictation Locale Catalog

struct AppleSpeechLocaleOption: Identifiable, Hashable, Sendable {
  let id: String
  let titleZH: String
  let titleEN: String

  var title: String { L(titleZH, titleEN) }

  static let catalog: [AppleSpeechLocaleOption] = [
    AppleSpeechLocaleOption(id: "zh_CN", titleZH: "简体中文", titleEN: "Chinese (Simplified)"),
    AppleSpeechLocaleOption(id: "en_US", titleZH: "English (US)", titleEN: "English (US)"),
    AppleSpeechLocaleOption(id: "zh_TW", titleZH: "繁體中文（台灣）", titleEN: "Chinese (Traditional, TW)"),
    AppleSpeechLocaleOption(id: "zh_HK", titleZH: "粵語 / 繁體（香港）", titleEN: "Cantonese / HK (zh-HK)"),
  ]

  static func normalizedKey(_ raw: String) -> String {
    raw.replacingOccurrences(of: "-", with: "_").lowercased()
  }
}

// MARK: - Apple Speech Asset Manager (macOS 26+ SpeechAnalyzer / DictationTranscriber)

@MainActor
final class AppleSpeechModelManager: ObservableObject {
  static let shared = AppleSpeechModelManager()

  @Published private(set) var isOSSupported: Bool = {
    if #available(macOS 26.0, *) { return true }
    return false
  }()
  @Published private(set) var installedLocaleKeys: Set<String> = []
  @Published private(set) var supportedLocaleKeys: Set<String> = []
  @Published private(set) var activeInstallLocaleID: String? = nil
  @Published private(set) var installProgress: Double? = nil
  @Published var lastError: String? = nil

  private var installTask: Task<Void, Never>?
  private var activeInstallID: UUID?
  private var activeProgress: Progress?
  private var progressTimer: Timer?

  private init() {
    refresh()
  }

  func isInstalled(_ localeID: String) -> Bool {
    let key = AppleSpeechLocaleOption.normalizedKey(localeID)
    if installedLocaleKeys.contains(key) { return true }
    // Handle variants like zh_hans_cn vs zh_cn
    if key == "zh_cn" && installedLocaleKeys.contains("zh_hans_cn") { return true }
    if key == "zh_tw" && installedLocaleKeys.contains("zh_hant_tw") { return true }
    if key == "zh_hk" && installedLocaleKeys.contains("zh_hant_hk") { return true }
    return false
  }

  func isSupported(_ localeID: String) -> Bool {
    guard isOSSupported else { return false }
    if supportedLocaleKeys.isEmpty { return true }
    let key = AppleSpeechLocaleOption.normalizedKey(localeID)
    return supportedLocaleKeys.contains(key)
  }

  func refresh() {
    guard #available(macOS 26.0, *) else {
      isOSSupported = false
      installedLocaleKeys = []
      supportedLocaleKeys = []
      return
    }
    isOSSupported = true
    Task {
      let supported = await DictationTranscriber.supportedLocales
      let installed = await DictationTranscriber.installedLocales
      self.supportedLocaleKeys = Set(supported.map { AppleSpeechLocaleOption.normalizedKey($0.identifier) })
      self.installedLocaleKeys = Set(installed.map { AppleSpeechLocaleOption.normalizedKey($0.identifier) })
    }
  }

  func install(localeID: String, onComplete: (() -> Void)? = nil) {
    guard activeInstallLocaleID == nil else { return }
    guard #available(macOS 26.0, *) else {
      lastError = L("Apple 本地听写需要 macOS 26 或更新版本", "Apple On-Device Dictation requires macOS 26 or later")
      return
    }
    lastError = nil
    let runID = UUID()
    activeInstallID = runID
    activeInstallLocaleID = localeID
    installProgress = 0

    installTask = Task {
      defer {
        if self.activeInstallID == runID {
          self.stopProgressTimer()
          self.activeProgress = nil
          self.activeInstallLocaleID = nil
          self.installProgress = nil
          self.installTask = nil
          self.activeInstallID = nil
        }
      }
      do {
        guard let resolved = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeID)) else {
          if self.activeInstallID == runID {
            self.lastError = L("当前系统不支持所选语言", "Selected language is not supported on this Mac")
          }
          return
        }
        let transcriber = DictationTranscriber(
          locale: resolved,
          contentHints: [],
          transcriptionOptions: [.punctuation],
          reportingOptions: [.volatileResults, .frequentFinalization],
          attributeOptions: []
        )
        let status = await AssetInventory.status(forModules: [transcriber])
        if status == .installed {
          guard self.activeInstallID == runID else { return }
          self.refresh()
          onComplete?()
          return
        }
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
          guard self.activeInstallID == runID else {
            req.progress.cancel()
            return
          }
          self.activeProgress = req.progress
          self.startProgressTimer()
          try await req.downloadAndInstall()
        }
        guard self.activeInstallID == runID else { return }
        let installed = await DictationTranscriber.installedLocales
        self.installedLocaleKeys = Set(installed.map { AppleSpeechLocaleOption.normalizedKey($0.identifier) })
        onComplete?()
      } catch is CancellationError {
        // Cancelled by user
      } catch {
        if self.activeInstallID == runID {
          self.lastError = error.localizedDescription
        }
      }
    }
  }

  func cancelInstall() {
    activeInstallID = nil
    activeProgress?.cancel()
    installTask?.cancel()
    stopProgressTimer()
    activeProgress = nil
    activeInstallLocaleID = nil
    installProgress = nil
    installTask = nil
  }

  private func startProgressTimer() {
    stopProgressTimer()
    progressTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, let prog = self.activeProgress else { return }
        if prog.totalUnitCount > 0 {
          self.installProgress = min(1.0, max(0.0, prog.fractionCompleted))
        }
      }
    }
  }

  private func stopProgressTimer() {
    progressTimer?.invalidate()
    progressTimer = nil
  }
}

// MARK: - Live Streaming Apple Dictation ASR Session

final class AppleLocalASRSession: ASRSession {
  var onPartialText: ((String) -> Void)?

  private let settings: AppSettings
  private let lock = NSLock()
  private var isCancelled = false
  private var isStarted = false
  private var pendingChunks: [Data] = []

  // Type-erased handles so the class compiles cleanly under deployment target macOS 15.0
  private var feedChunkClosure: ((Data) -> Void)?
  private var finishClosure: ((Data) async throws -> ASRResult)?
  private var cancelClosure: (() -> Void)?

  init(settings: AppSettings) {
    self.settings = settings
  }

  func start() async throws {
    guard #available(macOS 26.0, *) else {
      throw NSError(
        domain: "MomongaAppleASR",
        code: -1,
        userInfo: [NSLocalizedDescriptionKey: L("Apple 本地听写需要 macOS 26 或更新版本", "Apple On-Device Dictation requires macOS 26 or later")]
      )
    }
    try await startModernSession()
  }

  func sendAudioChunk(_ pcm16kMono: Data) {
    guard !pcm16kMono.isEmpty else { return }
    lock.lock()
    if isCancelled {
      lock.unlock()
      return
    }
    if !isStarted {
      pendingChunks.append(pcm16kMono)
      lock.unlock()
      return
    }
    let feeder = feedChunkClosure
    lock.unlock()
    feeder?(pcm16kMono)
  }

  func finish(finalChunk: Data) async throws -> ASRResult {
    let (cancelled, finisher) = lock.withLock { (isCancelled, finishClosure) }
    guard !cancelled, let finisher else {
      return ASRResult(text: "")
    }
    return try await withTaskCancellationHandler {
      try await finisher(finalChunk)
    } onCancel: { [weak self] in
      self?.cancel()
    }
  }

  func cancel() {
    lock.lock()
    isCancelled = true
    pendingChunks.removeAll()
    let canceller = cancelClosure
    feedChunkClosure = nil
    finishClosure = nil
    cancelClosure = nil
    lock.unlock()
    canceller?()
  }

  @available(macOS 26.0, *)
  private func startModernSession() async throws {
    let localeID = settings.appleSpeechLocale.isEmpty ? "zh_CN" : settings.appleSpeechLocale
    guard let resolvedLocale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeID)) else {
      throw NSError(
        domain: "MomongaAppleASR",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: L("当前系统不支持该语言 (\(localeID))", "Unsupported language (\(localeID)) on this Mac")]
      )
    }

    let transcriber = DictationTranscriber(
      locale: resolvedLocale,
      contentHints: [],
      transcriptionOptions: [.punctuation],
      reportingOptions: [.volatileResults, .frequentFinalization],
      attributeOptions: []
    )

    // Note: AssetInventory.status(forModules:) reports `.supported` rather than `.installed`
    // until a locale is explicitly reserved, even when macOS already ships the language pack.
    // Checking `installedLocales` and `assetInstallationRequest == nil` accurately reflects
    // whether the on-device speech assets are ready right now.
    let installedLocales = await DictationTranscriber.installedLocales
    let resolvedKey = AppleSpeechLocaleOption.normalizedKey(resolvedLocale.identifier)
    let isPreinstalled = installedLocales.contains {
      AppleSpeechLocaleOption.normalizedKey($0.identifier) == resolvedKey
    }
    if !isPreinstalled {
      if let req = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
        _ = req
        throw NSError(
          domain: "MomongaAppleASR",
          code: -3,
          userInfo: [NSLocalizedDescriptionKey: L("当前所选语言包尚未下载，请在「识别」页点击下载", "Selected language pack isn't downloaded yet. Click Download in Recognition.")]
        )
      }
    }

    let srcFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    let compatibleFormats = await transcriber.availableCompatibleAudioFormats
    let targetFormat: AVAudioFormat
    if compatibleFormats.contains(where: { $0.sampleRate == 16000 && $0.channelCount == 1 && $0.commonFormat == .pcmFormatInt16 }) {
      targetFormat = srcFormat
    } else if let best = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: srcFormat) {
      targetFormat = best
    } else {
      targetFormat = srcFormat
    }

    let converter: AVAudioConverter?
    if targetFormat == srcFormat {
      converter = nil
    } else {
      guard let c = AVAudioConverter(from: srcFormat, to: targetFormat) else {
        throw NSError(
          domain: "MomongaAppleASR",
          code: -4,
          userInfo: [NSLocalizedDescriptionKey: L("无法初始化音频格式转换器", "Unable to initialize audio format converter")]
        )
      }
      converter = c
    }

    let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
    let analyzer = SpeechAnalyzer(modules: [transcriber], options: options)

    let terms = settings.personalTerms
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    if !terms.isEmpty {
      let ctx = AnalysisContext()
      ctx.contextualStrings[.general] = Array(terms.prefix(100))
      try? await analyzer.setContext(ctx)
    }

    try await analyzer.prepareToAnalyze(in: targetFormat)

    let (inputStream, continuation) = AsyncStream<AnalyzerInput>.makeStream()

    let readerTask = Task<String, Error> { [weak self] in
      var finalized = ""
      var volatile = ""
      for try await result in transcriber.results {
        let piece = String(result.text.characters)
        if result.isFinal {
          finalized += piece
          volatile = ""
        } else {
          volatile = piece
        }
        let combined = (finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines)
        if !combined.isEmpty {
          self?.onPartialText?(combined)
        }
      }
      return (finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    do {
      try await analyzer.start(inputSequence: inputStream)
    } catch {
      continuation.finish()
      readerTask.cancel()
      throw error
    }

    let yieldPCM: (Data) -> Void = { pcmData in
      let frameCount = pcmData.count / MemoryLayout<Int16>.size
      guard frameCount > 0,
            let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(frameCount)),
            let dstPtr = srcBuf.int16ChannelData?[0] else {
        return
      }
      srcBuf.frameLength = AVAudioFrameCount(frameCount)
      pcmData.withUnsafeBytes { raw in
        if let base = raw.baseAddress {
          memcpy(dstPtr, base, frameCount * MemoryLayout<Int16>.size)
        }
      }

      if let converter {
        let ratio = targetFormat.sampleRate / srcFormat.sampleRate
        let outCap = AVAudioFrameCount(Double(frameCount) * ratio + 64)
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return }
        var consumed = false
        var err: NSError?
        converter.convert(to: outBuf, error: &err) { _, outStatus in
          if consumed {
            outStatus.pointee = .noDataNow
            return nil
          }
          consumed = true
          outStatus.pointee = .haveData
          return srcBuf
        }
        if outBuf.frameLength > 0 {
          continuation.yield(AnalyzerInput(buffer: outBuf))
        }
      } else {
        continuation.yield(AnalyzerInput(buffer: srcBuf))
      }
    }

    let finisher: (Data) async throws -> ASRResult = { finalChunk in
      if !finalChunk.isEmpty {
        yieldPCM(finalChunk)
      }
      continuation.finish()
      do {
        try await analyzer.finalizeAndFinishThroughEndOfInput()
      } catch {
        readerTask.cancel()
        throw error
      }
      let text = try await readerTask.value
      return ASRResult(text: text)
    }

    let canceller: () -> Void = {
      continuation.finish()
      readerTask.cancel()
      Task {
        await analyzer.cancelAndFinishNow()
      }
    }

    let buffered: [Data]? = lock.withLock {
      if isCancelled {
        return nil
      }
      feedChunkClosure = yieldPCM
      finishClosure = finisher
      cancelClosure = canceller
      let chunks = pendingChunks
      pendingChunks.removeAll()
      isStarted = true
      return chunks
    }
    guard let buffered else {
      canceller()
      return
    }

    for chunk in buffered {
      yieldPCM(chunk)
    }
  }
}
