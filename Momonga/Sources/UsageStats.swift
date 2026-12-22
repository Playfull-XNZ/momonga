import Foundation

/// Minutes of speech per month and engine, and polish requests per month and service.
/// The estimate multiplies minutes by the service's list price, or by its model's where models
/// cost different amounts, in that service's currency.
/// Nothing here records what was said.
@MainActor
final class UsageStats: ObservableObject {
  struct Month: Codable, Equatable {
    /// Milliseconds of recorded speech by engine choice ID.
    var speechMs: [String: Int] = [:]
    /// Successful polish requests by service choice ID.
    var polishCalls: [String: Int] = [:]

    init(speechMs: [String: Int] = [:], polishCalls: [String: Int] = [:]) {
      self.speechMs = speechMs
      self.polishCalls = polishCalls
    }

    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      speechMs = try c.decodeIfPresent([String: Int].self, forKey: .speechMs) ?? [:]
      polishCalls = try c.decodeIfPresent([String: Int].self, forKey: .polishCalls) ?? [:]
    }
  }

  static let shared = UsageStats(directory: SettingsStore.shared.appSupportDir)

  /// Keyed by month, "2026-12".
  @Published private(set) var months: [String: Month] = [:]
  private let url: URL

  init(directory: URL) {
    url = directory.appendingPathComponent("usage.json")
    if let data = try? Data(contentsOf: url),
       let saved = try? JSONDecoder().decode([String: Lossy<Month>].self, from: data) {
      months = saved.compactMapValues(\.value)
    }
    // The per-request cost ledger of earlier versions is replaced by these totals.
    for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    where name == "usage_ledger.json" || (name.hasPrefix("usage_ledger-unreadable-") && name.hasSuffix(".json")) {
      unlink(directory.appendingPathComponent(name).path)
    }
  }

  static func key(for date: Date) -> String {
    let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: date)
    return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
  }

  func month(of date: Date = Date()) -> Month { months[Self.key(for: date)] ?? Month() }

  func recordSpeech(engine: String, ms: Int, on date: Date = Date()) {
    guard ms > 0 else { return }
    update(date) { $0.speechMs[engine] = ($0.speechMs[engine] ?? 0).addingUsage(ms) }
  }

  func recordPolish(service: String, on date: Date = Date()) {
    update(date) { $0.polishCalls[service] = ($0.polishCalls[service] ?? 0).addingUsage(1) }
  }

  /// The list-price estimate for a month: one total per currency, never converted.
  /// `models` gives the model each engine uses, for services priced by model; without a known
  /// model their minutes aren't estimated.
  static func estimate(_ month: Month, models: [String: String] = [:]) -> [ServiceChoice.Price.Currency: Double] {
    var totals: [ServiceChoice.Price.Currency: Double] = [:]
    for (engine, ms) in month.speechMs {
      guard let price = ServiceChoice.engine(engine)?.price(model: models[engine] ?? "") else { continue }
      totals[price.currency, default: 0] += Double(ms) / 60_000 * price.perMinute
    }
    return totals
  }

  static func minutesText(_ ms: Int) -> String {
    let minutes = Double(max(0, ms)) / 60_000
    let number = String(format: minutes < 10 ? "%.1f" : "%.0f", minutes)
    return L("\(number) 分钟", "\(number) min")
  }

  /// "约 ¥1.20 + $0.05", each currency on its own; "免费" when nothing has a price.
  static func estimateText(_ totals: [ServiceChoice.Price.Currency: Double]) -> String {
    let parts = totals.filter { $0.value > 0 }.sorted { $0.key.rawValue < $1.key.rawValue }
      .map { "\($0.key.rawValue)\(String(format: $0.value < 0.01 ? "%.3f" : "%.2f", $0.value))" }
    return parts.isEmpty ? L("免费", "Free") : L("约 ", "~") + parts.joined(separator: " + ")
  }

  private func update(_ date: Date, _ change: (inout Month) -> Void) {
    let key = Self.key(for: date)
    var month = months[key] ?? Month()
    change(&month)
    months[key] = month
    // Keep about a year, so the file stays small.
    for old in months.keys.sorted().dropLast(13) { months[old] = nil }
    save()
  }

  #if MOMONGA_TESTS
  /// Puts back totals a test saved, so its retries don't show up in later tests.
  func testRestore(_ saved: [String: Month]) {
    months = saved
    save()
  }
  #endif

  private func save() {
    try? JSONEncoder().encode(months).write(to: url, options: .atomic)
  }
}
