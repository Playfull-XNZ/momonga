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
    // First-time setup (or re-enabling dictation from off) keeps post-processing local/off until explicitly configured.
    if (!settings.dictationEnabled || !settings.hasCompletedOnboarding) && !result.isLocalPolish && result.llmProvider != .asrBuiltIn {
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
    case .apple: return L("Apple 本地听写", "Apple Dictation")
    case .mlx: return L("本地 MLX", "Local MLX")
    case .service: return L("云端服务", "Cloud")
    }
  }

  var requirement: String {
    switch self {
    case .apple: return "macOS 26+"
    case .mlx: return L("Apple 芯片", "Apple silicon")
    case .service: return L("需服务商账号", "Provider account")
    }
  }

  var audience: String {
    switch self {
    case .apple: return L("系统内置，实时离线", "Built-in live dictation")
    case .mlx: return L("完全离线，支持中英混合", "Offline bilingual models")
    case .service: return L("高精度识别，无需下载模型", "High accuracy, no downloads")
    }
  }

  var benefit: String {
    switch self {
    case .apple: return L("由 macOS 实时离线转写，无需配置密钥。", "Live on-device macOS transcription; no API key.")
    case .mlx: return L("音频仅在本机处理，可选 Qwen3-ASR 或 Whisper。", "Audio stays on this Mac via Qwen3-ASR or Whisper.")
    case .service: return L("豆包语音与阿里云百炼支持低延迟实时转写，内存占用低。", "Fast live transcription via Doubao or DashScope.")
    }
  }

  var tradeoff: String {
    switch self {
    case .apple: return L("需 macOS 26 或更高版本，首次使用须下载语言包。", "Requires macOS 26+ and a one-time language pack.")
    case .mlx: return L("需要下载模型文件，录音结束后一次性转写。", "Requires a download; transcribes after recording.")
    case .service: return L("音频将发送至所选服务商，可能按用量计费。", "Audio is sent to your provider; usage fees may apply.")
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
            HStack(spacing: 6) {
              Text(option.title).font(.rowTitle)
              Text("· \(option.audience)\(L("（\(option.requirement)）", " (\(option.requirement))"))")
                .font(.rowDetail)
                .foregroundStyle(.secondary)
            }
            Text("\(option.benefit)\(L("", " "))\(option.tradeoff)")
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
  var onCredentialChange: () -> Void = {}
  @ObservedObject private var apple = AppleSpeechModelManager.shared
  @ObservedObject private var mlx = QwenLocalModelManager.shared
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var lastService: ASRProviderKind?
  @State private var requestedLocale: String?

  private var choice: SpeechChoice { SpeechChoice(draft.provider) }
  private var isDownloading: Bool { apple.activeInstallLocaleID != nil || mlx.activeInstallModelID != nil }

  var body: some View {
    let proposal = draft.applying(to: settings)
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 10) {
        ForEach(SpeechChoice.allCases, id: \.self) { option in
          let inUse = settings.dictationEnabled && SpeechChoice(settings.asrProvider) == option
          GuideChoiceCard(
            symbol: option.symbol, title: option.title,
            status: inUse ? L("当前设置", "Current") : option.requirement, inUse: inUse,
            audience: option.audience, benefit: option.benefit, tradeoff: option.tradeoff,
            selected: choice == option, compact: true
          ) { select(option) }
          .disabled(isDownloading || (option == .apple && !apple.isOSSupported) || (option == .mlx && !ASRProviderKind.supportsMLX))
        }
      }
      .fixedSize(horizontal: false, vertical: true)

      switch choice {
      case .apple: appleOptions
      case .mlx: modelOptions
      case .service:
        SpeechServiceOptions(settings: proposal, draft: $draft, onCredentialChange: onCredentialChange)
      }

      if let locale = apple.activeInstallLocaleID {
        let language = AppleSpeechLocaleOption.catalog.first { $0.id == locale }?.title ?? locale
        downloadProgress(L("正在安装\(language)语言包…", "Installing \(language) language pack…"),
                         progress: apple.installProgress, cancel: apple.cancelInstall)
      }
      if let id = mlx.activeInstallModelID {
        let name = QwenModelOption.option(for: id)?.title ?? id
        let phase = mlx.installPhase.isEmpty ? L("正在安装…", "Installing…") : mlx.installPhase
        downloadProgress("\(name) · \(phase)", progress: mlx.installProgress, cancel: mlx.cancelInstall)
      }

      privacySummary(for: proposal)
    }
    .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: choice)
  }

  private func privacySummary(for proposal: AppSettings) -> some View {
    let polishValue: String = {
      if proposal.polishMode == .raw || !proposal.canSendPolish {
        return L("关闭", "Off")
      }
      if proposal.llmProvider == .asrBuiltIn {
        let isOfficial = proposal.doubaoService?.origin == ServiceEndpoint(AppSettings.defaultDoubaoEndpoint, webSocket: true)?.origin
        return isOfficial ? L("随豆包云端整理", "Doubao Cloud") : proposal.transcriptDestination
      }
      return proposal.transcriptDestination
    }()
    let historyValue = proposal.persistHistoryToDisk ? L("保存在本机", "Saved on this Mac") : L("仅本次运行保留", "This session only")
    return HStack(spacing: 14) {
      summaryItem(L("音频处理", "Audio"), proposal.audioDestination)
      Divider().frame(height: 14)
      summaryItem(L("文本整理", "Polish"), polishValue)
      Divider().frame(height: 14)
      summaryItem(L("听写记录", "History"), historyValue)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 9)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.fillSubtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.hairline))
  }

  private func summaryItem(_ label: String, _ value: String) -> some View {
    HStack(spacing: 5) {
      Text(label)
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .fixedSize()
      Text(value)
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(.primary)
        .lineLimit(1)
        .truncationMode(.middle)
    }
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
        .disabled(apple.activeInstallLocaleID != nil)
        Spacer(minLength: 0)
        if apple.isInstalled(draft.localeID) {
          installed
        } else {
          Button(L("安装语言包", "Install Language Pack")) {
            requestedLocale = draft.localeID
            apple.install(localeID: draft.localeID)
          }
          .buttonStyle(.borderedProminent)
          .disabled(apple.activeInstallLocaleID != nil)
        }
      }
      if let error = apple.lastError, requestedLocale == draft.localeID {
        ResultLine(ok: false, text: error)
      } else if !apple.isInstalled(draft.localeID) && apple.activeInstallLocaleID == nil {
        detail(L("请先安装所选语言包后继续。普通话语音建议选择“简体中文”，同时支持识别常用英文词汇。",
                 "Install the selected language pack to continue. Choose Chinese (Simplified) for Mandarin; common English terms are also recognized."))
      } else {
        detail(L("普通话语音建议选择“简体中文”，同时支持识别常用英文词汇。",
                 "Choose Chinese (Simplified) for Mandarin; common English terms are also recognized."))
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
        .disabled(mlx.activeInstallModelID != nil)
        Spacer(minLength: 0)
        if mlx.isInstalled(draft.modelID) {
          installed
        } else {
          Button(L("下载并安装", "Download & Install")) { mlx.install(modelID: draft.modelID) }
            .buttonStyle(.borderedProminent)
            .disabled(QwenModelOption.option(for: draft.modelID) == nil || mlx.activeInstallModelID != nil)
        }
      }
      if let error = mlx.lastError, error.modelID == draft.modelID {
        ResultLine(ok: false, text: error.message)
      } else if let model = QwenModelOption.option(for: draft.modelID) {
        let base = (model.spec.hasSuffix("。") || model.spec.hasSuffix(".")) ? String(model.spec.dropLast()) : model.spec
        let runtime = mlx.isRuntimeInstalled(for: model.family) ? "" :
          L("；首次安装将同时下载本地运行环境", "; first-time installation also downloads the local runtime")
        let suffix = (!mlx.isInstalled(draft.modelID) && mlx.activeInstallModelID == nil)
          ? L("。请先下载并安装所选模型后继续。", ". Download and install the selected model to continue.")
          : L("。", ".")
        detail(base + runtime + suffix)
      } else {
        detail(L("请从上方列表选择一个本地模型并完成安装后继续。", "Choose a local model above and install it to continue."))
      }
    } else {
      detail(L("本地 MLX 模型需要 Apple 芯片。", "Local MLX models require Apple silicon."))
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
  var onCredentialChange: () -> Void
  @State private var editing: [KeychainAccount]?
  @State private var keysConfigured = false

  private var accounts: [KeychainAccount] {
    settings.asrProvider == .openAICompatible ? [settings.compatibleASRAccount] : settings.requiredSpeechAccounts
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Picker(L("服务", "Service"), selection: $draft.provider) {
          Text(ASRProviderKind.doubao.title).tag(ASRProviderKind.doubao)
          Text(ASRProviderKind.dashscopeRealtime.title).tag(ASRProviderKind.dashscopeRealtime)
          Text("\(settings.openAIASRPreset.shortName) · \(ASRProviderKind.openAICompatible.title)")
            .tag(ASRProviderKind.openAICompatible)
        }
        .frame(maxWidth: 235, alignment: .leading)
        if draft.provider == .doubao {
          Picker(L("认证方式", "Credentials"), selection: $draft.doubaoAuthMode) {
            ForEach(DoubaoAuthMode.allCases) { mode in Text(mode.title).tag(mode) }
          }
          .labelsHidden()
          .frame(width: 126)
        }
        Spacer(minLength: 4)
        if keysConfigured && editing != accounts {
          StatusPill(text: L("已配置", "Configured"), color: .ok, symbol: "checkmark")
            .fixedSize()
        }
        Button(
          editing == accounts
            ? L("收起密钥", accounts.count == 1 ? "Hide Key" : "Hide Keys")
            : (keysConfigured
               ? L("修改密钥", accounts.count == 1 ? "Edit Key" : "Edit Keys")
               : L("配置密钥", accounts.count == 1 ? "Set Up Key" : "Set Up Keys"))
        ) {
          editing = editing == accounts ? nil : accounts
          refreshConfigured()
        }
        .fixedSize()
        .disabled(accounts.contains(.invalid))
      }

      Text(hint).font(.rowDetail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if editing == accounts {
        HStack(spacing: 12) {
          ForEach(Array(accounts.enumerated()), id: \.element) { index, account in
            let label = accounts.count == 1 ? "API Key" : (index == 0 ? "App Key" : "Access Key")
            SecretField(placeholder: label, account: account, onChange: { refreshConfigured() })
              .accessibilityLabel(label)
          }
        }
        Text(L("密钥将立即保存至 macOS 钥匙串，退出向导后仍会保留。",
               "Keys are saved to macOS Keychain immediately and kept if you exit setup."))
          .font(.rowDetail).foregroundStyle(.secondary)
      }
    }
    .onAppear { refreshConfigured() }
    .onChange(of: accounts) { _, _ in
      editing = nil
      refreshConfigured()
    }
  }

  private func refreshConfigured() {
    keysConfigured = !accounts.isEmpty && !accounts.contains(.invalid) && accounts.allSatisfy { !KeychainStore.get($0).isEmpty }
    onCredentialChange()
  }

  private var hint: String {
    if accounts.contains(.invalid) {
      return L("请先在“语音识别”中配置有效的服务地址。", "Configure a valid endpoint in Speech Recognition first.")
    }
    switch draft.provider {
    case .doubao:
      return L("支持实时流式转写。请按火山引擎控制台中的认证方式选择密钥类型。",
               "Supports live streaming transcription. Select the credential type shown in your Volcengine console.")
    case .dashscopeRealtime:
      return L("支持实时流式转写，与通义千问共用同一 API Key。",
               "Supports live streaming transcription via DashScope. Shares the same API key as Qwen.")
    case .openAICompatible:
      let model = settings.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
      if model.isEmpty {
        return L("请先在“语音识别”中填写模型名称后再继续。", "Enter a model name in Speech Recognition before continuing.")
      }
      return settings.openAIASRPreset == .custom
        ? L("使用已配置的自定义接口（\(model)），录音结束后一次性转写。若服务无需认证，密钥可留空。",
            "Uses your configured endpoint (\(model)) and transcribes after recording ends. Leave the API key blank if not required.")
        : L("使用 \(model) 模型，录音结束后一次性转写。可在“语音识别”中切换其他兼容服务。",
            "Transcribes with \(model) after recording ends. Choose other compatible services in Speech Recognition.")
    case .appleSpeech, .qwenMLX: return ""
    }
  }
}
