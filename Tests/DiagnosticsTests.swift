import Foundation

@MainActor
enum DiagnosticsTests {
  private static let destination = "https://reports.example.test/v1/reports"

  static func run(home: URL) async throws {
    let suite = "app.momonga.tests.trace." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    var now = 800.0
    var secure = false
    var notices = 0
    var calls = [Data]()
    var fail = false
    var traceIDs = [UUID]()
    var traceEvents = [IMETraceEvent]()
    var secureOnReply = false
    var holdTrace = false
    var holdUpload = false
    var suspended: CheckedContinuation<Void, Never>?
    func make(_ url: String?) -> ProductDiagnostics {
      ProductDiagnostics(defaults: defaults, domain: suite, destination: url, trace: { consent in
        traceIDs.append(consent)
        if holdTrace { await withCheckedContinuation { suspended = $0 } }
        if secureOnReply { secure = true }
        return traceEvents
      }, upload: { data, endpoint, _ in
        precondition(endpoint.absoluteString == destination)
        calls.append(data)
        if holdUpload { await withCheckedContinuation { suspended = $0 } }
        if fail { throw URLError(.timedOut) }
        return UUID()
      }, notify: { notices += 1 }, now: { now }, secure: { secure }, delay: { now += Double($0) })
    }
    for value in ["http://example.test/v1/reports", destination + "?id=1", destination + "#x",
                  "https://user:secret@example.test/v1/reports", "https://example.test:65536/v1/reports",
                  "https://example.test", "https://example.test/v1/reports/"] {
      precondition(DiagnosticUpload.endpoint(value) == nil)
    }
    let legacy = try JSONSerialization.data(withJSONObject: [
      "id": UUID().uuidString, "includeApp": true, "destination": destination
    ])
    defaults.set(legacy, forKey: "diagnostics.consent.v1")
    precondition(!make(destination).enabled)
    for broken in [legacy, Data("{}".utf8), Data("invalid".utf8)] {
      defaults.set(broken, forKey: DiagnosticAuthorization.key)
      precondition(!make(destination).enabled)
      precondition(defaults.object(forKey: DiagnosticAuthorization.key) == nil)
    }
    notices = 0
    defaults.set(try JSONEncoder().encode(DiagnosticAuthorization(id: UUID(), destination: destination)),
                 forKey: "diagnostics.consent.v2")
    precondition(!make(destination).enabled, "A broader data collection policy needs new consent")
    let offline = make(nil)
    offline.setEnabled(true)
    offline.record(.settingsOpen)
    offline.capture(.noClient, target: "com.apple.Safari")
    let local = await offline.export()!
    precondition(!offline.enabled && offline.testTask == nil && notices == 0)
    precondition(local.app == nil && local.events.allSatisfy { $0.app == nil })
    precondition(local.events.map(\.kind) == [.settingsOpen, .noClient, .manual])
    precondition(traceIDs.isEmpty && calls.isEmpty)

    let diag = make(destination)
    diag.record(.iconChanged)
    diag.record(.voiceStart)
    diag.setEnabled(true)
    diag.setEnabled(true)
    diag.finishVoice(duration: 8000, pauses: 1, pauseMs: 500)
    let empty = await diag.export()!
    precondition(empty.events.count == 1 && empty.audio == nil && notices == 1 && make(destination).enabled)
    secure = true
    diag.record(.voiceStart)
    diag.capture(.noClient)
    let unavailable = await diag.export()
    precondition(unavailable == nil && diag.testTask == nil && calls.isEmpty)
    secure = false
    diag.record(.localSpeech)
    now += 121
    diag.record(.voiceStart, target: "com.apple.Safari")
    now += 3
    diag.record(.voicePartial)
    now += 5
    diag.finishVoice(duration: 8000, pauses: 2, pauseMs: 1700)
    diag.record(.voiceStop)
    traceEvents = [
      .init(time: now - 121, kind: .imeLeave, host: "safari", app: "com.expired.app"),
      .init(time: now - 0.25, kind: .imeEnter, host: "private string", app: "com.example.Editor"),
      .init(time: now + 30, kind: .compositionCommit, host: "safari", app: "com.future.app")
    ]
    let manual = await diag.export()!
    precondition(manual.events.map(\.ms) == [-8000, -5000, -250, 0, 0])
    precondition(manual.events.map(\.kind) == [.voiceStart, .voicePartial, .imeEnter, .voiceStop, .manual])
    precondition(manual.host == "other" && manual.app == "com.example.Editor" && manual.context.ime && calls.isEmpty)
    precondition(manual.audio == .init(duration: 8000, pauses: 2, pauseMs: 1700))
    diag.context = { .init(scheme: .wanxiang, voice: .doubao, stream: true, polish: true, stage: .processing) }
    diag.capture(.insertionFailure("bridge_timeout"), target: "com.apple.Safari")
    diag.record(.inlineRestored)
    await diag.testTask?.value
    precondition(calls.count == 1)
    let sample = calls[0]
    let sent = try JSONSerialization.jsonObject(with: sample) as! [String: Any]
    precondition(sent["app"] as? String == "com.apple.Safari" && sent["host"] as? String == "safari")
    let events = sent["events"] as! [[String: Any]]
    precondition(events.suffix(3).map { $0["kind"] as! String } == ["bridgeTimeout", "inlineRestored", "reportReady"])
    precondition(events.last?["ms"] as? Int == 0)
    let audio = sent["audio"] as! [String: Int]
    precondition(audio == ["durationMs": 8000, "pauseMs": 1700, "pauses": 2])
    let context = sent["context"] as! [String: Any]
    precondition(context["stage"] as? String == "processing" && context["voice"] as? String == "doubao")
    let utf8 = String(decoding: sample, as: UTF8.self)
    for value in ["private", "com.expired", "com.future", "transcript", "waveform", "peakRMS", "PCM"] {
      precondition(!utf8.contains(value))
    }
    try sample.write(to: home.appendingPathComponent("synthetic-report.json"))
    diag.testUsage()
    await diag.testTask?.value
    precondition(calls.count == 1)
    traceEvents = []
    now += 121
    let maxID = String(repeating: "a", count: 62) + ".b." + String(repeating: "z", count: 63)
    for _ in 0..<100 {
      now += 0.125
      diag.record(.compositionCommit, target: maxID)
    }
    let long = await diag.export()!
    precondition(long.events.count == 64 && long.audio == nil && long.app == maxID)
    secureOnReply = true
    diag.testUsage()
    await diag.testTask?.value
    precondition(calls.count == 1)
    secure = false
    secureOnReply = false
    fail = true
    diag.testUsage()
    await diag.testTask?.value
    precondition(calls.count == 2 && calls[1].count <= 16_384)
    guard case .failed = diag.lastDelivery else { preconditionFailure() }
    fail = false
    diag.testUsage()
    await diag.testTask?.value
    precondition(calls.count == 3 && calls[2] == calls[1])
    guard case .sent = diag.lastDelivery else { preconditionFailure() }
    diag.testUsage()
    await diag.testTask?.value
    precondition(calls.count == 3)
    holdTrace = true
    diag.capture(.previewFailed)
    let pending = diag.testTask!
    for _ in 0..<1000 where suspended == nil { await Task.yield() }
    precondition(suspended != nil)
    diag.setEnabled(false)
    suspended?.resume()
    suspended = nil
    await pending.value
    precondition(calls.count == 3 && pending.isCancelled)
    holdTrace = false
    holdUpload = true
    diag.setEnabled(true)
    diag.capture(.insertionFailure("private transcript"), target: "/Users/private/input")
    let outgoing = diag.testTask!
    for _ in 0..<1000 where suspended == nil { await Task.yield() }
    precondition(suspended != nil && calls.count == 4 && !String(decoding: calls[3], as: UTF8.self).contains("private"))
    diag.setEnabled(false)
    suspended?.resume()
    await outgoing.value
    precondition(!diag.enabled && outgoing.isCancelled && !make(destination).enabled)
    diag.setEnabled(true)
    precondition(!make("https://new.example.test/v1/reports").enabled && !make(destination).enabled)
    make(destination).setEnabled(true)
    precondition(!make(nil).enabled && !make(destination).enabled)
    try await delivery(defaults: defaults, domain: suite)
    try await overlappingReports(defaults: defaults, domain: suite)
    try await feedback(home: home, defaults: defaults, domain: suite)
    try await preview(home: home, defaults: defaults, domain: suite)
    print("Diagnostics: offline export, opt-in, timings, redaction, expiry, cancellation, retry and preview passed")
  }

  private static func delivery(defaults: UserDefaults, domain: String) async throws {
    for status in 100...599 {
      do {
        try DiagnosticUpload.validateResponse(status)
        precondition(status == 201)
      } catch DiagnosticUpload.Rejection.busy {
        precondition(status == 429)
      } catch DiagnosticUpload.Rejection.invalid {
        precondition([400, 409, 413, 415].contains(status))
      } catch let error as URLError {
        precondition(DiagnosticUpload.retryable(error.code) == [502, 503, 504].contains(status))
        precondition(![201, 400, 409, 413, 415, 429].contains(status))
      }
    }
    // Each queued failure has its own key. Only a transient response may replay the exact request.
    for code: URLError.Code in [.timedOut, .networkConnectionLost, .resourceUnavailable,
                                .cancelled, .badServerResponse, .serverCertificateUntrusted] {
      var calls: [(Data, UUID)] = []
      var now = 1.0
      let diag = ProductDiagnostics(defaults: defaults, domain: domain, destination: destination,
        trace: { _ in [] }, upload: { body, _, id in
          calls.append((body, id))
          if calls.count == 1 { throw URLError(code) }
          return UUID()
        }, notify: {}, now: { now }, secure: { false }, delay: { now += Double($0) })
      diag.setEnabled(true)
      defer { diag.setEnabled(false) }
      let reasons: [DiagnosticKind] = [.focusLost, .audioFailed, .updateFailed, .noClient]
      for reason in reasons { diag.capture(reason) }
      while let batch = diag.testTask { await batch.value }
      let shouldRetry = [.timedOut, .networkConnectionLost, .resourceUnavailable].contains(code)
      precondition(calls.count == reasons.count + (shouldRetry ? 1 : 0))
      if shouldRetry { precondition(calls[0] == calls[1]) }
      let attempts = calls.suffix(reasons.count)
      precondition(Set(attempts.map { $0.1 }).count == reasons.count)
      for ((body, _), reason) in zip(attempts, reasons) {
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        precondition(json["reason"] as? String == reason.rawValue)
      }
    }
    for event in ["revoke", "secure", "expire"] {
      var now = 1.0, secure = false
      var calls = 0
      var paused: CheckedContinuation<Void, Never>?
      let diag = ProductDiagnostics(defaults: defaults, domain: domain, destination: destination,
        trace: { _ in [] }, upload: { _, _, _ in
          calls += 1
          throw URLError(.timedOut)
        }, notify: {}, now: { now }, secure: { secure }, delay: { seconds in
          if seconds == 3 { await withCheckedContinuation { paused = $0 } }
          now += Double(seconds)
        })
      diag.setEnabled(true)
      diag.capture(.noClient)
      diag.capture(.focusLost)
      let task = diag.testTask!
      for _ in 0..<1000 where paused == nil { await Task.yield() }
      precondition(paused != nil)
      if event == "revoke" { diag.setEnabled(false); diag.setEnabled(true) }
      if event == "secure" { secure = true }
      if event == "expire" { now += 121 }
      paused!.resume()
      await task.value
      await diag.testTask?.value
      precondition(calls == 1 && diag.testTask == nil)
      diag.setEnabled(false)
    }
  }

  static func overlappingReports(defaults: UserDefaults, domain: String) async throws {
    var now = 50.0
    var gate: CheckedContinuation<Void, Never>?
    var calls: [Data] = []
    let diag = ProductDiagnostics(defaults: defaults, domain: domain, destination: destination,
      trace: { _ in [] }, upload: { data, _, _ in
        calls.append(data)
        if calls.count == 1 { await withCheckedContinuation { gate = $0 } }
        return UUID()
      }, notify: {}, now: { now }, secure: { false }, delay: { _ in })
    diag.setEnabled(true)
    defer { diag.setEnabled(false) }
    diag.record(.voiceStart, target: "com.apple.Safari")
    diag.finishVoice(duration: 7200, pauses: 1, pauseMs: 1000)
    diag.testUsage()
    let usage = diag.testTask!
    for _ in 0..<1000 where gate == nil { await Task.yield() }
    precondition(gate != nil)
    now += 1
    diag.capture(.recognitionFailed, target: "com.apple.Safari")
    now += 1
    diag.record(.voiceStart, target: "com.apple.Notes")
    diag.finishVoice(duration: 2300, pauses: 0, pauseMs: 0)
    for _ in 0..<100 { diag.record(.compositionCommit) }
    gate?.resume()
    await usage.value
    await diag.testTask?.value
    precondition(calls.count == 2, "An upload in progress lost the failure report")
    let fault = try JSONSerialization.jsonObject(with: calls[1]) as! [String: Any]
    precondition(fault["reason"] as? String == "recognitionFailed")
    precondition(fault["app"] as? String == "com.apple.Safari")
    precondition((fault["audio"] as? [String: Int])?["durationMs"] == 7200)
    let events = fault["events"] as! [[String: Any]]
    precondition(events.count <= 64 && events.filter { $0["kind"] as? String == "recognitionFailed" }.count == 1)
    diag.capture(.updateFailed)
    await diag.testTask?.value
    let update = try JSONSerialization.jsonObject(with: calls.last!) as! [String: Any]
    precondition(update["reason"] as? String == "updateFailed" && update["audio"] == nil && update["app"] == nil)
  }

  private static func feedback(home: URL, defaults: UserDefaults, domain: String) async throws {
    typealias Feedback = DiagnosticReport.Feedback
    var secure = false
    var now = 100.0
    var posted = [(Data, UUID)]()
    var traces = 0
    var fail = false
    var freeze = false
    var gate: CheckedContinuation<Void, Never>?
    let receipt = UUID()
    let diag = ProductDiagnostics(defaults: defaults, domain: domain, destination: destination, trace: { _ in
      traces += 1
      return [.init(time: now, kind: .imeEnter, host: nil, app: "com.apple.Safari")]
    }, upload: { data, url, key in
      precondition(url.absoluteString == destination)
      posted.append((data, key))
      if freeze { await withCheckedContinuation { gate = $0 } }
      if fail { throw URLError(.timedOut) }
      return receipt
    }, notify: {}, now: { now }, secure: { secure }, delay: { _ in })
    defer { diag.setEnabled(false) }
    func reject(_ ticket: ProductDiagnostics.FeedbackPreview) async {
      do { _ = try await diag.submitFeedback(ticket); preconditionFailure("accepted an invalid report") }
      catch {}
    }
    let example = Feedback(issue: .missingText, frequency: .sometimes)
    precondition(!diag.enabled)
    diag.record(.voiceStart, target: "com.apple.Safari")
    diag.record(.voiceFallback)
    let first = await diag.previewFeedback(example)!
    let body = String(decoding: first.json, as: UTF8.self)
    precondition(body.contains("missingText") && body.contains("voiceFallback") && !body.contains("Safari"))
    precondition(posted.isEmpty && traces == 0 && !diag.enabled)
    try first.json.write(to: home.appendingPathComponent("synthetic-feedback.json"))
    diag.record(.clientChange)
    fail = true
    await reject(first)
    fail = false
    let accepted = try await diag.submitFeedback(first)
    precondition(accepted == receipt && !diag.enabled && diag.lastDelivery == nil)
    precondition(posted.count == 2 && posted.allSatisfy { $0.0 == first.json && $0.1 == first.id })
    await reject(first)
    let stale = await diag.previewFeedback(example)!
    now += 121
    await reject(stale)
    let replaced = await diag.previewFeedback(example)!
    let fresh = await diag.previewFeedback(example)!
    await reject(replaced)
    secure = true
    let blocked = await diag.previewFeedback(example)
    precondition(blocked == nil)
    await reject(fresh)
    secure = false
    diag.setEnabled(true)
    await reject(fresh)
    let granted = await diag.previewFeedback(example)!
    precondition(String(decoding: granted.json, as: UTF8.self).contains("com.apple.Safari"))
    precondition(posted.count == 2 && traces == 1)
    freeze = true
    let task = Task { try await diag.submitFeedback(granted) }
    for _ in 0..<1000 where gate == nil { await Task.yield() }
    precondition(gate != nil)
    await reject(granted)
    diag.setEnabled(false)
    gate?.resume()
    do { _ = try await task.value; preconditionFailure("accepted revoked preview") } catch {}
    await reject(granted)
    precondition(posted.count == 3)
    diag.setEnabled(true)
    let id = String(repeating: "a", count: 62) + ".b." + String(repeating: "z", count: 63)
    for kind in DiagnosticKind.allCases where ![.manual, .usage, .reportReady].contains(kind) {
      diag.record(kind, target: id)
    }
    let allEvents = await diag.previewFeedback(example)!
    try allEvents.json.write(to: home.appendingPathComponent("synthetic-events.json"))
    for _ in 0..<64 { diag.record(.receiptUncertain, target: id) }
    for issue in Feedback.Issue.allCases {
      for frequency in Feedback.Frequency.allCases {
        let ticket = await diag.previewFeedback(.init(issue: issue, frequency: frequency))!
        precondition(ticket.json.count <= 16_384)
      }
    }
    let valid = try DiagnosticUpload.receipt(Data("{\"id\":\"\(receipt)\"}".utf8))
    precondition(valid == receipt)
    for invalid in ["", "{}", "{\"id\":0}", "{\"id\":\"bad\"}", "{\"id\":\"\(receipt)\",\"text\":\"no\"}", String(repeating: "a", count: 257)] {
      precondition((try? DiagnosticUpload.receipt(Data(invalid.utf8))) == nil)
    }
    print("Diagnostics: one-shot preview, consent, receipt, retries and 39 structured feedback combinations passed")
  }

  private static func preview(home: URL, defaults: UserDefaults, domain: String) async throws {
    var payload: Data?
    let diag = ProductDiagnostics(defaults: defaults, domain: domain, destination: destination, trace: { _ in [] },
                                  upload: { data, _, _ in payload = data; return UUID() }, notify: {}, secure: { false })
    diag.setEnabled(true)
    defer { diag.setEnabled(false) }
    let manager = RimeConfigManager(home: home.appendingPathComponent("test-diagnostics"),
                                    request: { preconditionFailure() })
    let center = NotificationCenter()
    var request: IMKRequest?
    let bridge = IMKBridgeClient(testExchange: { value in
      request = value
      return IMKReply()
    })
    let coordinator = DictationCoordinator(testRimeConfig: manager, testBridge: bridge,
                                           testCenter: center, diagnostics: diag)
    let ready = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
    let (_, submit) = coordinator.testBeginPreview(ready, inline: true)
    submit("", 1)
    submit("敏感听写 private phrase", 2)
    await bridge.testPreviewTask?.value
    submit("敏感听写 private phrase 1", 3)
    await bridge.testPreviewTask?.value
    center.post(name: IMKRequest.previewLost, object: request!.previewID.lossToken)
    submit("敏感听写 private phrase 2", 4)
    await bridge.testPreviewTask?.value
    precondition(payload == nil)
    let snapshot = await diag.export()!
    precondition(snapshot.events.map(\.kind) == [.voicePartial, .previewStarted, .focusLost, .overlayShown, .inlineRestored, .manual])
    diag.testUsage()
    await diag.testTask?.value
    for bytes in [snapshot.json, payload!] {
      let text = String(decoding: bytes, as: UTF8.self)
      precondition(!text.contains("private") && !text.contains("敏感听写"))
    }
  }
}
