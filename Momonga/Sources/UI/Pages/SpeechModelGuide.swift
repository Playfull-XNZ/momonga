import SwiftUI

struct SpeechGuideDraft: Equatable {
  var provider: ASRProviderKind
  var modelID: String
  var localeID: String
  var doubaoAuthMode: DoubaoAuthMode

  init(settings: AppSettings) {
    provider = settings.asrProvider
    modelID = settings.qwenModelID
    localeID = settings.appleSpeechLocale.isEmpty ? "zh_CN" : settings.appleSpeechLocale
    doubaoAuthMode = settings.doubaoAuthMode
  }

  func applying(to settings: AppSettings) -> AppSettings {
    var result = settings
    result.asrProvider = provider
    switch provider {
    case .appleSpeech: result.appleSpeechLocale = localeID
    case .qwenMLX: result.qwenModelID = modelID
    case .doubao: result.doubaoAuthMode = doubaoAuthMode
    case .dashscopeRealtime, .openAICompatible: break
    }
    if result.usesLocalRecognition && !settings.usesLocalRecognition {
      result.allowCloudPolishForLocalASR = false
    }
    // First-time setup grants access to the selected recognizer only.
    if !settings.dictationEnabled && !settings.hasCompletedOnboarding &&
        !result.isLocalPolish && result.llmProvider != .asrBuiltIn {
      result.polishMode = .raw
    }
    result.normalizeProviders()
    return result
  }
}

extension AppSettings {
  var requiredSpeechAccounts: [KeychainAccount] {
    switch asrProvider {
    case .doubao:
      return doubaoAuthMode == .apiKey
        ? [doubaoAccount(.doubaoApiKey)]
        : [doubaoAccount(.doubaoAppKey), doubaoAccount(.doubaoAccessKey)]
    case .dashscopeRealtime: return [dashscopeAccount]
    case .openAICompatible:
      return openAIASRPreset.requiresAPIKey || compatibleASRAccount == .invalid ? [compatibleASRAccount] : []
    case .appleSpeech, .qwenMLX: return []
    }
  }
}

private enum SpeechChoice: CaseIterable {
  case apple, mlx, service

  init(_ provider: ASRProviderKind) {
    switch provider {
    case .appleSpeech: self = .apple
    case .qwenMLX: self = .mlx
    default: self = .service
    }
  }

  var symbol: String {
    switch self {
    case .apple: return "apple.logo"
    case .mlx: return "cpu"
    case .service: return "cloud"
    }
  }

  var title: String {
    switch self {
    case .apple: return "Apple"
    case .mlx: return L("本地模型", "MLX")
    case .service: return L("云服务", "Cloud")
    }
  }

  var requirement: String {
    switch self {
    case .apple: return "macOS 26+"
    case .mlx: return L("Apple 芯片", "Apple silicon")
    case .service: return L("自备账号", "Your account")
    }
  }

  var audience: String {
    switch self {
    case .apple: return L("开箱即用 · 日常快记", "Built-in · quick notes")
    case .mlx: return L("重度隐私 · 中英混说", "Private · bilingual offline")
    case .service: return L("高精度 · 省本机空间", "High accuracy · low disk")
    }
  }

  var benefit: String {
    switch self {
    case .apple: return L("系统自带实时出字，完全离线、免密钥。", "Real-time text on this Mac; offline, no API key.")
    case .mlx: return L("音频留在本机，可选 Qwen3-ASR 或 Whisper。", "Audio stays on this Mac; choose Qwen3-ASR or Whisper.")
    case .service: return L("豆包与百炼支持极速实时出字，不占内存。", "Fast live text with Doubao or DashScope; low memory use.")
    }
  }

  var tradeoff: String {
    switch self {
    case .apple: return L("需 macOS 26+，首次需安装语言包。", "Requires macOS 26+ and a language pack.")
    case .mlx: return L("需下载本地模型，说完后整段出字。", "Requires model download; transcribes after speaking.")
    case .service: return L("音频发给服务商，按用量可能收费。", "Sends audio to your provider; fees may apply.")
    }
  }
}

struct SpeechModelComparison: View {
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      ForEach(SpeechChoice.allCases, id: \.self) { option in
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          Image(systemName: option.symbol).foregroundStyle(.secondary).frame(width: 18)
          VStack(alignment: .leading, spacing: 3) {
            Text("\(option.title) · \(option.audience)").font(.rowTitle)
            Text("\(option.benefit) · \(option.tradeoff) · \(option.requirement)")
              .font(.rowDetail)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(Metrics.rowInset)
    .cardSurface()
  }
}

struct SpeechModelGuide: View {
  let settings: AppSettings
  @Binding var draft: SpeechGuideDraft
  @ObservedObject private var apple = AppleSpeechModelManager.shared
  @ObservedObject private var mlx = QwenLocalModelManager.shared
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var lastService: ASRProviderKind?
  @State private var requestedLocale: String?

  private var choice: SpeechChoice { SpeechChoice(draft.provider) }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        ForEach(SpeechChoice.allCases, id: \.self) { option in
          let inUse = settings.dictationEnabled && SpeechChoice(settings.asrProvider) == option
          GuideChoiceCard(
            symbol: option.symbol, title: option.title,
            status: inUse ? L("当前设置", "Current") : option.requirement, inUse: inUse,
            audience: option.audience, benefit: option.benefit, tradeoff: option.tradeoff,
            selected: choice == option
          ) { select(option) }
          .disabled((option == .apple && !apple.isOSSupported) || (option == .mlx && !ASRProviderKind.supportsMLX))
        }
      }
      .fixedSize(horizontal: false, vertical: true)

      switch choice {
      case .apple: appleOptions
      case .mlx: modelOptions
      case .service: SpeechServiceOptions(settings: draft.applying(to: settings), draft: $draft)
      }

      if let locale = apple.activeInstallLocaleID {
        let language = AppleSpeechLocaleOption.catalog.first { $0.id == locale }?.title ?? locale
        downloadProgress(L("正在安装\(language)语言包", "Installing \(language)"),
                         progress: apple.installProgress, cancel: apple.cancelInstall)
      }
      if let id = mlx.activeInstallModelID {
        let name = QwenModelOption.option(for: id)?.title ?? id
        downloadProgress("\(name) · \(mlx.installPhase)", progress: mlx.installProgress, cancel: mlx.cancelInstall)
      }
    }
    .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: choice)
  }

  private func select(_ option: SpeechChoice) {
    if !draft.provider.isLocal { lastService = draft.provider }
    switch option {
    case .apple: draft.provider = .appleSpeech
    case .mlx: draft.provider = .qwenMLX
    case .service:
      draft.provider = lastService ?? (settings.asrProvider.isLocal ? .doubao : settings.asrProvider)
    }
  }

  @ViewBuilder private var appleOptions: some View {
    if apple.isOSSupported {
      HStack(spacing: 12) {
        Picker(L("识别语言", "Language"), selection: $draft.localeID) {
          if !AppleSpeechLocaleOption.catalog.contains(where: { $0.id == draft.localeID }) {
            Text(draft.localeID).tag(draft.localeID)
          }
          ForEach(AppleSpeechLocaleOption.catalog) { item in Text(item.title).tag(item.id) }
        }
        .fixedSize()
        Spacer(minLength: 0)
        if apple.isInstalled(draft.localeID) {
          installed
        } else if apple.activeInstallLocaleID == nil {
          Button(L("安装语言包", "Install Language Pack")) {
            requestedLocale = draft.localeID
            apple.install(localeID: draft.localeID)
          }
        }
      }
      if let error = apple.lastError, requestedLocale == draft.localeID {
        ResultLine(ok: false, text: error)
      } else {
        detail(L("主要说普通话就选简体中文，夹杂常用英文也能识别。", "Choose Simplified Chinese for Mandarin with occasional English terms."))
      }
    } else {
      detail(L("Apple 本地听写需要 macOS 26 或更高版本。", "Apple Dictation requires macOS 26 or later."))
    }
  }

  @ViewBuilder private var modelOptions: some View {
    if ASRProviderKind.supportsMLX {
      HStack(spacing: 12) {
        Picker(L("模型", "Model"), selection: $draft.modelID) {
          if QwenModelOption.option(for: draft.modelID) == nil {
            Text(L("请选择模型", "Choose a model")).tag(draft.modelID)
          }
          ForEach(QwenModelOption.catalog) { item in
            Text("\(item.title) · \(item.estimatedSize)").tag(item.id)
          }
        }
        .fixedSize()
        Spacer(minLength: 0)
        if mlx.isInstalled(draft.modelID) {
          installed
        } else if mlx.activeInstallModelID == nil {
          Button(L("下载并安装", "Download & Install")) { mlx.install(modelID: draft.modelID) }
            .disabled(QwenModelOption.option(for: draft.modelID) == nil)
        }
      }
      if let error = mlx.lastError, error.modelID == draft.modelID {
        ResultLine(ok: false, text: error.message)
      } else if let model = QwenModelOption.option(for: draft.modelID) {
        let runtime = mlx.isRuntimeInstalled(for: model.family) ? "" :
          L("。首次安装还会下载运行环境。", ". The first install also downloads the runtime.")
        detail(model.spec + runtime)
      }
    } else {
      detail(L("本地 MLX 模型需要 Apple 芯片。", "MLX models require Apple silicon."))
    }
  }

  private var installed: some View {
    StatusPill(text: L("已安装", "Installed"), color: .ok, symbol: "checkmark")
  }

  private func downloadProgress(_ title: String, progress: Double?, cancel: @escaping () -> Void) -> some View {
    HStack(spacing: 16) {
      VStack(alignment: .leading, spacing: 5) {
        detail(title)
        ProgressView(value: progress).progressViewStyle(.linear).controlSize(.small)
      }
      Button(L("取消", "Cancel"), action: cancel)
    }
  }

  private func detail(_ text: String) -> some View {
    Text(text).font(.rowDetail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
  }
}

private struct SpeechServiceOptions: View {
  let settings: AppSettings
  @Binding var draft: SpeechGuideDraft
  @State private var editing: [KeychainAccount]?

  private var accounts: [KeychainAccount] {
    settings.asrProvider == .openAICompatible ? [settings.compatibleASRAccount] : settings.requiredSpeechAccounts
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 10) {
        Picker(L("服务", "Service"), selection: $draft.provider) {
          Text(ASRProviderKind.doubao.title).tag(ASRProviderKind.doubao)
          Text(ASRProviderKind.dashscopeRealtime.title).tag(ASRProviderKind.dashscopeRealtime)
          Text("\(settings.openAIASRPreset.shortName) · \(ASRProviderKind.openAICompatible.title)")
            .tag(ASRProviderKind.openAICompatible)
        }
        .fixedSize()
        if draft.provider == .doubao {
          Picker(L("凭据类型", "Credentials"), selection: $draft.doubaoAuthMode) {
            ForEach(DoubaoAuthMode.allCases) { mode in Text(mode.title).tag(mode) }
          }
          .labelsHidden()
          .fixedSize()
        }
        Spacer(minLength: 0)
        Button(editing == accounts ? L("收起密钥", "Hide Keys") : L("设置密钥", "Set Up Keys")) {
          editing = editing == accounts ? nil : accounts
        }
        .disabled(accounts.contains(.invalid))
      }

      Text(hint).font(.rowDetail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if editing == accounts {
        HStack(spacing: 12) {
          ForEach(Array(accounts.enumerated()), id: \.element) { index, account in
            let label = accounts.count == 1 ? "API Key" : (index == 0 ? "App Key" : "Access Key")
            SecretField(placeholder: label, account: account).accessibilityLabel(label)
          }
        }
        Text(L("修改立即存入系统钥匙串，跳过引导也会保留。", "Changes are saved to Keychain immediately, even if you skip setup."))
          .font(.rowDetail).foregroundStyle(.secondary)
      }
    }
    .onChange(of: accounts) { _, _ in editing = nil }
  }

  private var hint: String {
    if accounts.contains(.invalid) {
      return L("请先在「语音识别」中设置有效的服务地址。", "Set a valid endpoint in Recognition first.")
    }
    switch draft.provider {
    case .doubao:
      return L("适合边说边看。按火山引擎控制台提供的密钥类型选择。", "For live text, choose the key type shown in your Volcengine console.")
    case .dashscopeRealtime:
      return L("适合已有百炼账号、希望实时出字的人。与通义千问共用 API Key。", "For live text with DashScope. Uses the same API key as Qwen.")
    case .openAICompatible:
      return settings.openAIASRPreset == .custom
        ? L("使用已配置的接口，说完后整段识别。服务无需密钥时可留空。", "Transcribes after you finish. Leave the key blank if your server allows it.")
        : L("使用 \(settings.openAIASRModel)，说完后整段识别。更多兼容服务可在「语音识别」中选择。",
            "Uses \(settings.openAIASRModel) after you finish. Choose other compatible services in Recognition.")
    case .appleSpeech, .qwenMLX: return ""
    }
  }
}
