import Foundation

@MainActor
enum DiagnosticsTests {
  private static let destination = "https://reports.example.test/v1/reports"

  static func run(home: URL) async throws {
    let suite = "app.momonga.tests.trace." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    for value in ["http://example.test/v1/reports", destination + "?id=1", destination + "#x",
                  "https://user:secret@example.test/v1/reports", "https://example.test:65536/v1/reports",
                  "https://example.test", "https://example.test/v1/reports/", "", "https://example.test/v1",
                  "https://example.test:0/v1/reports", "https://user@example.test/v1/reports",
                  "https://example..test/v1/reports", "https://-example.test/v1/reports",
                  destination + "?", destination + "#", destination + "\n"] {
      precondition(DiagnosticUpload.endpoint(value) == nil)
    }
    try await withdrawnConsent(defaults: defaults, domain: suite)
    try await localTimeline(home: home, defaults: defaults, domain: suite)
    descriptions()
    try await feedback(home: home, defaults: defaults, domain: suite)
    delivery()
    try await preview(home: home, defaults: defaults, domain: suite)
    print("Diagnostics: local timeline, withdrawn consent, nothing sent automatically, descriptions, expiry and preview passed")
  }

  // V2-T7-9. Automatic sharing is gone. A consent stored by 1.x is withdrawn at
  // launch, the input method is told to drop its trace, and failures stay local.
  private static func withdrawnConsent(defaults: UserDefaults, domain: String) async throws {
    var notices = 0
    var uploads = 0
    var now = 500.0
    func make() -> ProductDiagnostics {
      ProductDiagnostics(defaults: defaults, domain: domain, destination: destination,
                         upload: { _, _, _ in uploads += 1; return UUID() },
                         notify: { notices += 1 }, now: { now }, secure: { false })
    }
    _ = make()
    precondition(notices == 0)
    let granted = try JSONEncoder().encode(DiagnosticAuthorization(id: UUID(), destination: destination))
    for stored in [granted, Data("{}".utf8), Data("invalid".utf8)] {
      defaults.set(stored, forKey: DiagnosticAuthorization.key)
      notices = 0
      let diag = make()
      precondition(notices == 1 && defaults.object(forKey: DiagnosticAuthorization.key) == nil)
      _ = make()
      precondition(notices == 1)
      for kind in DiagnosticKind.allCases {
        diag.record(kind, target: "com.apple.Safari")
        diag.capture(kind, target: "com.apple.Safari")
        now += 1
      }
      now += 230
      for _ in 0..<100 { await Task.yield() }
      try await Task.sleep(for: .milliseconds(20))
      precondition(uploads == 0, "Nothing may leave this Mac without a report the user sends")
    }
  }

  private static func localTimeline(home: URL, defaults: UserDefaults, domain: String) async throws {
    var now = 800.0
    var secure = false
    let diag = ProductDiagnostics(defaults: defaults, domain: domain, destination: nil,
                                  upload: { _, _, _ in preconditionFailure("Builds without an inbox only export") },
                                  notify: {}, now: { now }, secure: { secure })
    precondition(diag.endpoint == nil)
    diag.record(.settingsOpen, target: "com.apple.Safari")
    diag.capture(.noClient, target: "com.apple.Safari")
    diag.capture(.voiceStart, target: "com.apple.Safari")
    let local = await diag.export()!
    precondition(local.events.map(\.kind) == [.settingsOpen, .noClient, .manual])
    let localJSON = String(decoding: local.json, as: UTF8.self)
    precondition(!["Safari", "\"app\"", "\"host\"", "\"feedback\""].contains(where: localJSON.contains))
    let unavailable = await diag.previewFeedback(.init(issue: .other, frequency: .once))
    precondition(unavailable == nil)

    secure = true
    diag.record(.voiceStart)
    diag.capture(.noClient)
    let blocked = await diag.export()
    precondition(blocked == nil)
    secure = false
    diag.record(.localSpeech)
    now += 121
    diag.record(.voiceStart, target: "com.apple.Safari")
    now += 3
    diag.record(.voicePartial)
    now += 5
    diag.finishVoice(duration: 8000, pauses: 2, pauseMs: 1700)
    diag.record(.voiceStop)
    let manual = await diag.export()!
    precondition(manual.events.map(\.ms) == [-8000, -5000, 0, 0])
    precondition(manual.events.map(\.kind) == [.voiceStart, .voicePartial, .voiceStop, .manual])
    precondition(manual.audio == .init(duration: 8000, pauses: 2, pauseMs: 1700) && !manual.context.ime)
    diag.context = { .init(scheme: .wanxiang, voice: .doubao, stream: true, polish: true, stage: .processing) }
    let typed = await diag.export()!
    let context = try JSONSerialization.jsonObject(with: typed.json) as! [String: Any]
    precondition((context["context"] as? [String: Any])?["voice"] as? String == "doubao")
    precondition(context["reason"] as? String == "manual")

    diag.record(.voiceStart)
    diag.record(.voiceCancel)
    diag.finishVoice(duration: 100, pauses: 0, pauseMs: 0)
    let cancelled = await diag.export()!
    precondition(cancelled.audio == nil)
    now += 121
    for _ in 0..<100 {
      now += 0.125
      diag.record(.compositionCommit, target: "com.example.Editor")
    }
    let long = await diag.export()!
    precondition(long.events.count == 64 && long.audio == nil && long.events.last?.kind == .manual)
    precondition(!String(decoding: long.json, as: UTF8.self).contains("Editor"))
    try long.json.write(to: home.appendingPathComponent("synthetic-report.json"))
  }

  private static func descriptions() {
    typealias Feedback = DiagnosticReport.Feedback
    func details(_ text: String) -> String? { Feedback(issue: .other, frequency: .once, details: text).details }
    precondition(Feedback(issue: .other, frequency: .once).details == nil)
    precondition(details("") == nil && details(" \n\t \u{200B}") == nil)
    precondition(details("  第一行\r\n第二行\t \n") == "第一行\n第二行")
    // Direction overrides could make the text read differently in the inbox.
    precondition(details("a\u{202E}b\u{2066}c\u{200B}d\u{0}e\u{7F}f\u{85}g") == "abcdefg")
    precondition(details("👨\u{200D}👩") == "👨👩")
    let limit = Feedback.detailsLimit
    let cut = details(String(repeating: "问", count: limit - 1) + "👍🏽" + "tail")!
    precondition(cut.unicodeScalars.count == limit && cut.hasPrefix(String(repeating: "问", count: limit - 1)))
    precondition(details(String(repeating: "a", count: limit - 1) + " b")?.unicodeScalars.count == limit - 1)
    precondition(details(String(repeating: "字", count: limit)) == String(repeating: "字", count: limit))
  }

  private static func feedback(home: URL, defaults: UserDefaults, domain: String) async throws {
    typealias Feedback = DiagnosticReport.Feedback
    var secure = false
    var now = 100.0
    var posted = [(Data, UUID)]()
    var fail = false
    var freeze = false
    var gate: CheckedContinuation<Void, Never>?
    let receipt = UUID()
    let diag = ProductDiagnostics(defaults: defaults, domain: domain, destination: destination, upload: { data, url, key in
      precondition(url.absoluteString == destination)
      posted.append((data, key))
      if freeze { await withCheckedContinuation { gate = $0 } }
      if fail { throw URLError(.timedOut) }
      return receipt
    }, notify: {}, now: { now }, secure: { secure })
    func reject(_ ticket: ProductDiagnostics.FeedbackPreview) async {
      do { _ = try await diag.submitFeedback(ticket); preconditionFailure("accepted an invalid report") }
      catch {}
    }
    let written = "切换到备忘录后，听写的文字没有出现。\n第二次正常。"
    let example = Feedback(issue: .missingText, frequency: .sometimes, details: "  \(written)\u{202E}\n ")
    diag.record(.voiceStart, target: "com.apple.Safari")
    diag.record(.voiceFallback)
    let first = await diag.previewFeedback(example)!
    let sent = try JSONSerialization.jsonObject(with: first.json) as! [String: Any]
    precondition(sent["feedback"] as? [String: String]
                 == ["issue": "missingText", "frequency": "sometimes", "details": written])
    let body = String(decoding: first.json, as: UTF8.self)
    precondition(body.contains("voiceFallback") && !body.contains("Safari") && posted.isEmpty)
    try first.json.write(to: home.appendingPathComponent("synthetic-feedback.json"))
    diag.record(.clientChange)
    fail = true
    await reject(first)
    fail = false
    let accepted = try await diag.submitFeedback(first)
    precondition(accepted == receipt)
    precondition(posted.count == 2 && posted.allSatisfy { $0.0 == first.json && $0.1 == first.id })
    await reject(first)
    let plain = await diag.previewFeedback(.init(issue: .other, frequency: .once))!
    precondition(!String(decoding: plain.json, as: UTF8.self).contains("details"))
    now += 121
    await reject(plain)
    let replaced = await diag.previewFeedback(example)!
    let fresh = await diag.previewFeedback(example)!
    await reject(replaced)
    secure = true
    let blocked = await diag.previewFeedback(example)
    precondition(blocked == nil)
    await reject(fresh)
    secure = false
    freeze = true
    let task = Task { try await diag.submitFeedback(fresh) }
    for _ in 0..<1000 where gate == nil { await Task.yield() }
    precondition(gate != nil && posted.count == 3)
    await reject(fresh)
    let overlapping = await diag.previewFeedback(example)
    precondition(overlapping == nil && posted.count == 3)
    task.cancel()
    gate?.resume()
    do { _ = try await task.value; preconditionFailure("accepted a cancelled report") } catch {}
    freeze = false
    let retried = try await diag.submitFeedback(fresh)
    precondition(retried == receipt && posted.count == 4 && posted[3].1 == fresh.id && posted[3].0 == fresh.json)
    let draft = DiagnosticFeedbackDraft()
    draft.issue = .other
    draft.details = "  草稿里的说明\n"
    draft.prepare(using: diag)
    await draft.work?.value
    let drafted = try JSONSerialization.jsonObject(with: draft.preview!.json) as! [String: Any]
    precondition((drafted["feedback"] as? [String: String])?["details"] == "草稿里的说明" && posted.count == 4)
    for kind in DiagnosticKind.allCases where kind != .manual {
      diag.record(kind, target: "com.apple.Safari")
    }
    let allEvents = await diag.previewFeedback(example)!
    try allEvents.json.write(to: home.appendingPathComponent("synthetic-events.json"))
    for _ in 0..<64 { diag.record(.receiptUncertain) }
    let escaped = String(repeating: "\"\\😀\u{2028}", count: 200)
    for issue in Feedback.Issue.allCases {
      for frequency in Feedback.Frequency.allCases {
        let ticket = await diag.previewFeedback(.init(issue: issue, frequency: frequency, details: escaped))!
        precondition(ticket.json.count <= 16_384)
      }
    }
    let valid = try DiagnosticUpload.receipt(Data("{\"id\":\"\(receipt)\"}".utf8))
    precondition(valid == receipt)
    for invalid in ["", "{}", "{\"id\":0}", "{\"id\":\"bad\"}", "{\"id\":\"\(receipt)\",\"text\":\"no\"}", String(repeating: "a", count: 257)] {
      precondition((try? DiagnosticUpload.receipt(Data(invalid.utf8))) == nil)
    }
    print("Diagnostics: one-shot preview with description, receipt, retries and 39 structured feedback combinations passed")
  }

  private static func delivery() {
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
      } catch {
        preconditionFailure("Unexpected response error \(error)")
      }
    }
  }

  private static func preview(home: URL, defaults: UserDefaults, domain: String) async throws {
    var payload: Data?
    let diag = ProductDiagnostics(defaults: defaults, domain: domain, destination: destination,
                                  upload: { data, _, _ in payload = data; return UUID() }, notify: {}, secure: { false })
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
    let snapshot = await diag.export()!
    precondition(snapshot.events.map(\.kind) == [.voicePartial, .previewStarted, .focusLost, .overlayShown, .inlineRestored, .manual])
    let report = await diag.previewFeedback(.init(issue: .dictation, frequency: .once))!
    _ = try await diag.submitFeedback(report)
    for bytes in [snapshot.json, payload!] {
      let text = String(decoding: bytes, as: UTF8.self)
      precondition(!text.contains("private") && !text.contains("敏感听写"))
    }
  }
}
