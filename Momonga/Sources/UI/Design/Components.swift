import AppKit
import SwiftUI

private struct ExpandAllSectionsKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
  /// True only in the offscreen screenshots (Tests/render-pages.sh), so one image shows a whole
  /// page. Every collapsible section (高级, disclosures, drawers) reads it and shows its content
  /// when `expanded || expandAllSections`. The app never sets it.
  var expandAllSections: Bool {
    get { self[ExpandAllSectionsKey.self] }
    set { self[ExpandAllSectionsKey.self] = newValue }
  }
}

// MARK: - Page scaffold

/// Every page: one centred, readable column with a large title block.
struct Page<Accessory: View, Content: View>: View {
  let title: String
  var subtitle: String? = nil
  var bottomPadding: CGFloat = Metrics.pageBottom
  var scrollToTopTrigger: Int = 0
  @ViewBuilder var accessory: () -> Accessory
  @ViewBuilder var content: () -> Content

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: Metrics.sectionGap) {
          PageHeader(title: title, subtitle: subtitle, accessory: accessory)
            .id("__pageTop")
          content()
        }
        .frame(minWidth: 0, maxWidth: Metrics.column, alignment: .leading)
        .padding(.horizontal, Metrics.pageHorizontal)
        .padding(.top, Metrics.pageTop)
        .padding(.bottom, bottomPadding)
        .frame(minWidth: 0, maxWidth: .infinity)
      }
      .scrollIndicators(.automatic)
      .background(Color.canvas)
      .onChange(of: scrollToTopTrigger) { _, _ in
        withAnimation(.snappy(duration: 0.22)) {
          proxy.scrollTo("__pageTop", anchor: .top)
        }
      }
    }
  }
}

extension Page where Accessory == EmptyView {
  init(
    title: String,
    subtitle: String? = nil,
    bottomPadding: CGFloat = Metrics.pageBottom,
    scrollToTopTrigger: Int = 0,
    @ViewBuilder content: @escaping () -> Content
  ) {
    self.title = title
    self.subtitle = subtitle
    self.bottomPadding = bottomPadding
    self.scrollToTopTrigger = scrollToTopTrigger
    self.accessory = { EmptyView() }
    self.content = content
  }
}

struct PageHeader<Accessory: View>: View {
  let title: String
  let subtitle: String?
  @ViewBuilder var accessory: () -> Accessory

  var body: some View {
    HStack(alignment: .center, spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title)
          .font(.pageTitle)
          .foregroundStyle(.primary)
        if let subtitle {
          Text(subtitle)
            .font(.pageSubtitle)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 16)
      accessory()
    }
    .frame(minHeight: 52)
  }
}

// MARK: - Sections & cards

struct FormSection<Trailing: View, Content: View>: View {
  var title: String? = nil
  var footer: String? = nil
  @ViewBuilder var trailing: () -> Trailing
  @ViewBuilder var content: () -> Content

  var body: some View {
    VStack(alignment: .leading, spacing: Metrics.sectionHeaderGap) {
      if title != nil || Trailing.self != EmptyView.self {
        HStack(alignment: .firstTextBaseline) {
          if let title {
            Text(title)
              .font(.sectionTitle)
              .foregroundStyle(.secondary)
          }
          Spacer(minLength: 8)
          trailing()
        }
        .padding(.horizontal, 4)
      }
      content()
      if let footer {
        Text(footer)
          .font(.rowDetail)
          .foregroundStyle(.tertiary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 4)
      }
    }
  }
}

extension FormSection where Trailing == EmptyView {
  init(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: @escaping () -> Content) {
    self.title = title
    self.footer = footer
    self.trailing = { EmptyView() }
    self.content = content
  }
}

struct CardSurface: ViewModifier {
  var radius: CGFloat = Metrics.cardRadius
  @Environment(\.displayScale) private var displayScale

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
    let px = 1 / max(displayScale, 1)
    content
      .background {
        shape
          .fill(Color.card)
          .shadow(color: .cardShadow, radius: 1, y: 0.5)
          .shadow(color: .cardShadow, radius: 12, y: 4)
      }
      .overlay {
        shape.strokeBorder(Color.cardBorder, lineWidth: px)
      }
  }
}

extension View {
  func cardSurface(radius: CGFloat = Metrics.cardRadius) -> some View {
    modifier(CardSurface(radius: radius))
  }
}

struct Card<Content: View>: View {
  @ViewBuilder var content: () -> Content

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      content()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .cardSurface()
  }
}

struct RowDivider: View {
  var leading: CGFloat = Metrics.rowInset
  @Environment(\.displayScale) private var displayScale

  /// One device pixel: half a point on Retina, a whole point on a 1x display, where a
  /// half-point line can round away.
  var body: some View {
    Rectangle()
      .fill(Color.hairline)
      .frame(height: 1 / max(displayScale, 1))
      .padding(.leading, leading)
  }
}

// MARK: - Page parts shared by every settings page

/// The page's one 高级 section, collapsed, at the bottom of the page. Its content is ordinary
/// cards and sections. Offscreen renders open it through `expandAllSections`.
struct AdvancedSection<Content: View>: View {
  @ViewBuilder var content: () -> Content
  @State private var expanded = false
  @Environment(\.expandAllSections) private var expandAll
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let open = expanded || expandAll
    VStack(alignment: .leading, spacing: Metrics.sectionHeaderGap) {
      Button {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) { expanded.toggle() }
      } label: {
        HStack(spacing: 5) {
          Text(L("高级", "Advanced"))
            .font(.sectionTitle)
          Image(systemName: "chevron.right")
            .font(.system(size: 9.5, weight: .bold))
            .rotationEffect(.degrees(open ? 90 : 0))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .frame(minHeight: 22)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityValue(open ? L("已展开", "Expanded") : L("已收起", "Collapsed"))
      if open {
        VStack(alignment: .leading, spacing: Metrics.sectionGap) { content() }
          .transition(.opacity)
      }
    }
  }
}

/// A row that opens a sheet or a detail view: 「默认英文的应用 · 3 个 ›」.
struct LinkRow: View {
  let title: String
  var value: String? = nil
  var icon: String? = nil
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      SettingRow(title: title, icon: icon) {
        HStack(spacing: 6) {
          if let value {
            Text(value)
              .font(.rowTitle)
              .foregroundStyle(.secondary)
              .monospacedDigit()
          }
          Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.tertiary)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}

/// What is true now, plus at most one next step: 「使用中」, 「正在下载 42%」, 「下载失败」 [重试].
/// Every page shows state with this, so the same state looks the same everywhere.
struct StatusLine: View {
  enum Tone { case ok, working, attention, info }

  let tone: Tone
  let text: String
  var actionTitle: String? = nil
  var action: (() -> Void)? = nil

  var body: some View {
    HStack(alignment: .center, spacing: 6) {
      mark.frame(width: 14)
      Text(text)
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if let actionTitle, let action {
        Spacer(minLength: 8)
        Button(actionTitle, action: action)
          .controlSize(.small)
      }
    }
  }

  @ViewBuilder private var mark: some View {
    switch tone {
    case .ok:
      Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(Color.ok)
    case .working:
      ProgressView().controlSize(.mini)
    case .attention:
      Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(Color.warn)
    case .info:
      Image(systemName: "info.circle").font(.system(size: 11)).foregroundStyle(.secondary)
    }
  }
}

// MARK: - Rows

struct RowIcon: View {
  let symbol: String
  var tint: Color? = nil

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(tint ?? Color.secondary)
      .frame(width: 26, height: 26)
      .background(
        Circle()
          .fill(tint.map { $0.opacity(0.13) } ?? Color.fillMedium)
      )
  }
}

struct SettingRow<Trailing: View>: View {
  let title: String
  var detail: String? = nil
  var icon: String? = nil
  var iconTint: Color? = nil
  @ViewBuilder var trailing: () -> Trailing

  var body: some View {
    HStack(spacing: 12) {
      if let icon { RowIcon(symbol: icon, tint: iconTint) }
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.rowTitle)
          .foregroundStyle(.primary)
        if let detail {
          Text(detail)
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 16)
      trailing()
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 48)
  }
}

struct ToggleRow: View {
  let title: String
  var detail: String? = nil
  var icon: String? = nil
  @Binding var isOn: Bool

  var body: some View {
    SettingRow(title: title, detail: detail, icon: icon) {
      Toggle(title, isOn: $isOn)
        .toggleStyle(.switch)
        .controlSize(.small)
        .labelsHidden()
    }
  }
}

/// Label on the left, control column of a fixed width on the right.
struct FieldRow<Control: View>: View {
  let title: String
  var detail: String? = nil
  var controlWidth: CGFloat = Metrics.fieldWidth
  @ViewBuilder var control: () -> Control

  var body: some View {
    HStack(alignment: .center, spacing: 16) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.rowTitle)
          .fixedSize(horizontal: false, vertical: true)
        if let detail {
          Text(detail)
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
      control()
        .frame(maxWidth: controlWidth, alignment: .trailing)
        .layoutPriority(1)
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 10)
    .frame(minHeight: 48)
  }
}

// MARK: - Inputs

struct InputField: View {
  let placeholder: String
  @Binding var text: String
  var monospaced: Bool = false
  var onSubmit: (() -> Void)? = nil
  var onBlur: (() -> Void)? = nil
  @FocusState private var focused: Bool

  var body: some View {
    TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(.tertiary))
      .textFieldStyle(.plain)
      .font(monospaced ? .system(size: 12, design: .monospaced) : .system(size: 13))
      .focused($focused)
      .onSubmit { onSubmit?() }
      .onChange(of: focused) { wasFocused, isFocused in
        if wasFocused && !isFocused { onBlur?() }
      }
      .padding(.horizontal, 13)
      .frame(height: 30)
      .fieldChrome(focused: focused)
  }
}

struct SearchBox: View {
  @Binding var text: String
  var prompt: String = L("搜索", "Search")
  var size: ControlScale = .regular
  @FocusState private var focused: Bool

  var body: some View {
    HStack(spacing: 7) {
      Image(systemName: "magnifyingglass")
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
      TextField("", text: $text, prompt: Text(prompt).foregroundStyle(.tertiary))
        .textFieldStyle(.plain)
        .font(.system(size: 13))
        .focused($focused)
      if !text.isEmpty {
        Button { text = "" } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.system(size: 12))
            .foregroundStyle(.tertiary)
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal, 12)
    .frame(height: size.height)
    .fieldChrome(focused: focused)
  }
}

@MainActor
enum SecretFieldFlusher {
  static let notificationName = Notification.Name("app.momonga.flushSecretFields")
  private static var handlers: [UUID: () -> Void] = [:]
  private static var observer: NSObjectProtocol?

  static func register(id: UUID, _ flush: @escaping () -> Void) {
    if observer == nil {
      observer = NotificationCenter.default.addObserver(
        forName: notificationName,
        object: nil,
        queue: .main
      ) { _ in
        MainActor.assumeIsolated {
          flushAll()
        }
      }
    }
    handlers[id] = flush
  }

  static func unregister(id: UUID) {
    handlers.removeValue(forKey: id)
  }

  static func flushAll() {
    for handler in Array(handlers.values) { handler() }
  }
}

@MainActor @Observable
final class SecretDraft {
  private(set) var value = ""
  private(set) var account: KeychainAccount?
  private(set) var loadFailed = false
  private(set) var saveFailed = false
  private var saved = ""
  @ObservationIgnored private(set) var timer: Task<Void, Never>?
  @ObservationIgnored private let write: (String, KeychainAccount) -> Bool
  @ObservationIgnored var onChange: (() -> Void)?

  init(write: @escaping (String, KeychainAccount) -> Bool = KeychainStore.set) {
    self.write = write
  }

  func load(_ target: KeychainAccount?, read: (KeychainAccount) -> KeychainReadResult = KeychainStore.readStatus) {
    flush()
    account = target
    saveFailed = false
    loadFailed = false
    switch target.map(read) ?? .notFound {
    case .value(let text): saved = text
    case .notFound: saved = ""
    case .error: saved = ""; loadFailed = true
    }
    value = saved
  }

  func edit(_ text: String, for target: KeychainAccount) {
    guard account == target, target != .invalid else { return }
    timer?.cancel()
    let old = value
    value = text
    if text.trimmingCharacters(in: .whitespacesAndNewlines) == saved.trimmingCharacters(in: .whitespacesAndNewlines) {
      saved = text
      saveFailed = false
    } else if SecretField.shouldDebounce(old: old, new: text) {
      timer = Task { [weak self] in
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        if !Task.isCancelled { self?.flush() }
      }
    } else {
      flush()
    }
  }

  func flush() {
    timer?.cancel()
    timer = nil
    guard let account, account != .invalid, value != saved else { return }
    let candidate = value
    let ok = write(candidate.trimmingCharacters(in: .whitespacesAndNewlines), account)
    guard self.account == account, value == candidate else { return }
    saveFailed = !ok
    if ok {
      loadFailed = false
      saved = candidate
      onChange?()
    }
  }
}

struct SecretField: View {
  @Environment(\.isEnabled) private var isEnabled
  let placeholder: String
  let account: KeychainAccount
  var onChange: (() -> Void)? = nil
  @State private var draft = SecretDraft()
  @State private var revealed = false
  @State private var flusherID = UUID()
  @FocusState private var focused: Bool

  static func shouldDebounce(old: String, new: String) -> Bool {
    abs(new.count - old.count) <= 1 && !new.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    let text = Binding(get: { draft.value }, set: { draft.edit($0, for: account) })
    return HStack(spacing: 6) {
      Group {
        if revealed && isEnabled {
          TextField("", text: text, prompt: Text(placeholder).foregroundStyle(.tertiary))
        } else {
          SecureField("", text: text, prompt: Text(placeholder).foregroundStyle(.tertiary))
        }
      }
      .textFieldStyle(.plain)
      .font(.system(size: 12, design: .monospaced))
      .focused($focused)
      .onSubmit { draft.flush() }

      if draft.saveFailed || draft.loadFailed || account == .invalid {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(Color.warn)
          .help(account == .invalid
            ? L("请先输入有效的安全服务地址", "Enter a valid, secure endpoint first")
            : (draft.loadFailed && !draft.saveFailed
              ? L("无法读取钥匙串，请检查系统钥匙串权限", "Unable to read from Keychain. Check Keychain permissions.")
              : L("未能更新钥匙串，请检查权限", "Keychain update failed. Check permissions.")))
      } else if !draft.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        Image(systemName: "checkmark.seal.fill")
          .font(.system(size: 11))
          .foregroundStyle(Color.ok)
          .help(L("已存入钥匙串", "Saved in Keychain"))
      }
      Button {
        revealed.toggle()
      } label: {
        Image(systemName: revealed ? "eye.slash" : "eye")
          .font(.system(size: 11.5))
          .foregroundStyle(.secondary)
          .frame(width: 18, height: 18)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(revealed ? L("隐藏", "Hide") : L("显示", "Show"))
      .accessibilityLabel(revealed ? L("隐藏", "Hide") : L("显示", "Show"))
    }
    .padding(.leading, 13)
    .padding(.trailing, 10)
    .frame(height: 30)
    .fieldChrome(focused: focused)
    .disabled(account == .invalid)
    .onChange(of: isEnabled ? account : nil, initial: true) { _, target in
      revealed = false
      if target == nil { focused = false }
      draft.load(target)
    }
    .onChange(of: focused) { wasFocused, isFocused in
      if wasFocused && !isFocused { draft.flush() }
    }
    .onAppear {
      draft.onChange = onChange
      SecretFieldFlusher.register(id: flusherID) { [draft] in draft.flush() }
    }
    .onDisappear {
      draft.flush()
      draft.onChange = nil
      SecretFieldFlusher.unregister(id: flusherID)
    }
  }
}

private struct FieldChrome: ViewModifier {
  let focused: Bool
  @Environment(\.displayScale) private var displayScale

  func body(content: Content) -> some View {
    let px = 1 / max(displayScale, 1)
    content
      .background(Capsule(style: .circular).fill(Color.fieldFill))
      .overlay(
        Capsule(style: .circular).strokeBorder(
          focused ? Color.accentColor.opacity(0.85) : Color.fieldBorder,
          lineWidth: focused ? 1.5 : px
        )
      )
      .shadow(color: focused ? Color.accentColor.opacity(0.14) : .clear, radius: 4, y: 0)
      .animation(.easeOut(duration: 0.14), value: focused)
  }
}

private struct EditorChrome: ViewModifier {
  let focused: Bool
  var cornerRadius: CGFloat = 12
  @Environment(\.displayScale) private var displayScale

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    let px = 1 / max(displayScale, 1)
    content
      .background(shape.fill(Color.fieldFill))
      .overlay(
        shape.strokeBorder(
          focused ? Color.accentColor.opacity(0.85) : Color.fieldBorder,
          lineWidth: focused ? 1.5 : px
        )
      )
      .shadow(color: focused ? Color.accentColor.opacity(0.14) : .clear, radius: 4, y: 0)
      .animation(.easeOut(duration: 0.14), value: focused)
  }
}

extension View {
  func fieldChrome(focused: Bool) -> some View {
    modifier(FieldChrome(focused: focused))
  }

  func editorChrome(focused: Bool, cornerRadius: CGFloat = 12) -> some View {
    modifier(EditorChrome(focused: focused, cornerRadius: cornerRadius))
  }
}

struct ValueStepper: View {
  @Binding var value: Int
  let range: ClosedRange<Int>
  var step: Int = 1
  var unit: String = ""

  var body: some View {
    HStack(spacing: 8) {
      Text("\(value)\(unit.isEmpty ? "" : " \(unit)")")
        .font(.system(size: 13, weight: .medium))
        .monospacedDigit()
        .foregroundStyle(.primary)
        .frame(minWidth: 44, alignment: .trailing)
      Stepper("", value: $value, in: range, step: step)
        .labelsHidden()
        .controlSize(.small)
    }
  }
}

// MARK: - Status vocabulary

struct StatusDot: View {
  let color: Color
  var size: CGFloat = 7
  var glow: Bool = true

  var body: some View {
    Circle()
      .fill(color)
      .frame(width: size, height: size)
      .shadow(color: glow ? color.opacity(0.45) : .clear, radius: 2.5)
  }
}

/// Vector Momonga head mark with animatable facial parameters.
/// Default parameter values render the resting icon silhouette.
struct MomongaLogoShape: Shape {
  var leftEyeRotation: CGFloat = 0
  var leftEyeScale: CGFloat = 1
  var rightEyeOpenness: CGFloat = 1
  var rightEyeWink: CGFloat = 0
  var earPerk: CGFloat = 0
  var eyeOffsetX: CGFloat = 0
  var eyeOffsetY: CGFloat = 0
  var noseLift: CGFloat = 0
  var includeFeatures: Bool = true

  func path(in rect: CGRect) -> Path {
    let cg = CGMutablePath()
    let minX: CGFloat = 11.0
    let minY: CGFloat = 17.3
    let srcW: CGFloat = 78.0
    let srcH: CGFloat = 64.2
    let scale = min(rect.width / srcW, rect.height / srcH)
    let drawW = srcW * scale
    let drawH = srcH * scale
    let ox = rect.midX - drawW * 0.5
    let oy = rect.midY - drawH * 0.5

    func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
      CGPoint(
        x: ox + (x - minX) / srcW * drawW,
        y: oy + (y - minY) / srcH * drawH
      )
    }

    // Ear perk shifts only the two ear tips & adjacent tangents symmetrically
    let eDx = earPerk * 1.9
    let eDy = -earPerk * 4.4

    // Outer symmetrical flying-squirrel head contour
    cg.move(to: P(50.0, 28.0))
    cg.addCurve(to: P(62.2, 30.8), control1: P(54.8, 28.0), control2: P(59.0, 29.0))
    cg.addCurve(
      to: P(81.5 + eDx, 17.5 + eDy),
      control1: P(67.2 + eDx * 0.35, 21.8 + eDy * 0.5),
      control2: P(74.8 + eDx * 0.75, 16.2 + eDy * 0.85)
    )
    cg.addCurve(
      to: P(81.0 + eDx * 0.25, 35.5 + eDy * 0.2),
      control1: P(85.5 + eDx * 0.85, 20.5 + eDy * 0.65),
      control2: P(84.5 + eDx * 0.45, 29.0 + eDy * 0.35)
    )
    cg.addCurve(to: P(76.2, 43.2), control1: P(79.4, 38.8), control2: P(77.8, 41.2))
    cg.addCurve(to: P(89.0, 59.8), control1: P(83.2, 47.6), control2: P(89.0, 53.2))
    cg.addCurve(to: P(72.0, 76.2), control1: P(89.0, 68.0), control2: P(81.5, 73.8))
    cg.addCurve(to: P(50.0, 81.5), control1: P(64.5, 78.4), control2: P(56.5, 81.5))
    cg.addCurve(to: P(28.0, 76.2), control1: P(43.5, 81.5), control2: P(35.5, 78.4))
    cg.addCurve(to: P(11.0, 59.8), control1: P(18.5, 73.8), control2: P(11.0, 68.0))
    cg.addCurve(to: P(23.8, 43.2), control1: P(11.0, 53.2), control2: P(16.8, 47.6))
    cg.addCurve(
      to: P(19.0 - eDx * 0.25, 35.5 + eDy * 0.2),
      control1: P(22.2, 41.2),
      control2: P(20.6, 38.8)
    )
    cg.addCurve(
      to: P(18.5 - eDx, 17.5 + eDy),
      control1: P(15.5 - eDx * 0.45, 29.0 + eDy * 0.35),
      control2: P(14.5 - eDx * 0.85, 20.5 + eDy * 0.65)
    )
    cg.addCurve(
      to: P(37.8, 30.8),
      control1: P(25.2 - eDx * 0.75, 16.2 + eDy * 0.85),
      control2: P(32.8 - eDx * 0.35, 21.8 + eDy * 0.5)
    )
    cg.addCurve(to: P(50.0, 28.0), control1: P(41.0, 29.0), control2: P(45.2, 28.0))
    cg.closeSubpath()

    guard includeFeatures else { return Path(cg) }

    // Left eye (4-point star)
    let starCenter = P(33.2 + eyeOffsetX, 54.0 + eyeOffsetY)
    let starRx = 9.0 * scale * leftEyeScale
    let starRy = 9.8 * scale * leftEyeScale
    let innerK: CGFloat = 0.34
    let star = CGMutablePath()
    star.move(to: CGPoint(x: 0, y: -starRy))
    star.addQuadCurve(to: CGPoint(x: starRx, y: 0), control: CGPoint(x: starRx * innerK, y: -starRy * innerK))
    star.addQuadCurve(to: CGPoint(x: 0, y: starRy), control: CGPoint(x: starRx * innerK, y: starRy * innerK))
    star.addQuadCurve(to: CGPoint(x: -starRx, y: 0), control: CGPoint(x: -starRx * innerK, y: starRy * innerK))
    star.addQuadCurve(to: CGPoint(x: 0, y: -starRy), control: CGPoint(x: -starRx * innerK, y: -starRy * innerK))
    star.closeSubpath()
    cg.addPath(
      star,
      transform: CGAffineTransform(translationX: starCenter.x, y: starCenter.y)
        .rotated(by: leftEyeRotation)
    )

    // Right eye (tilted oval morphing into blink or curved wink)
    let eyeCenter = P(66.8 + eyeOffsetX, 54.0 + eyeOffsetY)
    let tiltRad: CGFloat = 8.0 * .pi / 180.0
    let wink = min(max(rightEyeWink, 0), 1)
    let open = max(0.09, rightEyeOpenness)

    if wink < 0.001 && abs(open - 1.0) < 0.001 {
      let eyeRx = 7.4 * scale
      let eyeRy = 8.2 * scale
      let oval = CGPath(ellipseIn: CGRect(x: -eyeRx, y: -eyeRy, width: eyeRx * 2, height: eyeRy * 2), transform: nil)
      cg.addPath(oval, transform: CGAffineTransform(translationX: eyeCenter.x, y: eyeCenter.y).rotated(by: tiltRad))
    } else {
      let stretchX: CGFloat = 1 + max(0, 1 - open) * 0.16 + wink * 0.16
      let rx = 7.4 * scale * stretchX
      let ry = 8.2 * scale * open
      let k: CGFloat = 0.55228475

      func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * wink }
      let endY = mix(0, 2.7 * scale)
      let topY = mix(-ry, -5.0 * scale)
      let botY = mix(ry, -0.6 * scale)

      let eye = CGMutablePath()
      eye.move(to: CGPoint(x: -rx, y: endY))
      eye.addCurve(
        to: CGPoint(x: 0, y: topY),
        control1: CGPoint(x: -rx, y: mix(-k * ry, -2.0 * scale)),
        control2: CGPoint(x: -rx * mix(k, 0.56), y: topY)
      )
      eye.addCurve(
        to: CGPoint(x: rx, y: endY),
        control1: CGPoint(x: rx * mix(k, 0.56), y: topY),
        control2: CGPoint(x: rx, y: mix(-k * ry, -2.0 * scale))
      )
      eye.addCurve(
        to: CGPoint(x: 0, y: botY),
        control1: CGPoint(x: rx * mix(1.0, 0.74), y: mix(k * ry, 2.9 * scale)),
        control2: CGPoint(x: rx * mix(k, 0.46), y: botY)
      )
      eye.addCurve(
        to: CGPoint(x: -rx, y: endY),
        control1: CGPoint(x: -rx * mix(k, 0.46), y: botY),
        control2: CGPoint(x: -rx * mix(1.0, 0.74), y: mix(k * ry, 2.9 * scale))
      )
      eye.closeSubpath()
      cg.addPath(eye, transform: CGAffineTransform(translationX: eyeCenter.x, y: eyeCenter.y).rotated(by: tiltRad * (1 - wink * 0.45)))
    }

    // Nose
    let nTop: CGFloat = 60.2 - noseLift + eyeOffsetY * 0.45
    let noseH: CGFloat = 5.6
    let noseHalfW: CGFloat = 4.6
    let nBot: CGFloat = nTop + noseH
    let nMidY: CGFloat = nTop + noseH * 0.34
    let nX: CGFloat = 50.0 + eyeOffsetX * 0.45
    cg.move(to: P(nX, nTop))
    cg.addCurve(to: P(nX + noseHalfW, nMidY), control1: P(nX + noseHalfW * 0.65, nTop), control2: P(nX + noseHalfW * 1.06, nTop + noseH * 0.10))
    cg.addCurve(to: P(nX, nBot), control1: P(nX + noseHalfW * 0.94, nTop + noseH * 0.72), control2: P(nX + noseHalfW * 0.42, nBot))
    cg.addCurve(to: P(nX - noseHalfW, nMidY), control1: P(nX - noseHalfW * 0.42, nBot), control2: P(nX - noseHalfW * 0.94, nTop + noseH * 0.72))
    cg.addCurve(to: P(nX, nTop), control1: P(nX - noseHalfW * 1.06, nTop + noseH * 0.10), control2: P(nX - noseHalfW * 0.65, nTop))
    cg.closeSubpath()

    return Path(cg)
  }
}

/// Rounded-square Momonga brand mark used in onboarding.
struct MomongaMark: View {
  var size: CGFloat = 40
  @Environment(\.colorScheme) private var scheme
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    let r = size * 0.26
    let shape = RoundedRectangle(cornerRadius: r, style: .continuous)
    let px = 1 / max(displayScale, 1)
    let inset = size * 0.15
    ZStack {
      shape.fill(scheme == .dark ? Color.white.opacity(0.11) : Color.white.opacity(0.95))
      shape.strokeBorder(scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.09), lineWidth: px)
      MomongaLogoShape()
        .fill(
          scheme == .dark ? Color.white.opacity(0.94) : Color.black.opacity(0.84),
          style: FillStyle(eoFill: true)
        )
        .padding(inset)
    }
    .frame(width: size, height: size)
  }
}

struct StatusPill: View {
  let text: String
  let color: Color
  var symbol: String? = nil
  @Environment(\.colorScheme) private var scheme
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    let px = 1 / max(displayScale, 1)
    HStack(spacing: 5) {
      if let symbol {
        Image(systemName: symbol).font(.system(size: 9.5, weight: .bold))
      } else {
        Circle().fill(color).frame(width: 6, height: 6)
      }
      Text(text).font(.system(size: 11, weight: .semibold))
    }
    .foregroundStyle(color)
    .padding(.horizontal, 8.5)
    .frame(height: 22)
    .background(Capsule(style: .circular).fill(color.opacity(scheme == .dark ? 0.13 : 0.11)))
    .overlay(Capsule(style: .circular).strokeBorder(color.opacity(scheme == .dark ? 0.24 : 0.18), lineWidth: px))
  }
}

/// A new result owns its full display interval, even when its text repeats.
@MainActor @Observable
final class RowFeedback {
  private(set) var result: (ok: Bool, text: String)?
  @ObservationIgnored private var dismissal: Task<Void, Never>?

  @discardableResult
  func show(_ ok: Bool, _ text: String, duration: Duration = .seconds(4)) -> Task<Void, Never> {
    dismissal?.cancel()
    withAnimation(.snappy) { result = (ok, text) }
    let task = Task { [weak self] in
      do { try await Task.sleep(for: duration) } catch { return }
      guard !Task.isCancelled else { return }
      withAnimation(.snappy) { self?.result = nil }
    }
    dismissal = task
    return task
  }

  @ViewBuilder func row(minHeight: CGFloat = 38) -> some View {
    if let result {
      RowDivider(leading: 0)
      ResultLine(ok: result.ok, text: result.text)
        .padding(.horizontal, Metrics.rowInset)
        .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
    }
  }
}

/// Transient inline feedback (test results, sync results).
struct ResultLine: View {
  let ok: Bool
  let text: String

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
        .font(.system(size: 11))
        .foregroundStyle(ok ? Color.ok : Color.warn)
      Text(text)
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

// MARK: - Selection

struct SelectionMark: View {
  let selected: Bool

  var body: some View {
    ZStack {
      Circle()
        .strokeBorder(selected ? Color.clear : Color.secondary.opacity(0.35), lineWidth: 1)
      if selected {
        Circle().fill(Color.accentColor)
        Image(systemName: "checkmark")
          .font(.system(size: 8, weight: .heavy))
          .foregroundStyle(.white)
      }
    }
    .frame(width: 16, height: 16)
    .animation(.snappy(duration: 0.18), value: selected)
  }
}

/// Let the longest caption determine the height of every choice in the row.
struct ChoiceTileRow<Content: View>: View {
  @ViewBuilder let content: Content

  var body: some View {
    HStack(spacing: 12) { content }
      .fixedSize(horizontal: false, vertical: true)
  }
}

struct ChoiceTile: View {
  let symbol: String
  let title: String
  let caption: String
  let selected: Bool
  let action: () -> Void
  @State private var hovering = false
  @Environment(\.colorScheme) private var scheme
  @Environment(\.displayScale) private var displayScale

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  static func selectionAnimation(reduceMotion: Bool) -> Animation? {
    reduceMotion ? nil : .snappy(duration: 0.2)
  }

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
    let px = 1 / max(displayScale, 1)
    Button(action: action) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(alignment: .top) {
          Image(systemName: symbol)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .frame(width: 28, height: 28)
            .background(
              Circle()
                .fill(selected ? Color.accentColor.opacity(scheme == .dark ? 0.15 : 0.11) : Color.fillMedium)
            )
          Spacer(minLength: 4)
          SelectionMark(selected: selected)
        }
        VStack(alignment: .leading, spacing: 2.5) {
          Text(title)
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
          Text(caption)
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 12)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background {
        ZStack {
          shape
            .fill(selected ? Color.cardSelectedFill : Color.card)
            .shadow(color: .cardShadow, radius: 1, y: 0.5)
            .shadow(color: .cardShadow, radius: hovering ? 12 : 8, y: hovering ? 4 : 2)
          if selected {
            shape.fill(Color.accentColor.opacity(scheme == .dark ? 0.05 : 0.03))
          } else if hovering {
            shape.fill(Color.fillSubtle)
          }
        }
      }
      .overlay {
        if selected {
          shape.strokeBorder(
            Color.accentColor.opacity(scheme == .dark ? 0.52 : 0.62),
            lineWidth: 1.0
          )
        } else {
          shape.strokeBorder(
            hovering ? Color.cardBorderHover : Color.cardBorder,
            lineWidth: px
          )
        }
      }
      .contentShape(shape)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .onHover { hovering = $0 }
    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
    .animation(Self.selectionAnimation(reduceMotion: reduceMotion), value: selected)
  }
}

/// Radio-style row inside a card.
struct RadioRow: View {
  let title: String
  let detail: String
  var badge: String? = nil
  var leadingColumnWidth: CGFloat = 16
  let selected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 12) {
        SelectionMark(selected: selected)
          .frame(width: leadingColumnWidth, alignment: .center)
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Text(title).font(.rowTitle).foregroundStyle(.primary)
            if let badge {
              Text(badge)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .frame(height: 16)
                .background(Capsule(style: .circular).fill(Color.fillMedium))
            }
          }
          Text(detail).font(.rowDetail).foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, Metrics.rowInset)
      .padding(.vertical, 10)
      .frame(minHeight: 50)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}

// MARK: - Unified Neutral Segmented Control & Toolbar Chrome

enum ControlScale {
  case regular  // 30pt — toolbars, inline beside InputField
  case compact  // 28pt — inside 48pt SettingRow / FieldRow
  case mini     // 24pt — compact popovers

  var height: CGFloat {
    switch self {
    case .regular: return Metrics.controlHeight
    case .compact: return Metrics.controlHeightCompact
    case .mini: return Metrics.controlHeightMini
    }
  }
  var fontSize: CGFloat {
    switch self {
    case .regular: return 12.5
    case .compact: return 12
    case .mini: return 11.5
    }
  }
  var horizontalPadding: CGFloat {
    switch self {
    case .regular: return 11
    case .compact: return 10
    case .mini: return 8
    }
  }
  var minSegmentWidth: CGFloat {
    switch self {
    case .regular: return 30
    case .compact: return 28
    case .mini: return 26
    }
  }
}

struct SegmentOption<Value: Hashable>: Identifiable {
  let value: Value
  let title: String
  let templateImage: String?
  var symbol: String? = nil
  let dotColor: Color?
  var menu: (() -> AnyView)?
  var badgeCount: Int? = nil
  var badgeColor: Color = .warn
  var id: Value { value }

  init(
    _ value: Value,
    _ title: String,
    symbol: String? = nil,
    templateImage: String? = nil,
    dotColor: Color? = nil,
    badgeCount: Int? = nil,
    badgeColor: Color = .warn
  ) {
    self.value = value
    self.title = title
    self.symbol = symbol
    self.templateImage = templateImage
    self.dotColor = dotColor
    self.badgeCount = badgeCount
    self.badgeColor = badgeColor
  }

  init<Content: View>(_ value: Value, _ title: String, @ViewBuilder menu: @escaping () -> Content) {
    self.init(value, title)
    self.menu = { AnyView(menu()) }
  }
}

enum SegmentDistribution {
  /// Equal-width cells hugging the widest label (ideal in toolbars beside SearchBox).
  case equalFit
  /// Equal-width cells filling proposed width (ideal inside FieldRow or fixed width).
  case fill
}

struct SegmentedControl<Value: Hashable>: View {
  @Binding var selection: Value
  let options: [SegmentOption<Value>]
  var size: ControlScale = .compact
  var distribution: SegmentDistribution = .fill

  @Namespace private var thumbNamespace
  @State private var hoveredValue: Value?
  @Environment(\.colorScheme) private var scheme
  @Environment(\.displayScale) private var displayScale
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var px: CGFloat { 1 / max(displayScale, 1) }

  init(
    selection: Binding<Value>,
    options: [SegmentOption<Value>],
    size: ControlScale = .compact,
    distribution: SegmentDistribution = .fill
  ) {
    self._selection = selection
    self.options = options
    self.size = size
    self.distribution = distribution
  }

  init(
    selection: Binding<Value>,
    items: [Value],
    size: ControlScale = .compact,
    distribution: SegmentDistribution = .fill,
    title: (Value) -> String
  ) {
    self.init(
      selection: selection,
      options: items.map { SegmentOption($0, title($0)) },
      size: size,
      distribution: distribution
    )
  }

  var body: some View {
    let layout: AnyLayout = distribution == .equalFit
      ? AnyLayout(EqualWidthHStack(spacing: 2, minItemWidth: size.minSegmentWidth))
      : AnyLayout(HStackLayout(spacing: 2))

    layout {
      ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
        segmentButton(option, index: index)
      }
    }
    .padding(Metrics.controlInset)
    .frame(height: size.height)
    .background(Capsule(style: .circular).fill(Color.controlTrack))
    .overlay(Capsule(style: .circular).strokeBorder(Color.controlTrackBorder, lineWidth: px))
    .opacity(isEnabled ? 1 : 0.45)
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder
  private func segmentButton(_ option: SegmentOption<Value>, index: Int) -> some View {
    let isSelected = selection == option.value
    let isHovered = hoveredValue == option.value

    let label =
      HStack(spacing: 4.5) {
        if let color = option.dotColor {
          Circle().fill(color)
            .overlay(Circle().strokeBorder(.black.opacity(0.1), lineWidth: px))
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
        }
        if let symbol = option.symbol {
          Image(systemName: symbol)
            .font(.system(size: size.fontSize - 1, weight: .medium))
        }
        if let name = option.templateImage, let image = NSImage(named: name) {
          Image(nsImage: image).renderingMode(.template).resizable().scaledToFit()
            .frame(width: 18, height: 16)
            .accessibilityLabel(option.title)
            .help(option.title)
        } else {
          Text(option.title)
            .font(.system(size: size.fontSize, weight: isSelected ? .medium : .regular))
            .lineLimit(1)
        }
        if option.menu != nil {
          Image(systemName: "chevron.down")
            .font(.system(size: 9, weight: .semibold))
            .accessibilityHidden(true)
        }
        if let count = option.badgeCount, count > 0 {
          Text(count > 99 ? "99+" : "\(count)")
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(option.badgeColor)
            .padding(.horizontal, 4.5)
            .frame(minWidth: 16)
            .frame(height: 15)
            .background(Capsule(style: .circular).fill(option.badgeColor.opacity(scheme == .dark ? 0.16 : 0.13)))
        }
      }
      .foregroundStyle(isSelected ? Color.primary : (isHovered ? Color.primary.opacity(0.84) : Color.secondary))
      .padding(.horizontal, size.horizontalPadding)
      .frame(
        minWidth: size.minSegmentWidth,
        maxWidth: .infinity,
        maxHeight: .infinity
      )
      .background {
        if isSelected {
          Capsule(style: .circular)
            .fill(Color.controlThumb)
            .overlay(
              Capsule(style: .circular).strokeBorder(
                scheme == .dark ? Color.white.opacity(0.10) : Color.controlThumbBorder,
                lineWidth: px
              )
            )
            .shadow(color: scheme == .light ? .black.opacity(0.06) : .clear, radius: 1.5, y: 0.5)
            .matchedGeometryEffect(id: "thumb", in: thumbNamespace)
        } else if isHovered {
          Capsule(style: .circular).fill(scheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.035))
        }
      }
      .overlay(alignment: .trailing) {
        if options.count > 2, index < options.count - 1 {
          let next = options[index + 1].value
          let showTick = !isSelected && !isHovered && selection != next && hoveredValue != next
          Rectangle()
            .fill(Color.hairline)
            .frame(width: px, height: size.height * 0.42)
            .offset(x: 1)
            .opacity(showTick ? 1 : 0)
        }
      }
      .contentShape(Capsule(style: .circular))
    Group {
      if let menu = option.menu {
        Menu(content: menu) { label }
          .menuStyle(.button)
          .menuIndicator(.hidden)
      } else {
        Button {
          guard selection != option.value else { return }
          withAnimation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0.0)) {
            selection = option.value
          }
        } label: { label }
      }
    }
    .buttonStyle(.plain)
    .onHover { over in
      withAnimation(.easeOut(duration: 0.12)) {
        hoveredValue = over ? option.value : (hoveredValue == option.value ? nil : hoveredValue)
      }
    }
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
  }
}

private struct EqualWidthHStack: Layout {
  var spacing: CGFloat = 2
  var minItemWidth: CGFloat = 28

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard !subviews.isEmpty else { return .zero }
    let maxW = max(minItemWidth, subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0)
    let maxH = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
    let naturalW = maxW * CGFloat(subviews.count) + spacing * CGFloat(max(0, subviews.count - 1))
    let finalW = proposal.width.map { min(naturalW, $0) } ?? naturalW
    return CGSize(width: max(0, finalW), height: proposal.height ?? maxH)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    guard !subviews.isEmpty else { return }
    let totalSpacing = spacing * CGFloat(max(0, subviews.count - 1))
    let cellW = max(0, (bounds.width - totalSpacing) / CGFloat(subviews.count))
    var x = bounds.minX
    for view in subviews {
      view.place(
        at: CGPoint(x: x, y: bounds.minY),
        proposal: ProposedViewSize(width: cellW, height: bounds.height)
      )
      x += cellW + spacing
    }
  }
}

struct ToolbarChrome: ViewModifier {
  var size: ControlScale = .regular
  var hovering: Bool = false
  var pressed: Bool = false
  @Environment(\.displayScale) private var displayScale

  func body(content: Content) -> some View {
    let px = 1 / max(displayScale, 1)
    content
      .frame(width: size.height, height: size.height)
      .background(
        Circle().fill(
          pressed ? Color.controlSurfacePressed
            : (hovering ? Color.controlSurfaceHover : Color.controlSurface)
        )
      )
      .overlay(
        Circle().strokeBorder(
          hovering ? Color.controlBorderHover : Color.controlBorder,
          lineWidth: px
        )
      )
      .contentShape(Circle())
      .animation(.easeOut(duration: 0.12), value: hovering)
  }
}

struct ToolbarIconButton: View {
  let symbol: String
  var help: String = ""
  var size: ControlScale = .regular
  var tint: Color = .secondary
  var isBusy: Bool = false
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      Group {
        if isBusy {
          ProgressView().controlSize(.mini)
        } else {
          Image(systemName: symbol)
            .font(.system(size: size == .mini ? 11 : 12.5, weight: .medium))
            .foregroundStyle(hovering ? Color.primary : tint)
        }
      }
      .modifier(ToolbarChrome(size: size, hovering: hovering))
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(help)
    .onHover { hovering = $0 }
  }
}

struct ToolbarMenuIcon: View {
  let symbol: String
  var size: ControlScale = .regular
  @State private var hovering = false

  var body: some View {
    Image(systemName: symbol)
      .font(.system(size: size == .mini ? 10.5 : 12.5, weight: .medium))
      .foregroundStyle(hovering ? Color.primary : Color.secondary)
      .modifier(ToolbarChrome(size: size, hovering: hovering))
      .onHover { hovering = $0 }
  }
}

// MARK: - Small icon button

struct ControlFeedback {
  let enabled: Bool
  let hovering: Bool
  var highlighted: Bool { enabled && hovering }
  func opacity(disabled: Double) -> Double { enabled ? 1 : disabled }
}

struct IconButton: View {
  let symbol: String
  var help: String = ""
  var tint: Color = .secondary
  let action: () -> Void
  @State private var hovering = false
  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    let feedback = ControlFeedback(enabled: isEnabled, hovering: hovering)
    let activeHover = feedback.highlighted
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(activeHover ? Color.primary : tint)
        .frame(width: 28, height: 28)
        .background(
          Circle()
            .fill(activeHover ? Color.fillMedium : Color.clear)
        )
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .opacity(feedback.opacity(disabled: 0.4))
    .help(help)
    .accessibilityLabel(help)
    .onHover { hovering = isEnabled && $0 }
    .onChange(of: isEnabled) { _, enabled in
      if !enabled { hovering = false }
    }
    .animation(.easeOut(duration: 0.12), value: activeHover)
  }
}
