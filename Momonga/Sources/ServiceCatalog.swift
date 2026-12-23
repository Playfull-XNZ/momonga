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

    /// A short list-price label, e.g. "约 ¥0.017/分钟", or "免费".
    var label: String {
      guard perMinute > 0 else { return L("免费", "Free") }
      let amount = String(format: "%.2g", perMinute)
      return L("约 \(currency.rawValue)\(amount)/分钟", "~\(currency.rawValue)\(amount)/min")
    }
  }

  let id: String
  let zh: String
  let en: String
  let group: Group
  let requirements: [Requirement]
  let fields: [Field]
  /// The list price per minute of speech for recognition. Nil for local engines, custom services
  /// and services priced by model.
  let price: Price?
  /// List prices by model, for services whose models cost different amounts.
  let modelPrices: [String: Price]
  let billingURL: URL?
  /// The provider's page that hands out API keys, linked from the key row as 获取密钥. Only cloud
  /// services that take a key have one.
  let keyPageURL: URL?
  /// Listed under 高级 instead of the main menu.
  let isAdvanced: Bool
  let isRecommended: Bool

  var name: String { L(zh, en) }

  init(_ id: String, zh: String, en: String, group: Group, requirements: [Requirement] = [], fields: [Field] = [],
       price: Price? = nil, modelPrices: [String: Price] = [:], billing: String? = nil, keyPage: String? = nil,
       isAdvanced: Bool = false, isRecommended: Bool = false) {
    self.id = id
    self.zh = zh
    self.en = en
    self.group = group
    self.requirements = requirements
    self.fields = fields
    self.price = price
    self.modelPrices = modelPrices
    self.billingURL = billing.flatMap(URL.init(string:))
    self.keyPageURL = keyPage.flatMap(URL.init(string:))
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
    // Key pages were checked against each provider's own documentation on 2026-12-22.
    return [ServiceChoice("apple", zh: "Apple 本机听写", en: "Apple On-Device", group: .local, requirements: [.macOS26])]
      + models + [
      ServiceChoice("doubao", zh: "豆包语音", en: "Doubao Speech", group: .cloud, requirements: [.apiKey], fields: [.apiKey],
                    price: Price(perMinute: 1.0 / 60, currency: cny), billing: "https://console.volcengine.com/finance/",
                    keyPage: "https://console.volcengine.com/speech/new/setting/apikeys?projectName=default"),
      // Mainland list prices per second, checked 2026-12-22: paraformer-realtime-v2 0.00024 CNY,
      // fun-asr-realtime 0.00033 CNY, qwen3-asr-flash 0.00022 CNY.
      ServiceChoice("dashscope", zh: "阿里云百炼", en: "Alibaba DashScope", group: .cloud, requirements: [.apiKey],
                    fields: [.apiKey, .model],
                    modelPrices: ["paraformer-realtime-v2": Price(perMinute: 0.00024 * 60, currency: cny),
                                  "fun-asr-realtime": Price(perMinute: 0.00033 * 60, currency: cny),
                                  "qwen3-asr-flash": Price(perMinute: 0.00022 * 60, currency: cny)],
                    billing: "https://billing-cost.console.aliyun.com/",
                    keyPage: "https://bailian.console.aliyun.com/cn-beijing/model/settings/api-key"),
      ServiceChoice("groq", zh: "Groq", en: "Groq", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    modelPrices: ["whisper-large-v3": Price(perMinute: 0.111 / 60, currency: usd),
                                  "whisper-large-v3-turbo": Price(perMinute: 0.04 / 60, currency: usd)],
                    billing: "https://console.groq.com/settings/billing", keyPage: "https://console.groq.com/keys"),
      ServiceChoice("openai", zh: "OpenAI", en: "OpenAI", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    modelPrices: ["gpt-transcribe": Price(perMinute: 0.0045, currency: usd),
                                  "gpt-4o-transcribe": Price(perMinute: 0.006, currency: usd),
                                  "gpt-4o-mini-transcribe": Price(perMinute: 0.003, currency: usd)],
                    billing: "https://platform.openai.com/usage", keyPage: "https://platform.openai.com/api-keys"),
      ServiceChoice("siliconflow", zh: "硅基流动", en: "SiliconFlow", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    price: Price(perMinute: 0, currency: cny), billing: "https://cloud.siliconflow.cn/",
                    keyPage: "https://cloud.siliconflow.cn/account/ak"),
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
                    billing: "https://platform.openai.com/usage", keyPage: "https://platform.openai.com/api-keys"),
      ServiceChoice("deepseek", zh: "DeepSeek", en: "DeepSeek", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    billing: "https://platform.deepseek.com/usage", keyPage: "https://platform.deepseek.com/api_keys"),
      ServiceChoice("dashscope", zh: "通义千问", en: "Qwen", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    billing: "https://billing-cost.console.aliyun.com/",
                    keyPage: "https://bailian.console.aliyun.com/cn-beijing/model/settings/api-key"),
      ServiceChoice("gemini", zh: "Google Gemini", en: "Google Gemini", group: .cloud, requirements: [.apiKey],
                    fields: [.apiKey, .model], billing: "https://console.cloud.google.com/billing",
                    keyPage: "https://aistudio.google.com/apikey"),
      ServiceChoice("volc-ark", zh: "火山方舟", en: "Volcengine Ark", group: .cloud, requirements: [.apiKey], fields: [.apiKey, .model],
                    billing: "https://console.volcengine.com/finance/",
                    keyPage: "https://ark.volcengine.com/region:cn-beijing/apiKey"),
      ServiceChoice("openrouter", zh: "OpenRouter", en: "OpenRouter", group: .cloud, requirements: [.apiKey],
                    fields: [.apiKey, .model], billing: "https://openrouter.ai/activity",
                    keyPage: "https://openrouter.ai/settings/keys"),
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

  /// The list price per minute with `model`. A service priced by model has none for a model it
  /// doesn't list, so its use is shown in minutes only.
  func price(model: String) -> Price? {
    modelPrices.isEmpty ? price : modelPrices[model.trimmingCharacters(in: .whitespacesAndNewlines)]
  }

  /// A short list-price label for recognition, e.g. "约 ¥0.017/分钟". Empty when the price is unknown.
  var priceLabel: String {
    guard let price else { return group == .local ? L("免费", "Free") : "" }
    return price.label
  }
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
      case .dashscope: id = "dashscope"
      case .custom: id = "custom"
      }
    }
    return ServiceChoice.engine(id) ?? ServiceChoice(id, zh: activeASRDisplayName, en: activeASRDisplayName, group: .local)
  }

  /// The list price per minute of the chosen engine with its model. Nil when it isn't known.
  var speechPrice: ServiceChoice.Price? { engineChoice.price(model: speechModel) }

  /// Where the chosen engine hands out the key its key row asks for. Doubao's App Key and Access
  /// Key (高级 › 认证方式) come from another page, so their rows have no link.
  var engineKeyPage: URL? {
    asrProvider == .doubao && doubaoAuthMode != .apiKey ? nil : engineChoice.keyPageURL
  }

  /// Where the chosen polish service hands out its key.
  var polishKeyPage: URL? { polishServiceChoice.keyPageURL }

  /// Chooses a recognition engine from the catalog. Other settings are left as they are.
  mutating func chooseEngine(_ id: String) {
    switch id {
    case "apple": asrProvider = .appleSpeech
    case "doubao": asrProvider = .doubao
    case "dashscope": chooseDashScopeModel(dashscopeASRModel)
    case "groq", "openai", "siliconflow", "custom":
      let presets: [String: OpenAIASRPreset] = ["groq": .groq, "openai": .openai, "siliconflow": .siliconflow,
                                                "custom": .custom]
      selectCompatibleASRPreset(presets[id]!)
      asrProvider = .openAICompatible
    default:
      guard QwenModelOption.option(for: id) != nil else { return }
      asrProvider = .qwenMLX
      qwenModelID = id
    }
  }

  /// Chooses a 阿里云百炼 model and the connection it needs: the realtime models stream over 百炼's
  /// WebSocket, Qwen3-ASR is sent through the compatible path when you stop. Both use the same key
  /// and address.
  mutating func chooseDashScopeModel(_ model: String) {
    dashscopeASRModel = model
    if DashScopeModel.streams(model) {
      asrProvider = .dashscopeRealtime
    } else {
      selectCompatibleASRPreset(.dashscope)
      openAIASRModel = model
      asrProvider = .openAICompatible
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
