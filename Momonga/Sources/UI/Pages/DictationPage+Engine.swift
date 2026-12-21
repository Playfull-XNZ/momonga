import SwiftUI

/// 识别: one engine menu, only the fields that engine needs, and this month's use.
struct RecognitionSection: View {
  @ObservedObject var coordinator: DictationCoordinator
  let endpoint: EndpointDraft
  @ObservedObject private var models = QwenLocalModelManager.shared
  @ObservedObject private var apple = AppleSpeechModelManager.shared
  @ObservedObject private var usage = UsageStats.shared
  @State private var confirmDelete = false

  private var settings: AppSettings { coordinator.settings }
  private var busy: Bool { coordinator.isRecording || coordinator.isProcessing }

  var body: some View {
    let choice = settings.engineChoice
    FormSection(L("识别", "Recognition"), footer: footer) {
      Card {
        FieldRow(title: L("识别引擎", "Engine"), controlWidth: 260) {
          enginePicker(choice)
        }
        engineRows
        RowDivider()
        usageRow(running)
      }
    }
    .onAppear {
      models.refresh()
      apple.refresh()
    }
    .onChange(of: settings.asrProvider) { _, _ in endpoint.cancel() }
    .onChange(of: settings.openAIASRPreset) { _, _ in endpoint.cancel() }
    .onChange(of: EndpointProbe.speechURL(settings)) { _, _ in endpoint.cancelIfStale(coordinator.settings) }
    .onChange(of: settings.dictationEnabled) { _, enabled in
      if !enabled { endpoint.cancel() }
    }
    .onDisappear {
      endpoint.flush(coordinator)
      let preset = coordinator.settings.openAIASRPreset
      if coordinator.settings.dictationEnabled, preset != .custom,
         coordinator.settings.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        coordinator.updateSettings { $0.openAIASRModel = preset.defaultModel }
      }
    }
    .alert(L("删除这个本机模型？", "Delete This On-Device Model?"), isPresented: $confirmDelete) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("删除", "Delete"), role: .destructive) {
        LocalModelPolicy.remove(coordinator.settings.qwenModelID, coordinator: coordinator, manager: models)
      }
    } message: {
      Text(LocalModelPolicy.removalMessage(active: true))
    }
  }

  // MARK: Engine menu

  private func enginePicker(_ current: ServiceChoice) -> some View {
    // Other local models are chosen under 高级; the menu still names the current one.
    let shown = ServiceChoice.engines.filter { ($0.isAvailableOnThisMac && !$0.isAdvanced) || $0.id == current.id }
    return Picker(L("识别引擎", "Engine"), selection: Binding(
      get: { current.id },
      set: { id in
        guard id != coordinator.settings.engineChoice.id else { return }
        endpoint.flush(coordinator)
        coordinator.updateSettings { $0.chooseEngine(id) }
      }
    )) {
      Section(L("本机", "On This Mac")) {
        ForEach(shown.filter { $0.group == .local }) { Text(Self.label($0)).tag($0.id) }
      }
      Section(L("云端", "Cloud")) {
        ForEach(shown.filter { $0.group == .cloud }) { Text(Self.label($0)).tag($0.id) }
      }
      Section {
        ForEach(shown.filter { $0.group == .custom }) { Text(Self.label($0)).tag($0.id) }
      }
    }
    .labelsHidden()
    .pickerStyle(.menu)
  }

  static func label(_ choice: ServiceChoice) -> String {
    choice.isRecommended ? choice.name + L("（推荐）", " (Recommended)") : choice.name
  }

  private var footer: String {
    if settings.usesLocalRecognition { return L("音频只在这台 Mac 上处理。", "Audio stays on this Mac.") }
    let url: String
    if settings.usesDashScope {
      url = settings.dashscopeService == nil ? "" : "ok"
    } else if settings.asrProvider == .doubao {
      url = settings.doubaoService == nil ? "" : "ok"
    } else {
      url = ServiceEndpoint(settings.effectiveOpenAIASRBaseURL) == nil ? settings.effectiveOpenAIASRBaseURL : "ok"
    }
    if url == "ok" {
      return DestinationLine.audio(settings.audioDestinationDisplay)
    }
    // Only a custom service starts without an address.
    let custom = settings.asrProvider == .openAICompatible && settings.openAIASRPreset == .custom
    return custom && url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? L("填写服务地址后即可使用。", "Enter the server URL to use it.")
      : L("服务地址无效。", "The server URL isn't valid.")
  }

  // MARK: Fields the engine needs

  @ViewBuilder private var engineRows: some View {
    switch settings.asrProvider {
    case .appleSpeech:
      appleRows
    case .qwenMLX:
      localModelRows
    case .doubao:
      if settings.doubaoAuthMode == .apiKey {
        keyRow(L("密钥", "API Key"), account: settings.doubaoAccount(.doubaoApiKey))
      } else {
        keyRow("App Key", account: settings.doubaoAccount(.doubaoAppKey))
        keyRow("Access Key", account: settings.doubaoAccount(.doubaoAccessKey))
      }
    case .dashscopeRealtime:
      dashscopeRows
    case .openAICompatible:
      if settings.openAIASRPreset == .dashscope { dashscopeRows } else { compatibleRows }
    }
  }

  /// 阿里云百炼 is one engine whichever way it connects: the model decides that, and the key is shared.
  @ViewBuilder private var dashscopeRows: some View {
    let model = settings.speechModel.trimmingCharacters(in: .whitespacesAndNewlines)
    let models = model.isEmpty || DashScopeModel.all.contains(model) ? DashScopeModel.all : DashScopeModel.all + [model]
    RowDivider()
    FieldRow(title: L("模型", "Model"),
             detail: DashScopeModel.streams(model) ? L("边说边出字", "Text appears as you speak")
                                                   : L("说完再出字", "Text appears when you finish"),
             controlWidth: 250) {
      Picker(L("模型", "Model"), selection: Binding(
        get: { model },
        set: { picked in
          endpoint.flush(coordinator)
          coordinator.updateSettings { $0.chooseDashScopeModel(picked) }
        }
      )) {
        ForEach(models, id: \.self) { Text($0).tag($0) }
      }
      .labelsHidden()
    }
    keyRow(L("密钥", "API Key"), account: settings.dashscopeAccount)
  }

  private func keyRow(_ title: String, account: KeychainAccount,
                      placeholder: String = L("粘贴密钥", "Paste your key")) -> some View {
    Group {
      RowDivider()
      KeyRow(title: title, account: account, placeholder: placeholder, keyPage: settings.engineKeyPage)
    }
  }

  @ViewBuilder private var compatibleRows: some View {
    let preset = settings.openAIASRPreset
    if preset == .custom {
      RowDivider()
      EndpointRow(target: .speech(.custom), draft: endpoint, coordinator: coordinator,
                  title: L("服务地址", "Server URL"), placeholder: "https://api.example.com/v1")
    }
    let options = preset == .custom ? [] : preset.recommendedModels
    let model = settings.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
    if options.count > 1 || !options.contains(model) {
      RowDivider()
      ModelRows(model: modelBinding, options: options, placeholder: preset.defaultModel) { EmptyView() }
        .id(preset)
    }
    keyRow(L("密钥", "API Key"), account: settings.compatibleASRAccount,
           placeholder: preset.requiresAPIKey ? (preset == .groq ? "gsk_…" : "sk-…") : L("可选", "Optional"))
  }

  private var modelBinding: Binding<String> {
    Binding(
      get: { coordinator.settings.openAIASRModel },
      set: { value in
        coordinator.updateSettings { s in
          s.openAIASRModel = value
          let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty { s.openAIASRProviderModels[s.openAIASRPreset.rawValue] = trimmed }
        }
      }
    )
  }

  @ViewBuilder private var appleRows: some View {
    if !apple.isOSSupported {
      statusRow(.attention, L("Apple 本机听写需要 macOS 26 或更高版本", "Apple On-Device needs macOS 26 or later"))
    } else {
      let locale = settings.appleSpeechLocale
      RowDivider()
      FieldRow(title: L("语言", "Language"), controlWidth: 230) {
        Picker(L("语言", "Language"), selection: coordinator.binding(\.appleSpeechLocale)) {
          if !AppleSpeechLocaleOption.catalog.contains(where: { $0.id == locale }) {
            Text(locale).tag(locale)
          }
          ForEach(AppleSpeechLocaleOption.catalog) { Text($0.title).tag($0.id) }
        }
        .labelsHidden()
        .disabled(apple.activeInstallLocaleID != nil)
      }
      languagePackRow(standIn: false)
    }
  }

  /// Apple's language pack for the chosen language: needed for Apple's speech itself, and offered
  /// while a local model is missing, so dictation can start before that download finishes.
  @ViewBuilder private func languagePackRow(standIn: Bool) -> some View {
    let locale = settings.appleSpeechLocale
    if apple.activeInstallLocaleID != nil {
      let text = apple.installProgress.map { L("正在下载语言包 \(Int($0 * 100))%", "Downloading Language \(Int($0 * 100))%") }
        ?? L("正在下载语言包…", "Downloading Language…")
      statusRow(.working, text, action: L("取消", "Cancel")) { apple.cancelInstall() }
    } else if let error = apple.lastError {
      statusRow(.attention, L("语言包下载失败：\(error)", "Language download failed: \(error)"), action: L("重试", "Retry")) {
        apple.lastError = nil
        apple.install(localeID: locale)
      }
    } else if !apple.isInstalled(locale) {
      if standIn {
        statusRow(.info, L("模型下载完成前，可先用 Apple 本机听写", "Apple On-Device can dictate until the model is ready"),
                  action: L("下载语言包", "Download Language")) { apple.install(localeID: locale) }
      } else {
        statusRow(.attention, DictationStatus.statement(.needsDownload(size: nil)), action: L("下载", "Download")) {
          apple.install(localeID: locale)
        }
      }
    }
  }

  @ViewBuilder private var localModelRows: some View {
    let id = settings.qwenModelID
    let state = models.state(of: id)
    let installing = models.activeInstallModelID == id
    RowDivider()
    if models.isUninstalling(id) {
      SettingRow(title: L("正在删除…", "Deleting…")) { ProgressView().controlSize(.small) }
    } else if installing {
      downloadProgressRow
    } else if state == .ready {
      SettingRow(title: L("模型", "Model"), detail: LocalModelDownload.summary(for: id, state: models.state(of:))) {
        Button(L("删除", "Delete")) { confirmDelete = true }
          .controlSize(.small)
          .disabled(busy)
      }
    } else {
      SettingRow(title: L("模型", "Model"), detail: LocalModelDownload.summary(for: id, state: models.state(of:))) {
        Button(LocalModelDownload.action(state)) { models.install(modelID: id) }
          .controlSize(.small)
          .disabled(models.activeInstallModelID != nil)
      }
    }
    if let error = models.lastError, error.modelID == id, !installing {
      statusRow(.attention, L("下载失败：\(error.message)", "Download failed: \(error.message)"), action: L("重试", "Retry")) {
        models.install(modelID: id)
      }
    }
    if !models.isInstalled(id) && apple.isOSSupported {
      if coordinator.effectiveEngine == .appleSpeech {
        statusRow(.info, L("下载完成前，先用 Apple 本机听写", "Apple On-Device dictates until the model is ready"))
      } else {
        languagePackRow(standIn: true)
      }
    }
  }

  private var downloadProgressRow: some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack(spacing: 12) {
        Text(LocalModelDownload.progress(models.installProgress))
          .font(.rowTitle)
          .monospacedDigit()
        Spacer(minLength: 12)
        Button(L("取消", "Cancel")) { models.cancelInstall() }
          .controlSize(.small)
      }
      ProgressView(value: models.installProgress)
        .progressViewStyle(.linear)
        .controlSize(.small)
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 11)
  }

  private func statusRow(_ tone: StatusLine.Tone, _ text: String, action title: String? = nil,
                         _ action: (() -> Void)? = nil) -> some View {
    Group {
      RowDivider()
      StatusLine(tone: tone, text: text, actionTitle: title, action: action)
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
    }
  }

  /// The settings dictation runs with now. While Apple's speech stands in for a local model that
  /// isn't downloaded yet, minutes are recorded under Apple, so the usage line shows Apple's.
  private var running: AppSettings {
    var running = settings
    running.asrProvider = coordinator.effectiveEngine
    return running
  }

  private func usageRow(_ running: AppSettings) -> some View {
    let choice = running.engineChoice
    return HStack(spacing: 4) {
      Text(DictationUsage.speech(choice, model: running.speechModel, ms: usage.month().speechMs[choice.id] ?? 0))
        .monospacedDigit()
        .foregroundStyle(.secondary)
      if choice.group == .cloud, let url = choice.billingURL {
        Text("·").foregroundStyle(.tertiary)
        Link(L("查看账单", "View Billing"), destination: url)
      }
      Spacer(minLength: 0)
    }
    .font(.rowDetail)
    .padding(.horizontal, Metrics.rowInset)
    .frame(minHeight: 40)
  }
}

// MARK: - Local models

/// What a local model still downloads: its pinned files, plus the runtime its family shares
/// unless a ready model of that family already brought it. The runtime part is an estimate.
/// `modelSize` reads the pinned manifest in the app bundle.
@MainActor
enum LocalModelDownload {
  typealias Sizes = (String) -> Int64?
  nonisolated static func manifest(_ id: String) -> Int64? { LocalASRModel.catalog[id]?.size }

  static func remaining(for id: String, state: (String) -> LocalModelState,
                        modelSize: Sizes = manifest) -> (bytes: Int64, runtime: Bool)? {
    guard let option = QwenModelOption.option(for: id), let size = modelSize(id) else { return nil }
    let shared = QwenModelOption.catalog.contains { $0.family == option.family && state($0.id) == .ready }
    let runtime = shared ? 0 : option.family.runtimeDownloadBytes
    switch state(id) {
    case .ready: return nil
    case .downloaded: return (runtime, runtime > 0)
    case .missing, .incomplete: return (size + runtime, runtime > 0)
    }
  }

  static func bytes(for id: String, state: (String) -> LocalModelState, modelSize: Sizes = manifest) -> Int64? {
    remaining(for: id, state: state, modelSize: modelSize)?.bytes
  }

  /// "约 1.7 GB", one decimal and counted the way Finder counts.
  static func text(_ bytes: Int64) -> String {
    let size = bytes >= 950_000_000
      ? String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
      : String(format: "%.0f MB", max(1, (Double(bytes) / 1_000_000).rounded()))
    return L("约 \(size)", "~\(size)")
  }

  /// The line next to the download button: the whole download, and that the runtime is in it.
  static func consent(for id: String, state: (String) -> LocalModelState, modelSize: Sizes = manifest) -> String? {
    if state(id) == .incomplete { return L("文件不完整", "Some files are missing") }
    guard let need = remaining(for: id, state: state, modelSize: modelSize) else {
      // Without the bundled manifest, still say roughly how big the model is.
      return state(id) == .ready ? nil : QwenModelOption.option(for: id)?.estimatedSize
    }
    let size = text(need.bytes)
    if state(id) == .downloaded { return L("还需下载\(size)", "\(size) left to download") }
    return need.runtime ? L("\(size)，含运行组件", "\(size), including the runtime") : size
  }

  /// The line under 模型 on the main page: the model's real name, then its size once it is on
  /// this Mac, or what it still needs.
  static func summary(for id: String, state: (String) -> LocalModelState, modelSize: Sizes = manifest) -> String {
    let option = QwenModelOption.option(for: id)
    let size = state(id) == .ready
      ? modelSize(id).map(QwenLocalModelManager.formatBytes) ?? option?.estimatedSize
      : consent(for: id, state: state, modelSize: modelSize)
    return [option?.title ?? id, size].compactMap { $0 }.joined(separator: " · ")
  }

  static func action(_ state: LocalModelState) -> String {
    switch state {
    case .incomplete: return L("修复", "Repair")
    case .downloaded: return L("完成安装", "Finish Setup")
    case .missing, .ready: return L("下载", "Download")
    }
  }

  static func progress(_ value: Double?) -> String {
    guard let value else { return L("正在安装…", "Installing…") }
    return L("正在下载 \(Int(value * 100))%", "Downloading \(Int(value * 100))%")
  }
}

enum LocalModelPolicy {
  enum RowState { case uninstalling, installing, installed, available }

  static func row(installed: Bool, installing: Bool, uninstalling: Bool) -> RowState {
    if uninstalling { return .uninstalling }
    if installing { return .installing }
    return installed ? .installed : .available
  }

  @MainActor static func remove(_ id: String, coordinator: DictationCoordinator, manager: QwenLocalModelManager) {
    guard !coordinator.isRecording, !coordinator.isProcessing else { return }
    manager.uninstall(modelID: id)
  }

  static func removalMessage(active: Bool) -> String {
    let files = L("删除最后一个模型会一并移除运行环境。",
                  "Deleting the last model also removes its runtime.")
    guard active else { return files }
    return L("删除后，请重新安装或选择其他模型再听写。", "To dictate again, reinstall this model or choose another. ") + files
  }
}

/// One local model under 高级: choose it once it is on this Mac, download, cancel or delete it.
struct QwenModelRow: View {
  let option: QwenModelOption
  let isSelected: Bool
  let availability: LocalModelState
  private var isInstalled: Bool { availability == .ready }
  /// The size on disk, or for a model not here yet, what downloading it takes.
  let installedSize: String?
  let isInstallingThis: Bool
  let isUninstallingThis: Bool
  let isBusyElsewhere: Bool
  let installProgress: Double?
  let onSelect: () -> Void
  let onInstall: () -> Void
  let onCancel: () -> Void
  let onUninstall: () -> Void

  var body: some View {
    let state = LocalModelPolicy.row(installed: isInstalled, installing: isInstallingThis, uninstalling: isUninstallingThis)
    HStack(alignment: .center, spacing: 12) {
      if state == .installed {
        Button(action: onSelect) { rowInfo }
          .buttonStyle(.plain)
      } else {
        rowInfo
      }

      if state == .installing {
        Button(L("取消", "Cancel"), action: onCancel)
          .controlSize(.small)
      } else if state == .uninstalling {
        ProgressView().controlSize(.small)
      } else {
        HStack(spacing: 8) {
          if isInstalled {
            if isSelected {
              Text(L("使用中", "In Use"))
                .font(.rowDetail)
                .foregroundStyle(.secondary)
            }
          } else {
            Button(LocalModelDownload.action(availability), action: onInstall).disabled(isBusyElsewhere)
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
    case .incomplete: L("文件不完整", "Incomplete files")
    case .downloaded: L("已下载", "Downloaded") + " · " + (installedSize ?? option.estimatedSize)
    default: "\(option.spec) · \(installedSize ?? option.estimatedSize)"
    }
  }

  private var rowInfo: some View {
    HStack(alignment: .center, spacing: 12) {
      SelectionMark(selected: isInstalled && isSelected)
        .opacity(isInstalled ? 1 : 0.35)

      VStack(alignment: .leading, spacing: 4) {
        Text(option.title)
          .font(.rowTitle)
          .foregroundStyle(.primary)
        if isInstallingThis {
          VStack(alignment: .leading, spacing: 6) {
            Text(LocalModelDownload.progress(installProgress))
              .font(.rowDetail)
              .foregroundStyle(.secondary)
              .monospacedDigit()
              .lineLimit(1)
            ProgressView(value: installProgress)
              .progressViewStyle(.linear)
              .controlSize(.small)
          }
          .padding(.trailing, 8)
        } else {
          Text(detail)
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 8)
    }
    .contentShape(Rectangle())
  }
}

// MARK: - Usage

/// This month's use as the dictation page shows it. Cost is minutes times the list price;
/// polish only counts requests.
@MainActor
enum DictationUsage {
  /// `model` matters for services priced by model. One without a known price shows minutes only.
  static func speech(_ choice: ServiceChoice, model: String, ms: Int) -> String {
    let minutes = ms > 0 ? UsageStats.minutesText(ms) : L("0 分钟", "0 min")
    var parts = [L("本月 \(minutes)", "\(minutes) this month")]
    if let price = choice.price(model: model) {
      // Before any use, the list price says what a minute will cost.
      parts.append(ms > 0 && price.perMinute > 0
        ? UsageStats.estimateText(UsageStats.estimate(UsageStats.Month(speechMs: [choice.id: ms]),
                                                      models: [choice.id: model]))
        : price.label)
    }
    return parts.joined(separator: " · ")
  }

  static func polish(calls: Int) -> String {
    L("本月整理 \(calls) 次", calls == 1 ? "1 polish this month" : "\(calls) polishes this month")
  }
}
