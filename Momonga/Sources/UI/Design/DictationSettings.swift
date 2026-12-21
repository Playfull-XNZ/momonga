import AppKit
import AVFoundation
import Combine
import SwiftUI

extension View {
  func dictationSetting(_ enabled: Bool) -> some View {
    disabled(!enabled)
      .allowsHitTesting(enabled)
      .saturation(enabled ? 1 : 0)
      .opacity(enabled ? 1 : 0.78)
  }
}

/// The former dictation pages, shown inside 听写 until it is rebuilt as one page.
enum DictationSection {
  case recognition, shortcuts, polish

  var label: String {
    switch self {
    case .recognition: return L("语音识别", "Speech Recognition")
    case .shortcuts: return L("快捷键与输入", "Shortcuts & Input")
    case .polish: return L("AI 整理", "AI Polish")
    }
  }
}

struct DictationSettingsPage<Content: View>: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  let page: DictationSection
  var subtitle: String? = nil
  @ViewBuilder var content: () -> Content

  private var enabled: Bool { coordinator.settings.dictationEnabled }

  var body: some View {
    Page(
      title: page.label,
      subtitle: subtitle,
      scrollToTopTrigger: nav.dictationScrollTrigger
    ) {
      if page == .recognition {
        DictationControls(coordinator: coordinator)
      } else if !enabled {
        Card {
          HStack {
            Label(L("听写已关闭", "Dictation is off"), systemImage: "mic.slash")
              .foregroundStyle(.secondary)
            Spacer()
            if coordinator.micAuthStatus == .authorized {
              Button(L("启用听写", "Enable Dictation")) {
                coordinator.updateSettings { $0.dictationEnabled = true }
              }
              .controlSize(.small)
            } else {
              Button(L("前往语音识别", "Open Speech Recognition")) { nav.showDictationSettings() }
                .controlSize(.small)
            }
          }
          .padding(.horizontal, Metrics.rowInset)
          .frame(minHeight: 52)
        }
      }
      VStack(alignment: .leading, spacing: Metrics.sectionGap) {
        content()
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .dictationSetting(enabled && (page != .recognition || (!coordinator.isRecording && !coordinator.isProcessing)))
    }
  }
}

private struct DictationControls: View {
  @ObservedObject var coordinator: DictationCoordinator
  private var enabled: Bool { coordinator.settings.dictationEnabled }

  private var instruction: String {
    guard enabled else {
      return L("启用后可通过快捷键听写，文字将自动填入光标位置", "Enable dictation to enter text at the cursor with your voice.")
    }
    let key = coordinator.preferredHotKey
    guard !coordinator.hotKeyConflicts.contains(key) else {
      return L("快捷键已被占用，请在“快捷键”中更换", "Choose an available shortcut in Shortcuts.")
    }
    switch coordinator.settings.effectiveTrigger(for: key) {
    case .hold:
      return L("按住 \(key.displayString) 说话，松开结束", "Hold \(key.displayString) to talk. Release to finish.")
    case .toggle:
      return L("按 \(key.displayString) 开始说话，再按一次结束", "Press \(key.displayString) to talk. Press again to finish.")
    case .smart:
      return L("按住 \(key.displayString) 说话，轻按可连续听写", "Hold \(key.displayString) to talk or tap for hands-free dictation.")
    }
  }

  var body: some View {
    Card {
      HStack(spacing: 16) {
        Image(systemName: enabled ? "waveform" : "mic.slash.fill")
          .font(.system(size: 23, weight: .medium))
          .foregroundStyle(.white)
          .frame(width: 48, height: 48)
          .background((enabled ? Color.accentColor : Color.gray).gradient, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
          .contentTransition(.symbolEffect(.replace))
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 4) {
          Text(L("启用听写", "Enable Dictation"))
            .font(.system(size: 18, weight: .semibold))
          Text(instruction)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 12)
        Toggle(L("启用听写", "Enable Dictation"), isOn: coordinator.binding(\.dictationEnabled))
          .labelsHidden()
          .toggleStyle(.switch)
          .controlSize(.extraLarge)
          .accessibilityHint(instruction)
      }
      .padding(.horizontal, 22)
      .padding(.vertical, 20)

      RowDivider(leading: 0)
      MicrophoneSetting(coordinator: coordinator)
        .dictationSetting(enabled && !coordinator.isRecording && !coordinator.isProcessing)
    }
  }
}

enum MicrophoneEvents {
  static func changes(in center: NotificationCenter) -> some Publisher<Notification, Never> {
    center.publisher(for: AVCaptureDevice.wasConnectedNotification)
      .merge(with: center.publisher(for: AVCaptureDevice.wasDisconnectedNotification))
      .receive(on: DispatchQueue.main)
  }
}

private struct MicrophoneSetting: View {
  @ObservedObject var coordinator: DictationCoordinator
  @State private var inputDevices: [AudioInputDevice] = []

  var body: some View {
    MicrophonePickerRow(coordinator: coordinator, inputDevices: inputDevices)
      .onChange(of: coordinator.settings.dictationEnabled, initial: true) { _, _ in refreshDevices() }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
        refreshDevices()
      }
      .onReceive(MicrophoneEvents.changes(in: .default)) { _ in refreshDevices() }
      .onChange(of: coordinator.micAuthStatus) { _, status in
        if status == .authorized { refreshDevices() }
      }
  }

  private func refreshDevices() {
    let status = AudioRecorder.authorizationStatus()
    if coordinator.micAuthStatus != status { coordinator.micAuthStatus = status }
    inputDevices = status == .authorized ? AudioRecorder.availableInputDevices() : []
  }
}

struct MicrophonePickerRow: View {
  @ObservedObject var coordinator: DictationCoordinator
  let inputDevices: [AudioInputDevice]
  private var settings: AppSettings { coordinator.settings }

  var body: some View {
    SettingRow(title: L("麦克风", "Microphone"), detail: micDetail, icon: "mic") {
      micControl
    }
  }

  private var isSelectedMicDisconnected: Bool {
    settings.audioInputPreference == .specific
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
          return "uid:\(settings.preferredMicUID)"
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

  var micDetail: String {
    switch coordinator.micAuthStatus {
    case .authorized:
      switch settings.audioInputPreference {
      case .preferBuiltIn:
        return L("没有可用的内建麦克风时改用系统默认", "Uses the system default if no built-in mic is available")
      case .systemDefault:
        return L("跟随系统默认音频输入设备", "Follow macOS default audio input device")
      case .specific:
        return isSelectedMicDisconnected
          ? L("未连接，暂用系统默认。请重新连接或选择其他麦克风", "Not connected, using the system default. Reconnect it or choose another.")
          : L("使用所选麦克风", "Uses the selected microphone")
      }
    case .notDetermined:
      return L("首次听写前需要授权", "Required before your first dictation")
    default:
      return L("未获授权，请在“系统设置”中允许访问", "Access denied. Enable in System Settings.")
    }
  }

  @ViewBuilder private var micControl: some View {
    switch coordinator.micAuthStatus {
    case .authorized:
      Picker(L("麦克风", "Microphone"), selection: micSelectionBinding) {
        Text(L("优先内建麦克风", "Prefer Built-in Mic")).tag("prefer_builtin")
        Text(L("跟随系统默认", "System Default")).tag("system_default")
        if !inputDevices.isEmpty || isSelectedMicDisconnected {
          Divider()
          ForEach(inputDevices) { dev in
            Text(dev.name).tag("uid:\(dev.id)")
          }
          if isSelectedMicDisconnected {
            Text(L("所选设备未连接", "Disconnected Device")).tag("uid:\(settings.preferredMicUID)")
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
}
