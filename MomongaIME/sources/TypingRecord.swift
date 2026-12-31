import AppKit
import Carbon

extension DeveloperFiles {
  /// Called once at launch. Does nothing outside the developer edition.
  static func start() {
    guard isDeveloperEdition, shared == nil else { return }
    let home = FileManager.default.homeDirectoryForCurrentUser
    let files = DeveloperFiles(root: home.appending(components: "Library", "Application Support", "Momonga", "Developer"))
    shared = files
    TypingRecorder.shared = TypingRecorder(files: files)
    files.memoryTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { _ in
      DeveloperFiles.shared?.logMemory()
    }
  }
}

/// Follows typing in the field that has focus and turns it into `TypingEvent`s.
///
/// Picks are found by comparing the state before and after each update (the converted part
/// of the preedit, the committed text) with the candidates last shown, so space, digits,
/// clicks, the grid, punctuation and Rime's own commits all go through the same code.
/// Everything here runs on the main thread and only touches memory.
final class TypingRecorder {
  nonisolated(unsafe) static var shared: TypingRecorder?

  enum Key { case letter, backspace, escape, enter, space, digit, punctuation, move, page, other }

  let files: DeveloperFiles
  /// How long an edit and a dictation are followed.
  var editWindow: TimeInterval = 30
  var dictationWindow: TimeInterval = 60

  private weak var owner: SquirrelInputController?
  /// The app of that field. Kept, so what is written after leaving still names the right one.
  private var app = ""
  private var schema = ""

  // The composition in progress.
  private var composing = false
  private var secureAtStart = false
  private var startedAt: TimeInterval = 0
  private var input = "", longest = "", converted = ""
  private var consumedLetters = 0
  private var picks: [TypingEvent.Pick] = []
  private var keys = 0, back = 0, moves = 0, pages = 0
  private var slowest: TimeInterval = 0
  private var lastLetter: TimeInterval = 0
  private var shownItems: [CapsuleCandidateItem] = []
  private var shownPage: [String]?
  /// What 长句增强's language model did for the menu shown, which a pick then came from.
  private var report = ""

  // The key being handled. nil outside `handle`, so a pick then came from a click.
  private var key: Key?
  private var keyStart: TimeInterval = 0
  /// Where the current key's time went, for the slow key line.
  private var parts: [(name: String, seconds: TimeInterval)] = []
  /// The candidate bar follows after the key has returned. From the first key it has not shown yet
  /// until it is drawn, for the slow bar line.
  private var barKeyStart: TimeInterval?
  private var barParts: [(name: String, seconds: TimeInterval)] = []
  private var drawingBar = false
  /// From the key event to `keyStart`, when the event's time is usable; and the same for the
  /// key the bar is drawn for. Only the "each key" and "each bar" lines use them.
  private var keyWaited: TimeInterval?
  private var barKeyWaited: TimeInterval?
  private var english = 0

  // Text that just went in, and what has been deleted from its end since.
  private var recent: [(text: String, input: String)] = []
  private var recentSource = "typing"
  private var recentAt: TimeInterval = 0
  private var deleted = ""
  private var deletedAt: TimeInterval = 0

  private struct Dictation {
    weak var owner: SquirrelInputController?
    let app: String, text: String, start: Int
    var length: Int
  }
  private var dictation: Dictation?

  init(files: DeveloperFiles) { self.files = files }

  private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  /// V2.1-DEV-1: `defaults write app.momonga.inputmethod.Momonga LogEveryKey -bool true` gives
  /// every key and every bar drawn a line in the log ("each key", "each bar"), not only the slow
  /// ones, to measure typing latency. Off by default, no setting in the app. Read only here, so
  /// the public build, which never creates a recorder, ignores it.
  static var logsEveryKey: Bool { UserDefaults.standard.bool(forKey: "LogEveryKey") }

  private var secureLogged = false

  /// Secure input, checked when a field becomes active and when a composition starts or ends.
  /// The log notes each change.
  private var isSecure: Bool {
    #if IMK_BRIDGE_TESTS
    let on = IMKTestEnvironment.secure
    #else
    let on = IsSecureEventInputEnabled()
    #endif
    if on != secureLogged {
      secureLogged = on
      DeveloperLog.log("secure", on ? "secure input on" : "secure input off")
    }
    return on
  }

  // MARK: Hooks

  func activated(_ owner: SquirrelInputController) {
    files.refresh()
    take(owner, activated: true)
    DeveloperLog.log("focus", "activate \(app)")
    _ = isSecure
  }

  func deactivated(_ owner: SquirrelInputController) {
    guard owner === self.owner else { return }
    DeveloperLog.log("focus", "deactivate \(app)")
    guard files.typing else { return }
    readBackDictation()
    leaveField()
    files.flush()
  }

  func keyBegan(_ owner: SquirrelInputController, event: NSEvent, ascii isASCII: @autoclosure () -> Bool,
                composing isActive: @autoclosure () -> Bool) {
    guard files.typing else { return }
    let ascii = isASCII(), active = isActive()
    take(owner)
    let now = Self.now
    keyStart = now
    let waited = now - event.timestamp
    keyWaited = event.timestamp > 0 && waited >= 0 && waited < 10 ? waited : nil
    parts.removeAll(keepingCapacity: true)
    if recentAt > 0, now - recentAt > editWindow { finishEdit() }
    let modifiers = event.modifierFlags.intersection([.command, .option, .control])
    let char = event.charactersIgnoringModifiers?.unicodeScalars.first
    let kind: Key
    switch Int(event.keyCode) {
    case kVK_Delete, kVK_ForwardDelete: kind = .backspace
    case kVK_Escape: kind = .escape
    case kVK_Return, kVK_ANSI_KeypadEnter: kind = .enter
    case kVK_Space: kind = .space
    case kVK_LeftArrow, kVK_RightArrow, kVK_Home, kVK_End: kind = .move
    case kVK_UpArrow, kVK_DownArrow, kVK_PageUp, kVK_PageDown, kVK_Tab: kind = .page
    default:
      if let char, CharacterSet.letters.contains(char), char.isASCII { kind = .letter }
      else if let char, ("0"..."9").contains(char) { kind = .digit }
      else if active, let char, char == "=" || char == "-" { kind = .page }
      else if let char, char.value > 0x20, char.value < 0x7f { kind = .punctuation }
      else { kind = .other }
    }
    if kind == .backspace && !modifiers.isEmpty && !active {
      endEdit(key: modifiers.contains(.command) ? "⌘⌫" : "⌥⌫")
    } else if modifiers.contains(.command) {
      if char == "z" || char == "Z" { endEdit(key: "⌘Z") }
      key = .other
      return
    }
    if ascii && !active && kind == .letter {
      english += 1
      key = .other
      return
    }
    key = kind
    switch kind {
    case .letter: keys += 1; lastLetter = now
    case .backspace where active: back += 1
    case .move where active: moves += 1
    case .page where active: pages += 1
    default: break
    }
  }

  func keyEnded(handled: Bool, composing isActive: @autoclosure () -> Bool) {
    guard let kind = key else { return }
    let active = isActive()
    key = nil
    let ms = Self.now - keyStart
    if ms > 0.05 { DeveloperLog.log("key", Self.slowKey(ms, parts, first: startedAt >= keyStart)) }
    if DeveloperLog.enabled, Self.logsEveryKey {
      DeveloperLog.log("key", Self.eachLine("key", ms, waited: keyWaited, parts, first: startedAt >= keyStart))
    }
    if active || composing { slowest = max(slowest, ms) }
    guard !handled, !active else { return }
    if kind == .backspace, !recent.isEmpty {
      deleteFromRecent()
    } else if kind != .other || !deleted.isEmpty {
      // Any other key that reaches the app ends what we can follow.
      finishEdit()
    }
  }

  /// Measures one step of the key being handled, or of the bar drawn after it. The app answers
  /// some calls only when it has finished laying out its page, and the total alone cannot show that.
  static func timed<T>(_ name: String, _ body: () -> T) -> T {
    guard let recorder = shared, recorder.key != nil || recorder.drawingBar else { return body() }
    let start = now
    defer { note(name, since: start) }
    return body()
  }

  static func note(_ name: String, since start: TimeInterval) {
    guard let recorder = shared else { return }
    if recorder.key != nil {
      recorder.parts.append((name, now - start))
    } else if recorder.drawingBar {
      recorder.barParts.append((name, now - start))
    }
  }

  func barRequested() {
    if key != nil && barKeyStart == nil { barKeyStart = keyStart; barKeyWaited = keyWaited }
  }

  static func drawingBar(_ body: () -> Void) {
    guard let recorder = shared, !recorder.drawingBar else { return body() }
    recorder.drawingBar = true
    recorder.barParts.removeAll(keepingCapacity: true)
    body()
    recorder.drawingBar = false
    guard let start = recorder.barKeyStart else { return }
    recorder.barKeyStart = nil
    let total = now - start
    if total > 0.05 { DeveloperLog.log("key", slowBar(total, recorder.barParts)) }
    if DeveloperLog.enabled, logsEveryKey {
      DeveloperLog.log("key", eachLine("bar", total, waited: recorder.barKeyWaited, recorder.barParts))
    }
  }

  /// V2.1-DEV-1: "each key 7.4 ms, waited 0.3, first: mark 0.2, rime 5.1" and "each bar 12.6 ms,
  /// waited 0.3: caret 0.4, frame 2.1". The time counts from when the key's handling began, as in
  /// the slow lines; "waited" is from the key event to then (left out when the event has no usable
  /// time), so key event to bar drawn = bar + waited. Tenths of a millisecond; parts with the same
  /// name are added up, parts under 0.1 ms left out.
  static func eachLine(_ what: String, _ total: TimeInterval, waited: TimeInterval?,
                       _ parts: [(name: String, seconds: TimeInterval)], first: Bool = false) -> String {
    func ms(_ seconds: TimeInterval) -> String { String(format: "%.1f", seconds * 1000) }
    var sums: [(String, TimeInterval)] = []
    for (name, seconds) in parts {
      if let i = sums.firstIndex(where: { $0.0 == name }) { sums[i].1 += seconds } else { sums.append((name, seconds)) }
    }
    let steps = sums.filter { $0.1 >= 0.0001 }.map { "\($0.0) \(ms($0.1))" }
    return "each \(what) \(ms(total)) ms" + (waited.map { ", waited \(ms($0))" } ?? "") + (first ? ", first" : "")
      + (steps.isEmpty ? "" : ": " + steps.joined(separator: ", "))
  }

  static func slowBar(_ total: TimeInterval, _ parts: [(name: String, seconds: TimeInterval)]) -> String {
    func ms(_ seconds: TimeInterval) -> Int { Int(seconds * 1000) }
    var sums: [(String, TimeInterval)] = []
    for (name, seconds) in parts {
      if let i = sums.firstIndex(where: { $0.0 == name }) { sums[i].1 += seconds } else { sums.append((name, seconds)) }
    }
    let steps = sums.filter { $0.1 >= 0.001 }.map { "\($0.0) \(ms($0.1))" }
    return "slow bar \(ms(total)) ms" + (steps.isEmpty ? "" : ": " + steps.joined(separator: ", "))
  }

  static func slowKey(_ total: TimeInterval, _ parts: [(name: String, seconds: TimeInterval)], first: Bool) -> String {
    func ms(_ seconds: TimeInterval) -> Int { Int(seconds * 1000) }
    let steps = parts.filter { $0.seconds >= 0.001 }.map { "\($0.name) \(ms($0.seconds))" }
    return "slow key \(ms(total)) ms" + (first ? ", first" : "") + (steps.isEmpty ? "" : ": " + steps.joined(separator: ", "))
  }

  /// The candidates the bar fetched for the current composition, in the order shown.
  func shown(_ items: [CapsuleCandidateItem]) {
    guard files.typing else { return }
    shownItems = items
    shownPage = nil
  }

  /// After every update: what is being typed now.
  /// `lm` is the language model filter's report for the new menu (the property lm_rerank).
  func update(_ owner: SquirrelInputController, input next: String, preedit: String, selectionStart: Int32, schema: String,
              page: [String]?, lm: String = "") {
    guard files.typing else { return }
    defer { report = lm }
    take(owner)
    if schema != self.schema, !schema.isEmpty {
      self.schema = schema
      var start = TypingEvent("start")
      start.schema = schema
      start.version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
      start.build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
      start.macos = ProcessInfo.processInfo.operatingSystemVersionString
      files.record(start)
    }
    if page != nil { shownPage = page }
    if !composing {
      guard !next.isEmpty else { return }
      composing = true
      secureAtStart = isSecure
      startedAt = keyStart > 0 && key != nil ? keyStart : Self.now
    }
    if next.isEmpty {
      cancel(by: key == .escape ? "escape" : key == .backspace ? "backspace" : "blur")
      return
    }
    input = next
    if next.count > longest.count { longest = next }
    let split = preedit.utf8.index(preedit.utf8.startIndex, offsetBy: Int(max(0, selectionStart)),
                                   limitedBy: preedit.utf8.endIndex) ?? preedit.utf8.endIndex
    let done = String(preedit[..<split]).trimmingCharacters(in: .whitespaces)
    guard done != converted else { return }
    if done.hasPrefix(converted) {
      // A word was taken from the front, and the rest is still being typed.
      let rest = Self.letters(String(preedit[split...]))
      let all = Self.letters(next)
      var pickInput: String?
      if all.hasSuffix(rest) {
        let upTo = all.count - rest.count
        pickInput = Self.slice(next, from: consumedLetters, to: upTo)
        consumedLetters = upTo
      }
      addPick(String(done.dropFirst(converted.count)), input: pickInput)
    } else {
      // Backspace undid part of a selection.
      while let last = picks.last, !done.hasPrefix(picks.map(\.text).joined()) {
        picks.removeLast()
        consumedLetters -= Self.letters(last.input ?? "").count
      }
      consumedLetters = max(0, consumedLetters)
    }
    converted = done
  }

  /// Text went in. `blur` is the raw input put in when the field lost focus.
  func committed(_ owner: SquirrelInputController, text: String, blur: Bool = false) {
    guard files.typing else { return }
    take(owner)
    let now = Self.now
    if !composing {
      // Wanxiang's next-word suggestions, or a direct commit such as punctuation.
      startedAt = keyStart > 0 && key != nil ? keyStart : now
      secureAtStart = isSecure
    }
    defer { resetComposition() }
    guard !secureAtStart, !isSecure else { return }
    if key != nil { slowest = max(slowest, now - keyStart) }
    var event = TypingEvent("commit")
    event.app = app
    event.schema = schema
    let how: String
    if blur { how = "blur" } else {
      switch key {
      case nil: how = "click"
      case .space: how = "space"
      case .digit: how = "digit"
      case .enter: how = text == input ? "letters" : "auto"
      case .punctuation: how = "punctuation"
      default: how = "auto"
      }
    }
    event.how = how
    var pieces: [(String, String)]
    if (how == "letters" || how == "blur") && text == input {
      // It may be a password: keep only the length unless it is nothing but letters.
      if Self.isLetters(text) {
        event.input = text
        event.text = text
        pieces = [(text, text)]
      } else {
        event.length = text.count
        pieces = []
      }
    } else {
      var rest = Substring(text)
      if rest.hasPrefix(converted), converted == picks.map(\.text).joined() {
        rest = rest.dropFirst(converted.count)
      } else {
        // Rime put in something other than what was selected so far, or the cursor moved about and
        // the picks don't add up: keep only what went in.
        picks = []
        consumedLetters = 0
      }
      if !rest.isEmpty {
        let candidates = shownTexts
        let pick = candidates.contains(String(rest)) ? String(rest)
          : candidates.filter { !$0.isEmpty && rest.hasPrefix($0) }.max { $0.count < $1.count } ?? String(rest)
        addPick(pick, input: Self.slice(input, from: consumedLetters, to: Self.letters(input).count))
      }
      event.input = input
      event.text = text
      event.picks = picks
      pieces = picks.map { ($0.text, $0.input ?? "") }
      if let pick = picks.last?.text, text.hasSuffix(pick) == false, rest.hasPrefix(pick) {
        pieces.append((String(rest.dropFirst(pick.count)), ""))
      }
    }
    if input.isEmpty && how != "letters" && how != "blur" { event.input = "" }
    if !input.isEmpty || how == "letters" || how == "blur" {
      event.keys = keys
      event.back = back
      event.moves = moves
      event.pages = pages
    }
    event.ms = Int((now - startedAt) * 1000)
    event.slowest = Int(slowest * 1000)
    files.record(event)
    if !deleted.isEmpty { writeEdit(then: text) }
    if !pieces.isEmpty { remember(pieces, source: "typing") }
  }

  func forgot(input: String, text: String) {
    guard files.typing, !isSecure else { return }
    var event = TypingEvent("forget")
    event.app = app
    event.input = input
    event.text = text
    files.record(event)
  }

  func mode(_ owner: SquirrelInputController, ascii: Bool, by cause: String) {
    DeveloperLog.log("mode", "\(ascii ? "英" : "中") by \(cause)")
    guard files.typing else { return }
    take(owner)
    var event = TypingEvent("mode")
    event.app = app
    event.to = ascii ? "英" : "中"
    event.by = cause
    files.record(event)
  }

  func dictated(_ owner: SquirrelInputController, text: String, start: Int?) {
    guard files.typing else { return }
    take(owner)
    // The earlier dictation is read back once this one's commit has its answer (V2.1-PAL-54).
    if let earlier = dictation {
      dictation = nil
      afterReply { [weak self] in self?.readBack(earlier) }
    }
    finishEdit()
    var event = TypingEvent("dictation")
    event.app = app
    event.text = text
    files.record(event)
    remember([(text, "")], source: "dictation")
    if let start {
      // The document length just after the insert tells how much later typing grows it.
      // Ask for it once the insert has finished and the commit has its answer (V2.1-PAL-54).
      dictation = Dictation(owner: owner, app: app, text: text, start: start, length: NSNotFound)
      afterReply { [weak self] in
        guard let self, self.dictation?.text == text, let o = self.dictation?.owner, !o.hasActiveComposition else { return }
        // Read before writing: the call runs the event loop, and a deactivation inside it uses
        // `dictation` too. Assigning it directly holds that access during the call and crashes.
        let length = o.dictationDocumentLength
        guard self.dictation?.text == text, self.dictation?.owner === o else { return }
        self.dictation?.length = length
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + dictationWindow) { [weak self] in
        guard let self, let d = self.dictation, d.text == text, d.owner?.hasActiveComposition == false else { return }
        self.readBackDictation()
      }
    }
  }

  // MARK: Internals

  /// Reads into the app wait until a dictation commit has its answer (V2.1-PAL-54).
  private func afterReply(_ work: @escaping () -> Void) {
    SquirrelDictationBridge.afterCommitReply(work)
  }

  private var shownTexts: [String] { shownPage ?? shownItems.map(\.text) }

  private func take(_ next: SquirrelInputController, activated: Bool = false) {
    let isNew = next !== owner
    if isNew {
      if owner != nil { leaveField() }
      owner = next
    }
    // Some fields can't name their app yet when they become active, only with the first key.
    // Until then, and for one that never does, it is the app in front.
    if let name = next.appName { app = name } else if isNew || activated { app = Self.frontApp }
  }

  private static var frontApp: String {
    #if IMK_BRIDGE_TESTS
    IMKTestEnvironment.target.1
    #else
    NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
    #endif
  }

  private func leaveField() {
    if composing { cancel(by: "blur") }
    finishEdit()
    if english > 0 {
      var event = TypingEvent("english")
      event.app = app
      event.keys = english
      files.record(event)
      english = 0
    }
    shownItems = []
    shownPage = nil
  }

  private func addPick(_ text: String, input pickInput: String?) {
    let texts = shownTexts
    let rank = texts.firstIndex(of: text)
    var seen = Array(texts.prefix(10))
    if let rank, rank >= 10 { seen.append(text) }
    let wait = pickInput?.isEmpty == false && lastLetter > 0 ? Int((Self.now - lastLetter) * 1000) : nil
    picks.append(TypingEvent.Pick(input: pickInput, text: text, rank: rank, seen: seen, wait: wait,
                                  lm: report.isEmpty ? nil : report))
  }

  private func cancel(by cause: String) {
    defer { resetComposition() }
    guard !secureAtStart, !isSecure, !longest.isEmpty else { return }
    var event = TypingEvent("cancel")
    event.app = app
    event.schema = schema
    if Self.isLetters(longest) { event.input = longest } else { event.length = longest.count }
    event.seen = Array(shownTexts.prefix(10))
    event.by = cause
    files.record(event)
  }

  private func resetComposition() {
    composing = false
    input = ""; longest = ""; converted = ""
    consumedLetters = 0
    picks = []
    keys = 0; back = 0; moves = 0; pages = 0
    slowest = 0
    lastLetter = 0
    shownItems = []
    shownPage = nil
    report = ""
  }

  private func remember(_ pieces: [(String, String)], source: String) {
    if source != recentSource { recent = [] }
    recentSource = source
    recent += pieces.filter { !$0.0.isEmpty }
    var total = recent.reduce(0) { $0 + $1.text.count }
    while total > 200, recent.count > 1 { total -= recent.removeFirst().text.count }
    recentAt = Self.now
  }

  private func deleteFromRecent() {
    guard var last = recent.popLast(), let char = last.text.popLast() else { return }
    deleted = String(char) + deleted
    if deletedAt == 0 { deletedAt = Self.now }
    if !last.text.isEmpty { recent.append(last) }
    deletedInputs.insert(last.input, at: 0)
  }
  private var deletedInputs: [String] = []

  /// Stop following the text that went in, writing what was deleted from it.
  private func finishEdit(key name: String? = nil) {
    if !deleted.isEmpty || name != nil { writeEdit(key: name) }
    recent = []
    recentAt = 0
  }

  /// Write what was deleted from text that just went in, and what replaced it.
  private func writeEdit(then: String? = nil, key name: String? = nil) {
    defer { deleted = ""; deletedAt = 0; deletedInputs = [] }
    var event = TypingEvent("edit")
    event.app = app
    if !deleted.isEmpty { event.deleted = deleted }
    var inputs: [String] = []
    for item in deletedInputs where inputs.last != item { inputs.append(item) }
    let joined = inputs.joined()
    if !joined.isEmpty { event.input = joined }
    event.then = then
    if deletedAt > 0 { event.after = Int((Self.now - deletedAt) * 1000) }
    event.source = recentSource
    event.key = name
    files.record(event)
  }

  private func endEdit(key name: String) {
    guard recentAt > 0 else { return }
    finishEdit(key: name)
  }

  /// Read a dictation back once and write how it looks now. Never while composing.
  private func readBackDictation() {
    guard let d = dictation else { return }
    dictation = nil
    readBack(d)
  }

  private func readBack(_ d: Dictation) {
    guard let owner = d.owner, !owner.hasActiveComposition, owner === self.owner else { return }
    let length = owner.dictationDocumentLength
    guard length != NSNotFound, d.length != NSNotFound else { return }
    let growth = min(200, max(0, length - d.length))
    let count = min(d.text.utf16.count + growth, length - d.start)
    guard d.start >= 0, count > 0, let read = owner.dictationText(in: NSRange(location: d.start, length: count)) else { return }
    // Take the part that lines up with the dictation: its start, up to as much as it grew.
    var now = read
    let extra = read.utf16.count - d.text.utf16.count
    if extra > 0 && read.hasPrefix(d.text) { now = d.text }
    guard now != d.text, Self.similar(d.text, now) else { return }
    var event = TypingEvent("dictation-edit")
    event.app = d.app
    event.before = d.text
    event.now = now
    files.record(event)
  }

  /// Mostly the same text: the shared start and end cover at least half of the original.
  static func similar(_ a: String, _ b: String) -> Bool {
    let x = Array(a), y = Array(b)
    var p = 0
    while p < x.count, p < y.count, x[p] == y[p] { p += 1 }
    var s = 0
    while s < x.count - p, s < y.count - p, x[x.count - 1 - s] == y[y.count - 1 - s] { s += 1 }
    return (p + s) * 2 >= x.count
  }

  static func isLetters(_ text: String) -> Bool {
    !text.isEmpty && text.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.letters.contains($0)) || $0 == "'" }
  }

  private static func letters(_ text: String) -> String {
    String(text.unicodeScalars.filter { $0.isASCII && CharacterSet.letters.contains($0) }.map(Character.init))
  }

  /// The part of `input` that holds letters `from..<to`, with the separators between them.
  /// Any two counts are accepted: the input may have changed since they were taken.
  private static func slice(_ input: String, from: Int, to: Int) -> String {
    guard from >= 0, to > from else { return "" }
    let range = from..<to
    var result = "", count = 0
    for char in input {
      let isLetter = char.isASCII && char.isLetter
      if isLetter { defer { count += 1 }; if range.contains(count) { result.append(char) } }
      else if count > range.lowerBound && count < range.upperBound { result.append(char) }
    }
    return result
  }
}
