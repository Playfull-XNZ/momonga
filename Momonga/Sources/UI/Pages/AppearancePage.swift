import AppKit
import SwiftUI

/// 外观: how the candidate bar, the dictation pill and the input source icon look. Each change
/// shows in the preview at once and is saved by itself.
struct AppearancePage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @State private var confirmReset = false

  var body: some View {
    Page(title: L("外观", "Appearance")) {
      AppearanceControls(appearance: $coordinator.rimeDraft.appearance, switchKeysWork: coordinator.rimeDraft.switchKeysWork)
      if let choice = coordinator.inputIcon {
        Card {
          InputIconRow(choice: choice, changing: coordinator.changingIcon, needsRestart: coordinator.iconNeedsRestart) { next in
            Task { await coordinator.setInputIcon(next) }
          }
          .disabled(coordinator.applyingConfiguration || coordinator.isRecording || coordinator.isProcessing)
        }
      }
      AdvancedSection {
        Card { CandidateBarSize(appearance: $coordinator.rimeDraft.appearance) }
        Button(L("恢复默认…", "Restore Defaults…")) { confirmReset = true }
          .disabled(coordinator.isAppearanceAtDefault)
      }
    }
    .onAppear { coordinator.refreshInputIcon() }
    .onDisappear { coordinator.flushAppearance() }
    .alert(L("恢复默认外观？", "Restore the Default Appearance?"), isPresented: $confirmReset) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Restore Defaults"), role: .destructive) {
        Task { await coordinator.resetAppearanceToDefaults() }
      }
    } message: {
      Text(L("候选栏、听写浮窗和提示会恢复默认。", "The candidate bar, dictation pill and hints go back to their defaults."))
    }
  }
}

/// The preview and everything that changes what it shows, except the bar's size under 高级.
struct AppearanceControls: View {
  @Binding var appearance: CandidateAppearance
  /// Whether Shift or Caps Lock switches 中/英. Without one the 中/英 item never shows.
  var switchKeysWork = true
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  // Looking up an optional font by name can synchronously open FontRegistryUI.
  private static let fonts: [(String, String, String)] = {
    let installed = Set(NSFontManager.shared.availableFonts)
    return [
      ("PingFangSC-Regular", "苹方 · 常规", "PingFang SC Regular"),
      ("PingFangSC-Medium", "苹方 · 中等", "PingFang SC Medium"),
      ("HiraginoSansGB-W3", "冬青黑体", "Hiragino Sans GB"),
      ("STHeitiSC-Light", "华文黑体", "Heiti SC"),
      ("STSongti-SC-Regular", "宋体", "Songti SC"),
      ("STKaitiSC-Regular", "楷体", "Kaiti SC"),
      ("LXGWWenKai-Regular", "霞鹜文楷", "LXGW WenKai"),
      ("MiSans-Regular", "MiSans", "MiSans"),
      ("SourceHanSansSC-Regular", "思源黑体", "Source Han Sans"),
    ].filter { installed.contains($0.0) }
  }()

  var body: some View {
    FormSection(footer: reduceTransparency
      ? L("系统已开启“降低透明度”，玻璃效果会减弱。", "Reduce Transparency is on in System Settings, so glass looks less see-through.")
      : nil
    ) {
      VStack(spacing: 12) {
        CandidatePreview(appearance: appearance, showsVoice: true)
        style
      }
    }

    FormSection(L("候选栏", "Candidate Bar")) {
      Card {
        FieldRow(title: L("位置", "Position"), controlWidth: 250) {
          SegmentedControl(
            selection: $appearance.capsulePlacement,
            options: [
              SegmentOption("auto", L("自动", "Auto")),
              SegmentOption("below", L("下方", "Below")),
              SegmentOption("inline_right", L("右侧", "Right")),
            ],
            size: .compact,
            distribution: .fill
          )
        }
        RowDivider()
        FieldRow(title: L("字体", "Font"), controlWidth: 250) {
          Picker(L("字体", "Font"), selection: $appearance.fontFace) {
            if !Self.fonts.contains(where: { $0.0 == appearance.fontFace }) {
              Text(appearance.fontFace).tag(appearance.fontFace)
            }
            ForEach(Self.fonts, id: \.0) { face, zh, en in
              Text(L(zh, en)).tag(face)
            }
          }
          .labelsHidden()
        }
        RowDivider()
        SettingRow(title: L("字号", "Font Size")) {
          ValueStepper(value: $appearance.fontPoint, range: 12...28, unit: "pt")
        }
      }
    }

    FormSection(L("提示", "Hints")) {
      Card {
        ToggleRow(title: L("切换中英文时显示提示", "Show a Hint When Switching Chinese/English"),
                  isOn: Binding(get: { !appearance.hideStatusPopup }, set: { appearance.hideStatusPopup = !$0 }))
        RowDivider()
        let modeItem = Self.modeItemRow(appearance, switchKeysWork: switchKeysWork)
        ToggleRow(title: L("菜单栏显示中/英", "Show Chinese/English in the Menu Bar"), detail: modeItem.detail,
                  isOn: Binding(get: { modeItem.isOn }, set: { appearance.hideMenuStatusIcon = !$0 }))
          .disabled(!modeItem.enabled)
      }
    }
  }

  /// The row for the input method's own 中/英 item, beside the system's input menu. The item is on
  /// by default but only shows while Shift or Caps Lock switches 中/英. Without one the row is off,
  /// disabled and says why.
  static func modeItemRow(_ appearance: CandidateAppearance, switchKeysWork: Bool) -> (isOn: Bool, enabled: Bool, detail: String?) {
    (appearance.showsModeItem(switchKeys: switchKeysWork), switchKeysWork,
     switchKeysWork ? nil : L("Shift 和 Caps Lock 都不切换中英文", "Neither Shift nor Caps Lock switches Chinese/English"))
  }

  private var style: some View {
    Card {
      FieldRow(title: L("显示模式", "Appearance"), controlWidth: 250) {
        SegmentedControl(selection: $appearance.mode, options: [
          SegmentOption(.system, L("跟随系统", "System")),
          SegmentOption(.light, L("浅色", "Light"), symbol: "sun.max"),
          SegmentOption(.dark, L("深色", "Dark"), symbol: "moon"),
        ])
      }
      RowDivider()
      AccentPicker(selection: $appearance.accent)
      RowDivider()
      FieldRow(title: L("形状", "Shape"), controlWidth: 250) {
        SegmentedControl(selection: $appearance.shape, options: [
          SegmentOption(.capsule, L("胶囊", "Capsule"), symbol: "capsule"),
          SegmentOption(.rounded, L("圆角", "Rounded"), symbol: "rectangle"),
        ])
      }
      RowDivider()
      FieldRow(title: L("玻璃", "Glass"), controlWidth: 250) {
        GlassSlider(selection: $appearance.glass)
      }
    }
  }
}

/// 高级: the candidate bar's width, height and expand arrow.
private struct CandidateBarSize: View {
  @Binding var appearance: CandidateAppearance

  var body: some View {
    FieldRow(title: L("宽度", "Width"), controlWidth: 250) {
      HStack(spacing: 12) {
        Slider(value: Binding(
          get: { Double(appearance.capsuleWidth) },
          set: { appearance.capsuleWidth = Int($0.rounded()) }
        ), in: 240...600)
        .controlSize(.small)
        .accessibilityLabel(L("候选栏宽度", "Candidate Bar Width"))
        Text("\(appearance.capsuleWidth) pt")
          .font(.system(size: 13, weight: .medium))
          .monospacedDigit()
          .frame(minWidth: 46, alignment: .trailing)
      }
    }
    RowDivider()
    SettingRow(title: L("高度", "Height")) {
      ValueStepper(value: $appearance.capsuleHeight, range: 22...48, unit: "pt")
    }
    RowDivider()
    ToggleRow(title: L("展开箭头", "Expand Arrow"), isOn: $appearance.capsuleShowChevron)
  }
}

/// The input source icon in the menu bar. macOS only loads a new one when the Mac starts up.
private struct InputIconRow: View {
  let choice: InputIconChoice
  let changing: Bool
  let needsRestart: Bool
  let select: (InputIconChoice) -> Void

  var body: some View {
    SettingRow(title: L("输入法图标", "Input Source Icon"),
               detail: needsRestart ? L("重启 Mac 后生效", "Takes effect after you restart your Mac") : nil) {
      picker.disabled(changing)
    }
  }

  var picker: some View {
    SegmentedControl(selection: Binding(get: { choice }, set: select), options: [
      SegmentOption(.momonga, L("飞鼠头", "Momonga"), templateImage: "rime-momonga"),
      SegmentOption(.zhong, L("中", "Zhong"), templateImage: "rime-zhong"),
    ])
    .frame(width: 108)
  }
}

#if MOMONGA_TESTS
extension AppearancePage {
  /// The icon row as the page draws it, for tests that check both icons stay visible.
  static func iconRow(_ choice: InputIconChoice, needsRestart: Bool) -> some View {
    InputIconRow(choice: choice, changing: false, needsRestart: needsRestart) { _ in }
  }

  static func iconPicker(_ choice: InputIconChoice) -> some View {
    InputIconRow(choice: choice, changing: false, needsRestart: false) { _ in }.picker
  }
}
#endif

private extension CandidateAppearance.Accent {
  var title: String {
    switch self {
    case .system: return L("跟随系统", "System")
    case .blue: return L("蓝色", "Blue")
    case .purple: return L("紫色", "Purple")
    case .pink: return L("粉色", "Pink")
    case .red: return L("红色", "Red")
    case .orange: return L("橙色", "Orange")
    case .yellow: return L("黄色", "Yellow")
    case .green: return L("绿色", "Green")
    case .graphite: return L("石墨色", "Graphite")
    }
  }
}

struct AccentPicker: View {
  typealias Accent = CandidateAppearance.Accent
  static let colors = Accent.allCases.filter { $0 != .blue && $0 != .system }
  @Binding var selection: Accent

  // The menu represents all remaining colors and only commits a choice on selection.
  private var segment: Binding<Accent?> {
    Binding(
      get: { Self.colors.contains(selection) ? nil : selection },
      set: { if let accent = $0 { selection = accent } }
    )
  }

  var body: some View {
    FieldRow(title: L("强调色", "Accent Color"), controlWidth: 250) {
      SegmentedControl(selection: segment, options: [
        SegmentOption(.system, Accent.system.title),
        SegmentOption(.blue, Accent.blue.title, dotColor: Color(nsColor: Accent.blue.color)),
        SegmentOption(nil, L("自选", "Other")) {
          Picker(L("强调色", "Accent Color"), selection: $selection) {
            ForEach(Self.colors, id: \.self) { accent in
              Label(accent.title, systemImage: "circle.fill")
                .tag(accent)
                .tint(Color(nsColor: accent.color))
                .foregroundStyle(Color(nsColor: accent.color))
            }
          }
          .pickerStyle(.palette)
          .labelsHidden()
        },
      ])
      .accessibilityValue(selection.title)
    }
  }
}

struct GlassSlider: View {
  typealias Glass = CandidateAppearance.Glass
  @Binding var selection: Glass

  var position: Binding<Double> {
    Binding(
      get: { selection == .clear ? 0 : (selection == .regular ? 1 : 2) },
      set: { selection = $0 < 0.5 ? .clear : ($0 < 1.5 ? .regular : .dense) }
    )
  }

  private func label(_ glass: Glass) -> String {
    switch glass {
    case .clear: return L("通透", "Clear")
    case .regular: return L("标准", "Regular")
    case .dense: return L("厚实", "Dense")
    }
  }

  private func endpoint(_ glass: Glass) -> some View {
    let symbol: String
    if glass == .dense {
      symbol = "capsule.on.rectangle.fill"
    } else if #available(macOS 27.0, *) {
      symbol = "capsule.on.rectangle.liquid.glass"
    } else {
      symbol = "capsule.on.rectangle"
    }
    return Image(systemName: symbol)
      .font(.system(size: 13))
      .foregroundStyle(.secondary)
      .frame(width: 16, height: 20)
      .contentShape(Rectangle())
      .onTapGesture { selection = glass }
      .accessibilityHidden(true)
  }

  var body: some View {
    HStack(spacing: 5.5) {
      endpoint(.clear)
      Slider(value: position, in: 0...2, step: 1)
        .controlSize(.regular)
        .accessibilityLabel(L("玻璃", "Glass"))
        .accessibilityValue(label(selection))
      endpoint(.dense)
    }
  }
}

// MARK: - Live candidate preview

struct CandidatePreview: View {
  let appearance: CandidateAppearance
  var showsVoice: Bool = false
  @State private var containerWidth: CGFloat = 460
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var frameIndex = 0
  @State private var speechDemo = DictationDemo()

  private static let prefix = "就决定是你了，"
  private static let pinyin = "xiao fei shu"
  // One clock for both previews. Spaces belong to the next keystroke.
  static let frames = pinyin.indices.filter { pinyin[$0] != " " }.map { String(pinyin[...$0]) }
  static let frameInterval = Duration.milliseconds(115)
  static let endHold = Duration.seconds(15)

  // Merge both sets of deadlines. Only update the candidate row on a keystroke.
  static let pairedFrames: [(offset: Duration, key: Int, speech: Int)] = {
    let keys = frames.count - 1, words = DictationDemo.partials.count
    let keyTicks = (0...keys).map { $0 * words }
    let speechTicks = (0...words).map { $0 * keys }
    return Set(keyTicks + speechTicks).sorted().map { tick in
      (frameInterval * tick / words, tick / words, tick / keys)
    }
  }()
  private static let textSize: CGFloat = 15
  private static let indent = ceil((prefix as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: textSize)]).width)
  private static let lineWidth: CGFloat = {
    let font = NSFont.systemFont(ofSize: textSize)
    let width = (pinyin as NSString).size(withAttributes: [.font: font]).width
    return indent + ceil(width) + 4
  }()
  private var composition: String {
    reduceMotion ? Self.pinyin : Self.frames[frameIndex]
  }

  private var candidates: [String] {
    if composition.contains(" s") {
      return ["小飞鼠", "消费数", "小飞书", "小肥鼠", "小飞", "消费", "小", "笑", "晓", "消"]
    }
    if composition.contains(" f") {
      return ["消费", "小飞", "小费", "晓飞", "小菲", "校费", "笑飞", "小", "笑", "晓"]
    }
    return ["小", "笑", "晓", "消", "校", "肖", "效", "萧", "销", "宵"]
  }

  var body: some View {
    let inset: CGFloat = 28
    let spacing: CGFloat = 10
    let available = max(240, floor(min(containerWidth, Metrics.column) - 2 * inset))
    let isRight = appearance.capsulePlacement == "inline_right" && available >= Self.lineWidth + spacing + 240
    let room = isRight ? available - Self.lineWidth - spacing : available
    let width = min(CGFloat(appearance.capsuleWidth), room)
    let style = previewStyle(width: Int(width))
    let indent = isRight ? 0 : max(0, min(Self.indent - style.firstCandidateInset, available - width))
    let barHeight = SquirrelCapsuleView.barHeight(for: style)
    let layout = isRight
      ? AnyLayout(HStackLayout(spacing: spacing))
      // The underline extends one point below the line. Leave five points clear.
      : AnyLayout(VStackLayout(alignment: .leading, spacing: CapsuleStyle.compositionGap))

    VStack(spacing: 20) {
      layout {
        compositionLine
        NativeCandidatePreview(style: style, words: candidates, inline: isRight)
          .frame(width: width, height: barHeight)
          .allowsHitTesting(false)
          .shadow(color: .black.opacity(scheme == .dark ? 0.48 : 0.12), radius: 14, y: 6)
          .shadow(color: .black.opacity(scheme == .dark ? 0.24 : 0.05), radius: 2, y: 1)
          .padding(.leading, indent)
      }
      .frame(minWidth: 0, maxWidth: .infinity, minHeight: max(64, barHeight + 30), alignment: .leading)
      if showsVoice {
        VoicePillPreview(appearance: appearance, demo: speechDemo, maxWidth: available)
      }
    }
    .padding(.horizontal, inset)
    .padding(.vertical, 24)
    .background {
      Color.editorSurface
      if showsVoice {
        // Both samples cross the same bands so changes in blur stay visible.
        LinearGradient(colors: [.blue.opacity(0.05), .cyan.opacity(0.27), .indigo.opacity(0.38)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
        Ellipse()
          .fill(LinearGradient(colors: [.indigo.opacity(0.46), .blue.opacity(0.06)],
                               startPoint: .top, endPoint: .bottom))
          .scaleEffect(x: 1.25, y: 1.6)
          .rotationEffect(.degrees(-22))
          .offset(x: 90, y: 86)
        Ellipse()
          .fill(LinearGradient(colors: [.cyan.opacity(0.48), .blue.opacity(0.04)],
                               startPoint: .top, endPoint: .bottom))
          .overlay { Ellipse().stroke(.white.opacity(scheme == .dark ? 0.28 : 0.65), lineWidth: 2.5) }
          .scaleEffect(x: 1.25, y: 1.6)
          .rotationEffect(.degrees(-22))
          .offset(x: 90, y: 154)
      }
    }
    .onGeometryChange(for: CGFloat.self) { proxy in
      proxy.size.width
    } action: { newWidth in
      if newWidth > 0, abs(containerWidth - newWidth) > 0.5 {
        containerWidth = newWidth
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
    .cardSurface()
    // AppKit repacks immediately. Interpolating its frame would clip the new row.
    .animation(nil, value: appearance)
    .task(id: reduceMotion) {
      if reduceMotion {
        if showsVoice { speechDemo.show(step: DictationDemo.partials.count) }
        return
      }
      do {
        while !Task.isCancelled {
          if showsVoice {
            let start = ContinuousClock.now
            for frame in Self.pairedFrames {
              try await Task.sleep(until: start + frame.offset, clock: .continuous)
              if frameIndex != frame.key { frameIndex = frame.key }
              if frame.speech == 0 || speechDemo.step != frame.speech { speechDemo.show(step: frame.speech) }
            }
            try await Task.sleep(for: Self.endHold)
          } else {
            frameIndex = 0
            try await Task.sleep(for: .milliseconds(220))
            for frame in Self.frames.indices.dropFirst() {
              try await Task.sleep(for: Self.frameInterval)
              frameIndex = frame
            }
            try await Task.sleep(for: .seconds(4.5))
          }
        }
      } catch { return }
    }
  }

  private var compositionLine: some View {
    HStack(spacing: 0) {
      Text(Self.prefix)
        .foregroundStyle(.primary.opacity(0.68))
      Text(composition)
        .overlay(alignment: .bottom) {
          Rectangle()
            .fill(Color.primary.opacity(0.42))
            .frame(height: 1)
            .offset(y: 1)
        }
      RoundedRectangle(cornerRadius: 1, style: .continuous)
        .fill(Color.accentColor)
        .frame(width: 2, height: 17)
        .padding(.leading, 2)
    }
    .font(.system(size: Self.textSize, weight: .regular))
    .fixedSize()
  }

  private func previewStyle(width: Int) -> CapsuleStyle {
    var preview = appearance
    preview.capsuleWidth = width
    return CapsuleStyle(appearance: preview)
  }
}

// The sample text is synthetic. Measurement, drawing and material come from the IME.
struct NativeCandidatePreview: NSViewRepresentable {
  let style: CapsuleStyle
  let words: [String]
  let inline: Bool

  func makeCoordinator() -> SquirrelCapsuleView { SquirrelCapsuleView(frame: .zero) }

  func makeNSView(context: Context) -> NSView {
    context.coordinator.makeBackgroundView()
  }

  func updateNSView(_ surface: NSView, context: Context) {
    let bar = context.coordinator
    let items = words.enumerated().map { CapsuleCandidateItem(globalIndex: $0.offset, text: $0.element) }
    let rows = SquirrelCapsuleView.packRows(items: items, theme: style, expanded: false)
    bar.configureDynamic(theme: style, rows: rows, expanded: false, activeRow: 0, activeCol: 0,
                         scrollTopRow: 0, hasMoreCandidates: true, chevronPointsUp: inline)
    SquirrelCapsuleView.updateBackground(
      surface, radius: style.appearance.cornerRadius(for: bar.fittedSize.height), appearance: style.appearance
    )
    bar.frame = surface.bounds
  }
}
