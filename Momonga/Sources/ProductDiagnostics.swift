import AppKit
import Carbon

enum DiagnosticKind: String, Encodable, CaseIterable {
  case imeEnter, imeLeave, compositionStart, compositionCommit, compositionCancel, clientChange
  case voiceStart, voiceStop, voiceCancel, voiceInserted, voicePartial, overlayShown, inlineRestored
  case processing, localSpeech, cloudSpeech, appChanged, settingsOpen, iconChanged
  case noSpeech, voiceReady, voiceFinal, voiceFallback, receiptUncertain, clipboardCopy, voiceShortcut
  case voiceRetried, previewStarted, updateStart, updateDone, schemeChanged, appStarted
  case manual, insertFailed, recognitionFailed, noClient, bridgeTimeout, deploymentFailed
  case focusLost, previewFailed, audioFailed, processingFailed, updateFailed, iconFailed, usage, reportReady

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

/// Only typed operations, timing summaries and app metadata cross the diagnostic boundary.
struct DiagnosticReport: Encodable, Sendable {
  struct Feedback: Encodable, Sendable, Equatable {
    enum Issue: String, CaseIterable, Encodable, Sendable {
      case pinyin, candidates, switching, dictation, missingText, wrongTarget, duplicateText
      case voiceShortcut, audio, slow, crash, update, other
    }
    enum Frequency: String, CaseIterable, Encodable, Sendable { case once, sometimes, always }
    let issue: Issue
    let frequency: Frequency
  }

  struct Event: Encodable {
    let ms: Int
    let kind: DiagnosticKind
    let host: String?
    let app: String?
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
  let host: String?
  let app: String?
  let context: Context
  let audio: Audio?
  var feedback: Feedback?

  var json: Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = reason == .manual && feedback == nil ? [.sortedKeys, .prettyPrinted] : [.sortedKeys]
    return (try? encoder.encode(self)) ?? Data()
  }
}

@MainActor
final class ProductDiagnostics: ObservableObject {
  static let shared = ProductDiagnostics(
    defaults: .standard,
    destination: Bundle.main.object(forInfoDictionaryKey: "MomongaDiagnosticsURL") as? String,
    trace: { await IMKBridgeClient.diagnostics(consent: $0) },
    upload: { try await DiagnosticUpload.send($0, to: $1, requestID: $2) },
    notify: {
      DistributedNotificationCenter.default().postNotificationName(
        IMKRequest.diagnosticsChanged, object: nil, userInfo: nil, deliverImmediately: true)
    })

  enum Delivery: Equatable { case sent(Date), failed(Date) }
  @Published private(set) var lastDelivery: Delivery?

  struct FeedbackPreview: Identifiable {
    let id = UUID()
    let json: Data
    fileprivate let generation: UUID
    fileprivate let created: TimeInterval
  }

  private var generation = UUID()
  private var previewID: UUID?
  private var manualUpload: Task<UUID, Error>?
  @Published private var consent: UUID?
  var enabled: Bool { consent != nil }
  let endpoint: URL?
  var context: () -> DiagnosticReport.Context = { .init() }

  private struct Entry {
    let time: TimeInterval
    let kind: DiagnosticKind
    let app: String?
  }
  private struct Failure {
    let event: Entry
    let context: DiagnosticReport.Context
    let audio: DiagnosticReport.Audio?
  }
  private var failures: [Failure] = []
  private let defaults: UserDefaults
  private let trace: (UUID) async -> [IMETraceEvent]
  private let upload: (Data, URL, UUID) async throws -> UUID
  private let notify: () -> Void
  private let now: () -> TimeInterval
  private let secure: () -> Bool
  private let delay: (Int) async throws -> Void
  private var timeline: [Entry] = []
  private var audio: (time: TimeInterval, stats: DiagnosticReport.Audio)?
  private var startOfVoice: TimeInterval?
  private var sentThrough: TimeInterval = -.infinity
  private var pending: Task<Void, Never>?
  private var periodic: Task<Void, Never>?
  private var expiry: Task<Void, Never>?

  init(defaults: UserDefaults, domain: String = DiagnosticAuthorization.domain,
       destination: String?, trace: @escaping (UUID) async -> [IMETraceEvent],
       upload: @escaping (Data, URL, UUID) async throws -> UUID, notify: @escaping () -> Void,
       now: @escaping () -> TimeInterval = { IMETraceEvent.now },
       secure: @escaping () -> Bool = { IsSecureEventInputEnabled() },
       delay: @escaping (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
    self.defaults = defaults
    self.trace = trace
    self.upload = upload
    self.notify = notify
    self.now = now
    self.secure = secure
    self.delay = delay
    endpoint = destination.flatMap(DiagnosticUpload.endpoint)
    let preferences = defaults.persistentDomain(forName: domain)
    if let stored = DiagnosticAuthorization.read(from: preferences), stored.destination == endpoint?.absoluteString {
      consent = stored.id
      scheduleUsage()
    } else if preferences?[DiagnosticAuthorization.key] != nil {
      defaults.removeObject(forKey: DiagnosticAuthorization.key)
      notify()
    }
  }

  deinit {
    periodic?.cancel()
    pending?.cancel()
    manualUpload?.cancel()
    expiry?.cancel()
  }

  func setEnabled(_ value: Bool) {
    guard value != enabled, !value || endpoint != nil else { return }
    let grant = endpoint.flatMap { url in
      value ? DiagnosticAuthorization(id: UUID(), destination: url.absoluteString) : nil
    }
    let bytes = grant.flatMap { try? JSONEncoder().encode($0) }
    guard !value || bytes != nil else { return }
    periodic?.cancel()
    periodic = nil
    pending?.cancel()
    pending = nil
    failures.removeAll()
    generation = UUID()
    previewID = nil
    manualUpload?.cancel()
    manualUpload = nil
    lastDelivery = nil
    expiry?.cancel()
    expiry = nil
    timeline.removeAll()
    audio = nil
    startOfVoice = nil
    sentThrough = -.infinity
    defaults.set(bytes, forKey: DiagnosticAuthorization.key)
    consent = grant?.id
    notify()
    if value { scheduleUsage() }
  }

  // Export works without enabling uploads. Local events have no app identity,
  // never leave memory automatically and are discarded at every permission change.
  func record(_ kind: DiagnosticKind, target: String? = nil) {
    guard !secure() else { return }
    let time = now()
    if kind == .voiceStart { audio = nil; startOfVoice = time }
    if kind == .voiceCancel { startOfVoice = nil }
    if timeline.count >= 64 { timeline.removeFirst() }
    timeline.append(Entry(time: time, kind: kind, app: enabled ? IMETraceEvent.appID(target) : nil))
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

  private func scheduleUsage() {
    periodic = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(110)) } catch { return }
        guard let self, self.enabled else { return }
        self.enqueue()
      }
    }
  }

  func capture(_ reason: DiagnosticKind, target: String? = nil) {
    switch reason {
    case .insertFailed, .recognitionFailed, .noClient, .bridgeTimeout, .deploymentFailed,
         .focusLost, .previewFailed, .iconFailed, .processingFailed, .audioFailed, .updateFailed: break
    default: return
    }
    guard !secure() else { return }
    record(reason, target: target)
    guard enabled, let event = timeline.last, event.kind == reason else { return }
    let stats: DiagnosticReport.Audio?
    switch reason {
    case .deploymentFailed, .updateFailed, .iconFailed: stats = nil
    default: stats = audio.flatMap { event.time - $0.time <= 120 ? $0.stats : nil }
    }
    let failure = Failure(event: event, context: context(), audio: stats)
    if pending == nil { enqueue(failure) }
    else if failures.count < 8 { failures.append(failure) }
  }

  private func enqueue(_ failure: Failure? = nil) {
    guard let consent, let endpoint, !secure(), pending == nil else { return }
    let state = failure?.context ?? context()
    pending = Task { [weak self, upload, delay] in
      defer { self?.finishBatch(consent) }
      do {
        // Include the immediate recovery without changing the triggering session.
        if let failure, let time = self?.now(), time - failure.event.time < 2 {
          try await delay(2)
        }
        guard !Task.isCancelled, self?.consent == consent,
              let result = await self?.snapshot(failure?.event.kind ?? .usage, failure: failure, state: state),
              self?.consent == consent, !Task.isCancelled, self?.secure() == false else { return }
        let bytes = result.report.json
        let requestID = UUID()
        do {
          _ = try await upload(bytes, endpoint, requestID)
        } catch let error as URLError where failure != nil && DiagnosticUpload.retryable(error.code) {
          // Retry one transient failure. Keep exactly the same report and receipt key.
          try await delay(3)
          guard !Task.isCancelled, self?.consent == consent, self?.secure() == false,
                let now = self?.now(), now - result.through < 120 else { return }
          _ = try await upload(bytes, endpoint, requestID)
        }
        if let self, self.consent == consent, !Task.isCancelled {
          self.sentThrough = max(self.sentThrough, result.through)
          self.lastDelivery = .sent(Date())
        }
      } catch {
        guard self?.consent == consent, !Task.isCancelled else { return }
        self?.lastDelivery = .failed(Date())
      }
    }
  }

  private func finishBatch(_ id: UUID) {
    guard consent == id else { return }
    pending = nil
    if secure() { failures.removeAll(); return }
    if !failures.isEmpty { enqueue(failures.removeFirst()) }
  }

  // Bind one explicit submission to the exact bytes reviewed by the user.
  func previewFeedback(_ feedback: DiagnosticReport.Feedback) async -> FeedbackPreview? {
    guard endpoint != nil, manualUpload == nil else { return nil }
    let current = generation
    guard var report = await export(), generation == current, manualUpload == nil else { return nil }
    report.feedback = feedback
    let json = report.json
    guard (1...16384).contains(json.count) else { return nil }
    let ticket = FeedbackPreview(json: json, generation: current, created: now())
    previewID = ticket.id
    return ticket
  }

  func isCurrentFeedback(_ preview: FeedbackPreview) -> Bool {
    endpoint != nil && preview.generation == generation && previewID == preview.id
      && (0...120).contains(now() - preview.created) && !secure()
  }

  func submitFeedback(_ preview: FeedbackPreview) async throws -> UUID {
    guard let endpoint, isCurrentFeedback(preview),
          !Task.isCancelled, manualUpload == nil else { throw URLError(.cancelled) }
    let task = Task { [weak self, upload] in
      guard !Task.isCancelled, self?.generation == preview.generation,
            self?.secure() == false else { throw URLError(.cancelled) }
      return try await upload(preview.json, endpoint, preview.id)
    }
    manualUpload = task
    defer { if generation == preview.generation { manualUpload = nil } }
    let receipt = try await withTaskCancellationHandler {
      try await task.value
    } onCancel: { task.cancel() }
    guard generation == preview.generation, !Task.isCancelled else { throw URLError(.cancelled) }
    previewID = nil
    return receipt
  }

  func export() async -> DiagnosticReport? {
    await snapshot(.manual, failure: nil, state: context())?.report
  }

  private func snapshot(_ reason: DiagnosticKind, failure: Failure?, state: DiagnosticReport.Context)
    async -> (report: DiagnosticReport, through: TimeInterval)? {
    guard !secure(), !Task.isCancelled else { return nil }
    let grant = consent
    var ime: [IMETraceEvent] = []
    if let grant { ime = await trace(grant) }
    guard consent == grant, !Task.isCancelled, !secure() else { return nil }
    let end = now()
    let minimum = end - 120
    let fromIME = ime.suffix(64).compactMap { event -> Entry? in
      guard event.time >= minimum, event.time <= end,
            let kind = DiagnosticKind(rawValue: event.kind.rawValue) else { return nil }
      return Entry(time: event.time, kind: kind, app: IMETraceEvent.appID(event.app))
    }
    var recent = (timeline + fromIME).filter {
      $0.time >= minimum && $0.time <= end && (reason != .usage || $0.time > sentThrough)
    }.sorted { $0.time < $1.time }.suffix(63)
    guard reason != .usage || !recent.isEmpty else { return nil }
    if let failure {
      let event = failure.event
      guard event.time >= minimum, event.time <= end else { return nil }
      if !recent.contains(where: { $0.kind == event.kind && $0.time == event.time }) {
        recent = ([event] + recent.suffix(62)).sorted { $0.time < $1.time }[...]
      }
    }
    let target = failure == nil ? recent.last(where: { $0.app != nil })?.app : failure?.event.app
    var events = recent.map {
      DiagnosticReport.Event(ms: Int((($0.time - end) * 1000).rounded()), kind: $0.kind,
                             host: $0.app.map(IMETraceEvent.hostCategory), app: $0.app)
    }
    events.append(.init(ms: 0, kind: failure == nil ? reason : .reportReady, host: nil, app: nil))
    var info = state
    info.ime = !fromIME.isEmpty
    let stats = failure == nil ? audio.flatMap {
      $0.time >= minimum && (reason != .usage || $0.time > sentThrough) ? $0.stats : nil
    } : failure?.audio
    let report = DiagnosticReport(reason: reason, events: events, host: target.map(IMETraceEvent.hostCategory),
                                  app: target, context: info, audio: stats)
    return (report, recent.last?.time ?? sentThrough)
  }

  #if MOMONGA_TESTS
  var testTask: Task<Void, Never>? { pending }
  func testUsage() { enqueue() }
  #endif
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
