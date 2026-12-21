import SwiftUI

/// 高级 on the dictation page: how text is inserted, the result overlay, engine options,
/// local models, polish options and ways to try the setup.
struct DictationAdvanced: View {
  @ObservedObject var coordinator: DictationCoordinator
  let speech: EndpointDraft
  let polish: EndpointDraft

  var body: some View {
    Group {
      InsertOptions(coordinator: coordinator)
      RecognitionOptions(coordinator: coordinator, endpoint: speech)
      if ASRProviderKind.supportsMLX { LocalModelOptions(coordinator: coordinator) }
      PolishOptions(coordinator: coordinator, endpoint: polish)
      TryDictation(coordinator: coordinator)
    }
    .dictationSetting(coordinator.settings.dictationEnabled)
  }
}

// MARK: - Insert and overlay

private struct InsertOptions: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var lifecycle = AppLifecycle.shared
  // Observed so the row follows Apple standing in for a local model until it's downloaded.
  @ObservedObject private var models = QwenLocalModelManager.shared
  @ObservedObject private var apple = AppleSpeechModelManager.shared

  var body: some View {
    let s = coordinator.settings
    let streaming = coordinator.effectiveEngine.isStreaming
    let live = streaming && s.inlineLivePreview
    FormSection(L("填入与浮窗", "Inserting and Overlay")) {
      Card {
        if streaming {
          ToggleRow(title: L("光标处实时显示", "Live Text at Cursor"),
                    detail: L("边说边显示，说完换成整理后的文字", "Shows words as you speak, then the polished text"),
                    isOn: coordinator.binding(\.inlineLivePreview))
        } else {
          ToggleRow(title: L("光标处实时显示", "Live Text at Cursor"),
                    detail: L("当前引擎说完才出文字", "This engine returns text when you finish"),
                    isOn: .constant(false))
            .disabled(true)
        }
        RowDivider()
        FieldRow(title: L("切换输入法", "Switch Input Method"),
                 detail: live ? L("实时显示时按下即切换", "Switches on press while live text is on") : nil,
                 controlWidth: 160) {
          Picker(L("切换输入法", "Switch Input Method"), selection: Binding(
            get: { live ? .switchFirst : coordinator.settings.switchTiming },
            set: { timing in coordinator.updateSettings { $0.switchTiming = timing } }
          )) {
            ForEach(SwitchTiming.allCases) { Text($0.title).tag($0) }
          }
          .labelsHidden()
          .disabled(live)
        }
        RowDivider()
        ToggleRow(title: L("填入失败时自动拷贝", "Copy When Inserting Fails"),
                  detail: L("找不到输入框时，把文字放进剪贴板", "Puts the text on the clipboard when there's no text field"),
                  isOn: coordinator.binding(\.autoCopyOnFallback))
        RowDivider()
        ToggleRow(title: L("填入后保留听写结果", "Keep Results After Inserting"),
                  detail: L("从其他输入法开始听写，或应用没有回报写入结果时，填入后保留浮窗 5 秒。点按可复制全文。",
                            "When you dictate from another input method, or the app doesn't confirm the text, keep it for 5 seconds after inserting. Click to copy the full text."),
                  isOn: coordinator.binding(\.keepTranscriptAfterSwitch))
        RowDivider()
        FieldRow(title: L("浮窗位置", "Overlay"), controlWidth: 230) {
          SegmentedControl(
            selection: coordinator.binding(\.hudScreenPlacement),
            options: [
              SegmentOption(.mouseScreen, L("跟随指针", "With Pointer")),
              SegmentOption(.mainScreen, L("主屏幕", "Main Screen")),
            ],
            size: .compact,
            distribution: .fill
          )
        }
        RowDivider()
        ToggleRow(title: L("提示音", "Sounds"), isOn: coordinator.binding(\.soundFeedbackEnabled))
        RowDivider()
        // Both follow the dictation switch; System Settings can still turn off the login item.
        SettingRow(title: L("登录时启动、菜单栏图标", "Open at Login and Menu Bar Icon")) {
          if s.dictationEnabled && lifecycle.loginItem == .needsApproval {
            Button(L("打开登录项", "Open Login Items")) { SystemLinks.openLoginItems() }
              .controlSize(.small)
          } else {
            Text(L("跟随听写", "Follows Dictation"))
              .font(.rowTitle)
              .foregroundStyle(.secondary)
          }
        }
      }
    }
  }
}

// MARK: - Engine options

private struct RecognitionOptions: View {
  @ObservedObject var coordinator: DictationCoordinator
  let endpoint: EndpointDraft
  @State private var probe = EndpointProbe()
  @State private var result: (ok: Bool, text: String)?

  private struct Choice: Hashable { let id: String; let name: String }

  private static var doubaoResources: [Choice] {
    [
      Choice(id: "volc.seedasr.sauc.duration", name: L("2.0 · 小时版", "2.0 · Hourly")),
      Choice(id: "volc.seedasr.sauc.concurrent", name: L("2.0 · 并发版", "2.0 · Concurrent")),
      Choice(id: "volc.bigasr.sauc.duration", name: L("1.0 · 小时版", "1.0 · Hourly")),
      Choice(id: "volc.bigasr.sauc.concurrent", name: L("1.0 · 并发版", "1.0 · Concurrent")),
    ]
  }

  private static let dashscopeModels = ["paraformer-realtime-v2", "fun-asr-realtime"]

  var body: some View {
    let s = coordinator.settings
    if !s.asrProvider.isLocal {
      FormSection(L("识别 · \(s.engineChoice.name)", "Recognition · \(s.engineChoice.name)")) {
        Card {
          rows
          testRow
        }
      }
      .onChange(of: s.asrProvider) { _, _ in reset() }
      .onChange(of: s.openAIASRPreset) { _, _ in reset() }
      .onChange(of: EndpointProbe.speechURL(s)) { _, value in
        if probe.changed(to: value) { result = nil }
      }
      .onChange(of: s.dictationEnabled) { _, enabled in
        if !enabled { reset() }
      }
      .onDisappear { reset() }
    }
  }

  @ViewBuilder private var rows: some View {
    let s = coordinator.settings
    switch s.asrProvider {
    case .doubao:
      FieldRow(title: L("版本", "Version"), controlWidth: 200) {
        Picker(L("版本", "Version"), selection: coordinator.binding(\.doubaoResourceID)) {
          ForEach(Self.options(Self.doubaoResources, current: s.doubaoResourceID), id: \.id) { Text($0.name).tag($0.id) }
        }
        .labelsHidden()
      }
      RowDivider()
      ToggleRow(title: L("自动标点", "Punctuation"), isOn: coordinator.binding(\.doubaoAutoPunctuation))
      RowDivider()
      ToggleRow(title: L("停顿后精修", "Refine at Pauses"),
                detail: L("在停顿和句末校正识别结果", "Corrects the text at pauses and sentence ends"),
                isOn: coordinator.binding(\.doubaoEnableNonstream))
      RowDivider()
      FieldRow(title: L("认证方式", "Authentication"), controlWidth: 220) {
        SegmentedControl(
          selection: coordinator.binding(\.doubaoAuthMode),
          options: [SegmentOption(.apiKey, "API Key"), SegmentOption(.appAndAccessKey, "App + Access")],
          size: .compact,
          distribution: .fill
        )
      }
      RowDivider()
      FieldRow(title: L("热词表 ID", "Hotword Table ID"), detail: L("在火山引擎控制台创建", "Created in the Volcengine console")) {
        InputField(placeholder: L("可选", "Optional"), text: coordinator.binding(\.doubaoBoostingTableID), monospaced: true)
      }
      RowDivider()
      EndpointRow(target: .doubao, draft: endpoint, coordinator: coordinator,
                  title: L("服务地址", "Server URL"), placeholder: AppSettings.defaultDoubaoEndpoint)
    case .dashscopeRealtime:
      FieldRow(title: L("模型", "Model"), controlWidth: 220) {
        Picker(L("模型", "Model"), selection: coordinator.binding(\.dashscopeASRModel)) {
          ForEach(Self.options(Self.dashscopeModels.map { Choice(id: $0, name: $0) }, current: s.dashscopeASRModel), id: \.id) {
            Text($0.name).tag($0.id)
          }
        }
        .labelsHidden()
      }
      RowDivider()
      EndpointRow(target: .dashscope, draft: endpoint, coordinator: coordinator,
                  title: L("服务地址", "Server URL"), placeholder: AppSettings.defaultDashscopeEndpoint)
    case .openAICompatible:
      let preset = s.openAIASRPreset
      if preset != .custom {
        EndpointRow(target: .speech(preset), draft: endpoint, coordinator: coordinator,
                    title: L("接口地址", "Base URL"), detail: L("留空使用默认地址", "Leave empty for the default"),
                    placeholder: preset.defaultBaseURL)
        RowDivider()
      }
      FieldRow(title: L("识别语言", "Language"), detail: L("留空自动识别，可中英混说", "Leave empty to detect it. Mixed Chinese and English works.")) {
        InputField(placeholder: L("例如 zh、en", "e.g. en, zh"), text: coordinator.binding(\.openAIASRLanguage), monospaced: true)
      }
    case .qwenMLX, .appleSpeech:
      EmptyView()
    }
  }

  private static func options(_ list: [Choice], current: String) -> [Choice] {
    current.isEmpty || list.contains { $0.id == current } ? list : list + [Choice(id: current, name: current)]
  }

  private var testRow: some View {
    VStack(spacing: 0) {
      RowDivider()
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 3) {
          Text(L("测试连接", "Test Connection"))
            .font(.rowTitle)
          if let result {
            ResultLine(ok: result.ok, text: result.text)
          }
        }
        Spacer(minLength: 12)
        if probe.running { ProgressView().controlSize(.small) }
        Button(L("测试", "Test")) { runTest() }
          .controlSize(.small)
          .disabled(probe.running)
      }
      .padding(.horizontal, Metrics.rowInset)
      .padding(.vertical, 8)
      .frame(minHeight: 44)
    }
  }

  private func reset() {
    probe.cancel()
    result = nil
  }

  private func runTest() {
    result = nil
    probe.run(.speech, draft: endpoint, store: coordinator) { snap -> Result<String, Error> in
      switch snap.asrProvider {
      case .doubao: return await DoubaoASRSession.testConnection(settings: snap)
      case .dashscopeRealtime: return await DashScopeRealtimeASRSession.testConnection(settings: snap)
      case .openAICompatible: return await OpenAICompatibleASRSession.testConnection(settings: snap)
      case .qwenMLX, .appleSpeech: return .success("")
      }
    } completion: { outcome in
      switch outcome {
      case .success(let message): result = (true, message)
      case .failure(let error): result = (false, error.localizedDescription)
      }
    }
  }
}

// MARK: - Local models

/// Every model Momonga can run on this Mac: choose one that is here, download or delete any,
/// and how long an idle model stays in memory. Releasing memory never deletes files.
private struct LocalModelOptions: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var models = QwenLocalModelManager.shared
  @State private var pendingDelete: QwenModelOption?

  private var busy: Bool { coordinator.isRecording || coordinator.isProcessing }

  private static let idleMinutes = [1, 5, 15, 30, 60, 0]

  var body: some View {
    let s = coordinator.settings
    FormSection(L("本机模型", "On-Device Models"), footer: storage) {
      Card {
        ForEach(Array(QwenModelOption.catalog.enumerated()), id: \.element.id) { index, option in
          if index > 0 { RowDivider(leading: 44) }
          let state = models.state(of: option.id)
          QwenModelRow(
            option: option,
            isSelected: s.asrProvider == .qwenMLX && s.qwenModelID == option.id,
            availability: state,
            installedSize: state == .missing
              ? LocalModelDownload.bytes(for: option.id, state: models.state(of:)).map(LocalModelDownload.text)
              : models.installedSizeString(for: option.id),
            isInstallingThis: models.activeInstallModelID == option.id,
            isUninstallingThis: models.isUninstalling(option.id),
            isBusyElsewhere: models.activeInstallModelID != nil && models.activeInstallModelID != option.id,
            installPhase: models.installPhase,
            installProgress: models.installProgress,
            onSelect: {
              guard !busy, models.isInstalled(option.id) else { return }
              coordinator.updateSettings { $0.chooseEngine(option.id) }
            },
            onInstall: { models.install(modelID: option.id) },
            onCancel: { models.cancelInstall() },
            onUninstall: { pendingDelete = option }
          )
        }
        RowDivider()
        FieldRow(title: L("空闲释放内存", "Free Memory When Idle"),
                 detail: L("只释放内存，不删除模型文件", "Frees memory only. Model files stay."),
                 controlWidth: 130) {
          Picker(L("空闲释放内存", "Free Memory When Idle"), selection: coordinator.binding(\.qwenIdleUnloadMinutes)) {
            ForEach(Self.idleChoices(current: s.qwenIdleUnloadMinutes), id: \.self) { Text(Self.idleTitle($0)).tag($0) }
          }
          .labelsHidden()
        }
        if models.workerLoaded {
          RowDivider()
          SettingRow(title: L("模型在内存中", "Model Is in Memory")) {
            Button(L("立即释放", "Free Now")) { QwenMLXWorkerManager.shared.unloadNow() }
              .controlSize(.small)
              .disabled(busy)
          }
        }
      }
    }
    .onAppear { models.refresh() }
    .alert(L("删除“\(pendingDelete?.title ?? "")”？", "Delete “\(pendingDelete?.title ?? "")”?"),
           isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
      Button(L("取消", "Cancel"), role: .cancel) { pendingDelete = nil }
      Button(L("删除", "Delete"), role: .destructive) {
        guard let option = pendingDelete else { return }
        pendingDelete = nil
        LocalModelPolicy.remove(option.id, coordinator: coordinator, manager: models)
      }
      .disabled(busy)
    } message: {
      let s = coordinator.settings
      Text(LocalModelPolicy.removalMessage(active: s.asrProvider == .qwenMLX && pendingDelete?.id == s.qwenModelID))
    }
  }

  private var storage: String? {
    guard models.totalDiskBytes > 0 else { return nil }
    let size = QwenLocalModelManager.formatBytes(models.totalDiskBytes)
    return L("本机模型共占用 \(size)", "On-device models use \(size)")
  }

  private static func idleChoices(current: Int) -> [Int] {
    idleMinutes.contains(current) ? idleMinutes : [current] + idleMinutes
  }

  private static func idleTitle(_ minutes: Int) -> String {
    switch minutes {
    case 0: return L("永不", "Never")
    case 60: return L("1 小时", "1 hour")
    default: return L("\(minutes) 分钟", minutes == 1 ? "1 minute" : "\(minutes) minutes")
    }
  }
}

// MARK: - Try it

/// 试用听写: a field to dictate into, and a test that inserts a sample sentence through the
/// input method.
private struct TryDictation: View {
  @ObservedObject var coordinator: DictationCoordinator
  @State private var practice = ""
  @FocusState private var focused: Bool

  var body: some View {
    FormSection(L("试用听写", "Try Dictation")) {
      Card {
        HStack(spacing: 12) {
          TextField(L("试用听写", "Try Dictation"), text: $practice,
                    prompt: Text(L("在这里按快捷键说话", "Use your shortcut and speak here")).foregroundStyle(.tertiary),
                    axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: 13.5))
            .lineLimit(1...4)
            .focused($focused)
          if !practice.isEmpty {
            IconButton(symbol: "xmark.circle.fill", help: L("清空", "Clear"), tint: Color.secondary.opacity(0.6)) {
              practice = ""
            }
          }
          Button(L("测试填入", "Test Inserting")) {
            focused = true
            Task {
              try? await Task.sleep(for: .milliseconds(150))
              coordinator.triggerQuickInsertTest()
            }
          }
          .controlSize(.small)
          .help(L("用小飞鼠输入法在这里填入一句测试文字", "Inserts a test sentence here with the Momonga input method"))
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 10)
        .frame(minHeight: 46)
      }
    }
  }
}
