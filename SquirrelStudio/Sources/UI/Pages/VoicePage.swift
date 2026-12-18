import AppKit
import Carbon
import SwiftUI

struct VoicePage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var l10n = L10n.shared
  @State private var inputDevices: [AudioInputDevice] = []
  @State private var showUnsupportedStreamingTip = false
  @State private var tipDismissTask: Task<Void, Never>?

  private var settings: AppSettings { coordinator.settings }
  private var supportsStreaming: Bool { settings.asrProvider.isStreaming }
  private var effectiveInlineLive: Bool { supportsStreaming && settings.inlineLivePreview }

  private var isSelectedMicDisconnected: Bool {
    settings.audioInputPreference == .specific
      && !settings.preferredMicUID.isEmpty
      && !inputDevices.contains(where: { $0.id == settings.preferredMicUID })
  }

  private var micSelectionBinding: Binding<String> {
    Binding(
      get: {
        switch settings.audioInputPreference {
        case .preferBuiltIn:
          return "prefer_builtin"
        case .systemDefault:
          return "system_default"
        case .specific:
          return settings.preferredMicUID.isEmpty ? "prefer_builtin" : "uid:\(settings.preferredMicUID)"
        }
      },
      set: { newValue in
        if newValue == "prefer_builtin" {
          coordinator.updateSettings {
            $0.audioInputPreference = .preferBuiltIn
            $0.preferredMicUID = ""
          }
        } else if newValue == "system_default" {
          coordinator.updateSettings {
            $0.audioInputPreference = .systemDefault
            $0.preferredMicUID = ""
          }
        } else if newValue.hasPrefix("uid:") {
          let uid = String(newValue.dropFirst(4))
          coordinator.updateSettings {
            $0.audioInputPreference = .specific
            $0.preferredMicUID = uid
          }
        }
      }
    )
  }

  var body: some View {
    Page(
      title: L("快捷键", "Shortcuts"),
      subtitle: L("触发方式、输入行为与音频反馈", "Trigger mode, input behavior, and audio feedback")
    ) {
      FormSection(L("快捷键", "Shortcut")) {
        HotKeyRecorderCard(coordinator: coordinator)
      }

      FormSection(L("触发方式", "Trigger Mode")) {
        HStack(spacing: 12) {
          ForEach(TriggerMode.allCases) { mode in
            ChoiceTile(
              symbol: mode.symbol,
              title: mode.shortTitle,
              caption: mode.caption,
              selected: settings.triggerMode == mode
            ) {
              coordinator.updateSettings { $0.triggerMode = mode }
            }
          }
        }
      }

      FormSection(
        L("输入方式", "Input Behavior"),
        footer: effectiveInlineLive
          ? L("开启后按下快捷键即切至小飞鼠；仅支持流式识别引擎。", "Switches to Momonga immediately on press. Requires a streaming recognition engine.")
          : nil
      ) {
        Card {
          if supportsStreaming {
            ToggleRow(
              title: L("光标处实时显示", "Live Preview at Cursor"),
              detail: L("边说边输出，结束后替换为整理文本", "Stream text as you speak, then replace with polished text"),
              icon: "text.cursor",
              isOn: coordinator.binding(\.inlineLivePreview)
            )
          } else {
            SettingRow(
              title: L("光标处实时显示", "Live Preview at Cursor"),
              detail: L("当前引擎（\(settings.activeASRDisplayName)）不支持流式出字", "\(settings.activeASRDisplayName) doesn't support live streaming"),
              icon: "text.cursor"
            ) {
              Toggle("", isOn: .constant(false))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .disabled(true)
                .opacity(0.45)
                .overlay {
                  Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                      triggerUnsupportedStreamingTip()
                    }
                }
                .popover(isPresented: $showUnsupportedStreamingTip, arrowEdge: .trailing) {
                  VStack(alignment: .leading, spacing: 4) {
                    Text(L("当前模型不支持流式显示", "Live Preview Unavailable"))
                      .font(.system(size: 12, weight: .semibold))
                      .foregroundStyle(.primary)
                    Text(L(
                      "「\(settings.activeASRDisplayName)」为整句离线/批量识别，需在录音结束后一次填入；仅豆包、百炼与 Apple 本地听写支持光标处实时显示。",
                      "\(settings.activeASRDisplayName) transcribes after recording ends. Use Doubao, DashScope, or Apple Dictation for live streaming at the cursor."
                    ))
                    .font(.rowDetail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                  }
                  .padding(12)
                  .frame(width: 260, alignment: .leading)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
              triggerUnsupportedStreamingTip()
            }
          }
          RowDivider(leading: 54)
          Group {
            RadioRow(
              title: L("填入时切输入法", "Switch Input Method on Insert"),
              detail: L("录音时保持当前输入法，填入时切至小飞鼠并自动切回", "Keep your current input source while speaking; switch to Momonga to insert, then switch back"),
              badge: L("推荐", "Recommended"),
              leadingColumnWidth: 26,
              selected: !effectiveInlineLive && settings.switchTiming == .switchLate
            ) {
              coordinator.updateSettings { $0.switchTiming = .switchLate }
            }
            RowDivider(leading: 54)
            RadioRow(
              title: L("按下时切输入法", "Switch Input Method on Press"),
              detail: L("按下快捷键即切至小飞鼠，提前锁定输入焦点", "Switch to Momonga immediately on press to lock input focus"),
              leadingColumnWidth: 26,
              selected: effectiveInlineLive || settings.switchTiming == .switchFirst
            ) {
              coordinator.updateSettings { $0.switchTiming = .switchFirst }
            }
          }
          .opacity(effectiveInlineLive ? 0.45 : 1)
          .disabled(effectiveInlineLive)
          RowDivider(leading: 54)
          ToggleRow(
            title: L("填入失败时自动拷贝", "Copy on Insert Failure"),
            detail: L("无可用输入焦点时，将结果拷贝到剪贴板", "Copy text to the clipboard if no text field is focused"),
            icon: "doc.on.clipboard",
            isOn: coordinator.binding(\.autoCopyOnFallback)
          )
          RowDivider(leading: 54)
          SettingRow(
            title: L("浮窗位置", "Overlay Display"),
            detail: L("多显示器下的听写浮窗屏幕", "Which display shows the dictation overlay"),
            icon: "macwindow"
          ) {
            SegmentedControl(
              selection: coordinator.binding(\.hudScreenPlacement),
              options: [
                SegmentOption(.mouseScreen, L("鼠标屏", "Cursor")),
                SegmentOption(.mainScreen, L("主屏", "Main")),
              ],
              size: .compact,
              distribution: .fill
            )
            .frame(width: 148)
          }
        }
      }

      FormSection(L("音频与反馈", "Audio & Feedback")) {
        Card {
          SettingRow(title: L("麦克风", "Microphone"), detail: micDetail, icon: "mic") {
            micControl
          }
          RowDivider(leading: 54)
          ToggleRow(
            title: L("提示音与触感", "Sound & Haptics"),
            detail: L("开始、结束或取消听写时给出反馈", "Play feedback when starting, finishing, or canceling dictation"),
            icon: "speaker.wave.2",
            isOn: coordinator.binding(\.soundFeedbackEnabled)
          )
          RowDivider(leading: 54)
          ToggleRow(
            title: L("录音时压低音量", "Duck Audio While Recording"),
            detail: L("听写时自动降低媒体音量，结束后恢复", "Lower media volume during dictation and restore afterward"),
            icon: "speaker.minus",
            isOn: coordinator.binding(\.duckVolumeWhileRecording)
          )
        }
      }
    }
    .onAppear {
      coordinator.refreshSystemStatus()
      inputDevices = AudioRecorder.availableInputDevices()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      coordinator.refreshSystemStatus()
      inputDevices = AudioRecorder.availableInputDevices()
    }
    .onChange(of: coordinator.micAuthStatus) { _, status in
      if status == .authorized {
        inputDevices = AudioRecorder.availableInputDevices()
      }
    }
  }

  private var micDetail: String {
    switch coordinator.micAuthStatus {
    case .authorized:
      switch settings.audioInputPreference {
      case .preferBuiltIn:
        return L("避免蓝牙耳机切换至低音质通话模式", "Prevents Bluetooth headphones from switching to low-quality call mode")
      case .systemDefault:
        return L("跟随系统默认音频输入设备", "Follow macOS default audio input device")
      case .specific:
        return isSelectedMicDisconnected
          ? L("所选设备未连接，听写时将改用内建麦克风", "Selected device disconnected; using built-in mic instead")
          : L("始终使用所选麦克风", "Always use the selected microphone")
      }
    case .notDetermined:
      return L("首次听写前需要授权", "Required before your first dictation")
    default:
      return L("未获授权，请在“系统设置”中开启", "Access denied. Enable in System Settings.")
    }
  }

  @ViewBuilder private var micControl: some View {
    switch coordinator.micAuthStatus {
    case .authorized:
      Picker("", selection: micSelectionBinding) {
        Text(L("优先内建麦克风", "Prefer Built-in Mic")).tag("prefer_builtin")
        Text(L("跟随系统默认", "System Default")).tag("system_default")
        if !inputDevices.isEmpty || isSelectedMicDisconnected {
          Divider()
          ForEach(inputDevices) { dev in
            Text(dev.name).tag("uid:\(dev.id)")
          }
          if isSelectedMicDisconnected {
            Text(L("已断开设备（未连接）", "Disconnected Device")).tag("uid:\(settings.preferredMicUID)")
          }
        }
      }
      .labelsHidden()
      .pickerStyle(.menu)
      .controlSize(.small)
      .frame(maxWidth: 210, alignment: .trailing)
    case .notDetermined:
      Button(L("授权", "Allow")) { Task { await coordinator.requestMicrophonePermission() } }
        .controlSize(.small)
    default:
      Button(L("打开系统设置", "Open System Settings")) { SystemLinks.openMicrophonePrivacy() }
        .controlSize(.small)
    }
  }

  private func triggerUnsupportedStreamingTip() {
    showUnsupportedStreamingTip = true
    tipDismissTask?.cancel()
    tipDismissTask = Task { @MainActor in
      try? await Task.sleep(for: .seconds(3.5))
      if !Task.isCancelled {
        showUnsupportedStreamingTip = false
      }
    }
  }
}

// MARK: - Hotkey recorder

private extension StandaloneModifierKind {
  var keyCapLabel: String {
    switch self {
    case .none: return ""
    case .fn: return "Fn"
    case .rightOption: return L("右⌥", "R⌥")
    case .rightCommand: return L("右⌘", "R⌘")
    }
  }

  var hintLabel: String {
    switch self {
    case .none: return ""
    case .fn: return "Fn"
    case .rightOption: return L("右 ⌥", "Right ⌥")
    case .rightCommand: return L("右 ⌘", "Right ⌘")
    }
  }
}

struct HotKeyRecorderCard: View {
  private static let deviceLeftCommandMask: UInt64 = 0x0000_0008
  private static let deviceRightCommandMask: UInt64 = 0x0000_0010
  private static let deviceLeftOptionMask: UInt64 = 0x0000_0020
  private static let deviceRightOptionMask: UInt64 = 0x0000_0040

  @ObservedObject var coordinator: DictationCoordinator
  @State private var recording = false
  @State private var monitor: Any?
  @State private var hint: String?
  @State private var hovering = false
  @State private var pendingStandaloneModifier: StandaloneModifierKind = .none
  @State private var liveModifiers: [String] = []
  @State private var fnSystemUsage = Self.readAppleFnUsageType()

  private var spec: HotKeySpec { coordinator.settings.hotKey }

  var body: some View {
    Card {
      Button {
        recording ? stop() : start()
      } label: {
        ZStack {
          if recording {
            VStack(spacing: 10) {
              if pendingStandaloneModifier != .none {
                KeyCap(label: pendingStandaloneModifier.keyCapLabel, size: .large)
                  .overlay(
                    RoundedRectangle(cornerRadius: KeyCapSize.large.radius, style: .continuous)
                      .strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 1.5)
                      .padding(.bottom, KeyCapSize.large.depth)
                  )
              } else {
                HStack(spacing: 10) {
                  ForEach(liveModifiers, id: \.self) { mod in
                    KeyCap(label: mod, size: .large)
                  }
                  RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.accentColor.opacity(0.06))
                    .overlay(
                      RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                    )
                    .overlay {
                      Image(systemName: "keyboard")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(Color.accentColor.opacity(0.65))
                    }
                    .frame(width: 52, height: 52)
                }
              }
              Text(pendingStandaloneModifier != .none
                ? L("松开 \(pendingStandaloneModifier.hintLabel) 确认", "Release \(pendingStandaloneModifier.hintLabel) to confirm")
                : (hint ?? L("按下组合键，或单按 Fn / 右 ⌥ / 右 ⌘", "Press a key combo, or tap Fn / Right ⌥ / Right ⌘")))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hint == nil ? Color.accentColor : Color.warn)
            }
            .transition(.opacity)
          } else {
            VStack(spacing: 10) {
              KeyCapsRow(parts: spec.keyParts, size: .large)
              Text(L("点击修改快捷键", "Click to change shortcut"))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovering ? .secondary : .tertiary)
            }
            .transition(.opacity)
          }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 118)
        .background(
          RoundedRectangle(cornerRadius: Metrics.innerWellRadius, style: .continuous)
            .fill(recording ? Color.accentColor.opacity(0.06) : (hovering ? Color.fillMedium : Color.fillSubtle))
        )
        .overlay(
          RoundedRectangle(cornerRadius: Metrics.innerWellRadius, style: .continuous)
            .strokeBorder(recording ? Color.accentColor.opacity(0.35) : .clear, lineWidth: 1)
        )
        .padding(Metrics.innerWellInset)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .onHover { hovering = $0 }
      .animation(.easeOut(duration: 0.15), value: hovering)
      .animation(.snappy(duration: 0.2), value: recording)
      .animation(.snappy(duration: 0.15), value: pendingStandaloneModifier)
      .animation(.snappy(duration: 0.15), value: liveModifiers)

      RowDivider(leading: 0)

      HStack(spacing: 10) {
        Text(recording ? L("按 Esc 取消", "Press Esc to cancel") : L("全局生效 · 录音时按 Esc 取消", "Works globally · Press Esc to cancel while recording"))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
        Spacer(minLength: 8)
        if !recording {
          Menu(L("预设", "Presets")) {
            Toggle("Fn", isOn: quickPresetBinding(.fnSpec, checkFnUsage: true))
            Toggle(L("右 ⌥ Option", "Right ⌥ Option"), isOn: quickPresetBinding(.rightOptionSpec))
            Toggle(L("右 ⌘ Command", "Right ⌘ Command"), isOn: quickPresetBinding(.rightCommandSpec))
            Divider()
            Button(L("恢复默认 ⌃⌥D", "Reset to Default ⌃⌥D")) {
              coordinator.updateSettings { $0.hotKey = .defaultSpec }
            }
            .disabled(spec == .defaultSpec)
          }
          .controlSize(.small)
          .fixedSize()
        }
        if !coordinator.settings.dictationEnabled {
          StatusPill(text: L("已关闭", "Off"), color: .secondary, symbol: "pause")
        } else if coordinator.hotKeyStatus == noErr {
          StatusPill(text: L("已生效", "Active"), color: .ok, symbol: "checkmark")
        } else {
          StatusPill(text: L("已被占用", "In Use"), color: .warn, symbol: "exclamationmark")
        }
      }
      .padding(.horizontal, Metrics.rowInset)
      .frame(height: 44)

      if spec.isStandaloneFn && fnSystemUsage != 0 {
        RowDivider(leading: 0)
        HStack(spacing: 10) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 12))
            .foregroundStyle(Color.warn)
          Text(L("需将系统 🌐 键设为“不执行任何操作”以避免冲突", "Set the 🌐 key to “Do Nothing” in System Settings to avoid conflicts"))
            .font(.rowDetail)
            .foregroundStyle(.secondary)
          Spacer(minLength: 8)
          Button(L("键盘设置", "Keyboard Settings")) {
            SystemLinks.openKeyboardSettings()
          }
          .controlSize(.small)
        }
        .padding(.horizontal, Metrics.rowInset)
        .frame(height: 44)
      }
    }
    .onAppear { fnSystemUsage = Self.readAppleFnUsageType() }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      fnSystemUsage = Self.readAppleFnUsageType()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
      stop()
    }
    .onDisappear { stop() }
  }

  private func quickPresetBinding(_ target: HotKeySpec, checkFnUsage: Bool = false) -> Binding<Bool> {
    Binding(
      get: { spec == target },
      set: { _ in
        coordinator.updateSettings { $0.hotKey = target }
        if checkFnUsage {
          fnSystemUsage = Self.readAppleFnUsageType()
        }
      }
    )
  }

  private func start() {
    hint = nil
    pendingStandaloneModifier = .none
    liveModifiers = []
    recording = true
    coordinator.suspendHotKeyForRecording()
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
      return handle(event)
    }
  }

  private func handle(_ event: NSEvent) -> NSEvent? {
    let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
    let raw = UInt64(event.modifierFlags.rawValue)

    if event.type == .flagsChanged {
      var modsList: [String] = []
      if flags.contains(.control) { modsList.append("⌃") }
      if flags.contains(.option) { modsList.append("⌥") }
      if flags.contains(.shift) { modsList.append("⇧") }
      if flags.contains(.command) { modsList.append("⌘") }
      liveModifiers = modsList

      switch Int(event.keyCode) {
      case kVK_Function:
        let fnDown = (raw & CGEventFlags.maskSecondaryFn.rawValue) != 0
        let otherDown = !flags.isEmpty || event.modifierFlags.contains(.numericPad)
        if fnDown && !otherDown {
          hint = nil
          pendingStandaloneModifier = .fn
        } else if !fnDown && pendingStandaloneModifier == .fn && !otherDown {
          pendingStandaloneModifier = .none
          coordinator.updateSettings { $0.hotKey = .fnSpec }
          fnSystemUsage = Self.readAppleFnUsageType()
          stop()
        } else {
          pendingStandaloneModifier = .none
        }
        return nil

      case kVK_RightOption:
        let rightOptDown = (raw & Self.deviceRightOptionMask) != 0
        let leftOptDown = (raw & Self.deviceLeftOptionMask) != 0
        let otherDown = leftOptDown
          || !event.modifierFlags.intersection([.command, .control, .shift, .function, .numericPad]).isEmpty
        if rightOptDown && !otherDown {
          hint = nil
          pendingStandaloneModifier = .rightOption
        } else if !rightOptDown && pendingStandaloneModifier == .rightOption && !otherDown {
          pendingStandaloneModifier = .none
          coordinator.updateSettings { $0.hotKey = .rightOptionSpec }
          stop()
        } else {
          pendingStandaloneModifier = .none
        }
        return nil

      case kVK_RightCommand:
        let rightCmdDown = (raw & Self.deviceRightCommandMask) != 0
        let leftCmdDown = (raw & Self.deviceLeftCommandMask) != 0
        let otherDown = leftCmdDown
          || !event.modifierFlags.intersection([.option, .control, .shift, .function, .numericPad]).isEmpty
        if rightCmdDown && !otherDown {
          hint = nil
          pendingStandaloneModifier = .rightCommand
        } else if !rightCmdDown && pendingStandaloneModifier == .rightCommand && !otherDown {
          pendingStandaloneModifier = .none
          coordinator.updateSettings { $0.hotKey = .rightCommandSpec }
          stop()
        } else {
          pendingStandaloneModifier = .none
        }
        return nil

      default:
        pendingStandaloneModifier = .none
        return event
      }
    }

    let wasFnHeld = (pendingStandaloneModifier == .fn)
      || (event.modifierFlags.contains(.function) && !event.modifierFlags.contains(.numericPad))
    pendingStandaloneModifier = .none

    if event.keyCode == UInt16(kVK_Escape) && flags.isEmpty {
      stop()
      return nil
    }
    var mods: UInt32 = 0
    if flags.contains(.control) { mods |= UInt32(controlKey) }
    if flags.contains(.option) { mods |= UInt32(optionKey) }
    if flags.contains(.shift) { mods |= UInt32(shiftKey) }
    if flags.contains(.command) { mods |= UInt32(cmdKey) }
    let fKeys: Set<Int> = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]
    if mods == 0 && !fKeys.contains(Int(event.keyCode)) {
      hint = wasFnHeld
        ? L("Fn 仅支持单按；组合键请搭配 ⌃ ⌥ ⇧ ⌘", "Fn works standalone only; use ⌃ ⌥ ⇧ ⌘ for combinations")
        : L("按下组合键，或单按 Fn / 右 ⌥ / 右 ⌘", "Press a key combo, or tap Fn / Right ⌥ / Right ⌘")
      NSSound.beep()
      return nil
    }
    coordinator.updateSettings { $0.hotKey = HotKeySpec(keyCode: UInt32(event.keyCode), carbonModifiers: mods) }
    stop()
    return nil
  }

  private func stop() {
    if let m = monitor {
      NSEvent.removeMonitor(m)
      monitor = nil
    }
    pendingStandaloneModifier = .none
    liveModifiers = []
    if recording {
      recording = false
      hint = nil
      coordinator.resumeHotKeyAfterRecording()
    }
  }

  private static func readAppleFnUsageType() -> Int {
    guard let defaults = UserDefaults(suiteName: "com.apple.HIToolbox"),
          let obj = defaults.object(forKey: "AppleFnUsageType") as? NSNumber else {
      return 2
    }
    return obj.intValue
  }
}
