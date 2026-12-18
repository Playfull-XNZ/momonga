import AppKit
import Carbon
import SwiftUI

// MARK: - Layout metrics

enum Metrics {
  /// Readable measure for every page's content column.
  static let column: CGFloat = 680
  static let pageHorizontal: CGFloat = 28
  static let pageTop: CGFloat = 8
  static let pageBottom: CGFloat = 48
  static let sectionGap: CGFloat = 28
  static let sectionHeaderGap: CGFloat = 8
  static let toolbarGap: CGFloat = 16
  /// Outer card corner radius (nested wells with 6pt inset use 10pt -> 10 + 6 = 16).
  static let cardRadius: CGFloat = 16
  static let innerWellInset: CGFloat = 6
  static let innerWellRadius: CGFloat = 10
  static let tileRadius: CGFloat = 14
  static let controlHeight: CGFloat = 30
  static let controlHeightCompact: CGFloat = 28
  static let controlHeightMini: CGFloat = 24
  static let controlRadius: CGFloat = 8
  static let controlRadiusMini: CGFloat = 7
  static let controlInset: CGFloat = 2
  static let fieldRadius: CGFloat = controlRadius
  static let rowInset: CGFloat = 16
  static let fieldWidth: CGFloat = 330
}

// MARK: - Color palette

extension Color {
  init(light: NSColor, dark: NSColor) {
    self.init(nsColor: NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
    })
  }

  private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
  }

  static let canvas = Color(light: rgb(245, 245, 247), dark: rgb(26, 26, 28))
  static let card = Color(light: .white, dark: rgb(255, 255, 255, 0.048))
  static let cardBorder = Color(light: rgb(0, 0, 0, 0.085), dark: rgb(255, 255, 255, 0.10))
  static let cardBorderHover = Color(light: rgb(0, 0, 0, 0.13), dark: rgb(255, 255, 255, 0.15))
  static let cardSelectedFill = Color(light: .white, dark: rgb(255, 255, 255, 0.072))
  static let cardTopHighlight = Color(light: rgb(255, 255, 255, 0.9), dark: rgb(255, 255, 255, 0.14))
  static let cardShadow = Color(light: rgb(0, 0, 0, 0.045), dark: .clear)
  static let hairline = Color(light: rgb(0, 0, 0, 0.07), dark: rgb(255, 255, 255, 0.08))
  static let fillSubtle = Color(light: rgb(0, 0, 0, 0.032), dark: rgb(255, 255, 255, 0.045))
  static let fillMedium = Color(light: rgb(0, 0, 0, 0.06), dark: rgb(255, 255, 255, 0.088))
  static let fieldFill = Color(light: rgb(0, 0, 0, 0.028), dark: rgb(0, 0, 0, 0.26))
  static let fieldBorder = Color(light: rgb(0, 0, 0, 0.12), dark: rgb(255, 255, 255, 0.12))
  static let editorSurface = Color(light: rgb(251, 251, 253), dark: rgb(33, 33, 37))

  // Neutral control surface tokens
  static let controlTrack = Color(light: rgb(0, 0, 0, 0.055), dark: rgb(0, 0, 0, 0.28))
  static let controlTrackBorder = Color(light: rgb(0, 0, 0, 0.085), dark: rgb(255, 255, 255, 0.095))
  static let controlThumb = Color(light: .white, dark: rgb(255, 255, 255, 0.145))
  static let controlThumbTopHighlight = Color(light: .clear, dark: rgb(255, 255, 255, 0.22))
  static let controlThumbBorder = Color(light: rgb(0, 0, 0, 0.09), dark: rgb(255, 255, 255, 0.07))
  static let controlThumbShadow = Color(light: rgb(0, 0, 0, 0.09), dark: rgb(0, 0, 0, 0.34))
  static let controlSurface = Color(light: rgb(255, 255, 255, 0.90), dark: rgb(255, 255, 255, 0.055))
  static let controlSurfaceHover = Color(light: .white, dark: rgb(255, 255, 255, 0.10))
  static let controlSurfacePressed = Color(light: rgb(0, 0, 0, 0.04), dark: rgb(255, 255, 255, 0.035))
  static let controlBorder = Color(light: rgb(0, 0, 0, 0.115), dark: rgb(255, 255, 255, 0.115))
  static let controlBorderHover = Color(light: rgb(0, 0, 0, 0.18), dark: rgb(255, 255, 255, 0.18))
  static let sidebarWell = Color(light: rgb(0, 0, 0, 0.045), dark: rgb(255, 255, 255, 0.065))

  static let ok = Color(light: rgb(22, 128, 56), dark: rgb(72, 212, 118))
  static let warn = Color(light: rgb(164, 96, 0), dark: rgb(255, 184, 64))
  static let danger = Color(light: rgb(214, 48, 49), dark: rgb(255, 105, 97))
}

// MARK: - Typography

extension Font {
  static let pageTitle = Font.system(size: 26, weight: .bold)
  static let pageSubtitle = Font.system(size: 13)
  static let sectionTitle = Font.system(size: 12, weight: .semibold)
  static let rowTitle = Font.system(size: 13)
  static let rowDetail = Font.system(size: 11.5)
  static let caption2Soft = Font.system(size: 11, weight: .medium)
}

// MARK: - Model presentation helpers (UI-only vocabulary)

extension HotKeySpec {
  var keyParts: [String] {
    var parts: [String] = []
    if (carbonModifiers & UInt32(controlKey)) != 0 { parts.append("⌃") }
    if (carbonModifiers & UInt32(optionKey)) != 0 { parts.append("⌥") }
    if (carbonModifiers & UInt32(shiftKey)) != 0 { parts.append("⇧") }
    if (carbonModifiers & UInt32(cmdKey)) != 0 { parts.append("⌘") }
    parts.append(Self.keyName(for: keyCode))
    return parts
  }
}

extension ASRProviderKind {
  var shortTitle: String {
    switch self {
    case .doubao: return L("豆包语音", "Doubao Speech")
    case .dashscopeRealtime: return L("阿里云百炼", "Alibaba DashScope")
    case .openAICompatible: return L("OpenAI 兼容", "OpenAI-Compatible")
    case .qwenMLX: return L("本地离线", "On-Device")
    case .appleSpeech: return L("Apple 本地听写", "Apple Dictation")
    }
  }
  var caption: String {
    switch self {
    case .doubao: return L("云端实时识别", "Cloud streaming recognition")
    case .dashscopeRealtime: return "Paraformer / Fun-ASR"
    case .openAICompatible: return L("Groq / OpenAI / 硅基流动 / 自定义", "Groq / OpenAI / SiliconFlow / Custom")
    case .qwenMLX: return L("Qwen3-ASR / Whisper · 离线运行", "Qwen3-ASR / Whisper · Offline")
    case .appleSpeech: return L("macOS 内置 · 实时听写", "Built into macOS · Live dictation")
    }
  }
  var symbol: String {
    switch self {
    case .doubao: return "cloud"
    case .dashscopeRealtime: return "waveform.and.mic"
    case .openAICompatible: return "network"
    case .qwenMLX: return "cpu"
    case .appleSpeech: return "apple.logo"
    }
  }
}

extension PolishMode {
  var shortTitle: String {
    switch self {
    case .raw: return L("关闭", "Off")
    case .light: return L("轻度", "Light")
    case .smart: return L("智能", "Smart")
    case .custom: return L("自定义", "Custom")
    }
  }
  var caption: String {
    switch self {
    case .raw: return L("原样输出", "Raw transcript")
    case .light: return L("去除语气词与错字", "Remove fillers & typos")
    case .smart: return L("优化语序与分段", "Flow & structure")
    case .custom: return L("按提示词整理", "Use custom prompt")
    }
  }
  var symbol: String {
    switch self {
    case .raw: return "text.quote"
    case .light: return "pencil.line"
    case .smart: return "sparkles"
    case .custom: return "slider.horizontal.3"
    }
  }
}

extension TriggerMode {
  var shortTitle: String {
    switch self {
    case .smart: return L("智能", "Smart")
    case .hold: return L("按住", "Hold")
    case .toggle: return L("点按", "Tap")
    }
  }
  var caption: String {
    switch self {
    case .smart: return L("按住说话，轻按连续听写", "Hold to speak, tap for hands-free")
    case .hold: return L("按住说话，松开结束", "Hold to talk, release to finish")
    case .toggle: return L("轻按开始，再按结束", "Tap to start, tap to finish")
    }
  }
  var symbol: String {
    switch self {
    case .smart: return "wand.and.stars"
    case .hold: return "hand.tap"
    case .toggle: return "togglepower"
    }
  }
}

// MARK: - App icon cache

@MainActor
enum AppIconCache {
  private static var cache: [String: NSImage?] = [:]
  private static let maxEntries = 128

  static func icon(for bundleID: String) -> NSImage? {
    guard !bundleID.isEmpty else { return nil }
    if let hit = cache[bundleID] { return hit }
    if cache.count >= maxEntries { cache.removeAll(keepingCapacity: true) }
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
      cache[bundleID] = .some(nil)
      return nil
    }
    let img = NSWorkspace.shared.icon(forFile: url.path)
    cache[bundleID] = img
    return img
  }
}
