import Foundation

enum ProfileFilesTests {
  static func run() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let folder = root.appendingPathComponent("同步 Folder")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let request = root.appendingPathComponent("download-request")
    let files = ProfileFiles(folder: folder, requestDownload: { url in
      try! Data(url.lastPathComponent.utf8).write(to: request)
    })
    let a = UUID().uuidString, b = UUID().uuidString
    let before = Data(#"{"word":"小飞鼠"}"#.utf8), after = Data(#"{"word":"Momonga"}"#.utf8)
    func file(_ id: String) -> URL { folder.appendingPathComponent("Momonga-\(id).json") }
    func check(_ condition: @autoclosure () throws -> Bool, _ line: UInt = #line) throws {
      let result = try condition()
      precondition(result, "Check failed on line \(line)")
    }
    func reject(_ expected: ProfileFiles.Issue? = nil, _ run: () throws -> Void) {
      do { try run(); preconditionFailure("Invalid profile operation succeeded") }
      catch { if let expected { precondition((error as? ProfileFiles.Issue) == expected) } }
    }

    // Never recurse, open unrelated files, or expand untrusted device IDs.
    let nested = folder.appendingPathComponent("other")
    try fm.createDirectory(at: nested, withIntermediateDirectories: false)
    try Data().write(to: nested.appendingPathComponent(file(a).lastPathComponent))
    try fm.createSymbolicLink(at: folder.appendingPathComponent("Momonga-other.json"), withDestinationURL: nested)
    try check(files.read() == ProfileFiles.Contents())
    // Spellings 小飞鼠 never writes are left alone instead of stopping the folder.
    let lower = folder.appendingPathComponent("Momonga-\(a.lowercased()).json")
    try before.write(to: lower)
    try check(files.read() == ProfileFiles.Contents())
    try fm.removeItem(at: lower)
    for device in ["", "bad", "../\(a)", a + ".json", a + "\0"] {
      reject(.invalid) { try files.write(before, device: device) }
    }
    try files.write(before, device: a)
    try files.write(after, device: b)
    try check(files.read().documents == [a: before, b: after])
    let original = try FileHandle(forReadingFrom: file(a))
    try files.write(after, device: a)
    try check(original.readToEnd() == before)
    try original.close()
    try check(files.read().documents == [a: after, b: after])
    try check(fm.contentsOfDirectory(atPath: folder.path).count == 4)
    for bad in [Data(), Data("{".utf8), Data("[]".utf8)] {
      reject(.invalid) { try files.write(bad, device: a) }
      try check(Data(contentsOf: file(a)) == after)
      try bad.write(to: file(a))
      // One damaged file is reported and skipped. Its owner may replace it.
      try check(files.read() == .init(documents: [b: after], problems: [a: .damaged]))
      try files.write(before, device: a)
      try check(Data(contentsOf: file(a)) == before)
      try after.write(to: file(a))
    }
    try fm.removeItem(at: file(a))
    let hidden = folder.appendingPathComponent("." + file(a).lastPathComponent + ".icloud")
    try Data().write(to: hidden)
    try check(files.read() == .init(documents: [b: after], problems: [a: .waiting]))
    try check(Data(contentsOf: request) == Data(file(a).lastPathComponent.utf8))
    reject(.waiting) { try files.write(before, device: a) }
    try check(!fm.fileExists(atPath: file(a).path))
    try fm.removeItem(at: hidden)
    try files.write(before, device: a)

    // Modern providers can report an unresolved version despite locally readable bytes.
    try fm.removeItem(at: request)
    let name = file(a).lastPathComponent
    var remote = files
    remote.cloudIssue = { $0.lastPathComponent == name ? .conflict : nil }
    try check(remote.read().problems == [a: .conflict] && remote.read().documents == [b: after])
    reject(.conflict) { try remote.write(after, device: a) }
    try check(!fm.fileExists(atPath: request.path))
    remote.cloudIssue = { _ in throw CocoaError(.fileReadUnknown) }
    reject(.waiting) { try remote.write(after, device: a) }
    try check(fm.fileExists(atPath: request.path))
    try check(Data(contentsOf: file(a)) == before)
    // A new version can appear between reading our own document and the atomic rename.
    let seen = root.appendingPathComponent("seen")
    remote.cloudIssue = { url in
      guard url.lastPathComponent == name else { return nil }
      if FileManager.default.fileExists(atPath: seen.path) { return .conflict }
      try Data().write(to: seen)
      return nil
    }
    reject(.conflict) { try remote.write(after, device: a) }
    try check(Data(contentsOf: file(a)) == before)
    try check(fm.contentsOfDirectory(atPath: folder.path).count == 4)
    // If the staging name was replaced by a link, never publish or delete that link.
    let other = file(b)
    remote.cloudIssue = { url in
      let manager = FileManager.default
      if url.lastPathComponent == name,
         let temp = try manager.contentsOfDirectory(atPath: folder.path).first(where: { $0.hasPrefix(".") }) {
        let path = folder.appendingPathComponent(temp)
        try manager.removeItem(at: path)
        try manager.createSymbolicLink(at: path, withDestinationURL: other)
      }
      return nil
    }
    reject { try remote.write(after, device: a) }
    try check(Data(contentsOf: file(a)) == before)
    let swapped = try fm.contentsOfDirectory(atPath: folder.path).first { $0.hasPrefix(".") }!
    try fm.removeItem(at: folder.appendingPathComponent(swapped))

    let alias = root.appendingPathComponent("alias")
    try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
    for path in [alias, alias.appendingPathComponent("other"), root.appendingPathComponent("missing")] {
      let unsafe = ProfileFiles(folder: path)
      reject { _ = try unsafe.read() }
      reject { try unsafe.write(after, device: a) }
    }
    try fm.removeItem(at: file(a))
    for kind in 0..<3 {
      switch kind {
      case 0: try fm.createSymbolicLink(at: file(a), withDestinationURL: file(b))
      case 1: try fm.linkItem(at: file(b), to: file(a))
      default: try fm.createDirectory(at: file(a), withIntermediateDirectories: false)
      }
      try check(files.read().problems[a] == .invalid)
      reject(.invalid) { try files.write(before, device: a) }
      try check(Data(contentsOf: file(b)) == after)
      try fm.removeItem(at: file(a))
    }
    try fm.removeItem(at: file(b))

    // Inclusive quotas. Overwriting the same device must not double-count it.
    let limit = 4 * 1024 * 1024
    let full = Data("{}".utf8) + Data(repeating: 32, count: limit - 2)
    try files.write(full, device: a)
    reject(.limit) { try files.write(full + [32], device: a) }
    try (full + [32]).write(to: file(b))
    try check(files.read() == .init(documents: [a: full], problems: [b: .limit]))
    try fm.removeItem(at: file(b))
    let devices = (1...64).map { _ in UUID().uuidString }
    for id in devices.prefix(7) { try full.write(to: file(id)) }
    try check(files.read().documents.count == 8)
    try files.write(full, device: a)
    reject(.limit) { try files.write(before, device: b) }
    try before.write(to: file(b))
    let over = try files.read()
    try check(over.documents.count == 8 && over.problems.count == 1 && over.problems.values.first == .limit)
    try fm.removeItem(at: file(b))
    try fm.removeItem(at: file(a))
    for id in devices { try before.write(to: file(id)) }
    try check(files.read().documents.count == 64)
    try files.write(after, device: devices[0])
    reject(.limit) { try files.write(before, device: a) }
    try before.write(to: file(a))
    reject(.limit) { _ = try files.read() }
    for id in devices + [a] { try fm.removeItem(at: file(id)) }

    // Notes name each Mac for the status page. 1.x reads only Momonga-<ID>.json.
    let note = Data(#"{"name":"书房的 Mac"}"#.utf8)
    try files.writeNote(note, device: a)
    try check(files.read() == .init(notes: [a: note]))
    try check(fm.fileExists(atPath: folder.appendingPathComponent("Momonga-\(a).mac.json").path))
    reject(.limit) { try files.writeNote(Data("{}".utf8) + Data(repeating: 32, count: 4096), device: a) }
    try files.removeNote(device: a)
    try files.removeNote(device: a)
    try check(files.read() == ProfileFiles.Contents())

    // Folder problems stop the exchange with an accurate reason.
    func issue(_ files: ProfileFiles) -> ProfileFiles.Issue? {
      do { _ = try files.read(); return nil } catch { return error as? ProfileFiles.Issue }
    }
    try check(issue(ProfileFiles(folder: root.appendingPathComponent("missing"))) == .missing)
    try check(issue(ProfileFiles(folder: alias)) == .invalid)
    let locked = root.appendingPathComponent("locked")
    try fm.createDirectory(at: locked, withIntermediateDirectories: false)
    try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
    defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
    try check(issue(ProfileFiles(folder: locked)) == .denied)
  }
}
