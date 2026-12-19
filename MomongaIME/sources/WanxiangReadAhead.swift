import Foundation

/// The first sentence can fault in hundreds of scattered pages from both
/// of Rime's mappings. Issue cache hints once, outside the input event.
struct WanxiangReadAhead {
  static let language = "wanxiang-lts-zh-hans"
  private(set) var requested = false

  mutating func schedule(in directory: URL) {
    guard !requested else { return }
    requested = true
    DispatchQueue.global(qos: .utility).async {
      let system = ProcessInfo.processInfo
      guard !system.isLowPowerModeEnabled, [.nominal, .fair].contains(system.thermalState) else { return }
      Self.prepare(in: directory)
    }
  }

  typealias Hint = (Int32, inout radvisory) -> Int32

  static func prepare(in directory: URL, hint: Hint = { fcntl($0, F_RDADVISE, &$1) }) {
    let model = directory.appendingPathComponent(language + ".gram")
    guard advise(model, limitMiB: 384, hint: hint) else { return }
    _ = advise(directory.appendingPathComponent("build/wanxiang.table.bin"), limitMiB: 96, hint: hint)
  }

  // Do not follow links, materialize cloud placeholders or read remote files.
  // F_RDADVISE leaves pages reclaimable without copying them into the IME.
  private static func advise(_ file: URL, limitMiB: Int, hint: Hint) -> Bool {
    var info = stat()
    guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
    let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var volume = statfs()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size > 0, info.st_size <= limitMiB << 20,
          fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
    var offset: off_t = 0
    while offset < info.st_size {
      let count = min(1 << 20, info.st_size - offset)
      var range = radvisory(ra_offset: offset, ra_count: Int32(count))
      guard hint(fd, &range) == 0 else { return false }
      offset += count
    }
    return true
  }
}
