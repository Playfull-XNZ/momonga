import AppKit
import Carbon

// The developer edition's typing record, driven through the real controller and Rime.
extension SquirrelInputController {
  private struct Recording {
    let root: URL
    var files: DeveloperFiles { DeveloperFiles.shared! }

    init(_ name: String, typing: Bool = true) {
      root = SquirrelApp.userDir.appending(components: "developer-\(name)", "Developer")
      try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
      try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      setSwitch(typing)
      DeveloperFiles.shared = DeveloperFiles(root: root)
      TypingRecorder.shared = TypingRecorder(files: DeveloperFiles.shared!)
    }

    func setSwitch(_ on: Bool) {
      let url = root.appending(component: "recording.json")
      try! Data("{\"typing\": \(on), \"logs\": \(on)}".utf8).write(to: url)
      // A new modification date, even within the same second.
      try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double.random(in: 1...1000))],
                                             ofItemAtPath: url.path)
    }

    /// Every line written so far, parsed one by one.
    func events() -> [[String: Any]] {
      DeveloperFiles.shared?.flush(wait: true)
      let folder = root.appending(component: "Typing")
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
      return names.sorted().flatMap { name -> [[String: Any]] in
        let text = try! String(contentsOf: folder.appending(component: name), encoding: .utf8)
        return text.split(separator: "\n").map {
          try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
      }.filter { !["start", "mode"].contains($0["k"] as? String) }
    }

    func logText() -> String {
      DeveloperFiles.shared?.flush(wait: true)
      let folder = root.appending(component: "Logs")
      let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
      return names.map { try! String(contentsOf: folder.appending(component: $0), encoding: .utf8) }.joined()
    }
  }

  static func checkTypingRecord(_ panel: SquirrelPanel) {
    defer { DeveloperFiles.shared = nil; TypingRecorder.shared = nil; IMKTestEnvironment.secure = false }
    let space = UInt16(kVK_Space), back = UInt16(kVK_Delete)
    var previous: (IMKTextInput, SquirrelInputController)?
    defer { previous.map { $0.1.deactivateServer($0.0) } }
    func field() -> (IMKTextInput, SquirrelInputController) {
      previous.map { $0.1.deactivateServer($0.0) }
      let f = IMKTextInput()
      f.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
      f.bundle = "com.example.editor"
      let c = make(f)
      c.activateServer(f)
      sharedRimeAPI.set_option(c.session, "ascii_mode", false)
      previous = (f, c)
      return (f, c)
    }
    func type(_ c: SquirrelInputController, _ letters: String) {
      for l in letters { precondition(c.key(String(l))) }
    }
    func picks(_ e: [String: Any]) -> [[String: Any]] { e["picks"] as! [[String: Any]] }

    var rec = Recording("main")
    var (f, c) = field()
    // First candidate by Space, second by digit, third by a click.
    type(c, "xu")
    let items = c.gridItems.map(\.text)
    precondition(items.count >= 3 && c.key(" ", code: space))
    type(c, "xu"); precondition(c.key("2"))
    type(c, "xu"); precondition(c.selectGlobalCandidate(c.gridItems[2].globalIndex))
    var e = rec.events()
    precondition(e.count == 3 && e.allSatisfy { $0["k"] as? String == "commit" && $0["app"] as? String == "com.example.editor" })
    for (i, how) in ["space", "digit", "click"].enumerated() {
      precondition(e[i]["how"] as? String == how && e[i]["text"] as? String == items[i] && e[i]["input"] as? String == "xu")
      let p = picks(e[i])
      precondition(p.count == 1 && p[0]["rank"] as? Int == i && p[0]["input"] as? String == "xu")
      precondition((p[0]["seen"] as! [String]) == Array(items.prefix(10)) && p[0]["wait"] is Int)
      precondition(e[i]["keys"] as? Int == 2 && e[i]["back"] as? Int == 0 && e[i]["ms"] is Int && e[i]["slowest"] is Int)
    }
    precondition(f.inserts == Array(items.prefix(3)))

    // A sentence in two parts: the first word by a click, the rest by Space.
    rec = Recording("parts")
    (f, c) = field()
    type(c, "mingtian")
    let ming = c.gridItems.first { $0.text == "明" }!
    precondition(c.selectGlobalCandidate(ming.globalIndex) && c.hasActiveComposition)
    precondition(c.key(" ", code: space))
    e = rec.events()
    precondition(e.count == 1 && e[0]["text"] as? String == "明天" && e[0]["input"] as? String == "mingtian")
    var p = picks(e[0])
    precondition(p.count == 2 && p[0]["text"] as? String == "明" && p[0]["input"] as? String == "ming")
    precondition(p[1]["text"] as? String == "天" && p[1]["input"] as? String == "tian" && p[1]["rank"] as? Int == 0)

    // A pick from the expanded grid, past the first ten.
    rec = Recording("grid")
    (f, c) = field()
    type(c, "xu")
    c.toggleCapsuleExpand()
    precondition(c.gridItems.count > 20)
    let far = c.gridItems[20]
    precondition(c.selectGlobalCandidate(far.globalIndex))
    e = rec.events()
    p = picks(e[0])
    precondition(p[0]["rank"] as? Int == 20 && (p[0]["seen"] as! [String]).count == 11 && (p[0]["seen"] as! [String]).last == far.text)

    // Punctuation commits the first word with the mark.
    rec = Recording("punctuation")
    (f, c) = field()
    type(c, "xu"); precondition(c.key(";"))
    e = rec.events()
    precondition(e.count == 1 && e[0]["how"] as? String == "punctuation" && e[0]["text"] as? String == "一；")
    precondition(picks(e[0]).map { $0["text"] as! String } == ["一"])

    // Return puts letters in as letters. With a digit among them, only the length is kept.
    rec = Recording("letters")
    (f, c) = field()
    type(c, "xu"); precondition(c.key("\r", code: UInt16(kVK_Return)))
    type(c, "fan12"); precondition(c.key("\r", code: UInt16(kVK_Return)))
    precondition(f.inserts == ["xu", "fan12"])
    e = rec.events()
    precondition(e[0]["how"] as? String == "letters" && e[0]["text"] as? String == "xu" && e[0]["picks"] == nil)
    precondition(e[1]["how"] as? String == "letters" && e[1]["length"] as? Int == 5 && e[1]["text"] == nil && e[1]["input"] == nil)

    // Escape, Backspace to nothing and leaving the field.
    rec = Recording("cancel")
    (f, c) = field()
    type(c, "xu"); precondition(c.key("\u{1b}", code: UInt16(kVK_Escape)) && !c.hasActiveComposition)
    type(c, "x"); precondition(c.key("\u{7f}", code: back) && !c.hasActiveComposition)
    type(c, "xu"); c.deactivateServer(f)
    e = rec.events()
    precondition(e.count == 3)
    precondition(e[0]["k"] as? String == "cancel" && e[0]["by"] as? String == "escape" && e[0]["input"] as? String == "xu")
    precondition((e[0]["seen"] as! [String]).first == "一", "\(e[0])")
    precondition(e[1]["k"] as? String == "cancel" && e[1]["by"] as? String == "backspace" && e[1]["input"] as? String == "x")
    precondition(e[2]["k"] as? String == "commit" && e[2]["how"] as? String == "blur" && e[2]["text"] as? String == "xu")
    let log = rec.logText()
    precondition(log.contains(" focus activate com.example.editor\n") && log.contains(" focus deactivate com.example.editor\n"))
    precondition(!log.contains("xu"))

    // Delete and retype, part of a word deleted, ⌘Z.
    rec = Recording("edits")
    (f, c) = field()
    type(c, "xu"); precondition(c.key(" ", code: space))
    precondition(!c.key("\u{7f}", code: back))
    type(c, "xu"); precondition(c.key("2"))
    type(c, "mingtian"); precondition(c.key(" ", code: space))
    precondition(!c.key("\u{7f}", code: back))
    precondition(!c.key("\r", code: UInt16(kVK_Return)))
    type(c, "xu"); precondition(c.key(" ", code: space))
    precondition(!c.key("z", flags: .command))
    e = rec.events().filter { $0["k"] as? String == "edit" }
    precondition(e.count == 3, "\(e)")
    precondition(e[0]["deleted"] as? String == "一" && e[0]["input"] as? String == "xu" && e[0]["then"] as? String == "丁")
    precondition(e[0]["source"] as? String == "typing" && e[0]["after"] is Int)
    precondition(e[1]["deleted"] as? String == "天" && e[1]["input"] as? String == "mingtian" && e[1]["then"] == nil)
    precondition(e[2]["key"] as? String == "⌘Z" && e[2]["deleted"] == nil)

    // Wanxiang's next-word suggestions are commits with an empty input.
    rec = Recording("suggestion")
    (f, c) = field()
    let recorder = TypingRecorder.shared!
    recorder.shown([CapsuleCandidateItem(globalIndex: 0, text: "的"), CapsuleCandidateItem(globalIndex: 1, text: "了")])
    recorder.committed(c, text: "了")
    e = rec.events()
    precondition(e.count == 1 && e[0]["input"] as? String == "" && e[0]["how"] as? String == "click")
    precondition(picks(e[0])[0]["rank"] as? Int == 1 && picks(e[0])[0]["input"] as? String == "")

    // A dictation, corrected by Backspace, and later changed in place.
    rec = Recording("dictation")
    (f, c) = field()
    f.documentLength = 3
    guard case .sent = c.insertDictationText("你好", policy: .standard, beginWrite: { _ in true }, allowed: { true }) else {
      preconditionFailure("dictation not sent")
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    precondition(!c.key("\u{7f}", code: back))
    type(c, "xu"); precondition(c.key(" ", code: space))
    e = rec.events()
    precondition(e[0]["k"] as? String == "dictation" && e[0]["text"] as? String == "你好")
    let edit = e.first { $0["k"] as? String == "edit" }!
    precondition(edit["deleted"] as? String == "好" && edit["then"] as? String == "一" && edit["source"] as? String == "dictation")
    rec = Recording("dictation-later")
    (f, c) = field()
    f.documentLength = 3
    guard case .sent = c.insertDictationText("你好", policy: .standard, beginWrite: { _ in true }, allowed: { true }) else {
      preconditionFailure("dictation not sent")
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    f.documentLength = 4
    f.readback = { range in range.location == 1 ? String("你们好".prefix(range.length)) : nil }
    c.deactivateServer(f)
    e = rec.events().filter { $0["k"] as? String == "dictation-edit" }
    precondition(e.count == 1 && e[0]["before"] as? String == "你好" && e[0]["now"] as? String == "你们好", "\(e)")

    // Secure input: nothing.
    rec = Recording("secure")
    (f, c) = field()
    IMKTestEnvironment.secure = true
    type(c, "xu"); precondition(c.key(" ", code: space))
    type(c, "xu"); precondition(c.key("\u{1b}", code: UInt16(kVK_Escape)))
    IMKTestEnvironment.secure = false
    type(c, "xu"); IMKTestEnvironment.secure = true; precondition(c.key(" ", code: space))
    IMKTestEnvironment.secure = false
    precondition(rec.events().isEmpty && f.inserts.count == 2)

    // The switch goes off, the folder goes away or turns read-only: typing goes on and nothing comes back.
    rec = Recording("off")
    (f, c) = field()
    rec.setSwitch(false)
    type(c, "xu"); precondition(c.key(" ", code: space))
    precondition(rec.events().isEmpty)
    rec = Recording("gone")
    (f, c) = field()
    type(c, "xu"); precondition(c.key(" ", code: space))
    try! FileManager.default.removeItem(at: rec.root)
    rec.files.flush(wait: true)
    type(c, "xu"); precondition(c.key(" ", code: space))
    rec.files.flush(wait: true)
    precondition(!FileManager.default.fileExists(atPath: rec.root.path) && f.inserts == ["一", "一"])
    rec = Recording("read-only")
    (f, c) = field()
    precondition(chmod(rec.root.path, 0o500) == 0)
    type(c, "xu"); precondition(c.key(" ", code: space))
    precondition(rec.events().isEmpty && f.inserts == ["一"])
    precondition(chmod(rec.root.path, 0o700) == 0)
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    type(c, "xu"); precondition(c.key(" ", code: space))
    let written = rec.events()
    precondition(written.count == 1 && rec.logText().contains("could not be written"))
    var info = stat()
    precondition(stat(rec.root.appending(component: "Typing").path, &info) == 0 && info.st_mode & 0o777 == 0o700)
    let day = try! FileManager.default.contentsOfDirectory(atPath: rec.root.appending(component: "Typing").path)[0]
    precondition(stat(rec.root.appending(components: "Typing", day).path, &info) == 0 && info.st_mode & 0o777 == 0o600)

    // The public build: a switch that says yes changes nothing.
    rec = Recording("public")
    DeveloperFiles.shared = nil
    TypingRecorder.shared = nil
    (f, c) = field()
    type(c, "xu"); precondition(c.key(" ", code: space))
    c.deactivateServer(f)
    precondition(try! FileManager.default.contentsOfDirectory(atPath: rec.root.path) == ["recording.json"])
    print("Typing record: picks, cancels, edits, dictation, secure input, switch and public build passed")
  }
}
