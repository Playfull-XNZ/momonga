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

  static func matchesLocale(_ localeID: String, in set: Set<String>) -> Bool {
    let key = normalizedKey(localeID)
    if set.contains(key) { return true }
    if key == "zh_cn" && set.contains("zh_hans_cn") { return true }
    if key == "zh_hans_cn" && set.contains("zh_cn") { return true }
    if key == "zh_tw" && set.contains("zh_hant_tw") { return true }
    if key == "zh_hant_tw" && set.contains("zh_tw") { return true }
    if key == "zh_hk" && set.contains("zh_hant_hk") { return true }
    if key == "zh_hant_hk" && set.contains("zh_hk") { return true }
    return false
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
    AppleSpeechLocaleOption.matchesLocale(localeID, in: installedLocaleKeys)
  }

  func isSupported(_ localeID: String) -> Bool {
    guard isOSSupported else { return false }
    if supportedLocaleKeys.isEmpty { return true }
    return AppleSpeechLocaleOption.matchesLocale(localeID, in: supportedLocaleKeys)
  }

  #if MOMONGA_TESTS
  /// Offscreen renders show these languages instead of asking macOS. Set before first use.
  nonisolated(unsafe) static var testLocales: (installed: Set<String>, supported: Set<String>)?
  #endif

  func refresh() {
    guard #available(macOS 26.0, *) else {
      isOSSupported = false
      installedLocaleKeys = []
      supportedLocaleKeys = []
      return
    }
    isOSSupported = true
    #if MOMONGA_TESTS
    if let fixed = Self.testLocales {
      (installedLocaleKeys, supportedLocaleKeys) = fixed
      return
    }
    #endif
    Task {
      let supported = await DictationTranscriber.supportedLocales
      let installed = await DictationTranscriber.installedLocales
      self.supportedLocaleKeys = Set(supported.map { AppleSpeechLocaleOption.normalizedKey($0.identifier) })
      self.installedLocaleKeys = Set(installed.map { AppleSpeechLocaleOption.normalizedKey($0.identifier) })
    }
  }

  func install(localeID: String) {
    guard activeInstallLocaleID == nil else { return }
    guard #available(macOS 26.0, *) else {
      lastError = L("Apple 本地听写需要 macOS 26 或更高版本", "Apple Dictation requires macOS 26 or later")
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
          let installed = await DictationTranscriber.installedLocales
          guard self.activeInstallID == runID else { return }
          self.installedLocaleKeys = Set(installed.map { AppleSpeechLocaleOption.normalizedKey($0.identifier) })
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
        guard self.activeInstallID == runID else { return }
        self.installedLocaleKeys = Set(installed.map { AppleSpeechLocaleOption.normalizedKey($0.identifier) })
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

final class AppleLocalASRSession: ASRSession, @unchecked Sendable {
  var onPartialText: ((String) -> Void)?

  private let settings: AppSettings
  private let lock = NSLock()
  private let feedQueue = DispatchQueue(label: "app.momonga.studio.appleASR.feed", qos: .userInitiated)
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

  deinit {
    cancel()
  }

  func start() async throws { try await start(timeout: 15) }

  func start(timeout: TimeInterval) async throws {
    guard #available(macOS 26.0, *) else {
      throw NSError(
        domain: "MomongaAppleASR",
        code: -1,
        userInfo: [NSLocalizedDescriptionKey: L("Apple 本地听写需要 macOS 26 或更高版本", "Apple Dictation requires macOS 26 or later")]
      )
    }
    if Task.isCancelled || lock.withLock({ isCancelled }) {
      cancel()
      throw CancellationError()
    }
    try await AsyncTimeout.run(
      seconds: timeout,
      onTimeout: { [weak self] in self?.cancel() },
      operation: {
        try await self.startModernSession()
      }
    )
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
    if let feeder {
      feedQueue.async { feeder(pcm16kMono) }
    }
  }

  func finish(finalChunk: Data) async throws -> ASRResult {
    let (cancelled, finisher) = lock.withLock { (isCancelled, finishClosure) }
    if cancelled || Task.isCancelled {
      throw CancellationError()
    }
    guard let finisher else {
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
    func checkNotCancelled() throws {
      if Task.isCancelled || lock.withLock({ isCancelled }) {
        throw CancellationError()
      }
    }
    try checkNotCancelled()
    let localeID = settings.appleSpeechLocale.isEmpty ? "zh_CN" : settings.appleSpeechLocale
    guard let resolvedLocale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeID)) else {
      throw NSError(
        domain: "MomongaAppleASR",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: L("当前系统不支持该语言 (\(localeID))", "Unsupported language (\(localeID)) on this Mac")]
      )
    }
    try checkNotCancelled()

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
    try checkNotCancelled()
    let installedSet = Set(installedLocales.map { AppleSpeechLocaleOption.normalizedKey($0.identifier) })
    let isPreinstalled = AppleSpeechLocaleOption.matchesLocale(resolvedLocale.identifier, in: installedSet)
      || AppleSpeechLocaleOption.matchesLocale(localeID, in: installedSet)
    if !isPreinstalled {
      if let req = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
        req.progress.cancel()
        throw NSError(
          domain: "MomongaAppleASR",
          code: -3,
          userInfo: [NSLocalizedDescriptionKey: L("所选语言包尚未下载，请在“设置 › 听写 › 识别”中下载。", "The selected language pack is not downloaded yet. Download it in Settings › Dictation › Recognition.")]
        )
      }
    }
    try checkNotCancelled()

    let srcFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    let compatibleFormats = await transcriber.availableCompatibleAudioFormats
    try checkNotCancelled()
    let targetFormat: AVAudioFormat
    if let exact = compatibleFormats.first(where: { $0.sampleRate == 16000 && $0.channelCount == 1 && $0.commonFormat == .pcmFormatInt16 }) {
      targetFormat = exact
    } else if let best = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: srcFormat) {
      targetFormat = best
    } else {
      targetFormat = srcFormat
    }

    try checkNotCancelled()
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

    // Wire cancelClosure early BEFORE slow setContext / prepareToAnalyze / start so
    // cancellation during startup immediately stops the underlying SpeechAnalyzer.
    let cancelledEarly: Bool = lock.withLock {
      if isCancelled || Task.isCancelled { return true }
      cancelClosure = {
        Task { await analyzer.cancelAndFinishNow() }
      }
      return false
    }
    if cancelledEarly {
      await analyzer.cancelAndFinishNow()
      throw CancellationError()
    }

    let terms = settings.dictationTerms(limit: 100)
    if !terms.isEmpty {
      let ctx = AnalysisContext()
      ctx.contextualStrings[.general] = terms
      try? await analyzer.setContext(ctx)
    }
    try checkNotCancelled()

    try await analyzer.prepareToAnalyze(in: targetFormat)
    try checkNotCancelled()

    let (inputStream, continuation) = AsyncStream<AnalyzerInput>.makeStream()

    let readerTask = Task<String, Error> { [weak self] in
      var finalized = ""
      var volatile = ""
      for try await result in transcriber.results {
        let piece = String(result.text.characters)
        if result.isFinal {
          finalized = ASRTranscript.joinSegment(finalized, piece)
          volatile = ""
        } else {
          volatile = piece
        }
        let combined = ASRTranscript.joinSegment(finalized, volatile).trimmingCharacters(in: .whitespacesAndNewlines)
        if !combined.isEmpty {
          DispatchQueue.main.async { [weak self] in
            self?.onPartialText?(combined)
          }
        }
      }
      return ASRTranscript.joinSegment(finalized, volatile).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    let queue = self.feedQueue
    let canceller: () -> Void = {
      queue.async {
        continuation.finish()
      }
      readerTask.cancel()
      Task {
        await analyzer.cancelAndFinishNow()
      }
    }

    let cancelledBeforeStart: Bool = lock.withLock {
      if isCancelled || Task.isCancelled { return true }
      cancelClosure = canceller
      return false
    }
    if cancelledBeforeStart {
      canceller()
      throw CancellationError()
    }

    do {
      try await analyzer.start(inputSequence: inputStream)
    } catch {
      lock.withLock { cancelClosure = nil }
      canceller()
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
        guard ratio.isFinite && ratio > 0 else { return }
        let outCap = max(256, AVAudioFrameCount(Double(frameCount) * ratio + 64))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return }
        var consumed = false
        var err: NSError?
        let status = converter.convert(to: outBuf, error: &err) { _, outStatus in
          if consumed {
            outStatus.pointee = .noDataNow
            return nil
          }
          consumed = true
          outStatus.pointee = .haveData
          return srcBuf
        }
        if status != .error, err == nil, outBuf.frameLength > 0 {
          continuation.yield(AnalyzerInput(buffer: outBuf))
        }
      } else {
        continuation.yield(AnalyzerInput(buffer: srcBuf))
      }
    }

    let flushConverter: () -> Void = {
      guard let converter else { return }
      while true {
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 4096) else { break }
        var err: NSError?
        let status = converter.convert(to: outBuf, error: &err) { _, outStatus in
          outStatus.pointee = .endOfStream
          return nil
        }
        if status == .error || err != nil { break }
        if outBuf.frameLength > 0 {
          continuation.yield(AnalyzerInput(buffer: outBuf))
        }
        if status == .endOfStream || outBuf.frameLength == 0 { break }
      }
    }

    let finisher: (Data) async throws -> ASRResult = { [weak self] finalChunk in
      defer {
        self?.lock.withLock {
          self?.feedChunkClosure = nil
          self?.finishClosure = nil
          self?.cancelClosure = nil
        }
      }
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        queue.async {
          if !finalChunk.isEmpty {
            let chunkSize = 6400
            let base = finalChunk.startIndex
            let total = finalChunk.count
            var offset = 0
            while offset < total {
              let end = min(total, offset + chunkSize)
              yieldPCM(Data(finalChunk[(base + offset)..<(base + end)]))
              offset = end
            }
          }
          flushConverter()
          continuation.finish()
          done.resume()
        }
      }
      let text = try await AsyncTimeout.run(
        seconds: 15,
        onTimeout: {
          readerTask.cancel()
          Task { await analyzer.cancelAndFinishNow() }
        },
        operation: {
          do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
          } catch {
            readerTask.cancel()
            throw error
          }
          return try await readerTask.value
        }
      )
      if Task.isCancelled || (self?.lock.withLock({ self?.isCancelled ?? false }) ?? false) {
        throw CancellationError()
      }
      return ASRResult(text: text)
    }

    let accepted: Bool = lock.withLock {
      if isCancelled || Task.isCancelled {
        return false
      }
      feedChunkClosure = yieldPCM
      finishClosure = finisher
      cancelClosure = canceller
      let chunks = pendingChunks
      pendingChunks.removeAll()
      // Enqueue buffered chunks BEFORE releasing `lock` so strict FIFO order is guaranteed
      // relative to any live `sendAudioChunk` calls that start immediately after unlock.
      if !chunks.isEmpty {
        queue.async {
          for chunk in chunks {
            yieldPCM(chunk)
          }
        }
      }
      isStarted = true
      return true
    }
    if !accepted {
      lock.withLock { cancelClosure = nil }
      canceller()
      throw CancellationError()
    }
  }
}
