import Foundation

// Static 2026 reference pricing catalog + custom per-model overrides.
// All amounts use micro-units (1e-6 of currency) to prevent floating-point drift.
enum PricingCatalog {
  struct ASRPricingRule {
    enum Kind {
      case free
      case subscription
      case perHour(rate: Double, currency: BillingCurrency, minBillSeconds: Double)
      case audioTokens(audioPerMillion: Double, textOutPerMillion: Double, fallbackPerHour: Double, currency: BillingCurrency)
    }
    let kind: Kind
    let referenceLabel: String
  }

  struct LLMPricingRule {
    let inputPerMillion: Double
    let cachedInputPerMillion: Double?
    let outputPerMillion: Double
    let currency: BillingCurrency
    let isFree: Bool

    var referenceLabel: String {
      if isFree { return L("免费", "Free") }
      let s = currency.symbol
      return "\(s)\(PricingCatalog.trimRate(inputPerMillion)) / \(s)\(PricingCatalog.trimRate(outputPerMillion)) \(L("每百万 Token", "per 1M tokens"))"
    }
  }

  static func asrOverrideKey(providerID: String, modelID: String) -> String {
    "asr:\(providerID):\(modelID.trimmingCharacters(in: .whitespacesAndNewlines))"
  }

  static func llmOverrideKey(providerID: String, modelID: String) -> String {
    "llm:\(providerID):\(modelID.trimmingCharacters(in: .whitespacesAndNewlines))"
  }

  // MARK: - Built-in ASR Pricing Rules

  static func builtInASRRule(providerID: String, modelID: String) -> ASRPricingRule? {
    if providerID == "local_mlx" || providerID == "apple_speech" {
      return ASRPricingRule(kind: .free, referenceLabel: L("免费", "Free"))
    }
    if providerID == "doubao" {
      if modelID.contains("concurrent") {
        return ASRPricingRule(kind: .subscription, referenceLabel: L("并发包", "Plan"))
      }
      return ASRPricingRule(kind: .perHour(rate: 1.0, currency: .cny, minBillSeconds: 0), referenceLabel: L("约 ¥1.0 / 小时", "~¥1.0 / hr"))
    }
    if providerID == "dashscope_realtime" {
      switch modelID {
      case "paraformer-realtime-v2":
        return ASRPricingRule(kind: .perHour(rate: 0.864, currency: .cny, minBillSeconds: 0), referenceLabel: L("约 ¥0.86 / 小时", "~¥0.86 / hr"))
      case "fun-asr-realtime":
        return ASRPricingRule(kind: .perHour(rate: 1.188, currency: .cny, minBillSeconds: 0), referenceLabel: L("约 ¥1.19 / 小时", "~¥1.19 / hr"))
      case "qwen3-asr-flash-realtime":
        return ASRPricingRule(kind: .perHour(rate: 1.26, currency: .cny, minBillSeconds: 0), referenceLabel: L("约 ¥1.26 / 小时", "~¥1.26 / hr"))
      default:
        return ASRPricingRule(kind: .perHour(rate: 0.864, currency: .cny, minBillSeconds: 0), referenceLabel: L("约 ¥0.86 / 小时", "~¥0.86 / hr"))
      }
    }
    if providerID == "openai_compat:groq" {
      if modelID.contains("turbo") {
        return ASRPricingRule(kind: .perHour(rate: 0.04, currency: .usd, minBillSeconds: 10), referenceLabel: L("约 $0.04 / 小时", "~$0.04 / hr"))
      }
      return ASRPricingRule(kind: .perHour(rate: 0.111, currency: .usd, minBillSeconds: 10), referenceLabel: L("约 $0.11 / 小时", "~$0.11 / hr"))
    }
    if providerID == "openai_compat:openai" {
      if modelID.contains("mini-transcribe") {
        return ASRPricingRule(
          kind: .audioTokens(audioPerMillion: 3.0, textOutPerMillion: 5.0, fallbackPerHour: 0.18, currency: .usd),
          referenceLabel: L("约 $0.18 / 小时", "~$0.18 / hr")
        )
      }
      if modelID.contains("4o-transcribe") {
        return ASRPricingRule(
          kind: .audioTokens(audioPerMillion: 6.0, textOutPerMillion: 10.0, fallbackPerHour: 0.36, currency: .usd),
          referenceLabel: L("约 $0.36 / 小时", "~$0.36 / hr")
        )
      }
      return ASRPricingRule(kind: .perHour(rate: 0.36, currency: .usd, minBillSeconds: 0), referenceLabel: L("约 $0.36 / 小时", "~$0.36 / hr"))
    }
    if providerID == "openai_compat:siliconflow" {
      if modelID.contains("SenseVoiceSmall") || modelID.contains("TeleSpeechASR") {
        return ASRPricingRule(kind: .free, referenceLabel: L("免费", "Free"))
      }
      return nil
    }
    if providerID == "openai_compat:dashscope" {
      return ASRPricingRule(kind: .perHour(rate: 0.864, currency: .cny, minBillSeconds: 0), referenceLabel: L("约 ¥0.86 / 小时", "~¥0.86 / hr"))
    }
    return nil
  }

  // MARK: - Built-in LLM Pricing Rules

  static func builtInLLMRule(provider: LLMProviderPreset, modelID: String) -> LLMPricingRule? {
    if provider == .asrBuiltIn || provider == .ollama || provider == .appleIntelligence {
      return LLMPricingRule(inputPerMillion: 0, cachedInputPerMillion: nil, outputPerMillion: 0, currency: .cny, isFree: true)
    }
    let m = modelID.lowercased()
    switch provider {
    case .openai:
      if m.contains("gpt-4.1-nano") {
        return LLMPricingRule(inputPerMillion: 0.10, cachedInputPerMillion: 0.025, outputPerMillion: 0.40, currency: .usd, isFree: false)
      }
      if m.contains("gpt-4.1-mini") {
        return LLMPricingRule(inputPerMillion: 0.40, cachedInputPerMillion: 0.10, outputPerMillion: 1.60, currency: .usd, isFree: false)
      }
      if m.contains("gpt-4o-mini") {
        return LLMPricingRule(inputPerMillion: 0.15, cachedInputPerMillion: 0.075, outputPerMillion: 0.60, currency: .usd, isFree: false)
      }
    case .deepseek:
      if m.contains("deepseek-chat") {
        return LLMPricingRule(inputPerMillion: 2.0, cachedInputPerMillion: 0.5, outputPerMillion: 8.0, currency: .cny, isFree: false)
      }
    case .dashscope:
      if m.contains("qwen-turbo") || m.contains("qwen-flash") {
        return LLMPricingRule(inputPerMillion: 0.3, cachedInputPerMillion: 0.12, outputPerMillion: 0.6, currency: .cny, isFree: false)
      }
      if m.contains("qwen-plus") {
        return LLMPricingRule(inputPerMillion: 0.8, cachedInputPerMillion: 0.32, outputPerMillion: 2.0, currency: .cny, isFree: false)
      }
    case .gemini:
      if m.contains("gemini-2.5-flash-lite") {
        return LLMPricingRule(inputPerMillion: 0.10, cachedInputPerMillion: 0.025, outputPerMillion: 0.40, currency: .usd, isFree: false)
      }
      if m.contains("gemini-2.5-flash") {
        return LLMPricingRule(inputPerMillion: 0.30, cachedInputPerMillion: 0.075, outputPerMillion: 2.50, currency: .usd, isFree: false)
      }
    case .volcArk:
      if m.contains("doubao-seed-1-6-flash") || m.contains("doubao-1-5-lite") {
        return LLMPricingRule(inputPerMillion: 0.15, cachedInputPerMillion: 0.03, outputPerMillion: 1.50, currency: .cny, isFree: false)
      }
    case .openrouter, .custom, .asrBuiltIn, .ollama, .appleIntelligence:
      break
    }
    return nil
  }

  // MARK: - Reference Labels for Settings UI

  static func asrReferencePriceLabel(settings: AppSettings) -> String {
    let providerID = settings.activeASRProviderPricingID
    let modelID = settings.activeASRModelKey
    let key = asrOverrideKey(providerID: providerID, modelID: modelID)
    if let ov = settings.priceOverrides[key] {
      return "\(ov.currency.symbol)\(trimRate(ov.primaryRate)) / \(L("小时", "hr"))"
    }
    if settings.usesLocalRecognition {
      return L("免费", "Free")
    }
    return builtInASRRule(providerID: providerID, modelID: modelID)?.referenceLabel ?? L("未设单价", "Unpriced")
  }

  static func llmReferencePriceLabel(settings: AppSettings) -> String {
    if settings.llmProvider == .asrBuiltIn {
      return L("免费", "Free")
    }
    if settings.llmProvider == .appleIntelligence {
      return L("免费", "Free")
    }
    if settings.llmProvider == .openai && settings.openAIAuthMode == .chatGPTOAuth {
      return L("订阅额度", "Included")
    }
    let key = llmOverrideKey(providerID: settings.llmProvider.rawValue, modelID: settings.llmModel)
    if let ov = settings.priceOverrides[key] {
      let out = ov.secondaryRate ?? ov.primaryRate
      return "\(ov.currency.symbol)\(trimRate(ov.primaryRate)) / \(ov.currency.symbol)\(trimRate(out)) \(L("每百万 Token", "per 1M tokens"))"
    }
    if settings.isLocalPolish {
      return L("免费", "Free")
    }
    return builtInLLMRule(provider: settings.llmProvider, modelID: settings.llmModel)?.referenceLabel ?? L("未设单价", "Unpriced")
  }

  // MARK: - Usage Calculation

  private static func micros(_ amount: Double) -> Int64? {
    guard amount >= 0 else { return nil }
    return Int64(exactly: (amount * 1_000_000).rounded())
  }

  static func computeASRUsage(settings: AppSettings, recordedAudioMs: Int, result: ASRResult) -> ASRUsage {
    let provider = settings.activeASRProviderPricingID
    let model = settings.activeASRModelKey
    let duration = max(0, recordedAudioMs)
    let server = result.serverAudioDurationMs ?? 0
    let billed = server > 0 ? server : duration
    let hours = Double(billed) / 3_600_000

    func usage(_ cost: Double?, _ currency: BillingCurrency, _ accuracy: CostAccuracy,
               minimum: Int = 0) -> ASRUsage {
      let value = cost.flatMap(micros)
      return ASRUsage(providerID: provider, modelID: model, recordedAudioMs: duration,
                      billedAudioMs: max(billed, minimum), audioInputTokens: result.audioInputTokens,
                      textInputTokens: result.textInputTokens, textOutputTokens: result.textOutputTokens,
                      costMicros: value, currency: currency, accuracy: cost != nil && value == nil ? .unknown : accuracy)
    }

    if let reported = result.providerReportedCostUSD { return usage(reported, .usd, .exact) }
    if let rate = settings.priceOverrides[asrOverrideKey(providerID: provider, modelID: model)] {
      return usage(hours * rate.primaryRate, rate.currency, rate.primaryRate == 0 ? .exact : .estimated)
    }
    if settings.usesLocalRecognition { return usage(0, settings.displayCurrency, .exact) }
    guard let rule = builtInASRRule(providerID: provider, modelID: model) else {
      return usage(nil, settings.displayCurrency, .unknown)
    }
    switch rule.kind {
    case .free: return usage(0, settings.displayCurrency, .exact)
    case .subscription: return usage(nil, .cny, .subscription)
    case .perHour(let rate, let currency, let minSeconds):
      let minimum = Int((minSeconds * 1000).rounded())
      return usage(Double(max(billed, minimum)) / 3_600_000 * rate, currency, .estimated, minimum: minimum)
    case .audioTokens(let audioRate, let outRate, let fallback, let currency):
      guard let count = result.audioInputTokens, count > 0 else {
        return usage(hours * fallback, currency, .estimated)
      }
      let cost = Double(count) / 1_000_000 * audioRate + Double(max(0, result.textOutputTokens ?? 0)) / 1_000_000 * outRate
      return usage(cost, currency, .estimated)
    }
  }

  static func computeLLMUsage(
    settings: AppSettings, promptTokens: Int, cachedPromptTokens: Int?, completionTokens: Int,
    isEstimatedTokens: Bool, reportedCostUSD: Double?
  ) -> LLMUsage {
    let provider = settings.llmProvider.rawValue
    let model = settings.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
    let input = max(0, promptTokens)
    let output = max(0, completionTokens)
    let cached = cachedPromptTokens.map { min(input, max(0, $0)) }

    func usage(_ cost: Double?, _ currency: BillingCurrency, _ accuracy: CostAccuracy) -> LLMUsage {
      let value = cost.flatMap(micros)
      return LLMUsage(providerID: provider, modelID: model, promptTokens: input,
                      cachedPromptTokens: cached, completionTokens: output, isEstimatedTokens: isEstimatedTokens,
                      costMicros: value, currency: currency, accuracy: value == nil ? .unknown : accuracy)
    }

    if let reportedCostUSD { return usage(reportedCostUSD, .usd, .exact) }
    if let rate = settings.priceOverrides[llmOverrideKey(providerID: provider, modelID: model)] {
      let outRate = rate.secondaryRate ?? rate.primaryRate
      let cost = (Double(input) * rate.primaryRate + Double(output) * outRate) / 1_000_000
      return usage(cost, rate.currency, rate.primaryRate == 0 && outRate == 0 ? .exact : .estimated)
    }
    if settings.isLocalPolish { return usage(0, settings.displayCurrency, .exact) }
    guard let rule = builtInLLMRule(provider: settings.llmProvider, modelID: model) else {
      return usage(nil, settings.displayCurrency, .unknown)
    }
    if rule.isFree { return usage(0, settings.displayCurrency, .exact) }
    let cachedRate = rule.cachedInputPerMillion ?? rule.inputPerMillion
    let cost = Double(input - (cached ?? 0)) * rule.inputPerMillion
      + Double(cached ?? 0) * cachedRate + Double(output) * rule.outputPerMillion
    return usage(cost / 1_000_000, rule.currency, .estimated)
  }

  // MARK: - Formatting

  static func formatCost(micros: Int64, currency: BillingCurrency, prefixApprox: Bool = true) -> String {
    let sym = currency.symbol
    if micros <= 0 { return "\(sym)0" }
    let value = Double(micros) / 1_000_000.0
    if value < 0.001 {
      return "< \(sym)0.001"
    }
    let prefix = prefixApprox ? L("约 ", "~") : ""
    if value < 0.1 {
      return "\(prefix)\(sym)\(String(format: "%.3f", value))"
    }
    return "\(prefix)\(sym)\(String(format: "%.2f", value))"
  }

  static func formatSummaryCost(micros: Int64, currency: BillingCurrency) -> String {
    let sym = currency.symbol
    if micros <= 0 { return "\(sym)0.00" }
    let value = Double(micros) / 1_000_000.0
    if value < 0.01 { return "< \(sym)0.01" }
    return "\(sym)\(String(format: "%.2f", value))"
  }

  static func formatDuration(_ ms: Int) -> String {
    let sec = Double(max(0, ms)) / 1000.0
    if sec < 60 {
      return L(String(format: "%.1f 秒", sec), String(format: "%.1fs", sec))
    }
    let m = Int(sec) / 60
    let s = Int(sec) % 60
    return L("\(m) 分 \(s) 秒", "\(m)m \(s)s")
  }

  static func formatTokens(_ count: Int) -> String {
    if count >= 1_000_000 {
      return L(
        String(format: "%.2fM Token", Double(count) / 1_000_000.0),
        String(format: "%.2fM tokens", Double(count) / 1_000_000.0)
      )
    }
    if count >= 1_000 {
      return L(
        String(format: "%.1fK Token", Double(count) / 1_000.0),
        String(format: "%.1fK tokens", Double(count) / 1_000.0)
      )
    }
    return L("\(count) Token", "\(count) tokens")
  }

  static func trimRate(_ value: Double) -> String {
    guard value.isFinite else { return "0" }
    let eps = 1e-9
    if abs(value - value.rounded()) < eps { return String(format: "%.0f", value) }
    if abs(value * 10 - (value * 10).rounded()) < eps { return String(format: "%.1f", value) }
    if abs(value * 100 - (value * 100).rounded()) < eps { return String(format: "%.2f", value) }
    if abs(value * 1000 - (value * 1000).rounded()) < eps { return String(format: "%.3f", value) }
    var str = String(format: "%.4f", value)
    while str.contains(".") && (str.hasSuffix("0") || str.hasSuffix(".")) {
      str.removeLast()
    }
    return str
  }
}
