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
      coordinator: coordinator, nav: nav, page: .recognition,
      subtitle: L("配置云端或本地语音转写引擎", "Configure cloud or on-device speech engines")
    ) {
      FormSection(title: L("引擎", "Engine")) {
        Button {
          withAnimation(ChoiceTile.selectionAnimation(reduceMotion: reduceMotion)) { showModelGuide.toggle() }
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
                $0.asrProvider = useMLX ? .qwenMLX : .appleSpeech
              }
            }
          }
          .disabled(ASRProviderKind.onDeviceUnavailableReason != nil)
        }
      }

      if settings.asrProvider.isLocal {
        if ASRProviderKind.onDeviceUnavailableReason == nil {
          LocalASRSettings(coordinator: coordinator)
        }
      } else {
        CloudASRSettings(coordinator: coordinator, nav: nav)
      }
    }
    .animation(ChoiceTile.selectionAnimation(reduceMotion: reduceMotion), value: settings.asrProvider)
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
  @ObservedObject var coordinator: DictationCoordinator
  let nav: NavigationModel
  @State private var showAdvanced = false
  @State private var probe = EndpointProbe()
  @State private var result: (ok: Bool, text: String)?
  @State private var endpoint = EndpointDraft()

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

  private var cloudSectionFooter: String {
    let base = L("音频将发送至 \(settings.audioDestinationDisplay)。", "Audio is sent to \(settings.audioDestinationDisplay).")
    if settings.cloudASRSupportsVocabulary {
      let vocab = settings.allowCloudVocabulary
        ? L("已允许发送个人词典热词（可在“个人词典”中调整）。", "Personal dictionary terms are included (manage in Personal Dictionary).")
        : L("默认不发送个人词典，可在“个人词典”中开启。", "Personal dictionary is excluded by default; manage in Personal Dictionary.")
      return base + L("", " ") + vocab
    }
    return base
  }

  var body: some View {
    FormSection(title: L("云端服务", "Cloud Service"), footer: cloudSectionFooter) {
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

        ProviderAdvancedRows(expanded: $showAdvanced) { advancedRows }

        RowDivider(leading: 0)

        HStack(spacing: 12) {
          if let result {
            ResultLine(ok: result.ok, text: result.text)
          } else {
            Text(testHint)
              .font(.rowDetail)
              .foregroundStyle(.secondary)
          }
          Spacer(minLength: 12)
          if probe.running { ProgressView().controlSize(.small) }
          Button(L("测试连接", "Test Connection")) { runTest() }
            .disabled(probe.running)
            .controlSize(.small)
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
      }
    }
    .onChange(of: settings.dictationEnabled) { _, enabled in
      if !enabled {
        resetTestState()
        endpoint.cancel()
      }
    }
    .onChange(of: settings.asrProvider) { _, _ in
      resetTestState()
      endpoint.cancel()
    }
    .onChange(of: EndpointProbe.speechURL(settings)) { _, newValue in
      endpoint.cancelIfStale(settings)
      if probe.changed(to: newValue) { result = nil }
    }
    .onChange(of: settings.openAIASRPreset) { _, _ in
      resetTestState()
      endpoint.cancel()
    }
    .onDisappear {
      resetTestState()
      endpoint.flush(coordinator)
      guard settings.dictationEnabled else { return }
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

    ModelRows(model: openAIModelBinding, options: preset == .custom ? [] : preset.recommendedModels,
              placeholder: preset.defaultModel) { EmptyView() }
      .id(preset)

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
      EndpointRow(target: .speech(preset), draft: endpoint, coordinator: coordinator,
                  title: L("接口地址", "Base URL"), placeholder: "https://api.example.com/v1")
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
      EndpointRow(target: .doubao, draft: endpoint, coordinator: coordinator,
                  title: L("服务地址", "Endpoint"), placeholder: AppSettings.defaultDoubaoEndpoint)

    case .dashscopeRealtime:
      EndpointRow(target: .dashscope, draft: endpoint, coordinator: coordinator,
                  title: L("服务地址", "Endpoint"), placeholder: AppSettings.defaultDashscopeEndpoint)

    case .openAICompatible:
      let preset = settings.openAIASRPreset
      if preset != .custom {
        EndpointRow(target: .speech(preset), draft: endpoint, coordinator: coordinator,
                    title: L("接口地址", "Base URL"), detail: L("留空使用默认地址", "Leave blank for default"),
                    placeholder: preset.defaultBaseURL)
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
    PriceOverrideRow(coordinator: coordinator, unit: .hour)
  }

  // MARK: Bindings & helpers

  private var cloudProviderBinding: Binding<ASRProviderKind> {
    Binding(
      get: { settings.asrProvider.isLocal ? .doubao : settings.asrProvider },
      set: { kind in
        endpoint.flush(coordinator)
        resetTestState()
        coordinator.updateSettings { $0.asrProvider = kind }
      }
    )
  }

  private var openAIPresetBinding: Binding<OpenAIASRPreset> {
    Binding(
      get: { settings.openAIASRPreset },
      set: { newPreset in
        guard newPreset != settings.openAIASRPreset else { return }
        resetTestState()
        endpoint.select(newPreset, in: coordinator)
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
    probe.cancel()
    result = nil
  }

  private func runTest() {
    result = nil
    probe.run(.speech, draft: endpoint, store: coordinator) { snap -> Result<String, Error> in
      switch snap.asrProvider {
      case .doubao:
        return await DoubaoASRSession.testConnection(settings: snap)
      case .dashscopeRealtime:
        return await DashScopeRealtimeASRSession.testConnection(settings: snap)
      case .openAICompatible:
        return await OpenAICompatibleASRSession.testConnection(settings: snap)
      case .qwenMLX, .appleSpeech:
        return .failure(NSError(
          domain: "ASRTest",
          code: -1,
          userInfo: [NSLocalizedDescriptionKey: L("本地模型无需连接测试", "On-device models do not require a connection test")]
        ))
      }
    } completion: { r in
      switch r {
      case .success(let msg): result = (true, msg)
      case .failure(let err): result = (false, err.localizedDescription)
      }
    }
  }
}

// MARK: - On-Device ASR (Apple Dictation + MLX Qwen3-ASR & Whisper)

enum LocalModelPolicy {
  enum RowState { case uninstalling, installing, installed, available }

  static func row(installed: Bool, installing: Bool, uninstalling: Bool) -> RowState {
    if uninstalling { return .uninstalling }
    if installing { return .installing }
    return installed ? .installed : .available
  }

  static func canActivateDownload(_ settings: AppSettings, busy: Bool, hasActiveModel: Bool) -> Bool {
    settings.dictationEnabled && settings.asrProvider.isLocal && !busy && !hasActiveModel
  }

  static func afterRemoval(_ id: String, from settings: AppSettings, installed: [String], appleAvailable: Bool)
    -> (provider: ASRProviderKind, model: String)? {
    guard settings.asrProvider == .qwenMLX, settings.qwenModelID == id else { return nil }
    if let model = installed.first(where: { $0 != id }) { return (.qwenMLX, model) }
    return appleAvailable ? (.appleSpeech, settings.qwenModelID) : nil
  }
}

private struct LocalASRSettings: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var modelManager = QwenLocalModelManager.shared
  @ObservedObject private var appleSpeech = AppleSpeechModelManager.shared
  @State private var pendingUninstall: QwenModelOption?

  private var settings: AppSettings { coordinator.settings }
  private var isAppleActive: Bool { settings.asrProvider == .appleSpeech }
  private var selectedModelID: String { settings.qwenModelID }
  private var selectedAppleLocale: String { settings.appleSpeechLocale.isEmpty ? "zh_CN" : settings.appleSpeechLocale }

  private var busy: Bool { coordinator.isRecording || coordinator.isProcessing }

  private var hasInstalledActiveLocalEngine: Bool {
    let current = coordinator.settings
    switch current.asrProvider {
    case .appleSpeech:
      let locale = current.appleSpeechLocale.isEmpty ? "zh_CN" : current.appleSpeechLocale
      return appleSpeech.isOSSupported && appleSpeech.isInstalled(locale)
    case .qwenMLX:
      return modelManager.isInstalled(current.qwenModelID)
    default:
      return false
    }
  }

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
                guard LocalModelPolicy.canActivateDownload(settings, busy: busy, hasActiveModel: hasInstalledActiveLocalEngine) else { return }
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
            availability: modelManager.state(of: option.id),
            installedSize: modelManager.installedSizeString(for: option.id),
            isInstallingThis: modelManager.activeInstallModelID == option.id,
            isUninstallingThis: modelManager.isUninstalling(option.id),
            isBusyElsewhere: modelManager.activeInstallModelID != nil && modelManager.activeInstallModelID != option.id,
            installPhase: modelManager.installPhase,
            installProgress: modelManager.installProgress,
            onSelect: {
              guard !busy, modelManager.isInstalled(option.id) else { return }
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
                guard LocalModelPolicy.canActivateDownload(settings, busy: busy, hasActiveModel: hasInstalledActiveLocalEngine) else { return }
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
      let needsDownloadRow = !appleSpeech.isInstalled(selectedAppleLocale) || appleSpeech.activeInstallLocaleID != nil
      FormSection(
        L("识别语言", "Language"),
        footer: needsDownloadRow ? nil : L("语言包与内存由 macOS 自动管理。", "Language packs and memory are managed automatically by macOS.")
      ) {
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
          if needsDownloadRow {
            RowDivider()
            SettingRow(
              title: L("语言包", "Language Pack"),
              detail: appleRuntimeDetail
            ) {
              if appleSpeech.activeInstallLocaleID != nil {
                Button(L("取消", "Cancel")) {
                  appleSpeech.cancelInstall()
                }
                .controlSize(.small)
              } else {
                Button(L("下载语言包", "Download")) {
                  appleSpeech.install(localeID: selectedAppleLocale)
                }
                .controlSize(.small)
              }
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
              .disabled(busy)
            } else if modelManager.isInstalled(selectedModelID) {
              StatusPill(text: L("已就绪", "Ready"), color: .ok, symbol: "checkmark")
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
        guard let opt = pendingUninstall, !busy else { return }
        pendingUninstall = nil
        modelManager.uninstall(modelID: opt.id)
        guard modelManager.isUninstalling(opt.id) else { return }
        let installed = QwenModelOption.catalog.map(\.id).filter(modelManager.isInstalled)
        if let fallback = LocalModelPolicy.afterRemoval(opt.id, from: settings, installed: installed,
                                                       appleAvailable: appleSpeech.isOSSupported && appleSpeech.isInstalled(selectedAppleLocale)) {
          coordinator.updateSettings {
            $0.asrProvider = fallback.provider
            $0.qwenModelID = fallback.model
          }
        }
      }
      .disabled(busy)
    } message: {
      Text(L("将删除此模型的本地文件。删除最后一个模型时，运行环境也会一并移除。",
             "Deletes the model files and removes the runtime if this is the last model."))
    }
  }

  private var localStorageTrailing: String {
    if modelManager.totalDiskBytes > 0 {
      let size = QwenLocalModelManager.formatBytes(modelManager.totalDiskBytes)
      if !QwenModelOption.catalog.contains(where: { modelManager.state(of: $0.id) != .missing }) {
        return L("本地文件 · \(size)", "Local files · \(size)")
      }
      return L("模型与运行环境 · \(size)", "Models & runtime · \(size)")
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
      return modelManager.installPhase
    }
    if modelManager.workerLoaded {
      return L("模型已加载至内存", "Model loaded in memory")
    }
    switch modelManager.state(of: selectedModelID) {
    case .ready: return L("已安装，当前未占用内存", "Installed · Not using memory")
    case .downloaded: return L("完成安装后即可离线使用", "Finish setup to use the downloaded model")
    case .incomplete: return L("修复模型后即可离线使用", "Repair the model to use it offline")
    case .missing: return L("安装任意模型即可离线使用", "Install a model to dictate offline")
    }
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

struct QwenModelRow: View {
  let option: QwenModelOption
  let isSelected: Bool
  let availability: LocalModelState
  private var isInstalled: Bool { availability == .ready }
  let installedSize: String?
  let isInstallingThis: Bool
  let isUninstallingThis: Bool
  let isBusyElsewhere: Bool
  let installPhase: String
  let installProgress: Double?
  let onSelect: () -> Void
  let onInstall: () -> Void
  let onCancel: () -> Void
  let onUninstall: () -> Void

  var body: some View {
    let state = LocalModelPolicy.row(installed: isInstalled, installing: isInstallingThis, uninstalling: isUninstallingThis)
    HStack(alignment: .center, spacing: 12) {
      if state == .installed {
        Button(action: onSelect) {
          rowInfo
        }
        .buttonStyle(.plain)
      } else {
        rowInfo
      }

      if state == .installing {
        Button(L("取消", "Cancel"), action: onCancel)
          .controlSize(.small)
      } else if state == .uninstalling {
        HStack(spacing: 6) {
          ProgressView().controlSize(.mini)
          Button(L("正在删除…", "Deleting…")) {}
            .controlSize(.small)
            .disabled(true)
        }
      } else {
        HStack(spacing: 8) {
          if isInstalled {
            StatusPill(
              text: isSelected ? L("使用中", "Active") : availability.actionTitle,
              color: isSelected ? .ok : .secondary,
              symbol: isSelected ? "checkmark" : nil
            )
          } else {
            Button(availability.actionTitle, action: onInstall).disabled(isBusyElsewhere)
          }
          if availability != .missing {
            Button(L("删除", "Delete"), action: onUninstall)
          }
        }
        .controlSize(.small)
      }
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 12)
    .frame(minHeight: 58)
  }

  private var detail: String {
    switch availability {
    case .incomplete: L("本地文件不完整", "Incomplete model files")
    case .downloaded: L("已下载", "Downloaded") + " · " + (installedSize ?? option.estimatedSize)
    default: "\(option.spec) · \(installedSize ?? option.estimatedSize)"
    }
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
          Text(detail)
            .font(.rowDetail)
            .foregroundStyle(.secondary)
        }
      }
      Spacer(minLength: 8)
    }
    .contentShape(Rectangle())
  }
}
