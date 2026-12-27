import AppKit
import SwiftUI

/// 高级 on the dictation page: how text is inserted, the result overlay, engine options,
/// local models, polish options and a field to try dictation in.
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
        ToggleRow(title: L("填入失败时自动拷贝", "Copy When Inserting Fails"),
                  detail: L("找不到输入框时，把文字放进剪贴板", "Puts the text on the clipboard when there's no text field"),
                  isOn: coordinator.binding(\.autoCopyOnFallback))
        RowDivider()
        ToggleRow(title: L("填入后保留听写结果", "Keep Results After Inserting"),
                  detail: L("只在应用没有确认文字已填入时，浮窗保留 5 秒，点按可复制",
                            "Keeps the text for 5 seconds only when the app doesn't confirm it went in. Click to copy."),
                  isOn: coordinator.binding(\.keepUnconfirmedTranscript))
        RowDivider()
        PaletteRow(coordinator: coordinator)
        RowDivider()
        ToggleRow(title: L("听写后切回原来的输入法", "Switch Back After Dictation"),
                  detail: L("关闭时停在小飞鼠，下一次听写更容易填入",
                            "Off: stays on Momonga, so the next dictation goes in more reliably"),
                  isOn: coordinator.binding(\.switchBackAfterDictation))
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
        // Follows the dictation switch; System Settings can still turn off the login item.
        SettingRow(title: L("登录时启动", "Open at Login")) {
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

/// 从其他输入法听写: the 小飞鼠听写 palette, turned on once here. macOS asks to allow it in System
/// Settings; a dictation never asks.
struct PaletteRow: View {
  @ObservedObject var coordinator: DictationCoordinator

  var body: some View {
    SettingRow(title: L("从其他输入法听写", "Dictation from Other Input Sources"), detail: detail) {
      HStack(spacing: 8) {
        if coordinator.enablingPalette {
          ProgressView().controlSize(.small)
        }
        switch coordinator.paletteState {
        case .on:
          // macOS can't turn the palette off again; this switch is the person's (V2.1-PAL-43).
          Toggle(L("从其他输入法听写", "Dictation from Other Input Sources"),
                 isOn: coordinator.binding(\.useDictationPalette))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
        case .off, .notInstalled, .unsupported:
          Text(L("未启用", "Off"))
            .font(.rowTitle)
            .foregroundStyle(.secondary)
          Button(L("启用", "Turn On")) { Task { await coordinator.enablePalette() } }
            .controlSize(.small)
            .disabled(coordinator.paletteState == .unsupported || coordinator.enablingPalette
                      || coordinator.isRecording || coordinator.isProcessing)
        }
      }
    }
    .task { await coordinator.refreshPalette(.appeared) }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      Task { await coordinator.refreshPalette(.activated) }
    }
    .onReceive(DictationPaletteAccess.sourcesChanged) { _ in
      Task { await coordinator.refreshPalette(.sourcesChanged) }
    }
  }

  private var detail: String {
    if coordinator.paletteState == .unsupported { return DictationPaletteAccess.unsupportedNote }
    if let error = coordinator.paletteError { return error }
    if coordinator.paletteAsked {
      return L("请在“系统设置”中点按“允许”。", "Click Allow in System Settings.")
    }
    if coordinator.paletteNotAllowed { return DictationPaletteAccess.notAllowed }
    if coordinator.paletteState == .on && !coordinator.settings.useDictationPalette {
      return L("已关闭。使用其他输入法时，听写会临时切换到小飞鼠输入法再填入。",
               "Off. While another input source is selected, dictation switches to Momonga to insert.")
    }
    if coordinator.paletteState == .on {
      return L("使用其他输入法时，听写经“小飞鼠听写”填入，不切换输入法。",
               "While another input source is selected, dictation inserts through “小飞鼠听写” without switching input sources.")
    }
    return L("使用其他输入法时听写也能填入，且不切换输入法。启用时 macOS 会询问一次。",
             "Lets dictation insert while another input source is selected, without switching input sources. macOS asks once when you turn it on.")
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
      EndpointRow(target: .dashscope, draft: endpoint, coordinator: coordinator,
                  title: L("服务地址", "Server URL"), placeholder: AppSettings.defaultDashscopeEndpoint)
    case .openAICompatible:
      let preset = s.openAIASRPreset
      if preset == .dashscope {
        // 百炼's Qwen3-ASR follows the same address as its realtime models.
        EndpointRow(target: .dashscope, draft: endpoint, coordinator: coordinator,
                    title: L("服务地址", "Server URL"), placeholder: AppSettings.defaultDashscopeEndpoint)
        RowDivider()
      } else if preset != .custom {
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
    probe.run(draft: endpoint, store: coordinator) { snap -> Result<String, Error> in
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

/// Every model Momonga can run on this Mac: choose one that is here, download or delete any.
/// A loaded model leaves memory after five idle minutes; its files stay.
private struct LocalModelOptions: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var models = QwenLocalModelManager.shared
  @State private var pendingDelete: QwenModelOption?

  private var busy: Bool { coordinator.isRecording || coordinator.isProcessing }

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
}

// MARK: - Try it

/// 试用听写: a field to dictate into.
private struct TryDictation: View {
  @ObservedObject var coordinator: DictationCoordinator
  @State private var practice = ""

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
          if !practice.isEmpty {
            IconButton(symbol: "xmark.circle.fill", help: L("清空", "Clear"), tint: Color.secondary.opacity(0.6)) {
              practice = ""
            }
          }
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 10)
        .frame(minHeight: 46)
      }
    }
  }
}
