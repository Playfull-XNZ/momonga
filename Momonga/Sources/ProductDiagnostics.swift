import AppKit
import Carbon

enum DiagnosticKind: String, Encodable, CaseIterable {
  case imeEnter, imeLeave, compositionStart, compositionCommit, compositionCancel, clientChange
  case voiceStart, voiceStop, voiceCancel, voiceInserted, voicePartial, overlayShown, inlineRestored
  case processing, localSpeech, cloudSpeech, appChanged, settingsOpen, iconChanged
  case noSpeech, voiceReady, voiceFinal, voiceFallback, receiptUncertain, clipboardCopy, voiceShortcut
  case voiceRetried, previewStarted, updateStart, updateDone, schemeChanged, appStarted
  case manual, insertFailed, recognitionFailed, noClient, bridgeTimeout, deploymentFailed
  case focusLost, previewFailed, audioFailed, processingFailed, updateFailed, iconFailed

  static func insertionFailure(_ reason: String) -> Self {
    switch reason {
    case "focus_changed": return .focusLost
    case "bridge_timeout": return .bridgeTimeout
    case "no_client": return .noClient
    case "incomplete": return .recognitionFailed
    default: return .insertFailed
    }
  }
}

/// Only typed operations, timing summaries, app metadata and the user's own
/// description cross the diagnostic boundary. Never audio, typed or dictated
/// text, or the identity of other apps.
struct DiagnosticReport: Encodable, Sendable {
  struct Feedback: Encodable, Sendable, Equatable {
    enum Issue: String, CaseIterable, Encodable, Sendable {
      case pinyin, candidates, switching, dictation, missingText, wrongTarget, duplicateText
      case voiceShortcut, audio, slow, crash, update, other
    }
    enum Frequency: String, CaseIterable, Encodable, Sendable { case once, sometimes, always }
    /// Unicode scalars, the unit the inbox counts.
    static let detailsLimit = 500
    let issue: Issue
    let frequency: Frequency
    /// What the user wrote, sent exactly as the preview shows it. Omitted when empty.
    let details: String?

    init(issue: Issue, frequency: Frequency, details: String = "") {
      self.issue = issue
      self.frequency = frequency
      // Keep line breaks. Drop control and format characters, which include
      // the direction overrides that could make the text read differently.
      func clean(_ scalars: some Sequence<Unicode.Scalar>) -> String {
        let kept = scalars.filter { $0 == "\n" || !CharacterSet.controlCharacters.contains($0) }
        return String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
      }
      var text = clean(details.unicodeScalars)
      if text.unicodeScalars.count > Self.detailsLimit {
        text = clean(text.unicodeScalars.prefix(Self.detailsLimit))
      }
      self.details = text.isEmpty ? nil : text
    }
  }

  struct Event: Encodable {
    let ms: Int
    let kind: DiagnosticKind
  }

  struct Audio: Encodable, Equatable {
    let durationMs: Int
    let pauses: Int
    let pauseMs: Int

    init(duration: Int, pauses: Int, pauseMs: Int) {
      durationMs = min(86_400_000, max(0, duration))
      self.pauseMs = min(durationMs, max(0, pauseMs))
      self.pauses = min(self.pauseMs / 500, max(0, pauses))
    }
  }

  struct Context: Encodable {
    enum Scheme: String, Encodable { case wanxiang, rimeIce, other }
    enum Voice: String, Encodable { case off, apple, doubao, qwen, openAI, dashscope, other }
    enum Stage: String, Encodable { case idle, recording, processing }
    var scheme: Scheme = .other
    var voice: Voice = .off
    var stream = false
    var polish = false
    var stage: Stage = .idle
    var ime = false
    let build: String = {
      let number = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
      return number.wholeMatch(of: #/[0-9]{1,10}/#) == nil ? "0" : number
    }()
  }

  let schema = 2
  let version: String = {
    let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    return name.wholeMatch(of: #/[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}/#) == nil ? "0.0.0" : name
  }()
  let macOS: String = {
    let os = ProcessInfo.processInfo.operatingSystemVersion
    return "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
  }()
  #if arch(arm64)
  let arch = "arm64"
  #else
  let arch = "x86_64"
  #endif
  let reason: DiagnosticKind
  let events: [Event]
  let context: Context
  let audio: Audio?
  var feedback: Feedback?

  var json: Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = feedback == nil ? [.sortedKeys, .prettyPrinted] : [.sortedKeys]
    return (try? encoder.encode(self)) ?? Data()
  }
}

extension DiagnosticReport.Context {
  /// What was set up when something failed. During a dictation, pass the
  /// settings it started with.
  init(scheme: PinyinScheme?, recording: Bool, processing: Bool, settings: AppSettings) {
    self.init()
    switch scheme {
    case .wanxiang: self.scheme = .wanxiang
    case .ice: self.scheme = .rimeIce
    case nil: break
    }
    stage = recording ? .recording : processing ? .processing : .idle
    if settings.dictationEnabled {
      stream = settings.inlineLivePreview && settings.asrProvider.isStreaming
      polish = settings.polishMode != .raw
      switch settings.asrProvider {
      case .doubao: voice = .doubao
      case .appleSpeech: voice = .apple
      case .qwenMLX: voice = .qwen
      case .openAICompatible: voice = .openAI
      case .dashscopeRealtime: voice = .dashscope
      }
    }
  }
}

/// Keeps the last two minutes of typed events in memory for a report the user
/// chooses to preview and send, or to export. Nothing is sent automatically.
@MainActor
final class ProductDiagnostics: ObservableObject {
  static let shared = ProductDiagnostics(
    defaults: .standard,
    destination: Bundle.main.object(forInfoDictionaryKey: "MomongaDiagnosticsURL") as? String,
    upload: { try await DiagnosticUpload.send($0, to: $1, requestID: $2) },
    notify: {
      DistributedNotificationCenter.default().postNotificationName(
        IMKRequest.diagnosticsChanged, object: nil, userInfo: nil, deliverImmediately: true)
    })

  struct FeedbackPreview: Identifiable {
    let id = UUID()
    let json: Data
    fileprivate let created: TimeInterval
  }

  private var previewID: UUID?
  private var manualUpload: Task<UUID, Error>?
  let endpoint: URL?
  var context: () -> DiagnosticReport.Context = { .init() }

  private struct Entry {
    let time: TimeInterval
    let kind: DiagnosticKind
  }
  private let upload: (Data, URL, UUID) async throws -> UUID
  private let now: () -> TimeInterval
  private let secure: () -> Bool
  private var timeline: [Entry] = []
  private var audio: (time: TimeInterval, stats: DiagnosticReport.Audio)?
  private var startOfVoice: TimeInterval?
  private var expiry: Task<Void, Never>?

  init(defaults: UserDefaults, domain: String = DiagnosticAuthorization.domain, destination: String?,
       upload: @escaping (Data, URL, UUID) async throws -> UUID, notify: @escaping () -> Void,
       now: @escaping () -> TimeInterval = { IMETraceEvent.now },
       secure: @escaping () -> Bool = { IsSecureEventInputEnabled() }) {
    self.upload = upload
    self.now = now
    self.secure = secure
    endpoint = destination.flatMap(DiagnosticUpload.endpoint)
    // Automatic sharing was removed. Withdraw a consent stored by an earlier
    // version, which also stops the input method from keeping its trace.
    if defaults.persistentDomain(forName: domain)?[DiagnosticAuthorization.key] != nil {
      defaults.removeObject(forKey: DiagnosticAuthorization.key)
      notify()
    }
  }

  deinit {
    manualUpload?.cancel()
    expiry?.cancel()
  }

  /// Local only. Events carry no app identity and expire after two minutes.
  /// `target` is accepted for existing callers and never stored.
  func record(_ kind: DiagnosticKind, target: String? = nil) {
    guard !secure() else { return }
    let time = now()
    if kind == .voiceStart { audio = nil; startOfVoice = time }
    if kind == .voiceCancel { startOfVoice = nil }
    if timeline.count >= 64 { timeline.removeFirst() }
    timeline.append(Entry(time: time, kind: kind))
    if expiry == nil { scheduleExpiry() }
  }

  func finishVoice(duration: Int, pauses: Int, pauseMs: Int) {
    defer { startOfVoice = nil }
    guard startOfVoice != nil, !secure() else { return }
    audio = (now(), .init(duration: duration, pauses: pauses, pauseMs: pauseMs))
  }

  private func scheduleExpiry() {
    guard let first = timeline.first else { expiry = nil; audio = nil; return }
    let wait = max(0.1, first.time + 120 - now())
    expiry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(wait)) } catch { return }
      guard let self, !Task.isCancelled else { return }
      let cutoff = self.now() - 120
      self.timeline.removeAll { $0.time <= cutoff }
      if let audio = self.audio, audio.time <= cutoff { self.audio = nil }
      self.scheduleExpiry()
    }
  }

  /// Keeps a failure in the local timeline so a report the user sends explains it.
  func capture(_ reason: DiagnosticKind, target: String? = nil) {
    switch reason {
    case .insertFailed, .recognitionFailed, .noClient, .bridgeTimeout, .deploymentFailed,
         .focusLost, .previewFailed, .iconFailed, .processingFailed, .audioFailed, .updateFailed:
      record(reason)
    default: return
    }
  }

  // Bind one explicit submission to the exact bytes reviewed by the user.
  func previewFeedback(_ feedback: DiagnosticReport.Feedback) async -> FeedbackPreview? {
    guard endpoint != nil, manualUpload == nil, var report = await export(), manualUpload == nil else { return nil }
    report.feedback = feedback
    let json = report.json
    guard (1...16384).contains(json.count) else { return nil }
    let ticket = FeedbackPreview(json: json, created: now())
    previewID = ticket.id
    return ticket
  }

  func isCurrentFeedback(_ preview: FeedbackPreview) -> Bool {
    endpoint != nil && previewID == preview.id && (0...120).contains(now() - preview.created) && !secure()
  }

  func submitFeedback(_ preview: FeedbackPreview) async throws -> UUID {
    guard let endpoint, isCurrentFeedback(preview),
          !Task.isCancelled, manualUpload == nil else { throw URLError(.cancelled) }
    let task = Task { [weak self, upload] in
      guard !Task.isCancelled, self?.secure() == false else { throw URLError(.cancelled) }
      return try await upload(preview.json, endpoint, preview.id)
    }
    manualUpload = task
    defer { manualUpload = nil }
    let receipt = try await withTaskCancellationHandler {
      try await task.value
    } onCancel: { task.cancel() }
    guard !Task.isCancelled else { throw URLError(.cancelled) }
    previewID = nil
    return receipt
  }

  func export() async -> DiagnosticReport? {
    guard !secure(), !Task.isCancelled else { return nil }
    let end = now()
    let recent = timeline.filter { $0.time >= end - 120 && $0.time <= end }.suffix(63)
    var events = recent.map { DiagnosticReport.Event(ms: Int((($0.time - end) * 1000).rounded()), kind: $0.kind) }
    events.append(.init(ms: 0, kind: .manual))
    let stats = audio.flatMap { $0.time >= end - 120 ? $0.stats : nil }
    return DiagnosticReport(reason: .manual, events: events, context: context(), audio: stats)
  }
}

enum DiagnosticUpload {
  enum Rejection: Error { case busy, invalid }

  static func validateResponse(_ status: Int?) throws {
    switch status {
    case 201: return
    case 429: throw Rejection.busy
    case 400, 409, 413, 415: throw Rejection.invalid
    case 502, 503, 504: throw URLError(.resourceUnavailable)
    default: throw URLError(.badServerResponse)
    }
  }

  private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
      completionHandler(nil)
    }
  }

  static func endpoint(_ raw: String) -> URL? {
    DiagnosticAuthorization.endpoint(raw)
  }

  static func retryable(_ code: URLError.Code) -> Bool {
    switch code {
    case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
         .dnsLookupFailed, .notConnectedToInternet, .resourceUnavailable: return true
    default: return false
    }
  }

  static func send(_ data: Data, to url: URL, requestID: UUID) async throws -> UUID {
    guard endpoint(url.absoluteString) == url, (1...16384).contains(data.count) else { throw URLError(.badURL) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.timeoutIntervalForResource = 15
    let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("MomongaDiagnostics/1", forHTTPHeaderField: "User-Agent")
    request.setValue(requestID.uuidString, forHTTPHeaderField: "Idempotency-Key")
    request.httpBody = data
    try Task.checkCancellation()
    let (bytes, response) = try await session.bytes(for: request)
    try validateResponse((response as? HTTPURLResponse)?.statusCode)
    var body = Data()
    for try await byte in bytes {
      guard body.count < 256 else { throw URLError(.badServerResponse) }
      body.append(byte)
    }
    return try receipt(body)
  }

  static func receipt(_ body: Data) throws -> UUID {
    guard body.count <= 256,
          let fields = try? JSONDecoder().decode([String: String].self, from: body),
          fields.count == 1, let raw = fields["id"], let id = UUID(uuidString: raw) else {
      throw URLError(.badServerResponse)
    }
    return id
  }
}
