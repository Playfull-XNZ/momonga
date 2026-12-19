import Foundation

/// Display preferences shared by the companion and the input method. No Rime deployment is required.
struct CandidateAppearance: Codable, Equatable, Sendable {
  enum Placement: String {
    case auto, below
    case inlineRight = "inline_right"
  }

  enum Mode: String, Codable, CaseIterable, Sendable { case system, light, dark }
  enum Accent: String, Codable, CaseIterable, Sendable { case blue, system, custom }
  enum Shape: String, Codable, CaseIterable, Sendable { case capsule, rounded }
  enum Glass: String, Codable, CaseIterable, Sendable { case clear, regular, dense }

  var capsulePlacement = Placement.auto.rawValue
  var capsuleWidth = 397
  var capsuleHeight = 28
  var fontFace = "PingFangSC-Regular"
  var fontPoint = 16
  var capsuleShowChevron = true
  var hideMenuStatusIcon = true
  var hideStatusPopup = true
  var mode: Mode = .system
  var accent: Accent = .blue
  var customRGB: UInt32 = 0x007AFF
  var shape: Shape = .capsule
  var glass: Glass = .regular

  var normalized: Self {
    var result = self
    if customRGB > 0xFFFFFF { result.customRGB = Self().customRGB }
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
    let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard info.isRegularFile == true, let size = info.fileSize, size <= 16_384 else {
      throw CocoaError(.fileReadCorruptFile)
    }
    return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file)).normalized
  }

  func save(in home: URL) throws {
    let file = Self.url(in: home)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    try encoder.encode(normalized).write(to: file, options: .atomic)
  }

  static let didChange = Notification.Name("app.momonga.candidateAppearanceChanged")

  // Never accept values or paths from a distributed notification. The IME reads its own file.
  static func notifyChange() {
    DistributedNotificationCenter.default().postNotificationName(didChange, object: nil, userInfo: nil, deliverImmediately: true)
  }
}

// Existing native preferences and backups contain only the original eight fields.
extension CandidateAppearance {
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
    accent = try values.decodeIfPresent(Accent.self, forKey: .accent) ?? accent
    customRGB = try values.decodeIfPresent(UInt32.self, forKey: .customRGB) ?? customRGB
    shape = try values.decodeIfPresent(Shape.self, forKey: .shape) ?? shape
    glass = try values.decodeIfPresent(Glass.self, forKey: .glass) ?? glass
  }
}
