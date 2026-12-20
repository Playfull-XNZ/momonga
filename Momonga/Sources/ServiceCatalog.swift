import Foundation

/// One recognition engine or polish service as the settings list it. A single list drives the
/// grouped menus (本机 / 云端 / 自定义服务…), what each choice needs, and the usage estimate.
struct ServiceChoice: Identifiable, Equatable {
  enum Group { case local, cloud, custom }

  enum Requirement: Equatable {
    case apiKey
    case signIn
    case modelDownload
    case macOS26
    case appleSilicon
    case appleIntelligence
    /// Doubao's built-in cleanup works only with Doubao recognition and light polish.
    case doubaoRecognition
  }

  enum Field: Equatable { case apiKey, baseURL, model }

  struct Price: Equatable {
    enum Currency: String { case cny = "¥", usd = "$" }
    let perMinute: Double
    let currency: Currency
  }

  let id: String
  let zh: String
  let en: String
  let group: Group
  let requirements: [Requirement]
  let fields: [Field]
  /// The list price per minute of speech for recognition. Nil for local engines and custom services.
  let price: Price?
  let billingURL: URL?
  /// Listed under 高级 instead of the main menu.
  let isAdvanced: Bool
  let isRecommended: Bool

  var name: String { L(zh, en) }

  init(_ id: String, zh: String, en: String, group: Group, requirements: [Requirement] = [], fields: [Field] = [],
       price: Price? = nil, billing: String? = nil, isAdvanced: Bool = false, isRecommended: Bool = false) {
    self.id = id
    self.zh = zh
    self.en = en
    self.group = group
    self.requirements = requirements
    self.fields = fields
    self.price = price
    self.billingURL = billing.flatMap(URL.init(string:))
    self.isAdvanced = isAdvanced
    self.isRecommended = isRecommended
  }

  /// The local model a fresh install recommends.
  static let recommendedModelID = "mlx-community/Qwen3-ASR-1.7B-4bit"

  static var engines: [ServiceChoice] {
    let models = QwenModelOption.catalog.map { option in
      ServiceChoice(option.id, zh: option.id == recommendedModelID ? "Qwen 本机模型" : option.title,
                    en: option.id == recommendedModelID ? "Qwen On-Device" : option.title,
                    group: .local, requirements: [.appleSilicon, .modelDownload],
                    isAdvanced: option.id != recommendedModelID, isRecommended: option.id == recommendedModelID)
    }
    let cny = Price.Currency.cny, usd = Price.Currency.usd
    return [ServiceChoice("apple", zh: "Apple 本机听写", en: "Apple On-Device", group: .local, requirements: [.macOS26])]
      + models + [
      ServiceChoice("doubao", zh: "豆包语音", en: "Doubao Speech", group: .cloud, requirements: [.apiKey], fields: [.apiKey],
                    price: Price(perMinute: 1.0 / 60, currency: cny), billing: "https://console.volcengine.com/finance/"),
      ServiceChoice("dashscope", zh: "阿里云百炼", en: "Alibaba DashScope", group: .cloud, requirements: [.apiKey], fields: [.apiKey],
                    price: Price(perMinute: 0.864 / 60, currency: cny), billing: "https://billing-cost.console.aliyun.com/"),
      ServiceChoice("groq", zh: "Groq", en: "Groq", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    price: Price(perMinute: 0.04 / 60, currency: usd), billing: "https://console.groq.com/settings/billing"),
      ServiceChoice("openai", zh: "OpenAI", en: "OpenAI", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    price: Price(perMinute: 0.003, currency: usd), billing: "https://platform.openai.com/usage"),
      ServiceChoice("siliconflow", zh: "硅基流动", en: "SiliconFlow", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    price: Price(perMinute: 0, currency: cny), billing: "https://cloud.siliconflow.cn/"),
      ServiceChoice("dashscope-qwen", zh: "百炼 Qwen3-ASR", en: "DashScope Qwen3-ASR", group: .cloud, requirements: [.apiKey],
                    fields: [.apiKey, .model], price: Price(perMinute: 0.864 / 60, currency: cny),
                    billing: "https://billing-cost.console.aliyun.com/"),
      ServiceChoice("custom", zh: "自定义服务…", en: "Custom Service…", group: .custom, fields: [.baseURL, .model, .apiKey]),
    ]
  }

  static var polishServices: [ServiceChoice] {
    [
      ServiceChoice("apple-intelligence", zh: "Apple 智能", en: "Apple Intelligence", group: .local,
                    requirements: [.macOS26, .appleIntelligence]),
      ServiceChoice("ollama", zh: "Ollama", en: "Ollama", group: .local, fields: [.baseURL, .model]),
      ServiceChoice("doubao-builtin", zh: "豆包内置", en: "Doubao Built-in", group: .cloud, requirements: [.doubaoRecognition]),
      ServiceChoice("chatgpt", zh: "使用 ChatGPT 继续", en: "Continue with ChatGPT", group: .cloud, requirements: [.signIn],
                    fields: [.model]),
      ServiceChoice("openai", zh: "OpenAI", en: "OpenAI", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    billing: "https://platform.openai.com/usage"),
      ServiceChoice("deepseek", zh: "DeepSeek", en: "DeepSeek", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    billing: "https://platform.deepseek.com/usage"),
      ServiceChoice("dashscope", zh: "通义千问", en: "Qwen", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    billing: "https://billing-cost.console.aliyun.com/"),
      ServiceChoice("gemini", zh: "Google Gemini", en: "Google Gemini", group: .cloud, requirements: [.apiKey],
                    fields: [.apiKey, .model], billing: "https://console.cloud.google.com/billing"),
      ServiceChoice("volc-ark", zh: "火山方舟", en: "Volcengine Ark", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    billing: "https://console.volcengine.com/finance/"),
      ServiceChoice("openrouter", zh: "OpenRouter", en: "OpenRouter", group: .cloud, requirements: [.apiKey],
                    fields: [.apiKey, .model], billing: "https://openrouter.ai/activity"),
      ServiceChoice("custom", zh: "自定义服务…", en: "Custom Service…", group: .custom, fields: [.baseURL, .model, .apiKey]),
    ]
  }

  static func engine(_ id: String) -> ServiceChoice? { engines.first { $0.id == id } }
  static func polishService(_ id: String) -> ServiceChoice? { polishServices.first { $0.id == id } }

  /// Whether this Mac can run the choice at all. Keys, sign-in and downloads are handled by readiness.
  var isAvailableOnThisMac: Bool {
    requirements.allSatisfy { requirement in
      switch requirement {
      case .appleSilicon: return ASRProviderKind.supportsMLX
      case .macOS26: if #available(macOS 26.0, *) { return true } else { return false }
      default: return true
      }
    }
  }

  /// A short list-price label for recognition, e.g. "约 ¥0.017/分钟". Empty when the price is unknown.
  var priceLabel: String {
    guard let price else { return group == .local ? L("免费", "Free") : "" }
    guard price.perMinute > 0 else { return L("免费", "Free") }
    let amount = String(format: "%.2g", price.perMinute)
    return L("约 \(price.currency.rawValue)\(amount)/分钟", "~\(price.currency.rawValue)\(amount)/min")
  }

  /// The model download this choice needs, in bytes, from the pinned manifest.
  var downloadBytes: Int64? { requirements.contains(.modelDownload) ? LocalASRModel.catalog[id]?.size : nil }
}

extension AppSettings {
  /// The catalog entry for the chosen recognition engine.
  var engineChoice: ServiceChoice {
    let id: String
    switch asrProvider {
    case .appleSpeech: id = "apple"
    case .qwenMLX: id = qwenModelID
    case .doubao: id = "doubao"
    case .dashscopeRealtime: id = "dashscope"
    case .openAICompatible:
      switch openAIASRPreset {
      case .groq: id = "groq"
      case .openai: id = "openai"
      case .siliconflow: id = "siliconflow"
      case .dashscope: id = "dashscope-qwen"
      case .custom: id = "custom"
      }
    }
    return ServiceChoice.engine(id) ?? ServiceChoice(id, zh: activeASRDisplayName, en: activeASRDisplayName, group: .local)
  }

  /// Chooses a recognition engine from the catalog. Other settings are left as they are.
  mutating func chooseEngine(_ id: String) {
    switch id {
    case "apple": asrProvider = .appleSpeech
    case "doubao": asrProvider = .doubao
    case "dashscope": asrProvider = .dashscopeRealtime
    case "groq", "openai", "siliconflow", "dashscope-qwen", "custom":
      let presets: [String: OpenAIASRPreset] = ["groq": .groq, "openai": .openai, "siliconflow": .siliconflow,
                                                "dashscope-qwen": .dashscope, "custom": .custom]
      selectCompatibleASRPreset(presets[id]!)
      asrProvider = .openAICompatible
    default:
      guard QwenModelOption.option(for: id) != nil else { return }
      asrProvider = .qwenMLX
      qwenModelID = id
    }
  }

  /// The catalog entry for the chosen polish service.
  var polishServiceChoice: ServiceChoice {
    let id: String
    switch llmProvider {
    case .asrBuiltIn: id = "doubao-builtin"
    case .appleIntelligence: id = "apple-intelligence"
    case .openai: id = openAIAuthMode == .chatGPTOAuth ? "chatgpt" : "openai"
    case .volcArk: id = "volc-ark"
    default: id = llmProvider.rawValue
    }
    return ServiceChoice.polishService(id)!
  }

  /// Chooses a polish service from the catalog. The model and address it last used come back.
  mutating func choosePolishService(_ id: String) {
    let presets: [String: LLMProviderPreset] = ["doubao-builtin": .asrBuiltIn, "apple-intelligence": .appleIntelligence,
                                                "chatgpt": .openai, "volc-ark": .volcArk]
    guard let preset = presets[id] ?? LLMProviderPreset(rawValue: id) else { return }
    selectPolishService(preset)
    if preset == .openai { openAIAuthMode = id == "chatgpt" ? .chatGPTOAuth : .apiKey }
  }
}
