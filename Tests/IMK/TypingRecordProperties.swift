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
    func events(modes: Bool = false) -> [[String: Any]] {
      DeveloperFiles.shared?.flush(wait: true)
      let folder = root.appending(component: "Typing")
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
      return names.sorted().flatMap { name -> [[String: Any]] in
        let text = try! String(contentsOf: folder.appending(component: name), encoding: .utf8)
        return text.split(separator: "\n").map {
          try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
        }
      }.filter { $0["k"] as? String != "start" && (modes || $0["k"] as? String != "mode") }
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
    func field(_ app: String = "com.example.editor") -> (IMKTextInput, SquirrelInputController) {
      previous.map { $0.1.deactivateServer($0.0) }
      let f = IMKTextInput()
      f.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
      f.bundle = app
      f.reportsMarked = true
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
    precondition(p.allSatisfy { $0["lm"] == nil })

    // What 长句增强's language model did for a menu (the property lm_rerank) stays with the pick from it.
    rec = Recording("lm")
    (f, c) = field()
    let report = "ms=1.20 items=3 done=3 moved=1 new=4 nodes=12 ctx=1 picked=0 guesses=0"
    sharedRimeAPI.set_property(c.session, "lm_rerank", report)
    type(c, "xu")
    precondition(c.key(" ", code: space))
    e = rec.events()
    precondition(e.count == 1 && picks(e[0]).count == 1 && picks(e[0])[0]["lm"] as? String == report)
    // A report that fills the buffer has no NUL from librime, which made reading it trap.
    rec = Recording("lm-long")
    (f, c) = field()
    let long = String(repeating: "x", count: 300)
    sharedRimeAPI.set_property(c.session, "lm_rerank", long)
    type(c, "xu")
    precondition(c.key(" ", code: space))
    e = rec.events()
    precondition(e.count == 1 && picks(e[0])[0]["lm"] as? String == String(long.prefix(255)))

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
    // The app ended the marked text itself before we left (Notes' next note): nothing went in.
    rec = Recording("left")
    (f, c) = field()
    type(c, "xu")
    f.marked = NSRange(location: NSNotFound, length: 0)
    c.deactivateServer(f)
    e = rec.events()
    precondition(f.inserts.isEmpty && e.count == 1 && e[0]["k"] as? String == "cancel" && e[0]["by"] as? String == "blur", "\(e)")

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

    // V2.1-RM15-1: the person leaves the field while the app is asked for its length.
    rec = Recording("dictation-left")
    (f, c) = field()
    f.documentLength = 3
    guard case .sent = c.insertDictationText("你好", policy: .standard, beginWrite: { _ in true }, allowed: { true }) else {
      preconditionFailure("dictation not sent")
    }
    let (left, leaving) = (f, c)
    var nested = 0
    f.hook = {
      guard $0 == "length", nested == 0 else { return }
      nested += 1
      leaving.deactivateServer(left)
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    f.hook = nil
    precondition(nested == 1 && rec.events().map { $0["k"] as? String } == ["dictation"])

    // V2-RM8-3: the app a line names. One that can't say at activation, only with the first key,
    // one that never says, and one the next field is already active after.
    rec = Recording("app-names")
    (f, c) = field("")
    f.bundle = "com.example.late"
    type(c, "xu"); precondition(c.key(" ", code: space))
    (f, c) = field("")
    type(c, "xu"); precondition(c.key(" ", code: space))
    e = rec.events()
    precondition(e.map { $0["app"] as? String } == ["com.example.late", IMKTestEnvironment.target.1], "\(e)")
    rec = Recording("app-dictation")
    (f, c) = field()
    f.documentLength = 3
    guard case .sent = c.insertDictationText("你好", policy: .standard, beginWrite: { _ in true }, allowed: { true }) else {
      preconditionFailure("dictation not sent")
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    f.documentLength = 4
    f.readback = { range in range.location == 1 ? String("你们好".prefix(range.length)) : nil }
    let next = IMKTextInput()
    next.bundle = "com.example.next"
    let other = make(next)
    other.activateServer(next)
    precondition(!c.key("\u{f702}", code: UInt16(kVK_LeftArrow)))
    c.deactivateServer(f)
    other.deactivateServer(next)
    e = rec.events()
    precondition(e.map { $0["k"] as? String } == ["dictation", "dictation-edit"]
                 && e.allSatisfy { $0["app"] as? String == "com.example.editor" }, "\(e)")
    // A mode restored when a field becomes active belongs to that field.
    rec = Recording("app-mode")
    NSApp.squirrelAppDelegate.preferredASCII = true
    defer { NSApp.squirrelAppDelegate.preferredASCII = nil }
    (f, c) = field("com.example.first")
    NSApp.squirrelAppDelegate.preferredASCII = true
    (f, c) = field("com.example.second")
    NSApp.squirrelAppDelegate.preferredASCII = nil
    e = rec.events(modes: true)
    precondition(e.map { $0["app"] as? String } == ["com.example.first", "com.example.second"], "\(e)")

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
    precondition(rec.logText().contains(" secure secure input on\n") && rec.logText().contains(" secure secure input off\n"))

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

    // V2.1-KEY-1: a slow key says which step took the time, and whether it opened the composition.
    rec = Recording("slow-key")
    (f, c) = field()
    f.hook = { if $0 == "preview" { usleep(60_000) } }
    type(c, "x")
    panel.runPendingBar()
    panel.hide()
    f.hook = { if $0 == "rect" { usleep(60_000) } }
    type(c, "u")
    // V2.1-KEY-3: the caret is asked once the key has returned. The key stays fast, and the bar
    // has its own line from the key to the bar drawn.
    panel.windowDelay = 0.03
    panel.runPendingBar()
    panel.windowDelay = 0
    f.hook = nil
    let lines = rec.logText().split(separator: "\n")
    let slow = lines.filter { $0.contains("slow key") }, bar = lines.filter { $0.contains("slow bar") }
    precondition(slow.count == 1, "\(slow)")
    precondition(slow[0].contains(" ms, first: ") && slow[0].range(of: #"mark [6-9]\d"#, options: .regularExpression) != nil, "\(slow)")
    precondition(bar.last?.range(of: #"caret [6-9]\d"#, options: .regularExpression) != nil, "\(bar)")
    precondition(bar.last?.range(of: #"(frame|order) [2-9]\d"#, options: .regularExpression) != nil, "\(bar)")

    // V2.1-DEV-1: LogEveryKey (off by default) gives every key and every bar drawn a line in
    // tenths of a millisecond, fast ones too; the slow lines stay as they are. "waited" is from the
    // key event to the start of its handling, when the event's time is usable.
    precondition(!lines.contains { $0.contains(" each ") }, "LogEveryKey is off by default: \(lines)")
    UserDefaults.standard.set(true, forKey: "LogEveryKey")
    defer { UserDefaults.standard.removeObject(forKey: "LogEveryKey") }
    rec = Recording("each-key")
    (f, c) = field()
    type(c, "xu")
    panel.runPendingBar()
    let late = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                timestamp: ProcessInfo.processInfo.systemUptime - 0.02, windowNumber: 0, context: nil,
                                characters: "e", charactersIgnoringModifiers: "e", isARepeat: false, keyCode: 0)!
    precondition(c.handle(late, client: f))
    panel.runPendingBar()
    let each = rec.logText().split(separator: "\n")
    let keyLines = each.filter { $0.contains(" key each key ") }, barLines = each.filter { $0.contains(" key each bar ") }
    let keyForm = #" key each key \d+\.\d ms(, waited \d+\.\d)?(, first)?(: |$)"#, barForm = #" key each bar \d+\.\d ms(, waited \d+\.\d)?(: |$)"#
    precondition(keyLines.count == 3 && keyLines.allSatisfy { $0.range(of: keyForm, options: .regularExpression) != nil }, "\(each)")
    precondition(keyLines[0].contains(", first") && !keyLines[1].contains(", first"), "\(keyLines)")
    precondition(keyLines[2].range(of: #", waited (2\d|[3-9]\d|\d{3,})\.\d"#, options: .regularExpression) != nil, "\(keyLines)")
    precondition(barLines.count == 2 && barLines.allSatisfy { $0.range(of: barForm, options: .regularExpression) != nil }, "\(each)")
    precondition(barLines[1].contains(", waited "), "\(barLines)")
    precondition(!each.contains { $0.contains(" slow ") }, "\(each)")

    // The public build: a switch that says yes changes nothing, LogEveryKey included.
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

extension SquirrelInputController {
  /// With a real scheme: what recording costs per key, 英 mode, and records that match the typing.
  @MainActor static func measureTypingRecord(_ panel: SquirrelPanel, scheme: String) {
    defer { DeveloperFiles.shared = nil; TypingRecorder.shared = nil }
    let on = Recording("cost-on"), off = Recording("cost-off", typing: false)
    let onFiles = DeveloperFiles(root: on.root), offFiles = DeveloperFiles(root: off.root)
    precondition(onFiles.typing && !offFiles.typing)
    let field = IMKTextInput()
    field.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    let c = make(field)
    defer { c.deactivateServer(field) }
    func use(_ files: DeveloperFiles) {
      DeveloperFiles.shared = files
      TypingRecorder.shared = TypingRecorder(files: files)
      c.activateServer(field)
      sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    }
    let words = ["nihao", "shijie", "women", "mingtian", "gongyuan"]
    var samples: [Bool: [UInt64]] = [true: [], false: []]
    var expected: [(String, String)] = []
    for round in 0..<12 {
      for recording in round % 2 == 0 ? [false, true] : [true, false] {
        use(recording ? onFiles : offFiles)
        for word in words {
          for letter in word {
            let start = DispatchTime.now().uptimeNanoseconds
            precondition(c.key(String(letter)))
            samples[recording]!.append(DispatchTime.now().uptimeNanoseconds - start)
          }
          let first = c.gridRows.first!.items.first!.text
          let start = DispatchTime.now().uptimeNanoseconds
          precondition(c.key(" ", code: UInt16(kVK_Space)))
          samples[recording]!.append(DispatchTime.now().uptimeNanoseconds - start)
          if recording { expected.append((word, first)) }
        }
        c.deactivateServer(field)
      }
    }
    func median(_ v: [UInt64]) -> Double { Double(v.sorted()[v.count / 2]) / 1000 }
    let cost = median(samples[true]!) - median(samples[false]!)
    print("Typing record \(scheme): per key median on=\(median(samples[true]!)) off=\(median(samples[false]!)) cost=\(cost) us")
    precondition(cost < 100, "Recording costs \(cost) us per key")

    DeveloperFiles.shared = onFiles
    onFiles.flush(wait: true)
    let commits = on.events().filter { $0["k"] as? String == "commit" }
    precondition(commits.count == expected.count)
    for (event, (word, first)) in zip(commits, expected) {
      let picks = event["picks"] as! [[String: Any]]
      precondition(event["input"] as? String == word && event["text"] as? String == first && event["how"] as? String == "space")
      precondition(picks.count == 1 && picks[0]["rank"] as? Int == 0 && picks[0]["input"] as? String == word)
      precondition(event["schema"] as? String == c.schemaId && event["keys"] as? Int == word.count)
    }
    precondition(!FileManager.default.fileExists(atPath: off.root.appending(component: "Typing").path))

    // 英 mode: letters are only counted.
    let english = Recording("english-\(scheme)")
    use(english.files)
    sharedRimeAPI.set_option(c.session, "ascii_mode", true)
    for letter in "hello" { precondition(!c.key(String(letter))) }
    c.deactivateServer(field)
    let events = english.events()
    precondition(events.count == 1 && events[0]["k"] as? String == "english" && events[0]["keys"] as? Int == 5, "\(events)")
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    print("Typing record \(scheme): records match the typing, 英 mode only counted")
  }
}

extension SquirrelInputController {
  /// Random keys and clicks with recording on: never a trap, every line parses, and each
  /// commit's picks joined together are its text or the start of it.
  static func checkTypingRecordRandom(_ panel: SquirrelPanel) {
    // V2-W22-1: letters without a match, a ; after them and moves in between gave a pick 「；」 for
    // "naaht" in a commit of 「naaht；iafsa」.
    let given = UInt64(ProcessInfo.processInfo.environment["TYPING_SEED"] ?? "")
    for seed in given.map({ [$0] }) ?? [1084938518524, UInt64.random(in: 1...UInt64.max)] {
      checkTypingRecordRandom(panel, seed: seed)
    }
  }

  private static func checkTypingRecordRandom(_ panel: SquirrelPanel, seed first: UInt64) {
    defer { DeveloperFiles.shared = nil; TypingRecorder.shared = nil }
    let rec = Recording("random-\(first)")
    let field = IMKTextInput()
    field.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    let c = make(field)
    defer { c.deactivateServer(field) }
    var seed = first
    print("Typing record random seed: \(seed)")
    func next(_ n: Int) -> Int {
      seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
      return Int(seed % UInt64(n))
    }
    let letters = Array("xumingtianzaoshangwoyiqufan'")
    for _ in 0..<300 {
      c.activateServer(field)
      sharedRimeAPI.set_option(c.session, "ascii_mode", false)
      for _ in 0..<(4 + next(20)) {
        switch next(12) {
        case 0...5: _ = c.key(String(letters[next(letters.count)]))
        case 6: _ = c.key("\u{7f}", code: UInt16(kVK_Delete))
        case 7: _ = next(2) == 0 ? c.key("\u{F702}", code: UInt16(kVK_LeftArrow)) : c.key("\u{F703}", code: UInt16(kVK_RightArrow))
        case 8: _ = c.key(String(1 + next(9)))
        case 9:
          if !c.gridItems.isEmpty { _ = c.selectGlobalCandidate(c.gridItems[next(c.gridItems.count)].globalIndex) }
        case 10: _ = c.key(" ", code: UInt16(kVK_Space))
        default:
          let keys: [(String, Int)] = [("\u{1b}", kVK_Escape), (";", 0), (",", 0), ("\r", kVK_Return), ("=", 0)]
          let (value, code) = keys[next(keys.count)]
          _ = c.key(value, code: UInt16(code))
        }
      }
      c.deactivateServer(field)
    }
    let events = rec.events()
    let commits = events.filter { $0["k"] as? String == "commit" }
    precondition(commits.count > 100 && events.contains { $0["k"] as? String == "cancel" })
    for e in commits {
      guard let picks = e["picks"] as? [[String: Any]] else { continue }
      let joined = picks.map { $0["text"] as! String }.joined()
      let text = e["text"] as! String
      precondition(!picks.isEmpty && (joined == text || text.hasPrefix(joined)), "\(e)")
    }
    print("Typing record random: \(commits.count) commits, \(events.count) lines, picks match the text")
  }
}

extension SquirrelInputController {
  /// V2.1-PAL-54: from a dictation's write until its commit has its answer, nothing optional reads the
  /// field: not the typing record (developer edition), not the corrections (every edition). RM42: in
  /// 飞书 one such read held the reply back. They read once the answer is out, and still learn.
  @MainActor static func checkReadsWaitForReply(_ app: SquirrelApplicationDelegate) throws {
    let root = SquirrelApp.userDir.appending(components: "developer-reply", "Developer")
    try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("{\"typing\": true, \"logs\": true}".utf8).write(to: root.appending(component: "recording.json"))
    DeveloperFiles.shared = DeveloperFiles(root: root)
    TypingRecorder.shared = TypingRecorder(files: DeveloperFiles.shared!)
    let savedContext = TextBeforeCursor.shared
    TextBeforeCursor.shared = TextBeforeCursor()
    let saved = app.dictationBridge
    let bridge = SquirrelDictationBridge()
    app.dictationBridge = bridge
    defer {
      bridge.stop(); app.dictationBridge = saved
      DeveloperFiles.shared = nil; TypingRecorder.shared = nil; TextBeforeCursor.shared = savedContext
    }
    bridge.start()
    var pair = [Int32](repeating: -1, count: 2)
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    let socket = try IMKSocket(pair[0])
    defer { close(pair[1]) }
    IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
    IMKTestEnvironment.target = (101, "com.example.editor")
    let field = IMKTextInput()
    field.bundle = "com.example.editor"
    field.reportsMarked = true
    field.selection = NSRange(location: 3, length: 0)
    field.documentLength = 3
    let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
    ctrl.activateServer(field)
    defer { field.hook = nil; ctrl.deactivateServer(field) }
    var dictating = true, written = false, replied = false, early: [String] = [], late = 0
    var writtenAt = 0.0, repliedAt = 0.0
    // Like 飞书: the caret moves only after the app has handled the write, so the answer waits for the
    // bridge's second read (0.15 s later). The corrections' read (0.05 s) and anything put on the next
    // turn would fall inside that wait.
    field.readback = { _ in nil }
    field.hook = { operation in
      guard dictating else { return }
      if operation == "insert" {
        written = true
        writtenAt = ProcessInfo.processInfo.systemUptime
        let caret = field.selection
        field.selection = NSRange(location: caret.location - field.inserts.last!.utf16.count, length: 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
          field.selection = caret
          field.documentLength = caret.location
        }
      }
      guard written, operation == "length" || operation == "readback" else { return }
      if replied { late += 1 } else if operation == "length" { early.append(operation) }
    }
    func send(_ request: IMKRequest) -> IMKReply {
      var result: IMKReply?
      bridge.testInjectRequest(request, socket: socket) {
        result = $0
        if request.operation == .commit { replied = true; repliedAt = ProcessInfo.processInfo.systemUptime }
      }
      let end = Date().addingTimeInterval(1.5)
      while result == nil && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
      return result!
    }
    // Two dictations: the second one also reads the first back.
    let heard = ["你好", "我们去公丁"]
    var start = 0
    for (n, text) in heard.enumerated() {
      written = false; replied = false; late = 0
      start = field.selection.location
      let id = UUID()
      precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: "com.example.editor", switchNow: true)).ok)
      _ = send(IMKRequest(operation: .preview, session: id, text: text))
      let r = send(IMKRequest(operation: .commit, session: id, text: text))
      precondition(r.ok && field.inserts.last == text, "\(r)")
      // The answer waited for the second read, as in 飞书; otherwise this checks nothing.
      precondition(repliedAt - writtenAt > 0.1, "dictation \(n): answered \(repliedAt - writtenAt) s after the write")
      RunLoop.main.run(until: Date().addingTimeInterval(0.1))
      // Before the answer no length read; after it, the record's and the corrections' (and for the
      // second, the record's read-back of the first).
      precondition(early.isEmpty && late >= (n == 0 ? 2 : 4), "dictation \(n): early \(early), late \(late)")
    }
    // The corrections still learn: the person selects 丁 with the mouse and types over it. Only a
    // read of the field shows that (our own memory follows Backspace from the end), and it needs
    // the length the corrections read after the answer.
    dictating = false
    TextBeforeCursor.shared!.clicked()
    sharedRimeAPI.set_option(ctrl.session, "ascii_mode", false)
    for l in "yuan" { precondition(ctrl.key(String(l))) }
    precondition(ctrl.key(" ", code: UInt16(kVK_Space)))
    let typed = field.inserts.last!
    precondition(typed.count == 1 && typed != "丁", typed)
    field.readback = { range in range.location == start ? String(("我们去公" + typed).prefix(range.length)) : nil }
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    let pieces = TextBeforeCursor.shared!.corrections.take()
    precondition(pieces.count == 1 && pieces[0].heard == "丁" && pieces[0].typed == typed, "\(pieces)")
    DeveloperFiles.shared?.flush(wait: true)
    print("Typing record and corrections wait for the commit's answer, and still learn, passed")
  }
}
