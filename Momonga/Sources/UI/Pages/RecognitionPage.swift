import SwiftUI

struct RecognitionPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  let nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @State private var lastCloudProvider: ASRProviderKind = .doubao
  @State private var lastLocalProvider: ASRProviderKind = .appleSpeech
  @State private var showModelGuide = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var settings: AppSettings { coordinator.settings }

  var body: some View {
    DictationSettingsPage(
      coordinator: coordinator, nav: nav, page: .recognition
    ) {
      FormSection(title: L("引擎", "Engine")) {
        Button {
          withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { showModelGuide.toggle() }
        } label: {
          HStack(spacing: 4) {
            Text(showModelGuide ? L("收起对比", "Hide Comparison") : L("方案对比", "Compare Options"))
            Image(systemName: "chevron.down")
              .font(.system(size: 10, weight: .semibold))
              .rotationEffect(.degrees(showModelGuide ? 180 : 0))
          }
          .font(.rowDetail)
        }
        .buttonStyle(.link)
      } content: {
        if showModelGuide {
          SpeechModelComparison()
            .transition(reduceMotion ? .identity : .opacity)
        }
        HStack(spacing: 12) {
          ChoiceTile(
            symbol: "cloud",
            title: L("云端识别", "Cloud"),
            caption: L("豆包 / 百炼 / OpenAI 兼容服务", "Doubao, DashScope, or OpenAI-compatible"),
            selected: !settings.asrProvider.isLocal
          ) {
            if settings.asrProvider.isLocal {
              let target = lastCloudProvider.isLocal ? .doubao : lastCloudProvider
              coordinator.updateSettings { $0.asrProvider = target }
            }
          }
          ChoiceTile(
            symbol: "cpu",
            title: L("本地离线", "On-Device"),
            caption: ASRProviderKind.onDeviceUnavailableReason ?? L("音频仅在本机处理", "Audio stays on this Mac"),
            selected: settings.asrProvider.isLocal
          ) {
            if !settings.asrProvider.isLocal {
              lastCloudProvider = settings.asrProvider
              let useMLX = ASRProviderKind.supportsMLX &&
                (lastLocalProvider == .qwenMLX || !AppleSpeechModelManager.shared.isOSSupported)
              coordinator.updateSettings {
                $0.allowCloudPolishForLocalASR = false
                $0.asrProvider = useMLX ? .qwenMLX : .appleSpeech
              }
            }
          }
          .disabled(ASRProviderKind.onDeviceUnavailableReason != nil)
        }
      }

      FormSection(L("听写隐私", "Dictation Privacy")) {
        Card {
          SettingRow(title: L("音频", "Audio"), detail: settings.audioDestination) { EmptyView() }
          RowDivider()
          SettingRow(title: L("转写文本", "Transcript"), detail: settings.transcriptDestination) { EmptyView() }
          if settings.usesLocalRecognition {
            RowDivider()
            ToggleRow(
              title: L("允许本地识别后使用云端整理", "Allow Cloud Polish After Local Recognition"),
              detail: L("关闭后，小飞鼠不向云端整理服务发送转写文本。", "When off, Momonga does not send transcripts to cloud polish services."),
              isOn: coordinator.binding(\.allowCloudPolishForLocalASR)
            )
          }
          RowDivider()
          ToggleRow(
            title: L("允许向云服务发送个人词典", "Share Personal Dictionary with Cloud Services"),
            detail: settings.vocabularyDestination,
            isOn: coordinator.binding(\.allowCloudVocabulary)
          )
        }
      }

      if settings.asrProvider.isLocal {
        if ASRProviderKind.onDeviceUnavailableReason == nil {
          LocalASRSettings(coordinator: coordinator)
        }
      } else {
        CloudASRSettings(coordinator: coordinator)
      }
    }
    .animation(.snappy(duration: 0.22), value: settings.asrProvider)
    .onAppear {
      if settings.asrProvider.isLocal {
        lastLocalProvider = settings.asrProvider
      } else {
        lastCloudProvider = settings.asrProvider
      }
    }
    .onChange(of: settings.asrProvider) { _, newValue in
      if newValue.isLocal {
        lastLocalProvider = newValue
      } else {
        lastCloudProvider = newValue
      }
    }
  }
}

// MARK: - Shared binding helper

extension DictationCoordinator {
  func binding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
    Binding(
      get: { self.settings[keyPath: keyPath] },
      set: { value in self.updateSettings { $0[keyPath: keyPath] = value } }
    )
  }
}

// MARK: - Cloud ASR

private struct CloudASRSettings: View {
  private static let customModelTag = "__custom_asr_model__"

  @ObservedObject var coordinator: DictationCoordinator
  @State private var showAdvanced = false
  @State private var customASRModelOpen = false
  @State private var testing = false
  @State private var testToken = UUID()
  @State private var result: (ok: Bool, text: String)?
  @State private var doubaoEndpointDraft = ""
  @State private var dashscopeEndpointDraft = ""
  @State private var openAIASRBaseURLDraft = ""
  @State private var endpointDebounceTask: Task<Void, Never>?

  private var settings: AppSettings { coordinator.settings }

  private struct ResourceOption: Hashable { let id: String; let name: String }

  private static var doubaoResources: [ResourceOption] {
    [
      ResourceOption(id: "volc.seedasr.sauc.duration", name: L("2.0 · 小时版", "2.0 · Hourly")),
      ResourceOption(id: "volc.seedasr.sauc.concurrent", name: L("2.0 · 并发版", "2.0 · Concurrent")),
      ResourceOption(id: "volc.bigasr.sauc.duration", name: L("1.0 · 小时版", "1.0 · Hourly")),
      ResourceOption(id: "volc.bigasr.sauc.concurrent", name: L("1.0 · 并发版", "1.0 · Concurrent")),
    ]
  }

  private static let dashscopeModels: [String] = [
    "paraformer-realtime-v2",
    "fun-asr-realtime",
  ]

  var body: some View {
    FormSection(title: L("云端服务", "Cloud Service")) {
      Text(PricingCatalog.asrReferencePriceLabel(settings: settings))
        .font(.rowDetail)
        .foregroundStyle(.tertiary)
        .monospacedDigit()
    } content: {
      Card {
        FieldRow(title: L("服务商", "Provider"), controlWidth: 230) {
          Picker("", selection: cloudProviderBinding) {
            Text(L("豆包语音", "Doubao Speech")).tag(ASRProviderKind.doubao)
            Text(L("阿里云百炼", "Alibaba DashScope")).tag(ASRProviderKind.dashscopeRealtime)
            Text(L("OpenAI 兼容", "OpenAI-Compatible")).tag(ASRProviderKind.openAICompatible)
          }
          .labelsHidden()
        }

        RowDivider()

        switch settings.asrProvider {
        case .doubao:
          doubaoEssentialRows
        case .dashscopeRealtime:
          dashscopeEssentialRows
        case .openAICompatible:
          openAICompatEssentialRows
        case .qwenMLX, .appleSpeech:
          EmptyView()
        }

        RowDivider()

        Button {
          withAnimation(.snappy(duration: 0.22)) { showAdvanced.toggle() }
        } label: {
          HStack(spacing: 10) {
            Text(L("高级设置", "Advanced"))
              .font(.rowTitle)
              .foregroundStyle(.secondary)
            Spacer()
            Image(systemName: "chevron.down")
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(.tertiary)
              .rotationEffect(.degrees(showAdvanced ? 180 : 0))
          }
          .padding(.horizontal, Metrics.rowInset)
          .frame(minHeight: 44)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if showAdvanced {
          RowDivider()
          advancedRows
            .transition(.opacity)
        }

        RowDivider(leading: 0)

        HStack(spacing: 12) {
          if let result {
            ResultLine(ok: result.ok, text: result.text)
          } else {
            Text(testHint + L(" · 不发送个人词典", " · No vocabulary sent"))
              .font(.rowDetail)
              .foregroundStyle(.secondary)
          }
          Spacer(minLength: 12)
          if testing { ProgressView().controlSize(.small) }
          Button(L("测试连接", "Test Connection")) { runTest() }
            .disabled(testing)
            .controlSize(.small)
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
      }
    }
    .onAppear { syncEndpointDrafts() }
    .onChange(of: settings.asrProvider) { _, _ in
      resetTestState()
      syncEndpointDrafts()
    }
    .onChange(of: settings.audioDestination) { _, _ in resetTestState() }
    .onChange(of: settings.openAIASRPreset) { _, _ in
      resetTestState()
      syncEndpointDrafts()
    }
    .onChange(of: settings.doubaoEndpoint) { _, v in if doubaoEndpointDraft != v { doubaoEndpointDraft = v } }
    .onChange(of: settings.dashscopeASREndpoint) { _, v in if dashscopeEndpointDraft != v { dashscopeEndpointDraft = v } }
    .onChange(of: settings.openAIASRBaseURL) { _, v in
      let expected = (settings.openAIASRPreset != .custom && v.trimmingCharacters(in: .whitespacesAndNewlines) == settings.openAIASRPreset.defaultBaseURL) ? "" : v
      if openAIASRBaseURLDraft != expected { openAIASRBaseURLDraft = expected }
    }
    .onChange(of: doubaoEndpointDraft) { old, new in scheduleEndpointCommit(old: old, new: new) }
    .onChange(of: dashscopeEndpointDraft) { old, new in scheduleEndpointCommit(old: old, new: new) }
    .onChange(of: openAIASRBaseURLDraft) { old, new in scheduleEndpointCommit(old: old, new: new) }
    .onDisappear {
      commitEndpointDrafts()
      let preset = settings.openAIASRPreset
      if preset != .custom && settings.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        coordinator.updateSettings { $0.openAIASRModel = preset.defaultModel }
      }
    }
  }

  // MARK: Provider essential rows

  @ViewBuilder private var doubaoEssentialRows: some View {
    if settings.doubaoAuthMode == .apiKey {
      FieldRow(title: "API Key", detail: L("保存在系统钥匙串", "Stored in macOS Keychain")) {
        SecretField(placeholder: L("输入 API Key", "Enter API Key"), account: settings.doubaoAccount(.doubaoApiKey))
          .id(settings.doubaoAccount(.doubaoApiKey))
      }
    } else {
      FieldRow(title: "App Key") {
        SecretField(placeholder: L("输入 App Key", "Enter App Key"), account: settings.doubaoAccount(.doubaoAppKey))
          .id(settings.doubaoAccount(.doubaoAppKey))
      }
      RowDivider()
      FieldRow(title: "Access Key", detail: L("保存在系统钥匙串", "Stored in macOS Keychain")) {
        SecretField(placeholder: L("输入 Access Key", "Enter Access Key"), account: settings.doubaoAccount(.doubaoAccessKey))
          .id(settings.doubaoAccount(.doubaoAccessKey))
      }
    }
    RowDivider()
    FieldRow(title: L("版本", "Version"), controlWidth: 230) {
      Picker("", selection: coordinator.binding(\.doubaoResourceID)) {
        ForEach(doubaoResourceOptions, id: \.id) { option in
          Text(option.name).tag(option.id)
        }
      }
      .labelsHidden()
    }
    RowDivider()
    ToggleRow(
      title: L("自动标点", "Auto-Punctuation"),
      detail: L("转写时自动断句并添加标点", "Automatically add punctuation and sentence breaks"),
      isOn: coordinator.binding(\.doubaoAutoPunctuation)
    )
  }

  @ViewBuilder private var dashscopeEssentialRows: some View {
    FieldRow(title: "API Key", detail: L("与通义千问共用此密钥", "Shared with Qwen")) {
      SecretField(placeholder: "sk-…", account: settings.dashscopeAccount)
        .id(settings.dashscopeAccount)
    }
    RowDivider()
    FieldRow(title: L("模型", "Model"), controlWidth: 250) {
      Picker("", selection: coordinator.binding(\.dashscopeASRModel)) {
        ForEach(dashscopeModelOptions, id: \.self) { model in
          Text(model).tag(model)
        }
      }
      .labelsHidden()
    }
  }

  @ViewBuilder private var openAICompatEssentialRows: some View {
    let preset = settings.openAIASRPreset

    FieldRow(title: L("预设服务", "Preset"), controlWidth: 230) {
      Picker("", selection: openAIPresetBinding) {
        ForEach(OpenAIASRPreset.allCases) { item in
          Text(item.displayName).tag(item)
        }
      }
      .labelsHidden()
    }

    RowDivider()

    if preset == .custom || preset.recommendedModels.isEmpty {
      FieldRow(title: L("模型", "Model")) {
        InputField(
          placeholder: preset.defaultModel,
          text: openAIModelBinding,
          monospaced: true
        )
      }
    } else {
      FieldRow(title: L("模型", "Model"), controlWidth: 250) {
        Picker("", selection: openAIModelPickerSelection) {
          ForEach(preset.recommendedModels, id: \.self) { model in
            Text(model).tag(model)
          }
          Divider()
          Text(L("自定义模型…", "Custom Model…")).tag(Self.customModelTag)
        }
        .labelsHidden()
      }

      if isUsingCustomOpenAIASRModel {
        RowDivider()
        FieldRow(title: L("自定义模型", "Custom Model")) {
          InputField(
            placeholder: preset.defaultModel,
            text: openAIModelBinding,
            monospaced: true
          )
        }
      }
    }

    if preset.requiresAPIKey || preset == .custom {
      RowDivider()
      FieldRow(
        title: "API Key",
        detail: preset == .custom
          ? L("本地服务可留空", "Optional for local servers")
          : (preset == .dashscope ? L("与通义千问共用此密钥", "Shared with Qwen") : L("保存在系统钥匙串", "Stored in macOS Keychain"))
      ) {
        SecretField(
          placeholder: preset == .groq ? "gsk_…" : "sk-…",
          account: settings.compatibleASRAccount
        )
        .id(settings.compatibleASRAccount)
      }
    }

    if preset == .custom {
      RowDivider()
      FieldRow(title: L("接口地址", "Base URL")) {
        InputField(
          placeholder: "https://api.example.com/v1",
          text: $openAIASRBaseURLDraft,
          monospaced: true,
          onSubmit: commitEndpointDrafts,
          onBlur: commitEndpointDrafts
        )
      }
    }
  }

  // MARK: Collapsible advanced rows

  @ViewBuilder private var advancedRows: some View {
    switch settings.asrProvider {
    case .doubao:
      ToggleRow(
        title: L("停顿后精修", "Refine on Pause"),
        detail: L("在语句停顿与结束时自动校正识别结果", "Refine transcription automatically at pauses and sentence ends"),
        isOn: coordinator.binding(\.doubaoEnableNonstream)
      )
      RowDivider()
      FieldRow(title: L("认证方式", "Authentication"), controlWidth: 220) {
        SegmentedControl(
          selection: coordinator.binding(\.doubaoAuthMode),
          options: [
            SegmentOption(.apiKey, "API Key"),
            SegmentOption(.appAndAccessKey, "App + Access"),
          ],
          size: .compact,
          distribution: .fill
        )
      }
      RowDivider()
      FieldRow(title: L("热词表 ID", "Hotword Table ID"), detail: L("在火山引擎控制台创建（可选）", "Created in Volcengine Console (optional)")) {
        InputField(placeholder: L("输入热词表 ID", "Enter Hotword Table ID"), text: coordinator.binding(\.doubaoBoostingTableID), monospaced: true)
      }
      RowDivider()
      FieldRow(title: L("服务地址", "Endpoint")) {
        InputField(
          placeholder: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async",
          text: $doubaoEndpointDraft,
          monospaced: true,
          onSubmit: commitEndpointDrafts,
          onBlur: commitEndpointDrafts
        )
      }

    case .dashscopeRealtime:
      FieldRow(title: L("服务地址", "Endpoint")) {
        InputField(
          placeholder: "wss://dashscope.aliyuncs.com/api-ws/v1/inference",
          text: $dashscopeEndpointDraft,
          monospaced: true,
          onSubmit: commitEndpointDrafts,
          onBlur: commitEndpointDrafts
        )
      }

    case .openAICompatible:
      let preset = settings.openAIASRPreset
      if preset != .custom {
        FieldRow(title: L("接口地址", "Base URL"), detail: L("留空使用默认地址", "Leave blank for default")) {
          InputField(
            placeholder: preset.defaultBaseURL,
            text: $openAIASRBaseURLDraft,
            monospaced: true,
            onSubmit: commitEndpointDrafts,
            onBlur: commitEndpointDrafts
          )
        }
        RowDivider()
      }
      FieldRow(title: L("识别语言", "Language"), detail: L("留空以自动检测语言，支持中英文混合语音", "Leave blank to auto-detect mixed languages")) {
        InputField(
          placeholder: L("例如 zh、en", "e.g. en, zh"),
          text: coordinator.binding(\.openAIASRLanguage),
          monospaced: true
        )
      }

    case .qwenMLX, .appleSpeech:
      EmptyView()
    }

    RowDivider()
    ASRPriceOverrideRow(coordinator: coordinator)
  }

  // MARK: Bindings & helpers

  private var cloudProviderBinding: Binding<ASRProviderKind> {
    Binding(
      get: { settings.asrProvider.isLocal ? .doubao : settings.asrProvider },
      set: { kind in
        commitEndpointDrafts()
        resetTestState()
        coordinator.updateSettings { $0.asrProvider = kind }
      }
    )
  }

  private var openAIPresetBinding: Binding<OpenAIASRPreset> {
    Binding(
      get: { settings.openAIASRPreset },
      set: { newPreset in
        let oldPreset = settings.openAIASRPreset
        guard newPreset != oldPreset else { return }
        customASRModelOpen = false
        resetTestState()
        coordinator.updateSettings { s in
          let currentModel = s.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
          if !currentModel.isEmpty {
            s.openAIASRProviderModels[oldPreset.rawValue] = currentModel
          }
          s.openAIASRPreset = newPreset
          let remembered = s.openAIASRProviderModels[newPreset.rawValue]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
          s.openAIASRModel = (remembered?.isEmpty == false) ? remembered! : newPreset.defaultModel
          s.openAIASRBaseURL = ""
        }
      }
    )
  }

  private var isUsingCustomOpenAIASRModel: Bool {
    let preset = settings.openAIASRPreset
    if preset == .custom || preset.recommendedModels.isEmpty { return true }
    if customASRModelOpen { return true }
    let trimmed = settings.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty || !preset.recommendedModels.contains(trimmed)
  }

  private var openAIModelPickerSelection: Binding<String> {
    Binding(
      get: {
        let preset = settings.openAIASRPreset
        if isUsingCustomOpenAIASRModel { return Self.customModelTag }
        let trimmed = settings.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset.recommendedModels.contains(trimmed) { return trimmed }
        return preset.defaultModel
      },
      set: { picked in
        let preset = settings.openAIASRPreset
        if picked == Self.customModelTag {
          withAnimation(.snappy(duration: 0.2)) { customASRModelOpen = true }
        } else {
          withAnimation(.snappy(duration: 0.2)) { customASRModelOpen = false }
          coordinator.updateSettings {
            $0.openAIASRModel = picked
            $0.openAIASRProviderModels[preset.rawValue] = picked
          }
        }
      }
    )
  }

  private var openAIModelBinding: Binding<String> {
    Binding(
      get: { settings.openAIASRModel },
      set: { value in
        coordinator.updateSettings { s in
          s.openAIASRModel = value
          let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty {
            s.openAIASRProviderModels[s.openAIASRPreset.rawValue] = trimmed
          }
        }
      }
    )
  }

  private func syncEndpointDrafts() {
    endpointDebounceTask?.cancel()
    endpointDebounceTask = nil
    doubaoEndpointDraft = settings.doubaoEndpoint
    dashscopeEndpointDraft = settings.dashscopeASREndpoint
    let raw = settings.openAIASRBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    if settings.openAIASRPreset != .custom && raw == settings.openAIASRPreset.defaultBaseURL {
      openAIASRBaseURLDraft = ""
    } else {
      openAIASRBaseURLDraft = settings.openAIASRBaseURL
    }
  }

  private func scheduleEndpointCommit(old: String, new: String) {
    endpointDebounceTask?.cancel()
    endpointDebounceTask = nil
    guard settings.doubaoEndpoint != doubaoEndpointDraft ||
          settings.dashscopeASREndpoint != dashscopeEndpointDraft ||
          settings.openAIASRBaseURL != openAIASRBaseURLDraft else { return }
    if new.isEmpty || abs(new.count - old.count) > 2 {
      commitEndpointDrafts()
      return
    }
    endpointDebounceTask = Task { @MainActor in
      try? await Task.sleep(for: .milliseconds(400))
      guard !Task.isCancelled else { return }
      commitEndpointDrafts()
    }
  }

  private func commitEndpointDrafts() {
    endpointDebounceTask?.cancel()
    endpointDebounceTask = nil
    if settings.doubaoEndpoint != doubaoEndpointDraft ||
       settings.dashscopeASREndpoint != dashscopeEndpointDraft ||
       settings.openAIASRBaseURL != openAIASRBaseURLDraft {
      coordinator.updateSettings { s in
        s.doubaoEndpoint = doubaoEndpointDraft
        s.dashscopeASREndpoint = dashscopeEndpointDraft
        s.openAIASRBaseURL = openAIASRBaseURLDraft
      }
    }
  }

  private var doubaoResourceOptions: [ResourceOption] {
    let current = settings.doubaoResourceID
    if Self.doubaoResources.contains(where: { $0.id == current }) || current.isEmpty {
      return Self.doubaoResources
    }
    return Self.doubaoResources + [ResourceOption(id: current, name: current)]
  }

  private var dashscopeModelOptions: [String] {
    let current = settings.dashscopeASRModel
    if Self.dashscopeModels.contains(current) || current.isEmpty {
      return Self.dashscopeModels
    }
    return Self.dashscopeModels + [current]
  }

  private var testHint: String {
    switch settings.asrProvider {
    case .doubao: return L("验证密钥与服务连接", "Verify credentials and service connection")
    case .dashscopeRealtime: return L("验证百炼密钥与连接", "Verify DashScope API key and connection")
    case .openAICompatible: return L("验证接口地址与密钥是否可用", "Verify endpoint and API key")
    case .qwenMLX, .appleSpeech: return ""
    }
  }

  private func resetTestState() {
    testToken = UUID()
    testing = false
    result = nil
  }

  private func runTest() {
    commitEndpointDrafts()
    let token = UUID()
    testToken = token
    testing = true
    result = nil
    let snap = coordinator.settings
    Task {
      let r: Result<String, Error>
      switch snap.asrProvider {
      case .doubao:
        r = await DoubaoASRSession.testConnection(settings: snap)
      case .dashscopeRealtime:
        r = await DashScopeRealtimeASRSession.testConnection(settings: snap)
      case .openAICompatible:
        r = await OpenAICompatibleASRSession.testConnection(settings: snap)
      case .qwenMLX, .appleSpeech:
        r = .failure(NSError(
          domain: "ASRTest",
          code: -1,
          userInfo: [NSLocalizedDescriptionKey: L("本地模型无需连接测试", "On-device models do not require a connection test")]
        ))
      }
      guard testToken == token else { return }
      testing = false
      switch r {
      case .success(let msg): result = (true, msg)
      case .failure(let err): result = (false, err.localizedDescription)
      }
    }
  }
}

// MARK: - Custom ASR unit price override

private struct ASRPriceOverrideRow: View {
  @ObservedObject var coordinator: DictationCoordinator
  @State private var currency: BillingCurrency = .cny
  @State private var rateText: String = ""
  @State private var isSyncing = false

  private var settings: AppSettings { coordinator.settings }

  private var overrideKey: String {
    PricingCatalog.asrOverrideKey(
      providerID: settings.activeASRProviderPricingID,
      modelID: settings.activeASRModelKey
    )
  }

  private var hasOverride: Bool {
    settings.priceOverrides[overrideKey] != nil
  }

  private var defaultCurrency: BillingCurrency {
    if let rule = PricingCatalog.builtInASRRule(
      providerID: settings.activeASRProviderPricingID,
      modelID: settings.activeASRModelKey
    ) {
      switch rule.kind {
      case .perHour(_, let c, _), .audioTokens(_, _, _, let c):
        return c
      case .free, .subscription:
        return settings.displayCurrency
      }
    }
    return settings.displayCurrency
  }

  var body: some View {
    FieldRow(title: L("自定义单价", "Custom Rate"), detail: L("用于估算听写费用，留空恢复默认", "Used to estimate cost; leave blank for default"), controlWidth: Metrics.fieldWidth) {
      HStack(spacing: 6) {
        SegmentedControl(
          selection: $currency,
          options: [
            SegmentOption(.cny, "¥"),
            SegmentOption(.usd, "$"),
          ],
          size: .regular,
          distribution: .fill
        )
        .frame(width: 68)

        InputField(placeholder: L("默认", "Default"), text: $rateText, monospaced: true)

        Text(L("/ 小时", "/ hr"))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
          .fixedSize()

        if hasOverride {
          IconButton(symbol: "arrow.uturn.backward", help: L("恢复默认单价", "Reset to Default Rate")) {
            rateText = ""
            coordinator.updateSettings { $0.priceOverrides.removeValue(forKey: overrideKey) }
          }
        }
      }
    }
    .onAppear { syncFromSettings() }
    .onChange(of: overrideKey) { _, _ in syncFromSettings() }
    .onChange(of: rateText) { _, _ in commitIfNeeded() }
    .onChange(of: currency) { _, _ in commitIfNeeded() }
  }

  private func syncFromSettings() {
    isSyncing = true
    defer { DispatchQueue.main.async { isSyncing = false } }
    if let ov = settings.priceOverrides[overrideKey] {
      currency = ov.currency
      rateText = PricingCatalog.trimRate(ov.primaryRate)
    } else {
      currency = defaultCurrency
      rateText = ""
    }
  }

  private func commitIfNeeded() {
    guard !isSyncing, settings.dictationEnabled else { return }
    let trimmed = rateText.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      if settings.priceOverrides[overrideKey] != nil {
        coordinator.updateSettings { $0.priceOverrides.removeValue(forKey: overrideKey) }
      }
      return
    }
    guard let val = Double(trimmed), (0...1_000_000).contains(val) else { return }
    let target = CustomUnitPrice(currency: currency, primaryRate: val, secondaryRate: nil)
    if settings.priceOverrides[overrideKey] != target {
      coordinator.updateSettings { $0.priceOverrides[overrideKey] = target }
    }
  }
}

// MARK: - On-Device ASR (Apple Dictation + MLX Qwen3-ASR & Whisper)

private struct LocalASRSettings: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var modelManager = QwenLocalModelManager.shared
  @ObservedObject private var appleSpeech = AppleSpeechModelManager.shared
  @State private var pendingUninstall: QwenModelOption?

  private var settings: AppSettings { coordinator.settings }
  private var isAppleActive: Bool { settings.asrProvider == .appleSpeech }
  private var selectedModelID: String { settings.qwenModelID }
  private var selectedAppleLocale: String { settings.appleSpeechLocale.isEmpty ? "zh_CN" : settings.appleSpeechLocale }

  private struct IdleUnloadOption: Hashable {
    let minutes: Int
    let label: String
  }

  private var idleUnloadOptions: [IdleUnloadOption] {
    var base: [IdleUnloadOption] = [
      IdleUnloadOption(minutes: 1, label: L("1 分钟", "1 min")),
      IdleUnloadOption(minutes: 5, label: L("5 分钟", "5 min")),
      IdleUnloadOption(minutes: 15, label: L("15 分钟", "15 min")),
      IdleUnloadOption(minutes: 30, label: L("30 分钟", "30 min")),
      IdleUnloadOption(minutes: 60, label: L("1 小时", "1 hr")),
      IdleUnloadOption(minutes: 0, label: L("永不释放", "Never")),
    ]
    let current = settings.qwenIdleUnloadMinutes
    if !base.contains(where: { $0.minutes == current }) {
      base.insert(IdleUnloadOption(minutes: current, label: L("\(current) 分钟", "\(current) min")), at: 0)
    }
    return base
  }

  var body: some View {
    Group {
      FormSection(title: L("本地模型", "On-Device Models")) {
      Text(localStorageTrailing)
        .font(.rowDetail)
        .foregroundStyle(.tertiary)
        .monospacedDigit()
    } content: {
      Card {
        if appleSpeech.isOSSupported {
          AppleDictationRow(
            isSelected: isAppleActive,
            isInstalled: appleSpeech.isInstalled(selectedAppleLocale),
            isInstalling: appleSpeech.activeInstallLocaleID != nil,
            installProgress: appleSpeech.installProgress,
            onSelect: {
              coordinator.updateSettings { $0.asrProvider = .appleSpeech }
            },
            onInstall: {
              appleSpeech.install(localeID: selectedAppleLocale) {
                coordinator.updateSettings { $0.asrProvider = .appleSpeech }
              }
            },
            onCancel: {
              appleSpeech.cancelInstall()
            }
          )
        }

        let models = ASRProviderKind.supportsMLX ? QwenModelOption.catalog : []
        ForEach(Array(models.enumerated()), id: \.element.id) { index, option in
          if appleSpeech.isOSSupported || index > 0 { RowDivider(leading: 44) }
          QwenModelRow(
            option: option,
            isSelected: !isAppleActive && selectedModelID == option.id,
            isInstalled: modelManager.isInstalled(option.id),
            installedSize: modelManager.installedSizeString(for: option.id),
            isInstallingThis: modelManager.activeInstallModelID == option.id,
            isBusyElsewhere: modelManager.activeInstallModelID != nil && modelManager.activeInstallModelID != option.id,
            installPhase: modelManager.installPhase,
            installProgress: modelManager.installProgress,
            onSelect: {
              guard modelManager.isInstalled(option.id) else { return }
              if settings.qwenModelID != option.id {
                QwenMLXWorkerManager.shared.unloadNow()
              }
              coordinator.updateSettings {
                $0.asrProvider = .qwenMLX
                $0.qwenModelID = option.id
              }
            },
            onInstall: {
              modelManager.install(modelID: option.id) {
                coordinator.updateSettings {
                  $0.asrProvider = .qwenMLX
                  $0.qwenModelID = option.id
                }
              }
            },
            onCancel: {
              modelManager.cancelInstall()
            },
            onUninstall: {
              pendingUninstall = option
            }
          )
        }

        if let err = appleSpeech.lastError {
          RowDivider(leading: 0)
          HStack(spacing: 10) {
            ResultLine(ok: false, text: err)
            Spacer(minLength: 8)
            IconButton(symbol: "xmark", help: L("关闭提示", "Dismiss")) {
              appleSpeech.lastError = nil
            }
          }
          .padding(.horizontal, Metrics.rowInset)
          .padding(.vertical, 10)
        }

        if let err = modelManager.lastError {
          RowDivider(leading: 0)
          HStack(spacing: 10) {
            ResultLine(ok: false, text: err.message)
            Spacer(minLength: 8)
            IconButton(symbol: "xmark", help: L("关闭提示", "Dismiss")) {
              modelManager.lastError = nil
            }
          }
          .padding(.horizontal, Metrics.rowInset)
          .padding(.vertical, 10)
        }
      }
    }

    if isAppleActive {
      FormSection(L("语言与运行", "Language & Runtime")) {
        Card {
          FieldRow(
            title: L("识别语言", "Language"),
            detail: L("中文模式下亦可识别常用英文词汇", "Chinese mode also recognizes common English terms"),
            controlWidth: 210
          ) {
            Picker("", selection: coordinator.binding(\.appleSpeechLocale)) {
              if !AppleSpeechLocaleOption.catalog.contains(where: { $0.id == selectedAppleLocale }) {
                Text(selectedAppleLocale).tag(selectedAppleLocale)
              }
              ForEach(AppleSpeechLocaleOption.catalog) { opt in
                Text(opt.title).tag(opt.id)
              }
            }
            .labelsHidden()
            .disabled(appleSpeech.activeInstallLocaleID != nil)
          }
          RowDivider()
          SettingRow(
            title: L("运行状态", "Status"),
            detail: appleRuntimeDetail
          ) {
            if appleSpeech.activeInstallLocaleID != nil {
              Button(L("取消", "Cancel")) {
                appleSpeech.cancelInstall()
              }
              .controlSize(.small)
            } else if appleSpeech.isInstalled(selectedAppleLocale) {
              StatusPill(text: L("系统自动管理", "System Managed"), color: .ok, symbol: "checkmark")
            } else {
              Button(L("下载语言包", "Download")) {
                appleSpeech.install(localeID: selectedAppleLocale)
              }
              .controlSize(.small)
            }
          }
        }
      }
    } else if ASRProviderKind.supportsMLX {
      FormSection(L("内存与运行", "Memory & Runtime")) {
        Card {
          FieldRow(
            title: L("空闲释放内存", "Release Memory When Idle"),
            detail: L("闲置后仅释放内存，不删除本地模型文件，下次听写时自动加载", "Releases memory when idle without deleting model files; reloads on next dictation"),
            controlWidth: 150
          ) {
            Picker("", selection: coordinator.binding(\.qwenIdleUnloadMinutes)) {
              ForEach(idleUnloadOptions, id: \.minutes) { opt in
                Text(opt.label).tag(opt.minutes)
              }
            }
            .labelsHidden()
          }
          RowDivider()
          SettingRow(title: L("运行状态", "Status"), detail: runtimeStatusDetail) {
            if modelManager.workerLoaded {
              Button(L("释放内存", "Release Memory")) {
                QwenMLXWorkerManager.shared.unloadNow()
              }
              .controlSize(.small)
            } else if modelManager.isInstalled(selectedModelID) {
              StatusPill(text: L("已就绪", "Ready"), color: .ok, symbol: "checkmark")
            } else {
              StatusPill(text: L("未安装", "Not Installed"), color: .secondary)
            }
          }
        }
      }
    }
    }
    .onAppear {
      modelManager.refresh()
      appleSpeech.refresh()
    }
    .alert(
      L("删除模型 \(pendingUninstall?.title ?? "")？", "Delete Model \(pendingUninstall?.title ?? "")?"),
      isPresented: Binding(
        get: { pendingUninstall != nil },
        set: { if !$0 { pendingUninstall = nil } }
      )
    ) {
      Button(L("取消", "Cancel"), role: .cancel) { pendingUninstall = nil }
      Button(L("删除模型", "Delete Model"), role: .destructive) {
        guard let opt = pendingUninstall else { return }
        pendingUninstall = nil
        modelManager.uninstall(modelID: opt.id)
        if settings.qwenModelID == opt.id {
          if let fallback = QwenModelOption.catalog.first(where: { modelManager.isInstalled($0.id) }) {
            coordinator.updateSettings { $0.qwenModelID = fallback.id }
          } else if appleSpeech.isOSSupported && appleSpeech.isInstalled(selectedAppleLocale) {
            coordinator.updateSettings { $0.asrProvider = .appleSpeech }
          }
        }
      }
    } message: {
      if let opt = pendingUninstall {
        let size = modelManager.installedSizeString(for: opt.id) ?? opt.estimatedSize
        Text(L(
          "将删除 \(size) 的模型文件。若无其他已安装模型，将一并移除本地运行环境。",
          "This deletes \(size) of model files. If no other models remain, the local runtime will also be removed."
        ))
      }
    }
  }

  private var localStorageTrailing: String {
    if modelManager.totalDiskBytes > 0 {
      let size = QwenLocalModelManager.formatBytes(modelManager.totalDiskBytes)
      return L("免费 · 已占 \(size)", "Free · \(size) used")
    }
    return L("免费", "Free")
  }

  private var appleRuntimeDetail: String {
    if appleSpeech.activeInstallLocaleID != nil {
      return L("正在下载系统语言包…", "Downloading macOS speech language pack…")
    }
    if appleSpeech.isInstalled(selectedAppleLocale) {
      return L("由 macOS 管理语言包与内存", "Language packs and memory are managed by macOS.")
    }
    return L("所选语言包尚未下载，下载后即可离线使用", "Download the selected language pack to use offline.")
  }

  private var runtimeStatusDetail: String {
    if modelManager.activeInstallModelID != nil {
      return L("正在下载模型并配置本地运行环境", "Downloading model and setting up local runtime")
    }
    if modelManager.workerLoaded {
      return L("模型已加载至内存", "Model loaded in memory")
    }
    if modelManager.isInstalled(selectedModelID) {
      return L("已安装，当前未占用内存", "Installed · Not using memory")
    }
    return L("安装任意模型即可离线使用", "Install a model to dictate offline")
  }
}

private struct AppleDictationRow: View {
  let isSelected: Bool
  let isInstalled: Bool
  let isInstalling: Bool
  let installProgress: Double?
  let onSelect: () -> Void
  let onInstall: () -> Void
  let onCancel: () -> Void

  var body: some View {
    HStack(alignment: .center, spacing: 12) {
      Button(action: onSelect) {
        HStack(alignment: .center, spacing: 12) {
          SelectionMark(selected: isSelected)
            .opacity(isSelected || isInstalled ? 1 : 0.45)

          VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
              Text(L("Apple 本地听写", "Apple Dictation"))
                .font(.rowTitle)
                .foregroundStyle(.primary)
              Text(L("系统内置", "Built-in"))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .frame(height: 16)
                .background(Capsule(style: .circular).fill(Color.fillMedium))
            }

            if isInstalling {
              VStack(alignment: .leading, spacing: 6) {
                Text(L("正在下载系统语言包…", "Downloading macOS speech language pack…"))
                  .font(.rowDetail)
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
                if let progress = installProgress {
                  ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                } else {
                  ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                }
              }
              .padding(.trailing, 8)
            } else {
              Text(isInstalled
                ? L("实时听写 · 可离线使用", "Live dictation · Ready offline")
                : L("实时听写 · 需下载语言包", "Live dictation · Language pack required"))
                .font(.rowDetail)
                .foregroundStyle(.secondary)
            }
          }
          Spacer(minLength: 8)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if isInstalling {
        Button(L("取消", "Cancel"), action: onCancel)
          .controlSize(.small)
      } else if isInstalled {
        StatusPill(
          text: isSelected ? L("使用中", "Active") : L("可用", "Available"),
          color: isSelected ? .ok : .secondary,
          symbol: isSelected ? "checkmark" : nil
        )
      } else {
        Button(L("下载", "Download"), action: onInstall)
          .controlSize(.small)
      }
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 12)
    .frame(minHeight: 58)
  }
}

private struct QwenModelRow: View {
  let option: QwenModelOption
  let isSelected: Bool
  let isInstalled: Bool
  let installedSize: String?
  let isInstallingThis: Bool
  let isBusyElsewhere: Bool
  let installPhase: String
  let installProgress: Double?
  let onSelect: () -> Void
  let onInstall: () -> Void
  let onCancel: () -> Void
  let onUninstall: () -> Void

  var body: some View {
    HStack(alignment: .center, spacing: 12) {
      if isInstalled {
        Button(action: onSelect) {
          rowInfo
        }
        .buttonStyle(.plain)
      } else {
        rowInfo
      }

      if isInstallingThis {
        Button(L("取消", "Cancel"), action: onCancel)
          .controlSize(.small)
      } else if isInstalled {
        HStack(spacing: 8) {
          StatusPill(
            text: isSelected ? L("使用中", "Active") : L("已安装", "Installed"),
            color: isSelected ? .ok : .secondary,
            symbol: isSelected ? "checkmark" : nil
          )
          Button(L("删除", "Delete"), action: onUninstall)
            .controlSize(.small)
        }
      } else {
        Button(L("安装", "Install"), action: onInstall)
          .controlSize(.small)
          .disabled(isBusyElsewhere)
      }
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 12)
    .frame(minHeight: 58)
  }

  private var rowInfo: some View {
    HStack(alignment: .center, spacing: 12) {
      SelectionMark(selected: isInstalled && isSelected)
        .opacity(isInstalled ? 1 : 0.35)

      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 6) {
          Text(option.title)
            .font(.rowTitle)
            .foregroundStyle(.primary)
          if let badge = option.badge {
            Text(badge)
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(.secondary)
              .padding(.horizontal, 6)
              .frame(height: 16)
              .background(Capsule(style: .circular).fill(Color.fillMedium))
          }
        }

        if isInstallingThis {
          VStack(alignment: .leading, spacing: 6) {
            Text(installPhase.isEmpty ? L("正在安装…", "Installing…") : installPhase)
              .font(.rowDetail)
              .foregroundStyle(.secondary)
              .monospacedDigit()
              .lineLimit(1)
            if let progress = installProgress {
              ProgressView(value: progress)
                .progressViewStyle(.linear)
                .controlSize(.small)
            } else {
              ProgressView()
                .progressViewStyle(.linear)
                .controlSize(.small)
            }
          }
          .padding(.trailing, 8)
        } else {
          Text("\(option.spec) · \(installedSize ?? option.estimatedSize)")
            .font(.rowDetail)
            .foregroundStyle(.secondary)
        }
      }
      Spacer(minLength: 8)
    }
    .contentShape(Rectangle())
  }
}
