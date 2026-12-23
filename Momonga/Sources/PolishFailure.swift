import Foundation

/// Why 智能整理 did not happen, named where it failed. It picks the short line shown after the
/// original text went in; the history keeps the service's full message.
enum PolishFailure: Equatable {
  case noKey, invalidKey, noBalance, rateLimited, noModel, forbidden, serverError
  case offline, cannotConnect, timeout, incomplete
  case noEndpoint, noModelName, signIn
  case appleOff, applePreparing, appleUnsupported, appleNeedsMacOS26, appleRefused, appleTooLong, appleLanguage
  case doubaoLightOnly, doubaoNeedsSpeech, doubaoLiveOnly
  /// Anything else, with the HTTP status when there is one.
  case other(Int?)

  /// The line after the original text went in. `service` is the chosen service's display name.
  func line(service: String) -> String {
    let s = service
    // In Chinese a space stands only between the name's Latin letters and the Chinese words.
    let before = (s.first?.isASCII == true ? " " : "") + s, after = s + (s.last?.isASCII == true ? " " : "")
    let cause: (String, String)
    switch self {
    case .noKey: cause = ("未设置\(before) API Key", "\(s) API key is not set.")
    case .invalidKey: cause = ("\(s) API Key 无效", "\(s) API key is invalid.")
    case .noBalance: cause = ("\(after)账户余额或额度不足", "Insufficient \(s) balance or quota.")
    case .rateLimited: cause = ("\(after)请求过于频繁", "Too many requests to \(s).")
    case .noModel: cause = ("所选模型不可用", "The selected model is unavailable.")
    case .forbidden: cause = ("无权使用所选模型或接口", "No access to the selected model or endpoint.")
    case .serverError: cause = ("\(after)服务异常", "\(s) service error.")
    case .offline: cause = ("网络未连接", "No network connection.")
    case .cannotConnect: cause = ("无法连接\(before)", "Can't connect to \(s).")
    case .timeout: cause = ("\(after)响应超时", "\(s) timed out.")
    case .incomplete: cause = ("\(after)返回内容不完整", "\(s) response was incomplete.")
    case .noEndpoint: cause = ("未设置接口地址", "Endpoint URL is not set.")
    case .noModelName: cause = ("未设置模型名称", "Model name is not set.")
    case .signIn: cause = ("ChatGPT 登录已失效", "ChatGPT sign-in has expired.")
    case .appleOff: cause = ("Apple 智能未开启", "Apple Intelligence is turned off.")
    case .applePreparing: cause = ("Apple 智能正在准备", "Apple Intelligence is still preparing.")
    case .appleUnsupported: cause = ("此 Mac 不支持 Apple 智能", "This Mac doesn't support Apple Intelligence.")
    case .appleNeedsMacOS26: cause = ("Apple 智能需要 macOS 26 或更高版本", "Apple Intelligence requires macOS 26 or later.")
    case .appleRefused: cause = ("Apple 智能未处理此内容", "Apple Intelligence declined this text.")
    case .appleTooLong: cause = ("文本超出 Apple 智能处理上限", "Text exceeds Apple Intelligence's limit.")
    case .appleLanguage: cause = ("Apple 智能不支持此语言", "Apple Intelligence doesn't support this language.")
    case .doubaoLightOnly: cause = ("豆包内置整理仅支持轻度模式", "Doubao Built-in supports Light Polish only.")
    case .doubaoNeedsSpeech: cause = ("豆包内置整理需配合豆包语音识别", "Doubao Built-in requires Doubao Speech.")
    case .doubaoLiveOnly: cause = ("豆包内置整理仅在听写时可用", "Doubao Built-in works only while dictating.")
    case .other(let status?): cause = ("整理失败（错误 \(status)）", "Polish failed (error \(status)).")
    case .other(nil): cause = ("整理失败", "Polish failed.")
    }
    return L(cause.0 + "，已填入原文", cause.1 + " Original text inserted.")
  }

  /// The service a polish line names: ChatGPT when signed in with it, else the chosen preset.
  static func serviceName(_ settings: AppSettings) -> String {
    settings.llmProvider == .openai && settings.openAIAuthMode == .chatGPTOAuth ? "ChatGPT" : settings.llmProvider.displayName
  }

  /// A reply that was not 2xx. The codes come from each service's error reference: OpenAI,
  /// DeepSeek, 阿里云百炼, 火山方舟, Gemini and OpenRouter (see Tests/ProviderTests.swift).
  static func http(_ status: Int, body: Data) -> PolishFailure {
    let codes = errorCodes(body)
    func has(_ names: Set<String>) -> Bool { !codes.isDisjoint(with: names) }
    func hasPrefix(_ prefixes: [String]) -> Bool { codes.contains { code in prefixes.contains { code.hasPrefix($0) } } }
    if status == 402 || has(balanceCodes) || hasPrefix(["quotaexceeded"]) { return .noBalance }
    if has(["invalidaccountstatus"]) { return .forbidden }
    if status == 401 || has(["invalid_api_key", "invalidapikey", "authenticationerror", "authentication"]) { return .invalidKey }
    if has(modelCodes) { return .noModel }
    if status == 404 { return codes.isEmpty && !isJSON(body) || has(["pathnotfound", "invalidaction"]) ? .other(404) : .noModel }
    if has(["serveroverloaded", "provider_overloaded"]) || (500...599).contains(status) { return .serverError }
    if status == 429 { return .rateLimited }
    if status == 403 { return .forbidden }
    return .other(status)
  }

  /// Codes that mean money or a quota ran out, whatever the status they come with.
  static let balanceCodes: Set<String> = [
    // OpenAI (429)
    "insufficient_quota", "credit_balance_exhausted", "organization_spend_limit_exceeded",
    "project_spend_limit_exceeded", "api_key_spend_limit_exceeded", "organization_usage_limit_exceeded",
    // 阿里云百炼 (400 Arrearage, 403 FreeTierOnly, 429 AllocationQuota)
    "arrearage", "allocationquota.freetieronly", "throttling.allocationquota",
    // 火山方舟 (403, 429; QuotaExceeded.* by prefix)
    "accountoverdueerror", "operationdenied.serviceoverdue", "accountquotaexceeded", "setlimitexceeded",
    // Gemini and OpenRouter
    "payment_required", "quota_exceeded",
  ]

  /// Codes that mean the model name is unknown, not offered to the account, or not activated.
  static let modelCodes: Set<String> = [
    "model_not_found", "modelnotfound", "invalidendpointormodel.notfound", "modelnotopen",
    "unsupportedmodel", "invalidendpointormodel.modelidaccessdisabled",
  ]

  /// The machine-readable codes in an error body, lowercased: `error.code`, `error.type`,
  /// `error.status`, `error.metadata.error_type` and a top-level `code`, in any of the shapes the
  /// services use (Gemini wraps the object in a list).
  static func errorCodes(_ body: Data) -> Set<String> {
    guard var object = try? JSONSerialization.jsonObject(with: body) else { return [] }
    if let list = object as? [Any], let first = list.first { object = first }
    guard let top = object as? [String: Any] else { return [] }
    var values: [Any?] = [top["code"]]
    if let error = top["error"] as? [String: Any] {
      values += [error["code"], error["type"], error["status"], (error["metadata"] as? [String: Any])?["error_type"]]
    }
    return Set(values.compactMap { $0 as? String }.map { $0.lowercased() }.filter { !$0.isEmpty })
  }

  private static func isJSON(_ body: Data) -> Bool { (try? JSONSerialization.jsonObject(with: body)) != nil }

  /// A request that got no reply.
  static func transport(_ error: Error) -> PolishFailure {
    guard let url = error as? URLError else { return .other(nil) }
    switch url.code {
    case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return .offline
    case .timedOut: return .timeout
    case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed,
         .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
         .serverCertificateHasUnknownRoot, .clientCertificateRejected, .clientCertificateRequired,
         .appTransportSecurityRequiresSecureConnection:
      return .cannotConnect
    default: return .other(nil)
    }
  }
}

#if MOMONGA_TESTS
import AppKit

extension PolishFailure {
  static let every: [PolishFailure] = [
    .noKey, .invalidKey, .noBalance, .rateLimited, .noModel, .forbidden, .serverError,
    .offline, .cannotConnect, .timeout, .incomplete, .noEndpoint, .noModelName, .signIn,
    .appleOff, .applePreparing, .appleUnsupported, .appleNeedsMacOS26, .appleRefused, .appleTooLong, .appleLanguage,
    .doubaoLightOnly, .doubaoNeedsSpeech, .doubaoLiveOnly, .other(400), .other(nil),
  ]

  /// Every line with every service name, in the language now set.
  static var everyLine: [String] {
    let services = LLMProviderPreset.allCases.map(\.displayName) + ["ChatGPT"]
    return every.flatMap { failure in services.map { failure.line(service: $0) } }
  }

  /// How wide a line is in the notice pill's font.
  static func width(_ line: String) -> CGFloat {
    (line as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width
  }

  static var longest: String { everyLine.max { width($0) < width($1) }! }
}
#endif
