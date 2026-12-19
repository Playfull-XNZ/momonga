import SwiftUI

// A delayed edit may update only the URL that was visible when typing began.
enum ProviderEndpoint: Equatable {
  case doubao
  case dashscope
  case speech(OpenAIASRPreset)
  case polish(LLMProviderPreset, PolishMode)

  var path: WritableKeyPath<AppSettings, String> {
    switch self {
    case .doubao: \.doubaoEndpoint
    case .dashscope: \.dashscopeASREndpoint
    case .speech: \.openAIASRBaseURL
    case .polish: \.llmBaseURL
    }
  }

  func displayed(_ url: String) -> String {
    let defaultURL: String
    switch self {
    case .speech(let preset) where preset != .custom: defaultURL = preset.defaultBaseURL
    case .polish(let preset, _) where preset != .custom && preset != .ollama: defaultURL = preset.defaultBaseURL
    default: return url
    }
    return url.trimmingCharacters(in: .whitespacesAndNewlines) == defaultURL ? "" : url
  }

  func accepts(_ settings: AppSettings, original: String) -> Bool {
    guard settings.dictationEnabled, settings[keyPath: path] == original else { return false }
    switch self {
    case .doubao: return settings.asrProvider == .doubao
    case .dashscope: return settings.asrProvider == .dashscopeRealtime
    case .speech(let preset): return settings.asrProvider == .openAICompatible && settings.openAIASRPreset == preset
    case .polish(let provider, let mode):
      return mode != .raw && settings.polishMode == mode && settings.llmProvider == provider &&
        provider != .appleIntelligence && provider != .asrBuiltIn &&
        !(provider == .openai && settings.openAIAuthMode == .chatGPTOAuth)
    }
  }
}

@MainActor
protocol EndpointSettings: AnyObject {
  var settings: AppSettings { get }
  func updateSettings(_ mutate: (inout AppSettings) -> Void)
}

extension DictationCoordinator: EndpointSettings {}

// A settings change can arrive after a test has already started on the new URL.
// Keep the tested URL even after completion to preserve that result.
@MainActor @Observable
final class EndpointProbe {
  enum Kind { case speech, polish }
  private(set) var url: String?
  private(set) var task: Task<Void, Never>?
  var running: Bool { task != nil }

  static func speechURL(_ settings: AppSettings) -> String {
    switch settings.asrProvider {
    case .doubao: settings.doubaoEndpoint
    case .dashscopeRealtime: settings.dashscopeASREndpoint
    case .openAICompatible: settings.effectiveOpenAIASRBaseURL
    case .qwenMLX, .appleSpeech: ""
    }
  }

  func cancel() {
    task?.cancel()
    task = nil
    url = nil
  }

  func changed(to value: String) -> Bool {
    guard url != value else { return false }
    cancel()
    return true
  }

  func run<Result>(_ kind: Kind, draft: EndpointDraft, store: EndpointSettings,
                   operation: @escaping @MainActor (AppSettings) async -> Result,
                   completion: @escaping @MainActor (Result) -> Void) {
    SecretFieldFlusher.flushAll()
    draft.flush(store)
    cancel()
    let snapshot = store.settings
    url = kind == .speech ? Self.speechURL(snapshot) : snapshot.llmBaseURL
    task = Task { [weak self] in
      guard !Task.isCancelled else { return }
      let result = await operation(snapshot)
      guard let self, !Task.isCancelled else { return }
      self.task = nil
      completion(result)
    }
  }
}

@MainActor @Observable
final class EndpointDraft {
  private var pending: (target: ProviderEndpoint, original: String, text: String)?
  @ObservationIgnored private(set) var task: Task<Void, Never>?

  func cancel() {
    task?.cancel()
    task = nil
    pending = nil
  }

  func cancelIfStale(_ settings: AppSettings) {
    if let pending, !pending.target.accepts(settings, original: pending.original) { cancel() }
  }

  func flush(_ coordinator: EndpointSettings) {
    guard let edit = pending else { return }
    cancel()
    guard edit.target.accepts(coordinator.settings, original: edit.original),
          edit.target.displayed(edit.original) != edit.target.displayed(edit.text) else { return }
    coordinator.updateSettings { $0[keyPath: edit.target.path] = edit.text }
  }

  func select(_ newPreset: OpenAIASRPreset, in coordinator: EndpointSettings) {
    let oldPreset = coordinator.settings.openAIASRPreset
    guard newPreset != oldPreset else { return }
    cancel()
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

  func select(_ newPreset: LLMProviderPreset, in coordinator: EndpointSettings) {
    let oldPreset = coordinator.settings.llmProvider
    guard newPreset != oldPreset else { return }
    if newPreset == .asrBuiltIn && coordinator.settings.polishMode != .light {
      flush(coordinator)
    }
    cancel()
    coordinator.updateSettings { s in
      if newPreset == .asrBuiltIn && s.polishMode != .light {
        // Preserve the current mode's external LLM profile intact before jumping to Light mode
        s.saveCurrentPolishModeProfile()
        s.polishMode = .light
      }
      let currentModel = s.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
      if !currentModel.isEmpty {
        s.llmProviderModels[oldPreset.rawValue] = currentModel
      }
      s.llmProvider = newPreset
      let remembered = s.llmProviderModels[newPreset.rawValue]?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      s.llmModel = (remembered?.isEmpty == false) ? remembered! : newPreset.defaultModel
      if newPreset == .ollama {
        s.llmBaseURL = newPreset.defaultBaseURL
      } else {
        s.llmBaseURL = ""
      }
    }
  }

  func binding(_ target: ProviderEndpoint, _ coordinator: EndpointSettings) -> Binding<String> {
    let original = coordinator.settings[keyPath: target.path]
    let old = pending.flatMap { $0.target == target && $0.original == original ? $0.text : nil } ?? target.displayed(original)
    return Binding(get: { old }, set: { [self] text in
      guard target.accepts(coordinator.settings, original: original) else { return }
      self.task?.cancel()
      self.pending = (target, original, text)
      if text.isEmpty || abs(text.count - old.count) > 2 {
        self.flush(coordinator)
      } else {
        self.task = Task { [weak self] in
          do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
          guard !Task.isCancelled else { return }
          self?.flush(coordinator)
        }
      }
    })
  }
}

struct EndpointRow: View {
  let target: ProviderEndpoint
  let draft: EndpointDraft
  @ObservedObject var coordinator: DictationCoordinator
  let title: String
  var detail: String? = nil
  let placeholder: String

  var body: some View {
    let commit = { draft.flush(coordinator) }
    FieldRow(title: title, detail: detail) {
      InputField(placeholder: placeholder, text: draft.binding(target, coordinator),
                 monospaced: true, onSubmit: commit, onBlur: commit)
    }
  }
}

struct ProviderAdvancedRows<Content: View>: View {
  @Binding var expanded: Bool
  @ViewBuilder let content: () -> Content

  var body: some View {
    RowDivider()
    Button {
      withAnimation(.snappy(duration: 0.22)) { expanded.toggle() }
    } label: {
      HStack(spacing: 10) {
        Text(L("高级设置", "Advanced")).font(.rowTitle).foregroundStyle(.secondary)
        Spacer()
        Image(systemName: "chevron.down")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.tertiary)
          .rotationEffect(.degrees(expanded ? 180 : 0))
      }
      .padding(.horizontal, Metrics.rowInset)
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    if expanded {
      RowDivider()
      content().transition(.opacity)
    }
  }
}

struct ModelRows<Trailing: View>: View {
  @Binding var model: String
  let options: [String]
  let placeholder: String
  var detail: String? = nil
  var width: CGFloat = 250
  var onPick: () -> Void = {}
  @ViewBuilder let trailing: () -> Trailing
  @State private var editingCustom = false

  var body: some View {
    let current = model.trimmingCharacters(in: .whitespacesAndNewlines)
    let custom = editingCustom || current.isEmpty || !options.contains(current)
    if !options.isEmpty {
      FieldRow(title: L("模型", "Model"), detail: detail, controlWidth: width) {
        HStack(spacing: 6) {
          Picker("", selection: Binding<String?>(
            get: { custom ? nil : current },
            set: { selected in
              withAnimation(.snappy(duration: 0.2)) { editingCustom = selected == nil }
              if let selected {
                onPick()
                model = selected
              }
            }
          )) {
            ForEach(options, id: \.self) { Text($0).tag(Optional($0)) }
            Divider()
            Text(L("自定义模型…", "Custom Model…")).tag(String?.none)
          }
          .labelsHidden()
          trailing()
        }
      }
    }
    if custom {
      if !options.isEmpty { RowDivider() }
      FieldRow(title: options.isEmpty ? L("模型", "Model") : L("自定义模型", "Custom Model")) {
        InputField(placeholder: placeholder, text: $model, monospaced: true)
      }
    }
  }
}

enum RateEdit: Equatable {
  case invalid, save(CustomUnitPrice?)

  init(currency: BillingCurrency, input: String, output: String) {
    let first = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let second = output.trimmingCharacters(in: .whitespacesAndNewlines)
    if first.isEmpty && second.isEmpty {
      self = .save(nil)
      return
    }
    guard let primary = Double(first.isEmpty ? "0" : first), (0...1_000_000).contains(primary),
          let secondary = Double(second.isEmpty ? "0" : second), (0...1_000_000).contains(secondary) else {
      self = .invalid
      return
    }
    self = .save(CustomUnitPrice(currency: currency, primaryRate: primary, secondaryRate: second.isEmpty ? nil : secondary))
  }
}

struct PriceOverrideRow: View {
  enum Unit { case hour, tokens }

  @ObservedObject var coordinator: DictationCoordinator
  let unit: Unit
  private struct Draft {
    var currency: BillingCurrency = .cny
    var input = ""
    var output = ""
  }
  @State private var draft = Draft()

  private var settings: AppSettings { coordinator.settings }
  private var key: String {
    switch unit {
    case .hour: PricingCatalog.asrOverrideKey(providerID: settings.activeASRProviderPricingID, modelID: settings.activeASRModelKey)
    case .tokens: PricingCatalog.llmOverrideKey(providerID: settings.llmProvider.rawValue, modelID: settings.llmModel)
    }
  }

  private var defaultCurrency: BillingCurrency {
    switch unit {
    case .hour:
      if let rule = PricingCatalog.builtInASRRule(providerID: settings.activeASRProviderPricingID, modelID: settings.activeASRModelKey) {
        switch rule.kind {
        case .perHour(_, let c, _), .audioTokens(_, _, _, let c): return c
        case .free, .subscription: break
        }
      }
    case .tokens:
      if let rule = PricingCatalog.builtInLLMRule(provider: settings.llmProvider, modelID: settings.llmModel), !rule.isFree {
        return rule.currency
      }
    }
    return settings.displayCurrency
  }

  var body: some View {
    let hourly = unit == .hour
    let detail = hourly
      ? L("用于估算听写费用，留空恢复默认", "Used to estimate cost, leave blank for default")
      : L("每百万 Token，留空恢复默认", "Per 1M tokens, leave blank for default")
    FieldRow(title: L("自定义单价", "Custom Rate"), detail: detail) {
      HStack(spacing: 6) {
        SegmentedControl(selection: editing(\.currency), options: [SegmentOption(.cny, "¥"), SegmentOption(.usd, "$")],
                         size: .regular, distribution: .fill)
          .frame(width: 68)
        InputField(placeholder: hourly ? L("默认", "Default") : L("输入", "Input"), text: editing(\.input), monospaced: true)
        if hourly {
          Text(L("/ 小时", "/ hr")).font(.rowDetail).foregroundStyle(.secondary).fixedSize()
        } else {
          Text("/").font(.rowDetail).foregroundStyle(.tertiary)
          InputField(placeholder: L("输出", "Output"), text: editing(\.output), monospaced: true)
        }
        if settings.priceOverrides[key] != nil {
          IconButton(symbol: "arrow.uturn.backward", help: L("恢复默认单价", "Reset to Default Rate")) {
            let id = key
            draft = Draft(currency: draft.currency)
            coordinator.updateSettings { $0.priceOverrides[id] = nil }
          }
        }
      }
    }
    .onChange(of: key, initial: true) { _, key in
      let price = settings.priceOverrides[key]
      draft = Draft(currency: price?.currency ?? defaultCurrency,
                    input: price.map { PricingCatalog.trimRate($0.primaryRate) } ?? "",
                    output: hourly ? "" : price?.secondaryRate.map { PricingCatalog.trimRate($0) } ?? "")
    }
  }

  // Only user edits write back. Loading rounded display values must preserve stored precision.
  private func editing<Value>(_ field: WritableKeyPath<Draft, Value>) -> Binding<Value> {
    let id = key
    return Binding(get: { draft[keyPath: field] }, set: { newValue in
      guard settings.dictationEnabled, key == id else { return }
      var next = draft
      next[keyPath: field] = newValue
      draft = next
      guard case .save(let value) = RateEdit(currency: next.currency, input: next.input, output: next.output),
            settings.priceOverrides[id] != value else { return }
      coordinator.updateSettings { $0.priceOverrides[id] = value }
    })
  }
}
