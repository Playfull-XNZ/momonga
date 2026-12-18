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

    var totalCostMicros: Int64 { asrCostMicros + llmCostMicros }
    var totalTokens: Int { llmPromptTokens + llmCompletionTokens }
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
    let key = Self.dayFormatter.string(from: date)
    var b = buckets[key] ?? DailyBucket(dateKey: key)
    b.sessions += 1

    var isSubscriptionSession = false
    var isUnpricedSession = false
    if let asr = usage.asr {
      b.audioMs += asr.billedAudioMs ?? asr.recordedAudioMs
      if let cny = usage.asrCostMicros(in: .cny) { b.asrCostCNYMicros += cny }
      if let usd = usage.asrCostMicros(in: .usd) { b.asrCostUSDMicros += usd }
      if asr.accuracy == .unknown { isUnpricedSession = true }
      if asr.accuracy == .subscription { isSubscriptionSession = true }
    }
    if let llm = usage.llm {
      b.llmPromptTokens += llm.promptTokens
      b.llmCompletionTokens += llm.completionTokens
      if let cny = usage.llmCostMicros(in: .cny) { b.llmCostCNYMicros += cny }
      if let usd = usage.llmCostMicros(in: .usd) { b.llmCostUSDMicros += usd }
      if llm.accuracy == .unknown { isUnpricedSession = true }
      if llm.accuracy == .subscription { isSubscriptionSession = true }
    }
    if isUnpricedSession { b.unpricedCount += 1 }
    if isSubscriptionSession { b.subscriptionCount += 1 }

    buckets[key] = b
    pruneOldBuckets()
    save()
  }

  func recordLLMOnly(_ llm: LLMUsage, fxRate: Double, at date: Date = Date()) {
    let metrics = UsageMetrics(asr: nil, llm: llm, fxRateUSDToCNY: fxRate)
    let key = Self.dayFormatter.string(from: date)
    var b = buckets[key] ?? DailyBucket(dateKey: key)
    b.llmPromptTokens += llm.promptTokens
    b.llmCompletionTokens += llm.completionTokens
    if let cny = metrics.llmCostMicros(in: .cny) { b.llmCostCNYMicros += cny }
    if let usd = metrics.llmCostMicros(in: .usd) { b.llmCostUSDMicros += usd }
    if llm.accuracy == .unknown { b.unpricedCount += 1 }
    if llm.accuracy == .subscription { b.subscriptionCount += 1 }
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
      sessions += b.sessions
      audioMs += b.audioMs
      asrMicros += (currency == .cny ? b.asrCostCNYMicros : b.asrCostUSDMicros)
      inTok += b.llmPromptTokens
      outTok += b.llmCompletionTokens
      llmMicros += (currency == .cny ? b.llmCostCNYMicros : b.llmCostUSDMicros)
      unpriced += b.unpricedCount
      sub += b.subscriptionCount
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
