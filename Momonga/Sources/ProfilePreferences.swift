import Foundation

/// Only explicitly listed preferences can cross devices. A scheme's settings
/// remain in the shared profile when that scheme is not active on this Mac.
/// Keys and values from other versions of 小飞鼠 are never an error: this Mac
/// leaves them in the shared profile and keeps its own value.
struct ProfilePreferences {
  private typealias Snapshot = RimeSettingsSnapshot
  private typealias Title = (String, String)

  static func values(_ snapshot: RimeSettingsSnapshot) -> [String: String] {
    fields.compactMapValues { field in
      guard field.applies(to: snapshot) else { return nil }
      let value = field.read(snapshot)
      return field.format(value) == nil ? nil : value
    }
  }

  /// True when this version understands both the key and the value.
  static func supports(_ key: String, _ value: String) -> Bool {
    fields[key]?.format(value) != nil
  }

  static var keys: [String] { Array(fields.keys) }

  /// Settings that 1.x shared and this version no longer has. They stay in the
  /// folder and are not reported as unsupported here.
  static let retired = Set(["keys.pageSize", "wanxiang.userDictGuardMinCommits"]
    + ["wanxiang", "ice", "bundled"].map { $0 + ".pagingKeyPreset" })

  /// Applies what this Mac supports and skips the rest.
  static func applying(_ values: [String: String], to original: RimeSettingsSnapshot) -> RimeSettingsSnapshot {
    var result = original
    for (key, value) in values {
      guard let field = fields[key], field.format(value) != nil, field.applies(to: original) else { continue }
      field.write(value, &result)
    }
    return result
  }

  static func label(_ key: String) -> String {
    guard let field = fields[key] else { return L("未知设置", "Unknown Setting") }
    let name = L(field.title.0, field.title.1)
    switch field.target {
    case .scheme(.wanxiang): return L("万象", "Wanxiang") + " · " + name
    case .scheme(.ice): return L("雾凇", "Wusong") + " · " + name
    case .bundled: return L("基础拼音", "Basic Pinyin") + " · " + name
    case nil: return name
    }
  }

  static func display(_ value: String, for key: String) -> String {
    fields[key]?.format(value) ?? L("不可用", "Unavailable")
  }

  private struct Field: Sendable {
    let title: Title
    let target: Snapshot.Target?
    /// Only while Momonga writes the 词库's spelling rules: rules of the user's own stay.
    let spelling: Bool
    let read: @Sendable (Snapshot) -> String
    let write: @Sendable (String, inout Snapshot) -> Void
    let format: @Sendable (String) -> String?

    func applies(to snapshot: Snapshot) -> Bool {
      (target == nil || target == snapshot.target) && (!spelling || snapshot.canEditFuzzyPinyin)
    }

    init<T>(_ path: WritableKeyPath<Snapshot, T> & Sendable, _ title: Title,
            target: Snapshot.Target? = nil, spelling: Bool = false,
            encode: @escaping @Sendable (T) -> String, decode: @escaping @Sendable (String) -> T?,
            display: @escaping @Sendable (T) -> String?) {
      self.title = title
      self.target = target
      self.spelling = spelling
      read = { encode($0[keyPath: path]) }
      write = { raw, snapshot in
        if let value = decode(raw) { snapshot[keyPath: path] = value }
      }
      format = { raw in
        guard let value = decode(raw), encode(value) == raw else { return nil }
        return display(value)
      }
    }

    static func toggle(_ path: WritableKeyPath<Snapshot, Bool> & Sendable, _ title: Title,
                       target: Snapshot.Target? = nil, spelling: Bool = false, inverted: Bool = false) -> Field {
      Field(path, title, target: target, spelling: spelling, encode: { String($0) }, decode: { Bool($0) }) {
        $0 != inverted ? L("开启", "On") : L("关闭", "Off")
      }
    }

    static func number(_ path: WritableKeyPath<Snapshot, Int> & Sendable, _ title: Title,
                       _ range: ClosedRange<Int>, unit: String = "", target: Snapshot.Target? = nil) -> Field {
      Field(path, title, target: target, encode: { String($0) }, decode: { Int($0) }) {
        range.contains($0) ? String($0) + unit : nil
      }
    }

    static func choice<T: RawRepresentable & Sendable>(_ path: WritableKeyPath<Snapshot, T> & Sendable, _ title: Title,
                                             target: Snapshot.Target? = nil,
                                             display: @escaping @Sendable (T) -> String) -> Field where T.RawValue == String {
      Field(path, title, target: target, encode: { $0.rawValue }, decode: { T(rawValue: $0) }, display: display)
    }

    static func named(_ path: WritableKeyPath<Snapshot, String> & Sendable, _ title: Title, _ options: [String: Title]) -> Field {
      Field(path, title, encode: { $0 }, decode: { $0 }) { options[$0].map { L($0.0, $0.1) } }
    }
  }

  private static let fields: [String: Field] = {
    let wanxiang = Snapshot.Target.scheme(.wanxiang)
    var fields: [String: Field] = [
      "appearance.mode": .choice(\.appearance.mode, ("显示模式", "Appearance")) {
        switch $0 {
        case .system: return L("跟随系统", "System")
        case .light: return L("浅色", "Light")
        case .dark: return L("深色", "Dark")
        }
      },
      "appearance.accent": .choice(\.appearance.accent, ("强调色", "Accent Color")) {
        switch $0 {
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
      },
      "appearance.shape": .choice(\.appearance.shape, ("形状", "Shape")) {
        $0 == .capsule ? L("胶囊", "Capsule") : L("圆角矩形", "Rounded")
      },
      "appearance.glass": .choice(\.appearance.glass, ("玻璃效果", "Glass")) {
        switch $0 {
        case .clear: return L("通透", "Clear")
        case .regular: return L("标准", "Regular")
        case .dense: return L("厚实", "Dense")
        }
      },
      "appearance.capsulePlacement": .named(\.appearance.capsulePlacement, ("候选栏位置", "Candidate Bar Position"), [
        "auto": ("自动", "Auto"), "below": ("下方", "Below"), "inline_right": ("右侧", "Right"),
      ]),
      "appearance.capsuleWidth": .number(\.appearance.capsuleWidth, ("候选栏宽度", "Candidate Bar Width"), 240...600, unit: " pt"),
      "appearance.capsuleHeight": .number(\.appearance.capsuleHeight, ("候选栏高度", "Candidate Bar Height"), 22...48, unit: " pt"),
      "appearance.fontPoint": .number(\.appearance.fontPoint, ("字号", "Font Size"), 12...28, unit: " pt"),
      "appearance.fontFace": .named(\.appearance.fontFace, ("字体", "Font"), [
        "PingFangSC-Regular": ("苹方 · 常规", "PingFang SC Regular"),
        "PingFangSC-Medium": ("苹方 · 中等", "PingFang SC Medium"),
        "HiraginoSansGB-W3": ("冬青黑体", "Hiragino Sans GB"),
        "STHeitiSC-Light": ("华文黑体", "Heiti SC"),
        "STSongti-SC-Regular": ("宋体", "Songti SC"),
        "STKaitiSC-Regular": ("楷体", "Kaiti SC"),
        "LXGWWenKai-Regular": ("霞鹜文楷", "LXGW WenKai"),
        "MiSans-Regular": ("MiSans", "MiSans"),
        "SourceHanSansSC-Regular": ("思源黑体", "Source Han Sans"),
      ]),
      "appearance.capsuleShowChevron": .toggle(\.appearance.capsuleShowChevron, ("翻页箭头", "Paging Arrow")),
      "appearance.hideMenuStatusIcon": .toggle(\.appearance.hideMenuStatusIcon, ("菜单栏中英文图标", "Menu Bar Mode Indicator"), inverted: true),
      "appearance.hideStatusPopup": .toggle(\.appearance.hideStatusPopup, ("切换提示", "Switch Indicator"), inverted: true),
      "keys.shiftLAction": .choice(\.shiftLAction, ("左 Shift", "Left Shift")) { $0.displayName },
      "keys.shiftRAction": .choice(\.shiftRAction, ("右 Shift", "Right Shift")) { $0.displayName },
      "keys.capsLockAction": .choice(\.capsLockAction, ("Caps Lock", "Caps Lock")) { $0.displayName },
      "wanxiang.backtickMiddleDot": .toggle(\.backtickMiddleDot, ("反引号输入间隔号", "Backtick Inserts Middle Dot"), target: wanxiang),
      "wanxiang.enableCorrection": .toggle(\.enableCorrection, ("拼音容错", "Typo Tolerance"), target: wanxiang),
      "wanxiang.contextualSuggestions": .toggle(\.contextualSuggestions, ("联想建议", "Predictive Suggestions"), target: wanxiang),
      "wanxiang.contextReorderEnabled": .toggle(\.contextReorderEnabled, ("上下文调序", "Contextual Ranking"), target: wanxiang),
      "ice.enableCorrection": .toggle(\.enableCorrection, ("拼音容错", "Typo Tolerance"), target: .scheme(.ice)),
      // One setting each for both 词库, as on 输入. A Mac using the built-in pinyin keeps them in
      // the 词库 files for later; spelling rules of the user's own (自定义) stay.
      "pinyin.layout": Field(\.pinyinLayout, ("拼音方式", "Pinyin Layout"), spelling: true,
                             encode: { $0?.rawValue ?? "" }, decode: { PinyinLayout(rawValue: $0).map(Optional.some) },
                             display: { $0?.title }),
      "pinyin.traditional": .toggle(\.traditional, ("繁体字", "Traditional Characters")),
    ]
    let pairs: [(String, FuzzyPinyinPair)] = [
      ("z", .z), ("c", .c), ("s", .s), ("n", .n), ("f", .f), ("r", .r), ("an", .an), ("en", .en), ("inIng", .inIng),
    ]
    for (prefix, target) in [("wanxiang", wanxiang), ("ice", .scheme(.ice)), ("bundled", .bundled)] {
      fields[prefix + ".asciiPunctuation"] = .toggle(\.asciiPunctuation, ("英文标点", "English Punctuation"), target: target)
      fields[prefix + ".fullShape"] = .toggle(\.fullShape, ("全角字符", "Full-Width Characters"), target: target)
      for (id, pair) in pairs {
        fields[prefix + ".fuzzy." + id] = .toggle(\.[fuzzy: pair], ("模糊拼音 " + pair.rawValue, "Fuzzy " + pair.rawValue),
                                                  target: target, spelling: true)
      }
      if target != .bundled {
        fields[prefix + ".emojiEnabled"] = .toggle(\.emojiEnabled, ("Emoji 候选", "Emoji Candidates"), target: target)
      }
    }
    return fields
  }()
}

private extension RimeSettingsSnapshot {
  subscript(fuzzy pair: FuzzyPinyinPair) -> Bool {
    get { fuzzyPinyin.contains(pair) }
    set {
      if newValue { fuzzyPinyin.insert(pair) } else { fuzzyPinyin.remove(pair) }
    }
  }
}
