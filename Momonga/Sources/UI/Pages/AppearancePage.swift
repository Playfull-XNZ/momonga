import AppKit
import SwiftUI

struct AppearancePage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var l10n = L10n.shared
  @State private var fontOptions: [RimeFontOption] = []
  @State private var externalIconStyle: ExternalIMEIconStyle = RimeConfigManager.shared.currentExternalIconStyle()
  @State private var deployFeedback: (ok: Bool, text: String)?
  @State private var confirmReset = false

  private var isDirty: Bool { coordinator.isRimeDraftDirty }
  private var capsuleOn: Bool { coordinator.rimeDraft.capsuleEnabled }

  var body: some View {
    Page(
      title: L("外观", "Appearance"),
      subtitle: L("候选栏样式与系统显示图标", "Candidate bar style and system icons"),
      bottomPadding: isDirty ? 96 : Metrics.pageBottom
    ) {
      Button(L("恢复默认…", "Reset…")) {
        confirmReset = true
      }
      .controlSize(.small)
    } content: {
      FormSection(title: L("候选栏", "Candidate Bar")) {
        Text(L("实际尺寸预览", "Actual Size Preview"))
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
            .disabled(!capsuleOn)
            RowDivider()
            Group {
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
            RowDivider()
            ToggleRow(title: L("展开箭头", "Expand Arrow"), isOn: $coordinator.rimeDraft.capsuleShowChevron)
              .opacity(capsuleOn ? 1 : 0.45)
              .disabled(!capsuleOn)
            if let deployFeedback {
              RowDivider(leading: 0)
              ResultLine(ok: deployFeedback.ok, text: deployFeedback.text)
                .padding(.horizontal, Metrics.rowInset)
                .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            }
          }
        }
      }

      FormSection(L("系统显示", "System Display")) {
        Card {
          SettingRow(
            title: L("输入法图标", "Input Source Icon"),
            detail: L("随签名版输入法内置，不可单独更改", "Bundled with the signed input method")
          ) {
            Text(externalIconStyle.label).foregroundStyle(.secondary)
          }
          RowDivider()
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
    }
    .overlay(alignment: .bottom) {
      if isDirty {
        DeployBar(
          revert: { withAnimation(.snappy(duration: 0.22)) { coordinator.revertRimeDraft() } },
          deploy: {
            Task {
              let ok = await coordinator.deployRimeDraft()
              flashDeploy(ok, ok ? L("外观设置已保存并重新部署", "Appearance settings saved and deployed") : L("保存或部署失败，请检查输入法状态及配置文件。", "Failed to save or deploy. Check the input method status and configuration."))
            }
          }
        )
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .animation(.snappy(duration: 0.25), value: isDirty)
    .onAppear(perform: refresh)
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      externalIconStyle = RimeConfigManager.shared.currentExternalIconStyle()
    }
    .onChange(of: coordinator.rimeDraft.fontFace) { _, newFace in
      fontOptions = RimeConfigManager.shared.availableCandidateFonts(including: newFace)
    }
    .alert(L("恢复默认外观？", "Reset Appearance to Defaults?"), isPresented: $confirmReset) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Reset"), role: .destructive) {
        Task {
          let ok = await coordinator.resetAppearanceToDefaults()
          flashDeploy(ok, ok ? L("已恢复默认外观并重新部署", "Appearance reset and redeployed") : L("保存或部署失败，请检查输入法状态及配置文件。", "Failed to save or deploy. Check the input method status and configuration."))
        }
      }
    } message: {
      Text(L("此操作将把候选栏样式、尺寸、字体与状态提示还原为默认设置并重新部署，不会影响其他页面的未部署更改。", "Resets the candidate bar style, size, font, and indicators to their defaults and redeploys. Undeployed changes on other pages will not be affected."))
    }
  }

  private func refresh() {
    coordinator.refreshSystemStatus()
    externalIconStyle = RimeConfigManager.shared.currentExternalIconStyle()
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
  @State private var containerWidth: CGFloat = Metrics.column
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
    let isRight = snap.capsuleEnabled && (snap.capsulePlacement == "inline_right" || snap.capsulePlacement == "right")
    let fs = CGFloat(snap.fontPoint)
    let barHeight = snap.capsuleEnabled
      ? max(CGFloat(snap.capsuleHeight), fs + 8)
      : max(fs + 12, 28)
    let availableColumn = containerWidth > 0 ? min(containerWidth, Metrics.column) : Metrics.column
    let inset: CGFloat = 28
    let spacing: CGFloat = 10
    let leading = isRight ? Self.lineWidth + spacing : Self.indent
    let visibleWidth = min(CGFloat(snap.capsuleWidth), max(180, availableColumn - 2 * inset - leading))

    ZStack(alignment: .leading) {
      Color.editorSurface

      if isRight {
        HStack(alignment: .center, spacing: spacing) {
          compositionLine
          candidateBar(width: visibleWidth)
        }
        .padding(.horizontal, inset)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
      } else {
        VStack(alignment: .leading, spacing: spacing) {
          compositionLine
          candidateBar(width: visibleWidth)
            .padding(.leading, Self.indent)
        }
        .padding(.horizontal, inset)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .frame(minHeight: max(112, barHeight + 78))
    .frame(maxWidth: .infinity)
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

  private func candidateBar(width: CGFloat) -> some View {
    let fs = CGFloat(snap.fontPoint)
    let h = snap.capsuleEnabled
      ? max(CGFloat(snap.capsuleHeight), fs + 8)
      : max(fs + 12, 28)
    let showChevron = snap.capsuleEnabled && snap.capsuleShowChevron
    let inset: CGFloat = 3
    let pillHeight = max(18, h - inset * 2)
    let outerShape = RoundedRectangle(
      cornerRadius: snap.capsuleEnabled ? h / 2 : 8,
      style: snap.capsuleEnabled ? .circular : .continuous
    )
    let highlightShape = RoundedRectangle(
      cornerRadius: snap.capsuleEnabled ? pillHeight / 2 : 5,
      style: snap.capsuleEnabled ? .circular : .continuous
    )

    let displayedCandidates = Array(candidates.prefix(max(3, min(10, snap.pageSize))))
    let candidateFont: Font = NSFont(name: snap.fontFace, size: fs) != nil
      ? .custom(snap.fontFace, size: fs)
      : .system(size: fs, weight: .regular)

    let chevronReserve: CGFloat = showChevron ? 28 : 10
    let stripWidth = max(40, width - inset - chevronReserve)

    return HStack(spacing: 0) {
      HStack(spacing: max(11, fs * 0.65)) {
        ForEach(Array(displayedCandidates.enumerated()), id: \.offset) { i, c in
          HStack(spacing: 4.5) {
            Text("\(i + 1)")
              .font(.system(size: max(10, fs * 0.68), weight: .medium))
              .monospacedDigit()
              .foregroundStyle(i == 0 ? Color.white.opacity(0.84) : Color.secondary.opacity(0.8))
            Text(c)
              .font(candidateFont)
              .foregroundStyle(i == 0 ? Color.white : Color.primary.opacity(0.94))
          }
          .padding(.horizontal, i == 0 ? 11 : 1)
          .frame(height: pillHeight)
          .background {
            if i == 0 {
              highlightShape.fill(Color.accentColor)
            }
          }
          .fixedSize()
        }
      }
      .frame(width: stripWidth, height: h, alignment: .leading)
      .clipped()
      .mask(
        HStack(spacing: 0) {
          Rectangle()
          LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
            .frame(width: 16)
        }
      )

      if showChevron {
        Image(systemName: "chevron.down")
          .font(.system(size: max(9.5, fs * 0.62), weight: .semibold))
          .foregroundStyle(.secondary.opacity(0.7))
          .frame(width: chevronReserve, height: h, alignment: .center)
      }
    }
    .padding(.leading, inset)
    .padding(.trailing, showChevron ? 0 : 10)
    .frame(width: width, height: h, alignment: .leading)
    .background {
      outerShape.fill(
        scheme == .dark
          ? Color(white: 0.165, opacity: 0.94)
          : Color(white: 0.995, opacity: 0.95)
      )
    }
    .clipShape(outerShape)
    .overlay {
      outerShape.strokeBorder(
        scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.09),
        lineWidth: 0.75
      )
    }
    .shadow(color: .black.opacity(scheme == .dark ? 0.48 : 0.12), radius: 14, y: 6)
    .shadow(color: .black.opacity(scheme == .dark ? 0.24 : 0.05), radius: 2, y: 1)
  }
}
