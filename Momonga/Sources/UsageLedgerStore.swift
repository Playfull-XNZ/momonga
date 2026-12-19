import Foundation

// Privacy-preserving anonymous numeric ledger: stores ONLY daily aggregated audio duration,
// token counts, and estimated costs (NEVER stores any spoken text or app names).
// Keeps monthly cost totals accurate even when `persistHistoryToDisk == false`.
@MainActor
final class UsageLedgerStore: ObservableObject {
  static let shared = UsageLedgerStore()

  struct DailyBucket: Codable, Equatable {
    var dateKey: String // YYYY-MM-DD
    var sessions: Int = 0
    var audioMs: Int = 0
    var asrCostCNYMicros: Int64 = 0
    var asrCostUSDMicros: Int64 = 0
    var llmPromptTokens: Int = 0
    var llmCompletionTokens: Int = 0
    var llmCostCNYMicros: Int64 = 0
    var llmCostUSDMicros: Int64 = 0
    var unpricedCount: Int = 0
    var subscriptionCount: Int = 0

    init(dateKey: String) { self.dateKey = dateKey }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      dateKey = try c.decodeIfPresent(String.self, forKey: .dateKey) ?? ""
      sessions = try c.decodeIfPresent(Int.self, forKey: .sessions) ?? 0
      audioMs = try c.decodeIfPresent(Int.self, forKey: .audioMs) ?? 0
      asrCostCNYMicros = try c.decodeIfPresent(Int64.self, forKey: .asrCostCNYMicros) ?? 0
      asrCostUSDMicros = try c.decodeIfPresent(Int64.self, forKey: .asrCostUSDMicros) ?? 0
      llmPromptTokens = try c.decodeIfPresent(Int.self, forKey: .llmPromptTokens) ?? 0
      llmCompletionTokens = try c.decodeIfPresent(Int.self, forKey: .llmCompletionTokens) ?? 0
      llmCostCNYMicros = try c.decodeIfPresent(Int64.self, forKey: .llmCostCNYMicros) ?? 0
      llmCostUSDMicros = try c.decodeIfPresent(Int64.self, forKey: .llmCostUSDMicros) ?? 0
      unpricedCount = try c.decodeIfPresent(Int.self, forKey: .unpricedCount) ?? 0
      subscriptionCount = try c.decodeIfPresent(Int.self, forKey: .subscriptionCount) ?? 0
    }
  }

  struct PeriodSummary: Equatable {
    let sessions: Int
    let audioMs: Int
    let asrCostMicros: Int64
    let llmPromptTokens: Int
    let llmCompletionTokens: Int
    let llmCostMicros: Int64
    let unpricedCount: Int
    let subscriptionCount: Int

    var totalCostMicros: Int64 { asrCostMicros.addingUsage(llmCostMicros) }
    var totalTokens: Int { llmPromptTokens.addingUsage(llmCompletionTokens) }
    var isEmpty: Bool { sessions == 0 && audioMs == 0 && totalTokens == 0 }
  }

  @Published private(set) var buckets: [String: DailyBucket] = [:]

  private let url: URL
  private static let dayFormatter: DateFormatter = {
    let f = DateFormatter()
    f.calendar = Calendar(identifier: .gregorian)
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = .autoupdatingCurrent
    f.dateFormat = "yyyy-MM-dd"
    return f
  }()

  init(url: URL = SettingsStore.shared.ledgerURL) {
    self.url = url
    load()
  }

  func record(_ usage: UsageMetrics, at date: Date = Date()) {
    accumulate(usage, at: date, newSession: true)
  }

  func recordLLMOnly(_ llm: LLMUsage, fxRate: Double, at date: Date = Date()) {
    accumulate(UsageMetrics(asr: nil, llm: llm, fxRateUSDToCNY: fxRate), at: date, newSession: false)
  }

  private func accumulate(_ usage: UsageMetrics, at date: Date, newSession: Bool) {
    let key = Self.dayFormatter.string(from: date)
    var b = buckets[key] ?? DailyBucket(dateKey: key)
    if newSession { b.sessions = b.sessions.addingUsage(1) }
    b.audioMs = b.audioMs.addingUsage(usage.asr?.billedAudioMs ?? usage.asr?.recordedAudioMs ?? 0)
    b.llmPromptTokens = b.llmPromptTokens.addingUsage(usage.llm?.promptTokens ?? 0)
    b.llmCompletionTokens = b.llmCompletionTokens.addingUsage(usage.llm?.completionTokens ?? 0)
    b.asrCostCNYMicros = b.asrCostCNYMicros.addingUsage(usage.asrCostMicros(in: .cny) ?? 0)
    b.asrCostUSDMicros = b.asrCostUSDMicros.addingUsage(usage.asrCostMicros(in: .usd) ?? 0)
    b.llmCostCNYMicros = b.llmCostCNYMicros.addingUsage(usage.llmCostMicros(in: .cny) ?? 0)
    b.llmCostUSDMicros = b.llmCostUSDMicros.addingUsage(usage.llmCostMicros(in: .usd) ?? 0)
    let accuracies = [usage.asr?.accuracy, usage.llm?.accuracy]
    if accuracies.contains(.unknown) { b.unpricedCount = b.unpricedCount.addingUsage(1) }
    if accuracies.contains(.subscription) { b.subscriptionCount = b.subscriptionCount.addingUsage(1) }
    buckets[key] = b
    pruneOldBuckets()
    save()
  }

  func todaySummary(in currency: BillingCurrency) -> PeriodSummary {
    let key = Self.dayFormatter.string(from: Date())
    guard let b = buckets[key] else {
      return PeriodSummary(sessions: 0, audioMs: 0, asrCostMicros: 0, llmPromptTokens: 0, llmCompletionTokens: 0, llmCostMicros: 0, unpricedCount: 0, subscriptionCount: 0)
    }
    return summarize([b], in: currency)
  }

  func monthSummary(in currency: BillingCurrency) -> PeriodSummary {
    let monthPrefix = String(Self.dayFormatter.string(from: Date()).prefix(7)) // YYYY-MM
    let matching = buckets.values.filter { $0.dateKey.hasPrefix(monthPrefix) }
    return summarize(matching, in: currency)
  }

  func allTimeSummary(in currency: BillingCurrency) -> PeriodSummary {
    summarize(Array(buckets.values), in: currency)
  }

  func reset() {
    buckets.removeAll()
    try? FileManager.default.removeItem(at: url)
  }

  private func summarize(_ list: [DailyBucket], in currency: BillingCurrency) -> PeriodSummary {
    var sessions = 0
    var audioMs = 0
    var asrMicros: Int64 = 0
    var inTok = 0
    var outTok = 0
    var llmMicros: Int64 = 0
    var unpriced = 0
    var sub = 0
    for b in list {
      sessions = sessions.addingUsage(b.sessions)
      audioMs = audioMs.addingUsage(b.audioMs)
      asrMicros = asrMicros.addingUsage(currency == .cny ? b.asrCostCNYMicros : b.asrCostUSDMicros)
      inTok = inTok.addingUsage(b.llmPromptTokens)
      outTok = outTok.addingUsage(b.llmCompletionTokens)
      llmMicros = llmMicros.addingUsage(currency == .cny ? b.llmCostCNYMicros : b.llmCostUSDMicros)
      unpriced = unpriced.addingUsage(b.unpricedCount)
      sub = sub.addingUsage(b.subscriptionCount)
    }
    return PeriodSummary(
      sessions: sessions,
      audioMs: audioMs,
      asrCostMicros: asrMicros,
      llmPromptTokens: inTok,
      llmCompletionTokens: outTok,
      llmCostMicros: llmMicros,
      unpricedCount: unpriced,
      subscriptionCount: sub
    )
  }

  private func pruneOldBuckets() {
    // Keep up to 400 days of numeric buckets (< 40 KB)
    guard buckets.count > 400 else { return }
    let sortedKeys = buckets.keys.sorted()
    for k in sortedKeys.prefix(buckets.count - 400) {
      buckets.removeValue(forKey: k)
    }
  }

  private func load() {
    do {
      let data = try Data(contentsOf: url)
      buckets = try JSONDecoder().decode([String: DailyBucket].self, from: data)
    } catch CocoaError.fileReadNoSuchFile {
      return
    } catch {
      let backup = url.deletingLastPathComponent().appendingPathComponent("usage_ledger-unreadable-\(UUID().uuidString).json")
      try? FileManager.default.copyItem(at: url, to: backup)
    }
  }

  private func save() {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(buckets) {
      try? data.write(to: url, options: .atomic)
    }
  }
}
