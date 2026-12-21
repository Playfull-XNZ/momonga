import AppKit
import SwiftUI

/// AI 整理: how much to clean up, the service that does it and what that service needs.
/// Each mode keeps its own service, so changing the mode never changes the user's choice.
struct PolishSection: View {
  @ObservedObject var coordinator: DictationCoordinator
  let endpoint: EndpointDraft
  @ObservedObject private var chatGPT = OpenAIOAuthManager.shared
  @ObservedObject private var usage = UsageStats.shared
  @State private var ollama = OllamaModels()
  @State private var intelligence: AppleIntelligenceStatus?
  @State private var confirmReset = false

  private var settings: AppSettings { coordinator.settings }

  var body: some View {
    let mode = settings.polishMode
    FormSection(L("AI 整理", "AI Polish"), footer: footer) {
      Card {
        FieldRow(title: L("整理方式", "Mode"), detail: mode.caption, controlWidth: 290) {
          SegmentedControl(
            selection: Binding(
              get: { coordinator.settings.polishMode },
              set: { mode in
                guard mode != coordinator.settings.polishMode else { return }
                endpoint.choose(in: coordinator) { $0.switchPolishMode(to: mode) }
              }
            ),
            options: PolishMode.allCases.map { SegmentOption($0, $0.shortTitle) },
            size: .compact,
            distribution: .fill
          )
        }
        if mode != .raw {
          RowDivider()
          FieldRow(title: L("整理服务", "Service"), controlWidth: 260) { servicePicker }
          serviceRows
          if mode == .custom { promptRows }
          RowDivider()
          Text(DictationUsage.polish(calls: usage.month().polishCalls.values.reduce(0, +)))
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .padding(.horizontal, Metrics.rowInset)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        }
      }
    }
    .onAppear { refresh(silent: true) }
    .onChange(of: settings.polishServiceChoice.id) { _, _ in
      endpoint.cancel()
      refresh(silent: true)
    }
    .onChange(of: settings.polishMode) { _, _ in endpoint.cancel() }
    .onChange(of: settings.llmBaseURL) { _, _ in endpoint.cancelIfStale(coordinator.settings) }
    .onChange(of: settings.dictationEnabled) { _, enabled in
      if enabled { refresh(silent: true) } else { endpoint.cancel() }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      refresh(silent: true)
    }
    .onDisappear {
      endpoint.flush(coordinator)
      let s = coordinator.settings
      // A service that needs a model never stays without one.
      guard s.dictationEnabled, s.polishMode != .raw,
            ![LLMProviderPreset.custom, .asrBuiltIn, .appleIntelligence].contains(s.llmProvider),
            s.llmModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
      let fallback = modelOptions.first ?? s.llmProvider.defaultModel
      if !fallback.isEmpty { coordinator.updateSettings { $0.llmModel = fallback } }
    }
    .alert(L("恢复默认提示词？", "Restore the Default Prompt?"), isPresented: $confirmReset) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Restore"), role: .destructive) {
        coordinator.updateSettings { $0.customSystemPrompt = AppSettings.defaultLightPrompt }
      }
    } message: {
      Text(L("你改过的提示词会被替换。", "Your edits to the prompt will be replaced."))
    }
  }

  // MARK: Service

  private var servicePicker: some View {
    let current = settings.polishServiceChoice
    // The built-in cleanup works only with Doubao recognition in 轻度.
    let builtIn = settings.asrProvider == .doubao && settings.polishMode == .light
    let shown = ServiceChoice.polishServices.filter {
      $0.id == current.id || ($0.isAvailableOnThisMac && ($0.id != "doubao-builtin" || builtIn))
    }
    return Picker(L("整理服务", "Service"), selection: Binding(
      get: { current.id },
      set: { id in
        guard id != coordinator.settings.polishServiceChoice.id else { return }
        endpoint.choose(in: coordinator) { $0.choosePolishService(id) }
      }
    )) {
      Section(L("本机", "On This Mac")) {
        ForEach(shown.filter { $0.group == .local }) { Text($0.name).tag($0.id) }
      }
      Section(L("云端", "Cloud")) {
        ForEach(shown.filter { $0.group == .cloud }) { Text($0.name).tag($0.id) }
      }
      Section {
        ForEach(shown.filter { $0.group == .custom }) { Text($0.name).tag($0.id) }
      }
    }
    .labelsHidden()
    .pickerStyle(.menu)
  }

  @ViewBuilder private var serviceRows: some View {
    switch settings.polishServiceChoice.id {
    case "apple-intelligence":
      if let intelligence, !intelligence.isAvailable {
        statusRow(.attention, intelligence.summary,
                  action: intelligence.canOpenSettings ? L("打开系统设置", "Open System Settings") : nil) {
          SystemLinks.openAppleIntelligenceSettings()
        }
      }
    case "doubao-builtin":
      if settings.asrProvider != .doubao {
        statusRow(.attention, L("需要使用豆包语音识别", "Needs Doubao Speech recognition"))
      }
    case "chatgpt":
      chatGPTRows
    case "ollama":
      RowDivider()
      modelRows(placeholder: LLMProviderPreset.ollama.defaultModel)
      RowDivider()
      EndpointRow(target: .polish(.ollama, settings.polishMode), draft: endpoint, coordinator: coordinator,
                  title: L("服务地址", "Server URL"), placeholder: LLMProviderPreset.ollama.defaultBaseURL)
    case "custom":
      RowDivider()
      EndpointRow(target: .polish(.custom, settings.polishMode), draft: endpoint, coordinator: coordinator,
                  title: L("服务地址", "Server URL"), placeholder: "https://api.example.com/v1")
      RowDivider()
      modelRows(placeholder: L("模型名称", "Model name"))
      keyRow(placeholder: L("可选", "Optional"))
    default:
      RowDivider()
      modelRows(placeholder: settings.llmProvider.defaultModel)
      keyRow(placeholder: "sk-…")
    }
  }

  @ViewBuilder private var chatGPTRows: some View {
    RowDivider()
    SettingRow(title: L("ChatGPT 账号", "ChatGPT Account"), detail: chatGPTDetail) {
      if chatGPT.isSigningIn {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Button(L("取消", "Cancel")) { chatGPT.cancelSignIn() }
        }
        .controlSize(.small)
      } else if chatGPT.isSignedIn {
        Button(L("退出登录", "Sign Out")) { chatGPT.signOut() }
          .controlSize(.small)
      } else {
        Button(L("使用 ChatGPT 继续", "Continue with ChatGPT")) { chatGPT.startSignIn() }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
      }
    }
    if let error = chatGPT.lastError, !error.isEmpty {
      statusRow(.attention, error)
    }
    if chatGPT.isSignedIn {
      RowDivider()
      modelRows(placeholder: LLMProviderPreset.openai.defaultModel)
    }
  }

  private var chatGPTDetail: String {
    if chatGPT.isSigningIn { return L("请在浏览器中完成登录", "Finish signing in in your browser") }
    if let session = chatGPT.session { return session.accountLabel }
    return L("使用 ChatGPT Plus 或 Pro 的额度", "Uses your ChatGPT Plus or Pro plan")
  }

  private func modelRows(placeholder: String) -> some View {
    let service = settings.polishServiceChoice.id
    return ModelRows(model: modelBinding, options: modelOptions, placeholder: placeholder,
                     detail: service == "ollama" ? ollama.note : nil, width: 260,
                     onPick: { ollama.note = nil }) {
      if service == "ollama" {
        ToolbarIconButton(symbol: "arrow.clockwise", help: L("刷新模型列表", "Refresh Models"),
                          size: .compact, isBusy: ollama.fetching) {
          endpoint.flush(coordinator)
          ollama.refresh(coordinator.settings.effectiveLLMBaseURL, silent: false)
        }
        .disabled(ollama.fetching)
      } else if service == "chatgpt" {
        ToolbarIconButton(symbol: "arrow.clockwise", help: L("刷新模型列表", "Refresh Models"),
                          size: .compact, isBusy: chatGPT.isFetchingModels) {
          Task { await chatGPT.refreshModels(silent: false) }
        }
        .disabled(chatGPT.isFetchingModels)
      }
    }
    .id(service)
  }

  private var modelOptions: [String] {
    let preset = settings.llmProvider
    switch settings.polishServiceChoice.id {
    case "custom": return []
    case "chatgpt" where !chatGPT.availableModels.isEmpty: return chatGPT.availableModels
    case "ollama": return ollama.names + preset.recommendedModels.filter { !ollama.names.contains($0) }
    default: return preset.recommendedModels
    }
  }

  private var modelBinding: Binding<String> {
    Binding(
      get: { coordinator.settings.llmModel },
      set: { value in
        coordinator.updateSettings { s in
          s.llmModel = value
          let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty { s.llmProviderModels[s.llmProvider.rawValue] = trimmed }
        }
      }
    )
  }

  private func keyRow(placeholder: String) -> some View {
    let account = settings.polishAccount
    return Group {
      RowDivider()
      FieldRow(title: L("密钥", "API Key")) {
        SecretField(placeholder: placeholder, account: account)
          .id(account)
      }
    }
  }

  // MARK: Prompt

  private var promptEdited: Bool {
    coordinator.settings.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
      != AppSettings.defaultLightPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  @ViewBuilder private var promptRows: some View {
    RowDivider()
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text(L("提示词", "Prompt")).font(.rowTitle)
        Spacer()
        Button(L("恢复默认", "Restore Default")) { confirmReset = true }
          .buttonStyle(.link)
          .font(.rowDetail)
          .disabled(!promptEdited)
      }
      .padding(.horizontal, Metrics.rowInset)
      TextEditor(text: coordinator.binding(\.customSystemPrompt))
        .font(.system(size: 12.5))
        .lineSpacing(3)
        .scrollContentBackground(.hidden)
        .frame(minHeight: 150)
        .padding(.horizontal, 11)
    }
    .padding(.vertical, 10)
  }

  private func statusRow(_ tone: StatusLine.Tone, _ text: String, action title: String? = nil,
                         _ action: (() -> Void)? = nil) -> some View {
    Group {
      RowDivider()
      StatusLine(tone: tone, text: text, actionTitle: title, action: title == nil ? nil : action)
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
    }
  }

  private var footer: String? {
    let s = settings
    guard s.polishMode != .raw else { return nil }
    if s.llmProvider == .asrBuiltIn {
      return L("豆包语音在识别时一并整理，不另外发送文字。", "Doubao Speech cleans up while it recognizes. No text is sent elsewhere.")
    }
    if s.isLocalPolish { return L("文字只在这台 Mac 上整理。", "Text is polished on this Mac.") }
    if (s.llmProvider == .openai && s.openAIAuthMode == .chatGPTOAuth) || ServiceEndpoint(s.effectiveLLMBaseURL) != nil {
      return DestinationLine.text(s.transcriptDestinationDisplay)
    }
    return s.effectiveLLMBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? L("填写服务地址后即可使用。", "Enter the server URL to use it.")
      : L("服务地址无效。", "The server URL isn't valid.")
  }

  private func refresh(silent: Bool) {
    let s = coordinator.settings
    switch s.polishServiceChoice.id {
    case "apple-intelligence":
      intelligence = AIPolishService.appleIntelligenceStatus()
    case "chatgpt" where s.dictationEnabled:
      chatGPT.reloadFromKeychainIfNeeded()
      if chatGPT.isSignedIn && chatGPT.availableModels.isEmpty {
        Task { await chatGPT.refreshModels(silent: true) }
      }
    case "ollama" where s.dictationEnabled && ollama.names.isEmpty:
      ollama.refresh(s.effectiveLLMBaseURL, silent: silent)
    default:
      break
    }
  }
}

/// The models an Ollama server reports. A newer request replaces an older one.
@MainActor @Observable
final class OllamaModels {
  private(set) var names: [String] = []
  private(set) var fetching = false
  var note: String?
  @ObservationIgnored private var token = UUID()

  func refresh(_ baseURL: String, silent: Bool) {
    let token = UUID()
    self.token = token
    if !silent {
      fetching = true
      note = nil
    }
    Task {
      let result = await AIPolishService.fetchOllamaModels(baseURL: baseURL)
      guard self.token == token else { return }
      fetching = false
      switch result {
      case .success(let models):
        names = models
        if !silent {
          note = models.isEmpty
            ? L("已连接，但没有找到模型", "Connected, but no models were found")
            : L("找到 \(models.count) 个模型", models.count == 1 ? "1 model found" : "\(models.count) models found")
        }
      case .failure(let error):
        if !silent { note = L("无法获取模型：\(error.localizedDescription)", "Couldn't get models: \(error.localizedDescription)") }
      }
    }
  }
}

// MARK: - 高级: polish

/// Polish options most people never change, and a way to try the current setup.
struct PolishOptions: View {
  @ObservedObject var coordinator: DictationCoordinator
  let endpoint: EndpointDraft

  var body: some View {
    let s = coordinator.settings
    let preset = s.llmProvider
    let chatGPT = preset == .openai && s.openAIAuthMode == .chatGPTOAuth
    if s.polishMode != .raw && preset != .asrBuiltIn {
      FormSection(L("AI 整理", "AI Polish")) {
        Card {
          if s.polishMode != .custom {
            ToggleRow(title: L("按应用调整风格", "Adapt to the App"),
                      detail: L("聊天应用省略句末句号，代码编辑器保留半角符号", "Drops final periods in chat apps and keeps ASCII punctuation in code editors"),
                      isOn: coordinator.binding(\.contextAwarePolish))
            RowDivider()
          }
          if ![LLMProviderPreset.custom, .ollama, .appleIntelligence].contains(preset) && !chatGPT {
            EndpointRow(target: .polish(preset, s.polishMode), draft: endpoint, coordinator: coordinator,
                        title: L("接口地址", "Base URL"), detail: L("留空使用默认地址", "Leave empty for the default"),
                        placeholder: preset.defaultBaseURL)
            RowDivider()
          }
          if !chatGPT {
            FieldRow(title: L("温度", "Temperature"), detail: L("越低越贴近原话", "Lower stays closer to what you said")) {
              HStack(spacing: 12) {
                Slider(value: Binding(
                  get: { coordinator.settings.llmTemperature },
                  set: { value in coordinator.updateSettings { $0.llmTemperature = (value * 20).rounded() / 20 } }
                ), in: 0...1)
                .controlSize(.small)
                Text(s.llmTemperature, format: .number.precision(.fractionLength(2)))
                  .font(.system(size: 12.5, weight: .medium))
                  .monospacedDigit()
                  .foregroundStyle(.secondary)
                  .frame(width: 34, alignment: .trailing)
              }
            }
            RowDivider()
          }
          PolishTester(coordinator: coordinator, endpoint: endpoint)
        }
      }
    }
  }
}

/// 整理效果测试: polish a sample sentence with the current mode, service and prompt.
private struct PolishTester: View {
  @ObservedObject var coordinator: DictationCoordinator
  let endpoint: EndpointDraft
  @State private var input = L(
    "呃 那个我觉得今天这个会议讨论的方案 就是说 能不能先做个简单版本试试看",
    "Um so I think for today's meeting proposal, like, can we start with a simpler prototype first"
  )
  @State private var output: String?
  @State private var note: String?
  @State private var probe = EndpointProbe()
  @FocusState private var editorFocused: Bool

  var body: some View {
    let settings = coordinator.settings
    VStack(alignment: .leading, spacing: 10) {
      Text(L("整理效果测试", "Try AI Polish")).font(.rowTitle)
      TextEditor(text: $input)
        .font(.system(size: 13))
        .lineSpacing(3)
        .scrollContentBackground(.hidden)
        .focused($editorFocused)
        .frame(height: 52)
        .padding(6)
        .editorChrome(focused: editorFocused)
      if let output {
        Text(output)
          .font(.system(size: 13))
          .lineSpacing(3)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      HStack(spacing: 10) {
        if let note { ResultLine(ok: false, text: note) }
        Spacer(minLength: 8)
        if probe.running { ProgressView().controlSize(.small) }
        Button(L("整理", "Polish")) { run() }
          .controlSize(.small)
          .disabled(probe.running || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(Metrics.rowInset)
    .onChange(of: settings.polishMode) { _, _ in reset() }
    .onChange(of: settings.llmProvider) { _, _ in reset() }
    .onChange(of: settings.llmModel) { _, _ in reset() }
    .onChange(of: settings.openAIAuthMode) { _, _ in reset() }
    .onChange(of: settings.llmBaseURL) { _, value in
      if probe.changed(to: value) { reset() }
    }
    .onChange(of: settings.dictationEnabled) { _, enabled in
      if !enabled { reset() }
    }
    .onDisappear { reset() }
  }

  private func reset() {
    probe.cancel()
    output = nil
    note = nil
  }

  private func run() {
    reset()
    let text = input
    let consent = coordinator.requestConsent
    probe.run(.polish, draft: endpoint, store: coordinator) { settings in
      await AIPolishService.polish(rawText: text, settings: settings, consent: consent)
    } completion: { result in
      output = result.error == nil ? result.text : nil
      note = result.error
    }
  }
}
