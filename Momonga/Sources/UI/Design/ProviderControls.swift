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
    coordinator.updateSettings { $0.selectCompatibleASRPreset(newPreset) }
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
      s.selectPolishService(newPreset)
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
  @Environment(\.expandAllSections) private var expandAll

  var body: some View {
    let open = expanded || expandAll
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
          .rotationEffect(.degrees(open ? 180 : 0))
      }
      .padding(.horizontal, Metrics.rowInset)
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    if open {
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

