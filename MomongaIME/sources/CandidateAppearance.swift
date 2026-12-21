import Darwin
import Foundation

/// Display preferences shared by the companion and the input method. No Rime deployment is required.
struct CandidateAppearance: Codable, Equatable, Sendable {
  enum Placement: String {
    case auto, below
    case inlineRight = "inline_right"
  }

  enum Mode: String, Codable, CaseIterable, Sendable { case system, light, dark }
  enum Accent: String, Codable, CaseIterable, Sendable {
    case system, blue, purple, pink, red, orange, yellow, green, graphite

    var rgb: UInt32? {
      switch self {
      case .system: return nil
      case .blue: return 0x007AFF
      case .purple: return 0x953D96
      case .pink: return 0xF74F9E
      case .red: return 0xE0383E
      case .orange: return 0xF7821B
      case .yellow: return 0xFFC726
      case .green: return 0x62BA46
      case .graphite: return 0x999999
      }
    }

    // Only used when importing preferences from versions with a free-form color picker.
    static func nearest(to rgb: UInt32) -> Self {
      guard rgb <= 0xFFFFFF else { return .blue }
      func distance(_ option: Self) -> Int {
        guard let value = option.rgb else { return .max }
        return [0, 8, 16].reduce(0) { sum, shift in
          let delta = Int((value >> shift) & 255) - Int((rgb >> shift) & 255)
          return sum + delta * delta
        }
      }
      return allCases.min { distance($0) < distance($1) } ?? .blue
    }
  }
  enum Shape: String, Codable, CaseIterable, Sendable { case capsule, rounded }
  enum Glass: String, Codable, CaseIterable, Sendable { case clear, regular, dense }

  var capsulePlacement = Placement.auto.rawValue
  var capsuleWidth = 397
  var capsuleHeight = 28
  var fontFace = "PingFangSC-Regular"
  var fontPoint = 16
  var capsuleShowChevron = true
  /// The input method's 中/英 item in the menu bar. On by default; it only shows while a switch
  /// key works (`showsModeItem`).
  var hideMenuStatusIcon = false
  var hideStatusPopup = false
  var mode: Mode = .system
  var accent: Accent = .system
  var shape: Shape = .capsule
  var glass: Glass = .regular

  var normalized: Self {
    var result = self
    if Placement(rawValue: capsulePlacement) == nil {
      result.capsulePlacement = capsulePlacement == "right" ? Placement.inlineRight.rawValue : Placement.auto.rawValue
    }
    result.capsuleWidth = min(600, max(240, capsuleWidth))
    result.capsuleHeight = min(48, max(22, capsuleHeight))
    result.fontPoint = min(28, max(12, fontPoint))
    let name = fontFace.trimmingCharacters(in: .whitespacesAndNewlines)
    result.fontFace = !name.isEmpty && name.utf8.count <= 255 && !name.contains("\0") ? name : Self().fontFace
    return result
  }

  static func url(in home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Momonga/CandidateAppearance.json")
  }

  static func load(in home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Self {
    (try? read(from: url(in: home))) ?? Self()
  }

  // Backups must surface unreadable preferences. Only the live UI falls back.
  static func read(from file: URL) throws -> Self {
    try decode(contents(of: file))
  }

  static func decode(_ data: Data) throws -> Self {
    try JSONDecoder().decode(Self.self, from: data).normalized
  }

  // Check the opened file, not cached URL metadata or a path a writer may replace.
  static func contents(of file: URL) throws -> Data {
    let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw CocoaError(errno == ENOENT ? .fileReadNoSuchFile : .fileReadUnknown) }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, (1...16_384).contains(info.st_size) else {
      throw CocoaError(.fileReadCorruptFile)
    }
    var data = Data(count: Int(info.st_size) + 1)
    let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
    guard count == info.st_size else { throw CocoaError(.fileReadCorruptFile) }
    data.removeLast()
    return data
  }

  func save(in home: URL) throws {
    let file = Self.url(in: home)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    try encoder.encode(normalized).write(to: file, options: .atomic)
  }

  /// The keys the 输入 page offers for switching 中/英, as Rime names them under
  /// ascii_composer/switch_key.
  static let languageSwitchKeys = ["Shift_L", "Shift_R", "Caps_Lock"]

  /// Whether any of these switch_key styles switches 中/英. Like librime, a key set to noop, to an
  /// unknown style or to nothing switches nothing.
  static func switchesLanguage(_ styles: [String?]) -> Bool {
    let switching: Set = ["inline_ascii", "commit_text", "commit_code", "clear", "set_ascii_mode", "unset_ascii_mode"]
    return styles.contains { $0.map(switching.contains) == true }
  }

  /// The 中/英 item shows when chosen, but never while no key switches 中/英: it could not change.
  func showsModeItem(switchKeys: Bool) -> Bool { !hideMenuStatusIcon && switchKeys }

  static let didChange = Notification.Name("app.momonga.candidateAppearanceChanged")

  // Never accept values or paths from a distributed notification. The IME reads its own file.
  static func notifyChange() {
    DistributedNotificationCenter.default().postNotificationName(didChange, object: nil, userInfo: nil, deliverImmediately: true)
  }
}

// Support both the original eight-field format and the former custom swatch.
extension CandidateAppearance {
  private enum LegacyKeys: String, CodingKey { case customRGB }

  init(from decoder: Decoder) throws {
    self.init()
    let values = try decoder.container(keyedBy: CodingKeys.self)
    capsulePlacement = try values.decode(String.self, forKey: .capsulePlacement)
    capsuleWidth = try values.decode(Int.self, forKey: .capsuleWidth)
    capsuleHeight = try values.decode(Int.self, forKey: .capsuleHeight)
    fontFace = try values.decode(String.self, forKey: .fontFace)
    fontPoint = try values.decode(Int.self, forKey: .fontPoint)
    capsuleShowChevron = try values.decode(Bool.self, forKey: .capsuleShowChevron)
    hideMenuStatusIcon = try values.decode(Bool.self, forKey: .hideMenuStatusIcon)
    hideStatusPopup = try values.decode(Bool.self, forKey: .hideStatusPopup)
    mode = try values.decodeIfPresent(Mode.self, forKey: .mode) ?? mode
    // Files that name no accent were shown in blue, the default before the
    // system accent. Keep them as they look instead of reading them as new.
    if try values.decodeIfPresent(String.self, forKey: .accent) == "custom" {
      let legacy = try decoder.container(keyedBy: LegacyKeys.self)
      accent = try legacy.decodeIfPresent(UInt32.self, forKey: .customRGB).map { .nearest(to: $0) } ?? .blue
    } else {
      accent = try values.decodeIfPresent(Accent.self, forKey: .accent) ?? .blue
    }
    shape = try values.decodeIfPresent(Shape.self, forKey: .shape) ?? shape
    glass = try values.decodeIfPresent(Glass.self, forKey: .glass) ?? glass
  }
}
