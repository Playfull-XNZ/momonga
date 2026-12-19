import AppKit
import SwiftUI

struct AppearancePage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @State private var fontOptions: [RimeFontOption] = []
  @State private var deployFeedback: (ok: Bool, text: String)?
  @State private var confirmReset = false

  private var isDirty: Bool { coordinator.isRimeDraftDirty }
  private var capsuleOn: Bool { coordinator.rimeDraft.capsuleEnabled }

  var body: some View {
    Page(
      title: L("外观", "Appearance"),
      subtitle: L("候选栏样式与状态提示", "Candidate bar style and status indicators"),
      bottomPadding: isDirty ? 96 : Metrics.pageBottom
    ) {
      Button(L("恢复默认…", "Reset…")) {
        confirmReset = true
      }
      .controlSize(.small)
      .disabled(coordinator.isAppearanceAtDefault || !updater.controls.canEditConfiguration)
    } content: {
      FormSection(title: L("候选栏", "Candidate Bar")) {
        Text(coordinator.rimeDraft.hasAppearanceOverrides
          ? L("内置样式预览", "Built-in Style Preview")
          : L("实际尺寸预览", "Actual Size Preview"))
          .font(.rowDetail)
          .foregroundStyle(.tertiary)
      } content: {
        VStack(spacing: 12) {
          CandidatePreview(snap: coordinator.rimeDraft)
          Card {
            ToggleRow(
              title: L("胶囊样式", "Capsule Style"),
              detail: L("单行胶囊外观，跟随光标显示", "Single-row capsule bar that follows the cursor"),
              isOn: $coordinator.rimeDraft.capsuleEnabled
            )
            RowDivider()
            Group {
              FieldRow(title: L("位置", "Placement"), controlWidth: 210) {
                SegmentedControl(
                  selection: $coordinator.rimeDraft.capsulePlacement,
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
              FieldRow(title: L("宽度", "Width"), controlWidth: 250) {
                HStack(spacing: 12) {
                  Slider(value: Binding(
                    get: { Double(coordinator.rimeDraft.capsuleWidth) },
                    set: { coordinator.rimeDraft.capsuleWidth = Int($0.rounded()) }
                  ), in: 240...600)
                  .controlSize(.small)
                  Text("\(coordinator.rimeDraft.capsuleWidth) pt")
                    .font(.system(size: 13, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .frame(minWidth: 46, alignment: .trailing)
                }
              }
              RowDivider()
              SettingRow(title: L("高度", "Height")) {
                ValueStepper(value: $coordinator.rimeDraft.capsuleHeight, range: 22...48, unit: "pt")
              }
              RowDivider()
              ToggleRow(title: L("展开箭头", "Expand Arrow"), isOn: $coordinator.rimeDraft.capsuleShowChevron)
            }
            .opacity(capsuleOn ? 1 : 0.45)
            .disabled(!capsuleOn)
            RowDivider()
            FieldRow(title: L("字体", "Font"), controlWidth: 210) {
              Picker("", selection: $coordinator.rimeDraft.fontFace) {
                ForEach(fontOptions) { font in
                  Text(font.displayName).tag(font.postScriptName)
                }
              }
              .labelsHidden()
            }
            RowDivider()
            SettingRow(title: L("字号", "Font Size")) {
              ValueStepper(value: $coordinator.rimeDraft.fontPoint, range: 12...28, unit: "pt")
            }
            RowDivider()
            SettingRow(title: L("每页候选", "Candidates per Page")) {
              ValueStepper(value: $coordinator.rimeDraft.pageSize, range: 3...10, unit: L("个", ""))
            }
          }
        }
      }

      FormSection(L("状态提示", "Status Indicators")) {
        Card {
          ToggleRow(
            title: L("菜单栏中英文图标", "Menu Bar Mode Indicator"),
            detail: L("在系统菜单栏显示当前中英文输入状态", "Show the current Chinese or English input mode in the menu bar"),
            isOn: Binding(
              get: { !coordinator.rimeDraft.hideMenuStatusIcon },
              set: { coordinator.rimeDraft.hideMenuStatusIcon = !$0 }
            )
          )
          RowDivider()
          ToggleRow(
            title: L("切换提示", "Switch Indicator"),
            detail: L("切换中英文或拼音方案时显示浮动提示", "Show a floating indicator when switching input mode or Pinyin scheme"),
            isOn: Binding(
              get: { !coordinator.rimeDraft.hideStatusPopup },
              set: { coordinator.rimeDraft.hideStatusPopup = !$0 }
            )
          )
        }
      }

      if let deployFeedback {
        ResultLine(ok: deployFeedback.ok, text: deployFeedback.text)
          .padding(.horizontal, 4)
      }
    }
    .overlay(alignment: .bottom) {
      if isDirty {
        DeployBar(
          revert: { withAnimation(.snappy(duration: 0.22)) { coordinator.revertRimeDraft() } },
          deploy: {
            guard updater.controls.canEditConfiguration else { return }
            Task {
              let ok = await coordinator.deployRimeDraft()
              flashDeploy(ok, ok ? L("输入法设置已保存并重新部署", "Input method settings saved and deployed") : L("保存或部署失败，请检查输入法状态及配置文件。", "Failed to save or deploy. Check the input method status and configuration."))
            }
          }
        )
        .disabled(!updater.controls.canEditConfiguration)
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .animation(.snappy(duration: 0.25), value: isDirty)
    .onAppear(perform: refresh)
    .onChange(of: coordinator.rimeDraft.fontFace) { _, newFace in
      fontOptions = RimeConfigManager.shared.availableCandidateFonts(including: newFace)
    }
    .alert(L("恢复默认外观？", "Reset Appearance to Defaults?"), isPresented: $confirmReset) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Reset"), role: .destructive) {
        guard updater.controls.canEditConfiguration else {
          flashDeploy(false, L("正在更新或检查更新，请稍后再试。", "An update or update check is in progress. Try again shortly."))
          return
        }
        Task {
          let ok = await coordinator.resetAppearanceToDefaults()
          flashDeploy(ok, ok ? L("已恢复默认外观并重新部署", "Appearance reset and redeployed") : L("保存或部署失败，请检查输入法状态及配置文件。", "Failed to save or deploy. Check the input method status and configuration."))
        }
      }
    } message: {
      Text(L("恢复内置候选栏和默认状态提示，停用自定义外观并保留主题预设。其他页面的未保存更改会保留。", "Restore the built-in candidate bar and default indicators. Custom styling will be turned off. Saved presets and unsaved changes on other pages will be kept."))
    }
  }

  private func refresh() {
    coordinator.refreshSystemStatus()
    fontOptions = RimeConfigManager.shared.availableCandidateFonts(including: coordinator.rimeDraft.fontFace)
  }

  private func flashDeploy(_ ok: Bool, _ text: String) {
    withAnimation(.snappy) { deployFeedback = (ok, text) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
      if deployFeedback?.text == text { withAnimation(.snappy) { deployFeedback = nil } }
    }
  }
}

// MARK: - Live candidate preview (1:1 point scale)

struct CandidatePreview: View {
  let snap: RimeSettingsSnapshot
  var loops: Bool = false
  @State private var containerWidth: CGFloat = 460
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var visibleLength = 1

  private static let prefix = "就决定是你了，"
  private static let pinyin = "xiao fei shu"
  private static let textSize: CGFloat = 15
  private static let indent = CGFloat(prefix.count) * textSize
  private static let lineWidth: CGFloat = {
    let font = NSFont.systemFont(ofSize: textSize)
    let width = (pinyin as NSString).size(withAttributes: [.font: font]).width
    return indent + ceil(width) + 4
  }()
  private var composition: String {
    reduceMotion ? Self.pinyin : String(Self.pinyin.prefix(visibleLength))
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
    let available = min(containerWidth, Metrics.column) - 2 * inset
    let wantsRight = snap.capsulePlacement == "inline_right" || snap.capsulePlacement == "right"
    let isRight = snap.capsuleEnabled && wantsRight && available >= Self.lineWidth + spacing + 240
    let indent = isRight ? Self.lineWidth + spacing : min(Self.indent, max(0, available - 240))
    let width = min(CGFloat(snap.capsuleWidth), max(240, available - indent))
    let style = previewStyle(width: width)
    let barHeight = snap.capsuleEnabled
      ? SquirrelCapsuleView.barHeight(for: style)
      : max(style.font.pointSize + 12, 28)
    let words = Array(candidates.prefix(max(3, min(10, snap.pageSize))))
    let bar = candidateBar(style: style, words: words, height: barHeight, inline: isRight)
      .frame(width: width, height: barHeight)
      .allowsHitTesting(false)
      .shadow(color: .black.opacity(scheme == .dark ? 0.48 : 0.12), radius: 14, y: 6)
      .shadow(color: .black.opacity(scheme == .dark ? 0.24 : 0.05), radius: 2, y: 1)

    ZStack(alignment: .leading) {
      Color.editorSurface

      if isRight {
        HStack(alignment: .center, spacing: spacing) {
          compositionLine
          bar
        }
        .padding(.horizontal, inset)
        .padding(.vertical, 24)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
      } else {
        VStack(alignment: .leading, spacing: spacing) {
          compositionLine
          bar.padding(.leading, indent)
        }
        .padding(.horizontal, inset)
        .padding(.vertical, 24)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
      }
    }
    .frame(minWidth: 0, maxWidth: .infinity, minHeight: max(112, barHeight + 78), alignment: .leading)
    .onGeometryChange(for: CGFloat.self) { proxy in
      proxy.size.width
    } action: { newWidth in
      if newWidth > 0, abs(containerWidth - newWidth) > 0.5 {
        containerWidth = newWidth
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
    .cardSurface()
    .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: snap)
    .task(id: reduceMotion) {
      guard !reduceMotion else { return }
      while !Task.isCancelled {
        visibleLength = 1
        if loops {
          do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
        }
        for length in 2...Self.pinyin.count where Self.pinyin.prefix(length).last != " " {
          do { try await Task.sleep(for: .milliseconds(115)) } catch { return }
          visibleLength = length
        }
        guard loops else { return }
        do { try await Task.sleep(for: .seconds(4.5)) } catch { return }
      }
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

  private func previewStyle(width: CGFloat) -> CapsuleStyle {
    let style = CapsuleStyle(fontFace: snap.fontFace, fontPoint: snap.fontPoint)
    style.capsuleWidth = width
    style.capsuleHeight = CGFloat(snap.capsuleHeight)
    style.capsuleShowChevron = snap.capsuleShowChevron
    return style
  }

  @ViewBuilder
  private func candidateBar(style: CapsuleStyle, words: [String], height: CGFloat, inline: Bool) -> some View {
    if snap.capsuleEnabled {
      NativeCandidatePreview(style: style, words: words, inline: inline)
    } else {
      // The legacy, non-capsule panel uses its own text layout.
      HStack(spacing: max(11, style.font.pointSize * 0.65)) {
        ForEach(Array(words.enumerated()), id: \.offset) { i, word in
          HStack(spacing: 4.5) {
            Text("\(i + 1)")
              .font(Font(style.capsuleLabelFont))
              .foregroundStyle(i == 0 ? Color.white.opacity(0.84) : Color.secondary)
            Text(word)
              .font(Font(style.font))
              .foregroundStyle(i == 0 ? Color.white : Color.primary)
          }
          .padding(.horizontal, i == 0 ? 5 : 1)
          .frame(height: height - 5)
          .background {
            if i == 0 { RoundedRectangle(cornerRadius: 5).fill(Color.accentColor) }
          }
          .fixedSize()
        }
      }
      .padding(.horizontal, 2.5)
      .frame(width: style.capsuleWidth, height: height, alignment: .leading)
      .clipped()
      .modifier(CandidateSurface(shape: RoundedRectangle(cornerRadius: 8)))
    }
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
    SquirrelCapsuleView.updateBackground(surface, radius: bar.fittedSize.height / 2)
    bar.frame = surface.bounds
  }
}

private struct CandidateSurface: ViewModifier {
  let shape: RoundedRectangle

  func body(content: Content) -> some View {
    if #available(macOS 26.0, *) {
      content.glassEffect(.regular, in: shape)
    } else {
      content.background(.regularMaterial, in: shape)
    }
  }
}
