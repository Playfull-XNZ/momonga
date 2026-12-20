import SwiftUI

struct PolishPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  let nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @State private var endpoint = EndpointDraft()

  private var settings: AppSettings { coordinator.settings }
  private var isRaw: Bool { settings.polishMode == .raw }
  private var isASRBuiltIn: Bool { settings.llmProvider == .asrBuiltIn }

  var body: some View {
    DictationSettingsPage(
      coordinator: coordinator, nav: nav, page: .polish,
      subtitle: L("填入前自动整理口语与标点", "Clean up speech and punctuation before inserting")
    ) {
      FormSection(
        L("模式", "Mode"),
        footer: isRaw
          ? L("直接输出语音识别原文，不经 AI 处理，不向整理服务发送文本。", "Inserts the raw transcript directly without AI processing or uploading text.")
          : nil
      ) {
        ChoiceTileRow {
          ForEach(PolishMode.allCases) { mode in
            ChoiceTile(
              symbol: mode.symbol,
              title: mode.shortTitle,
              caption: mode.caption,
              selected: settings.polishMode == mode
            ) {
              endpoint.flush(coordinator)
              coordinator.updateSettings { $0.switchPolishMode(to: mode) }
            }
          }
        }
      }

      if !isRaw {
        PolishModelSection(coordinator: coordinator, endpoint: endpoint)

        if !isASRBuiltIn {
          PromptSection(coordinator: coordinator, nav: nav, endpoint: endpoint)
          PolishTester(coordinator: coordinator, endpoint: endpoint)
        }
      }
    }
    .animation(.snappy(duration: 0.22), value: settings.polishMode)
    .animation(.snappy(duration: 0.22), value: settings.llmProvider)
  }
}

// MARK: - Model Configuration

private struct PolishModelSection: View {
  @ObservedObject var coordinator: DictationCoordinator
  let endpoint: EndpointDraft
  @ObservedObject private var openAIOAuth = OpenAIOAuthManager.shared

  @State private var showAdvanced = false
  @State private var ollamaModels: [String] = []
  @State private var fetchingOllama = false
  @State private var ollamaNotice: String?
  @State private var ollamaFetchToken = UUID()
  @State private var appleIntelligenceStatus = AppleIntelligenceStatus(
    isAvailable: false,
    canOpenSettings: false,
    summary: "",
    detail: "",
    supportsChinese: false
  )

  private var settings: AppSettings { coordinator.settings }
  private var preset: LLMProviderPreset { settings.llmProvider }
  private var isOpenAIOAuth: Bool { preset == .openai && settings.openAIAuthMode == .chatGPTOAuth }

  var body: some View {
    FormSection(
      title: L("\(settings.polishMode.shortTitle)模式 · 模型", "\(settings.polishMode.shortTitle) Mode · Model"),
      footer: sectionFooter
    ) {
      Text(PricingCatalog.llmReferencePriceLabel(settings: settings))
        .font(.rowDetail)
        .foregroundStyle(.tertiary)
        .monospacedDigit()
    } content: {
      Card {
        FieldRow(title: L("服务商", "Provider"), controlWidth: 230) {
          Picker("", selection: providerBinding) {
            if settings.asrProvider == .doubao || settings.llmProvider == .asrBuiltIn {
              Text(LLMProviderPreset.asrBuiltIn.displayName).tag(LLMProviderPreset.asrBuiltIn)
              Divider()
            }
            Text(LLMProviderPreset.appleIntelligence.displayName).tag(LLMProviderPreset.appleIntelligence)
            Text(LLMProviderPreset.ollama.displayName).tag(LLMProviderPreset.ollama)
            Divider()
            ForEach([LLMProviderPreset.openai, .deepseek, .dashscope, .gemini, .volcArk, .openrouter, .custom]) { item in
              Text(item.displayName).tag(item)
            }
          }
          .labelsHidden()
        }

        RowDivider()

        if preset == .asrBuiltIn {
          asrBuiltInStatusRow
        } else if preset == .appleIntelligence {
          SettingRow(
            title: L("系统状态", "System Status"),
            detail: appleIntelligenceStatus.detail
          ) {
            HStack(spacing: 8) {
              if appleIntelligenceStatus.isAvailable {
                StatusPill(text: appleIntelligenceStatus.summary, color: .ok, symbol: "checkmark")
              } else {
                StatusPill(text: appleIntelligenceStatus.summary, color: .warn, symbol: "exclamationmark")
                if appleIntelligenceStatus.canOpenSettings {
                  Button(L("打开系统设置", "Open System Settings")) {
                    SystemLinks.openAppleIntelligenceSettings()
                  }
                  .controlSize(.small)
                }
              }
            }
          }
        } else {
          if preset == .openai {
            FieldRow(title: L("认证方式", "Authentication"), controlWidth: 264) {
              SegmentedControl(
                selection: coordinator.binding(\.openAIAuthMode),
                options: [
                  SegmentOption(.apiKey, "API Key"),
                  SegmentOption(.chatGPTOAuth, L("ChatGPT 账号", "ChatGPT Account")),
                ],
                size: .compact,
                distribution: .fill
              )
            }

            RowDivider()

            if settings.openAIAuthMode == .chatGPTOAuth {
              openAIOAuthRow
            } else {
              FieldRow(title: "API Key", detail: apiKeyDetail) {
                SecretField(placeholder: "sk-…", account: settings.polishAccount)
                  .id(settings.polishAccount)
              }
            }

            RowDivider()
          }

          ModelRows(
            model: modelBinding, options: preset == .custom ? [] : effectiveModelOptions,
            placeholder: preset.defaultModel.isEmpty || preset == .custom ? L("输入模型名称", "Enter model name") : preset.defaultModel,
            detail: modelRowDetail, width: 256, onPick: { ollamaNotice = nil }
          ) {
            if preset == .ollama {
              ToolbarIconButton(
                symbol: "arrow.clockwise",
                help: L("刷新 Ollama 模型列表", "Refresh Ollama models"),
                size: .compact,
                isBusy: fetchingOllama
              ) {
                endpoint.flush(coordinator)
                refreshOllamaModels(silent: false)
              }
              .disabled(fetchingOllama)
            } else if preset == .openai && settings.openAIAuthMode == .chatGPTOAuth && openAIOAuth.isSignedIn {
              ToolbarIconButton(
                symbol: "arrow.clockwise",
                help: L("刷新 ChatGPT 可用模型列表", "Refresh ChatGPT models"),
                size: .compact,
                isBusy: openAIOAuth.isFetchingModels
              ) {
                Task { await openAIOAuth.refreshModels(silent: false) }
              }
              .disabled(openAIOAuth.isFetchingModels)
            }
          }
          .id([preset.rawValue, settings.openAIAuthMode.rawValue])

          if preset != .openai {
            RowDivider()
            if preset != .ollama {
              FieldRow(title: "API Key", detail: apiKeyDetail) {
                SecretField(placeholder: "sk-…", account: settings.polishAccount)
                  .id(settings.polishAccount)
              }
            }
            if preset == .ollama || preset == .custom {
              if preset == .custom { RowDivider() }
              EndpointRow(target: .polish(preset, settings.polishMode), draft: endpoint, coordinator: coordinator,
                          title: preset == .ollama ? L("服务地址", "Server URL") : L("接口地址", "Base URL"),
                          placeholder: preset == .ollama ? "http://localhost:11434/v1" : "https://api.openai.com/v1")
            }
          }
        }

        if preset != .asrBuiltIn && !isOpenAIOAuth {
          ProviderAdvancedRows(expanded: $showAdvanced) { advancedRows }
        }
      }
    }
    .onChange(of: settings.polishMode) { _, _ in endpoint.cancel() }
    .onChange(of: settings.llmBaseURL) { _, _ in endpoint.cancelIfStale(settings) }
    .onChange(of: settings.dictationEnabled, initial: true) { _, enabled in
      if preset == .appleIntelligence {
        appleIntelligenceStatus = AIPolishService.appleIntelligenceStatus()
      }
      guard enabled else {
        endpoint.cancel()
        return
      }
      if isOpenAIOAuth {
        openAIOAuth.reloadFromKeychainIfNeeded()
      }
      if preset == .ollama && ollamaModels.isEmpty {
        refreshOllamaModels(silent: true)
      }
      if isOpenAIOAuth && openAIOAuth.isSignedIn && openAIOAuth.availableModels.isEmpty {
        Task { await openAIOAuth.refreshModels(silent: true) }
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      if settings.dictationEnabled && isOpenAIOAuth {
        openAIOAuth.reloadFromKeychainIfNeeded()
      }
      if preset == .appleIntelligence {
        appleIntelligenceStatus = AIPolishService.appleIntelligenceStatus()
      }
    }
    .onChange(of: settings.llmProvider) { _, newValue in
      endpoint.cancel()
      if newValue == .appleIntelligence {
        appleIntelligenceStatus = AIPolishService.appleIntelligenceStatus()
      }
      guard settings.dictationEnabled else { return }
      ollamaNotice = nil
      if newValue == .ollama {
        refreshOllamaModels(silent: true)
      } else if newValue == .openai && settings.openAIAuthMode == .chatGPTOAuth {
        openAIOAuth.reloadFromKeychainIfNeeded()
      }
    }
    .onChange(of: settings.openAIAuthMode) { _, newMode in
      endpoint.cancel()
      guard settings.dictationEnabled else { return }
      if preset == .openai && newMode == .chatGPTOAuth {
        openAIOAuth.reloadFromKeychainIfNeeded()
        if openAIOAuth.isSignedIn && openAIOAuth.availableModels.isEmpty {
          Task { await openAIOAuth.refreshModels(silent: true) }
        }
      }
    }
    .onDisappear {
      endpoint.flush(coordinator)
      guard settings.dictationEnabled else { return }
      if preset != .custom && preset != .asrBuiltIn && preset != .appleIntelligence && settings.llmModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        let fallback = effectiveModelOptions.first ?? preset.defaultModel
        if !fallback.isEmpty {
          coordinator.updateSettings { $0.llmModel = fallback }
        }
      }
    }
  }

  @ViewBuilder private var openAIOAuthRow: some View {
    VStack(alignment: .leading, spacing: 0) {
      SettingRow(
        title: L("ChatGPT 账号", "ChatGPT Account"),
        detail: openAIOAuthDetail
      ) {
        if openAIOAuth.isSigningIn {
          HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Button(L("取消", "Cancel")) { openAIOAuth.cancelSignIn() }
              .controlSize(.small)
          }
        } else if openAIOAuth.isSignedIn {
          HStack(spacing: 8) {
            StatusPill(text: L("已登录", "Signed In"), color: .ok, symbol: "checkmark")
            Button(L("退出登录", "Sign Out")) { openAIOAuth.signOut() }
              .controlSize(.small)
          }
        } else {
          Button(L("使用 ChatGPT 登录", "Sign In with ChatGPT")) {
            openAIOAuth.startSignIn()
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        }
      }

      if let err = openAIOAuth.lastError, !err.isEmpty {
        RowDivider(leading: Metrics.rowInset)
        ResultLine(ok: false, text: err)
          .padding(.horizontal, Metrics.rowInset)
          .padding(.vertical, 8)
      }
    }
  }

  private var openAIOAuthDetail: String {
    if openAIOAuth.isSigningIn {
      return L("请在浏览器中完成登录，授权后自动返回", "Complete sign-in in your browser to continue")
    }
    if let session = openAIOAuth.session {
      return L("\(session.accountLabel) · 已存于系统钥匙串", "\(session.accountLabel) · Stored in Keychain")
    }
    return L("使用 ChatGPT Plus / Pro 订阅额度，无需 API Key", "Use your ChatGPT Plus / Pro plan — no API key needed")
  }

  @ViewBuilder private var asrBuiltInStatusRow: some View {
    if settings.asrProvider != .doubao {
      SettingRow(
        title: L("可用状态", "Status"),
        detail: L(
          "当前识别引擎为 \(settings.activeASRDisplayName)，需先切换为豆包语音",
          "Current engine is \(settings.activeASRDisplayName). Switch to Doubao Speech first."
        )
      ) {
        StatusPill(text: L("需豆包语音", "Doubao Required"), color: .warn, symbol: "exclamationmark")
      }
    } else {
      SettingRow(
        title: L("可用状态", "Status"),
        detail: L("由豆包语音在转写过程中同步去除语气词，无额外延迟", "Removes filler words during transcription with zero added latency")
      ) {
        StatusPill(text: L("已就绪", "Ready"), color: .ok, symbol: "checkmark")
      }
    }
  }

  @ViewBuilder private var advancedRows: some View {
    if preset != .custom && preset != .ollama && preset != .appleIntelligence && !isOpenAIOAuth {
      EndpointRow(target: .polish(preset, settings.polishMode), draft: endpoint, coordinator: coordinator,
                  title: L("接口地址", "Base URL"), detail: L("留空使用默认地址", "Leave blank for default"),
                  placeholder: preset.defaultBaseURL)
      RowDivider()
    }

    if !isOpenAIOAuth {
      FieldRow(title: L("温度", "Temperature"), detail: L("数值越低，结果越贴近原始表述", "Lower values stay closer to the original wording")) {
        HStack(spacing: 12) {
          Slider(value: Binding(
            get: { settings.llmTemperature },
            set: { v in
              let snapped = (v * 20).rounded() / 20
              coordinator.updateSettings { $0.llmTemperature = snapped }
            }
          ), in: 0...1)
          .controlSize(.small)
          Text(settings.llmTemperature, format: .number.precision(.fractionLength(2)))
            .font(.system(size: 12.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(width: 34, alignment: .trailing)
        }
      }
    }

    if preset != .appleIntelligence && !isOpenAIOAuth {
      RowDivider()
      PriceOverrideRow(coordinator: coordinator, unit: .tokens)
    }
  }

  // MARK: Helpers & bindings

  private var sectionFooter: String {
    if preset == .asrBuiltIn {
      return L("仅支持轻度模式，随豆包语音同步整理；各模式配置独立保存。", "Available in Light mode only, handled by Doubao Speech. Each mode saves its own configuration.")
    }
    if preset == .appleIntelligence {
      return L(
        "在本机运行，转写文本不上传；各模式配置独立保存，整理失败时保留原文。",
        "Runs on-device with no data uploaded. Each mode saves its own settings; falls back to raw text on error."
      )
    }
    if preset == .openai && settings.openAIAuthMode == .chatGPTOAuth {
      return L(
        "转写文本发送至 OpenAI (api.openai.com)，不留存于云端对话历史；可在 ChatGPT 设置中管理授权。各模式配置独立保存。",
        "Transcripts are sent to OpenAI (api.openai.com) and excluded from cloud chat history. Manage access in ChatGPT settings. Each mode saves its own configuration."
      )
    }
    if preset == .ollama && ServiceEndpoint(settings.effectiveLLMBaseURL) == nil {
      return L("当前服务地址无效，请检查后重试。", "The current server URL is invalid. Check the address and try again.")
    }
    if settings.isLocalPolish {
      return L("转写文本仅在本机处理；各模式配置独立保存，整理失败时保留原文。", "Transcripts stay on this Mac. Each mode saves its own configuration; falls back to raw text on error.")
    }
    return L(
      "转写文本将发送至 \(settings.transcriptDestinationDisplay)；各模式配置独立保存，整理失败时保留原文。",
      "Transcripts are sent to \(settings.transcriptDestinationDisplay). Each mode saves its own configuration; falls back to raw text on error."
    )
  }

  private var apiKeyDetail: String {
    switch preset {
    case .dashscope: return L("与百炼识别共用此密钥", "Shared with DashScope")
    case .custom: return L("本地服务可留空", "Optional for local servers")
    default: return L("保存在系统钥匙串", "Stored in macOS Keychain")
    }
  }

  private var modelRowDetail: String? {
    if preset == .ollama {
      if let ollamaNotice { return ollamaNotice }
      if !ollamaModels.isEmpty {
        let count = ollamaModels.count
        return settings.isLocalPolish
          ? L("已发现 \(count) 个本地模型", count == 1 ? "1 local model found" : "\(count) local models found")
          : L("已发现 \(count) 个可用模型", count == 1 ? "1 model found" : "\(count) models found")
      }
    } else if preset == .openai && settings.openAIAuthMode == .chatGPTOAuth && !openAIOAuth.availableModels.isEmpty {
      let count = openAIOAuth.availableModels.count
      return L("已同步 \(count) 个可用模型", count == 1 ? "1 available model synced" : "\(count) available models synced")
    }
    return nil
  }

  private var effectiveModelOptions: [String] {
    if preset == .openai && settings.openAIAuthMode == .chatGPTOAuth && !openAIOAuth.availableModels.isEmpty {
      return openAIOAuth.availableModels
    }
    if preset == .ollama {
      var merged = ollamaModels
      for m in preset.recommendedModels where !merged.contains(m) {
        merged.append(m)
      }
      return merged
    }
    return preset.recommendedModels
  }

  private var providerBinding: Binding<LLMProviderPreset> {
    Binding(
      get: { settings.llmProvider },
      set: { newPreset in
        endpoint.select(newPreset, in: coordinator)
      }
    )
  }

  private var modelBinding: Binding<String> {
    Binding(
      get: { settings.llmModel },
      set: { value in
        coordinator.updateSettings { s in
          s.llmModel = value
          let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty {
            s.llmProviderModels[s.llmProvider.rawValue] = trimmed
          }
        }
      }
    )
  }

  private func refreshOllamaModels(silent: Bool) {
    let token = UUID()
    ollamaFetchToken = token
    let baseURL = settings.effectiveLLMBaseURL
    let isLocal = ServiceEndpoint(baseURL)?.isLoopback == true
    if !silent {
      fetchingOllama = true
      ollamaNotice = nil
    }
    Task {
      let res = await AIPolishService.fetchOllamaModels(baseURL: baseURL)
      guard ollamaFetchToken == token else { return }
      fetchingOllama = false
      switch res {
      case .success(let models):
        ollamaModels = models
        if !silent {
          ollamaNotice = models.isEmpty
            ? (isLocal ? L("已连接 Ollama，但未找到本地模型", "Connected to Ollama, but no local models found") : L("已连接 Ollama，但未找到可用模型", "Connected to Ollama, but no models found"))
            : (isLocal ? L("已发现 \(models.count) 个本地模型", models.count == 1 ? "1 local model found" : "\(models.count) local models found") : L("已发现 \(models.count) 个可用模型", models.count == 1 ? "1 model found" : "\(models.count) models found"))
        }
      case .failure(let err):
        if !silent {
          ollamaNotice = L("获取模型列表失败：\(err.localizedDescription)", "Failed to fetch models: \(err.localizedDescription)")
        }
      }
    }
  }
}

// MARK: - Prompt

private struct PromptSection: View {
  @ObservedObject var coordinator: DictationCoordinator
  let nav: NavigationModel
  let endpoint: EndpointDraft
  @State private var showBuiltIn = false
  @State private var confirmOverwritePrompt = false
  @State private var confirmResetTemplate = false

  private var mode: PolishMode { coordinator.settings.polishMode }

  private var builtInPrompt: String {
    mode == .smart ? AppSettings.defaultSmartPrompt : AppSettings.defaultLightPrompt
  }

  private var hasCustomPromptEdits: Bool {
    let current = coordinator.settings.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !current.isEmpty else { return false }
    return current != AppSettings.defaultLightPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
      && current != AppSettings.defaultSmartPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var body: some View {
    let usesVocab = coordinator.settings.isLocalPolish || coordinator.settings.allowCloudVocabulary
    VStack(alignment: .leading, spacing: 6) {
      FormSection(
        title: L("风格与提示词", "Style & Prompt"),
        footer: usesVocab
          ? L("个人词典用于提供拼写参考。", "Personal Dictionary terms are used as spelling hints.")
          : nil
      ) {
      if mode == .custom {
        Button(L("恢复默认模板", "Reset to Default")) {
          if hasCustomPromptEdits {
            confirmResetTemplate = true
          } else {
            coordinator.updateSettings { $0.customSystemPrompt = AppSettings.defaultLightPrompt }
          }
        }
        .buttonStyle(.plain)
        .font(.rowDetail)
        .foregroundStyle(Color.accentColor)
      } else {
        Button(L("自定义提示词", "Customize Prompt")) {
          if hasCustomPromptEdits {
            confirmOverwritePrompt = true
          } else {
            endpoint.flush(coordinator)
            let base = builtInPrompt
            coordinator.updateSettings {
              $0.customSystemPrompt = base
              $0.switchPolishMode(to: .custom)
            }
          }
        }
        .buttonStyle(.plain)
        .font(.rowDetail)
        .foregroundStyle(Color.accentColor)
      }
    } content: {
      Card {
        ToggleRow(
          title: L("按应用调整风格", "Adapt to Active App"),
          detail: mode == .custom
            ? L("自定义模式下不启用场景适配", "Disabled in Custom mode")
            : L("聊天应用省略句末句号，代码工具保留半角符号", "Omit trailing periods in chat apps; preserve ASCII punctuation in code editors"),
          icon: "app.badge.checkmark",
          isOn: coordinator.binding(\.contextAwarePolish)
        )
        .opacity(mode == .custom ? 0.55 : 1)
        .disabled(mode == .custom)

        RowDivider(leading: mode == .custom ? 0 : 54)

        if mode == .custom {
          TextEditor(text: coordinator.binding(\.customSystemPrompt))
            .font(.system(size: 12.5))
            .lineSpacing(3)
            .scrollContentBackground(.hidden)
            .frame(minHeight: 196)
            .padding(.horizontal, 11)
            .padding(.vertical, 12)
        } else {
          Button {
            withAnimation(.snappy(duration: 0.24)) { showBuiltIn.toggle() }
          } label: {
            HStack(spacing: 12) {
              RowIcon(symbol: "text.alignleft")
              VStack(alignment: .leading, spacing: 2) {
                Text(mode == .smart ? L("智能整理提示词", "Smart Polish Prompt") : L("轻度整理提示词", "Light Polish Prompt"))
                  .font(.rowTitle)
                  .foregroundStyle(.primary)
                Text(showBuiltIn ? L("收起", "Hide") : L("查看内置提示词", "View built-in prompt"))
                  .font(.rowDetail)
                  .foregroundStyle(.secondary)
              }
              Spacer()
              Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(showBuiltIn ? 180 : 0))
            }
            .padding(.horizontal, Metrics.rowInset)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)

          if showBuiltIn {
            RowDivider(leading: 0)
            Text(builtInPrompt)
              .font(.system(size: 12.5))
              .lineSpacing(4)
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
              .padding(16)
              .frame(maxWidth: .infinity, alignment: .leading)
              .transition(.opacity)
          }
        }
      }
      }
      if !usesVocab {
        HStack(spacing: 6) {
          Text(L("未向云端整理服务发送个人词典。", "Personal Dictionary terms are excluded from cloud polish."))
            .font(.rowDetail)
            .foregroundStyle(.secondary)
          Button(L("前往个人词典", "Open Personal Dictionary")) {
            nav.selection = .dictionary
          }
          .buttonStyle(.plain)
          .font(.rowDetail)
          .foregroundStyle(Color.accentColor)
        }
        .padding(.horizontal, 4)
      }
    }
    .alert(L("覆盖现有自定义提示词？", "Replace Custom Prompt?"), isPresented: $confirmOverwritePrompt) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("覆盖并编辑", "Replace"), role: .destructive) {
        endpoint.flush(coordinator)
        let base = builtInPrompt
        coordinator.updateSettings {
          $0.customSystemPrompt = base
          $0.switchPolishMode(to: .custom)
        }
      }
    } message: {
      Text(L("此操作将使用当前内置提示词覆盖已编辑的自定义内容。", "This replaces your custom prompt edits with the built-in prompt."))
    }
    .alert(L("恢复默认提示词模板？", "Reset Custom Prompt to Default?"), isPresented: $confirmResetTemplate) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Reset"), role: .destructive) {
        coordinator.updateSettings { $0.customSystemPrompt = AppSettings.defaultLightPrompt }
      }
    } message: {
      Text(L("此操作将放弃当前的自定义修改，并恢复为默认轻度整理模板。", "This discards your custom prompt edits and restores the default template."))
    }
  }
}

// MARK: - Live test drawer

private struct PolishTester: View {
  @ObservedObject var coordinator: DictationCoordinator
  let endpoint: EndpointDraft
  @State private var expanded = false
  @State private var input = L(
    "呃 那个我觉得今天这个会议讨论的方案 就是说 能不能先做个简单版本试试看",
    "Um so I think for today's meeting proposal, like, can we start with a simpler prototype first"
  )
  @State private var output: String?
  @State private var note: String?
  @State private var elapsedMs: Int?
  @State private var usage: LLMUsage?
  @State private var probe = EndpointProbe()
  @FocusState private var editorFocused: Bool

  var body: some View {
    FormSection(L("效果测试", "Live Test")) {
      Card {
        Button {
          withAnimation(.snappy(duration: 0.25)) { expanded.toggle() }
        } label: {
          HStack(spacing: 12) {
            RowIcon(symbol: "text.badge.checkmark")
            VStack(alignment: .leading, spacing: 2) {
              Text(L("测试当前整理效果", "Test AI Polish")).font(.rowTitle)
              Text(L("使用当前模型与提示词预览输出", "Preview output with the current model and prompt")).font(.rowDetail).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.down")
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(.tertiary)
              .rotationEffect(.degrees(expanded ? 180 : 0))
          }
          .padding(.horizontal, Metrics.rowInset)
          .frame(minHeight: 54)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if expanded {
          RowDivider(leading: 0)
          VStack(alignment: .leading, spacing: 12) {
            TextEditor(text: $input)
              .font(.system(size: 13))
              .lineSpacing(3)
              .scrollContentBackground(.hidden)
              .focused($editorFocused)
              .frame(height: 64)
              .padding(.horizontal, 6)
              .padding(.vertical, 6)
              .editorChrome(focused: editorFocused)

            if let output {
              VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                  Image(systemName: "sparkles").font(.system(size: 11, weight: .medium))
                  Text(L("整理结果", "Result")).font(.system(size: 11.5, weight: .semibold))
                  Spacer()
                  if !resultMetricsSummary.isEmpty {
                    Text(resultMetricsSummary)
                      .font(.system(size: 11))
                      .monospacedDigit()
                  }
                }
                .foregroundStyle(.secondary)
                Text(output)
                  .font(.system(size: 13.5))
                  .lineSpacing(3)
                  .textSelection(.enabled)
                  .fixedSize(horizontal: false, vertical: true)
              }
              .padding(14)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.accentColor.opacity(0.06)))
              .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 0.5))
            }

            HStack(spacing: 10) {
              if let note { ResultLine(ok: false, text: note) }
              Spacer(minLength: 8)
              if probe.running { ProgressView().controlSize(.small) }
              Button(L("开始整理", "Polish")) { run() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(probe.running || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
          }
          .padding(Metrics.rowInset)
          .transition(.opacity)
        }
      }
    }
    .onChange(of: coordinator.settings.polishMode) { _, _ in invalidateTest() }
    .onChange(of: coordinator.settings.llmProvider) { _, _ in invalidateTest() }
    .onChange(of: coordinator.settings.llmModel) { _, _ in invalidateTest() }
    .onChange(of: coordinator.settings.openAIAuthMode) { _, _ in invalidateTest() }
    .onChange(of: coordinator.settings.llmBaseURL) { _, newValue in
      if probe.changed(to: newValue) {
        invalidateTest()
      }
    }
    .onChange(of: coordinator.settings.dictationEnabled) { _, enabled in
      if !enabled { invalidateTest() }
    }
    .onDisappear { invalidateTest() }
  }

  private func invalidateTest() {
    probe.cancel()
    output = nil
    note = nil
    elapsedMs = nil
    usage = nil
  }

  private var resultMetricsSummary: String {
    var parts: [String] = []
    if let elapsedMs {
      parts.append("\(elapsedMs) ms")
    }
    if let usage {
      let prefix = usage.isEstimatedTokens ? "~" : ""
      parts.append(L(
        "\(prefix)\(usage.promptTokens)+\(usage.completionTokens) Token",
        "\(prefix)\(usage.promptTokens)+\(usage.completionTokens) tokens"
      ))
      if let costText = formattedCost(for: usage) {
        parts.append(costText)
      }
    }
    return parts.joined(separator: " · ")
  }

  private func formattedCost(for usage: LLMUsage) -> String? {
    let targetCurrency = coordinator.settings.displayCurrency
    if usage.accuracy == .subscription {
      return L("订阅额度", "Subscription")
    }
    if usage.providerID == LLMProviderPreset.appleIntelligence.rawValue {
      return L("本机 · 免费", "On-Device · Free")
    }
    if usage.providerID == LLMProviderPreset.ollama.rawValue && usage.costMicros == 0 && usage.accuracy == .exact {
      return coordinator.settings.isLocalPolish ? L("本地 · 免费", "Local · Free") : L("免费", "Free")
    }
    if usage.costMicros == 0 && usage.accuracy == .exact {
      return L("免费", "Free")
    }
    let metrics = UsageMetrics(
      asr: nil,
      llm: usage,
      fxRateUSDToCNY: coordinator.settings.usdToCnyRate
    )
    if let micros = metrics.llmCostMicros(in: targetCurrency) {
      return PricingCatalog.formatCost(
        micros: micros,
        currency: targetCurrency,
        prefixApprox: usage.accuracy != .exact
      )
    }
    return nil
  }

  private func run() {
    invalidateTest()
    let text = input
    let started = Date()
    endpoint.flush(coordinator)
    let consent = coordinator.requestConsent
    probe.run(.polish, draft: endpoint, store: coordinator) { settings in
      await AIPolishService.polish(rawText: text, settings: settings, consent: consent)
    } completion: { r in
      elapsedMs = Int(Date().timeIntervalSince(started) * 1000)
      usage = r.usage
      if r.error == nil {
        withAnimation(.snappy) { output = r.text }
      } else {
        output = nil
      }
      note = r.error
    }
  }
}
