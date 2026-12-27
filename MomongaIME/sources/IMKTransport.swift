import CryptoKit
import Darwin
import Foundation
import Security

// The consent that automatic sharing stored in 1.x, which the app withdraws at
// launch. `endpoint` also checks the address that problem reports go to.
struct DiagnosticAuthorization: Codable, Equatable {
  static let domain = "app.momonga.studio"
  static let key = "diagnostics.consent.v3"
  let id: UUID
  let destination: String

  static func endpoint(_ raw: String) -> URL? {
    guard raw.utf8.allSatisfy({ $0 < 128 }),
          raw.wholeMatch(of: #/https:\/\/[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?\/v1\/reports/#) != nil,
          let parts = URLComponents(string: raw), parts.scheme == "https",
          (1...65535).contains(parts.port ?? 443),
          let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
          host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
            (1...63).contains($0.utf8.count) && $0.first != "-" && $0.last != "-"
          }),
          parts.percentEncodedPath == "/v1/reports", parts.query == nil, parts.fragment == nil,
          let url = parts.url, url.absoluteString == raw else { return nil }
    return url
  }
}

struct IMETraceEvent {
  // Continuous time includes sleep and has a common origin in both processes.
  private static let secondsPerTick: Double = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return Double(info.numer) / Double(info.denom) * 1e-9
  }()

  static var now: TimeInterval { Double(mach_continuous_time()) * secondsPerTick }
}

/// Where the 小飞鼠听写 palette is offered: macOS 27.2 or later, the versions where turning it on
/// was verified. On 27.0.1 macOS takes the request, opens System Settings and never asks (VM and
/// test MacBook, V2.1-PAL-39); 27.1 and macOS 26 or earlier were never tried. The app, the
/// settings row and the input method all ask here.
enum PaletteSupport {
  static let minimum = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 0)

  static func supported(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
    (version.majorVersion, version.minorVersion, version.patchVersion)
      >= (minimum.majorVersion, minimum.minorVersion, minimum.patchVersion)
  }
}

/// One request per mutually authenticated local connection. All deadlines use
/// the host's monotonic clock, which is shared across the two processes.
struct IMKRequest: Codable {
  static let previewLost = Notification.Name("app.momonga.inlinePreviewLost")
  static let diagnosticsChanged = Notification.Name("app.momonga.diagnosticsChanged")
  enum Operation: String, Codable {
    case prepare, preview, refreshPreview, commit, restore, claimMenuToggle, canInterrupt
    /// The words the user dictionary learned, and deleting some of them (`learned`).
    case learnedWords, forgetLearned
  }
  let operation: Operation
  let session: UUID
  var issued = ProcessInfo.processInfo.systemUptime
  var pid: pid_t = 0
  var bundle = ""
  var switchNow = false
  var text = ""
  var fallbackPreviousSource: String? = nil
  // Whether the session returns to the input source it borrowed 小飞鼠 from.
  // Missing means an older app, which expects the source back.
  var switchBack: Bool? = nil
  // Whether a dictation from another input source may go through the 小飞鼠听写 palette, the
  // person's switch in the settings (V2.1-PAL-43). Missing means yes, as before the switch.
  var usePalette: Bool? = nil
  // Unlike the individual request timestamp, this precedes microphone
  // startup and stays fixed across retry attempts.
  var recordingStarted: TimeInterval? = nil
  var learned: [LearnedEntry]? = nil
  // The keyboard source at preparation, set by the input method when it forwards a dictation
  // to the palette. The palette never infers it.
  var paletteSource: String? = nil
  // A commit the person asked for with 「重新填入」. Missing means no (V2.1-PAL-51).
  var explicitRetry: Bool? = nil

  // The bridge accepts strictly increasing preview timestamps per session.
  // Derive a one-use notification token only on loss, never exposing the session.
  struct PreviewID: Equatable {
    let session: UUID
    let issued: TimeInterval
    var lossToken: String {
      let key = "preview/\(session.uuidString)/\(issued.bitPattern)"
      return Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
    }
  }
  var previewID: PreviewID { PreviewID(session: session, issued: issued) }

  var deadline: TimeInterval {
    switch operation {
    case .preview, .refreshPreview, .canInterrupt: return issued + 0.8
    case .commit: return issued + 4.5
    // Each word takes a few milliseconds, between which typing goes on.
    case .forgetLearned: return issued + 30
    default: return issued + 3.5
    }
  }
  var valid: Bool {
    let now = ProcessInfo.processInfo.systemUptime
    return issued <= now + 0.05 && now < deadline
  }
}

/// A piece of a dictation that the person replaced by typing: what was heard, what they typed
/// instead, and up to four characters of what stands before and after it now.
struct IMKCorrection: Codable, Equatable {
  var heard, typed, before, after: String

  static let limit = 20
  var bounded: Bool {
    (1...32).contains(heard.count) && (1...32).contains(typed.count) && before.count <= 4 && after.count <= 4
  }
}

struct IMKReply: Codable {
  var ok = true
  var reason = ""
  var reasonDetail: String? = nil
  /// A failed dictation's other client: the first one that took an activation while the dictation
  /// looked for its field, by bundle ID (V2.1-PAL-51). For the developer log and history only.
  var otherClient: String? = nil
  var previousInputSource = ""
  /// A prepare reply's text before the cursor, at most `contextLimit` characters, for the
  /// speech model and AI cleanup. Absent when the field has none or secure input is on.
  var context: String? = nil
  static let contextLimit = 150

  /// What the person corrected after earlier dictations, for the companion's hints.
  var corrections: [IMKCorrection]? = nil

  /// The context, or nil when it is longer than any the input method sends.
  var boundedContext: String? {
    context.flatMap { $0.isEmpty || $0.count > Self.contextLimit ? nil : $0 }
  }
  var learned: [LearnedEntry]? = nil

  /// The corrections, or none when there are more or longer ones than the input method sends.
  var boundedCorrections: [IMKCorrection] {
    guard let corrections, corrections.count <= IMKCorrection.limit, corrections.allSatisfy(\.bounded) else { return [] }
    return corrections
  }

  static func failure(_ reason: String, detail: String? = nil) -> Self {
    Self(ok: false, reason: reason, reasonDetail: detail)
  }

  /// The learned words, the most used first, as many as fit in one frame: about 3,000. The
  /// companion never sees the rest, so its list, search and 「全部删除…」 cover only these.
  static func listing(_ entries: [LearnedEntry]) -> Self {
    var kept = entries.sorted { $0.weight > $1.weight }
    while let size = try? JSONEncoder().encode(Self(learned: kept)).count, size > IMKSocket.maxFrame {
      // A list many times the frame would otherwise ask for more than it holds.
      kept.removeLast(min(kept.count, max(1, kept.count * (size - IMKSocket.maxFrame) / size + kept.count / 50)))
    }
    return Self(learned: kept)
  }
}

/// An entry the user dictionary learned while the person typed, as the input method reads it:
/// `text` as stored and `shown` as typed (the built-in pinyin stores traditional characters),
/// its code, how often it was picked as a whole, and librime's weight, which grows with use
/// and fades with time.
struct LearnedEntry: Codable, Equatable, Hashable {
  let text: String
  let shown: String
  let code: String
  let commits: Int
  let weight: Double

  private enum CodingKeys: String, CodingKey {
    case text = "t", shown = "s", code = "c", commits = "n", weight = "w"
  }
}

enum IMKEndpoint {
  case studio, ime, palette

  fileprivate var caller: Self? {
    switch self {
    case .studio: nil
    case .ime: .studio
    case .palette: .ime
    }
  }

  fileprivate func allows(_ operation: IMKRequest.Operation) -> Bool {
    guard self == .palette else { return self == .ime }
    switch operation {
    case .prepare, .preview, .refreshPreview, .commit, .restore: return true
    case .claimMenuToggle, .canInterrupt, .learnedWords, .forgetLearned: return false
    }
  }

  enum InstanceLock {
    case acquired([Int32]), alreadyLocked, unavailable

    static func openLock(_ path: URL) -> InstanceLock {
      let fd = open(path.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
      guard fd >= 0 else { return .unavailable }
      while flock(fd, LOCK_EX | LOCK_NB) != 0 {
        let err = errno
        if err == EINTR { continue }
        close(fd)
        return (err == EWOULDBLOCK || err == EAGAIN) ? .alreadyLocked : .unavailable
      }
      return .acquired([fd])
    }

    func release() {
      if case .acquired(let files) = self {
        for fd in files { close(fd) }
      }
    }
  }

  /// Hold both locks for each IMK server when available. Otherwise a launch during a cache
  /// outage and another after recovery could each become the sole IMKServer.
  func acquireInstanceLock(in cache: URL, temporary: URL = FileManager.default.temporaryDirectory) -> InstanceLock {
    try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let role = switch self {
    case .studio: "app"
    case .ime: "ime"
    case .palette: "palette"
    }
    let primary = InstanceLock.openLock(cache.appendingPathComponent("\(role).lock"))
    guard self != .studio else { return primary }
    if case .alreadyLocked = primary { return primary }
    let fallback = InstanceLock.openLock(temporary.appendingPathComponent("momonga_\(role)_\(getuid()).lock"))
    switch (primary, fallback) {
    case (_, .alreadyLocked):
      primary.release()
      return .alreadyLocked
    case let (.acquired(first), .acquired(second)):
      return .acquired(first + second)
    case (.unavailable, _): return fallback
    default: return primary
    }
  }

  // Any account can create a name in the shared /tmp first and block the
  // listener. Each account's own temporary folder admits no other account.
  static let userDirectory: String = {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    _ = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
    return String(cString: buffer) + "app.momonga.imk"
  }()
  #if IMK_BRIDGE_TESTS
  static let root = IMKTestEnvironment.root
  static let directory = root + "/ipc"
  #else
  static let directory = userDirectory
  #endif
  static let path = IMKEndpoint.ime.socketPath

  // Each listener holds an exclusive lock on its own directory.
  var socketDirectory: String { self == .palette ? Self.directory + "-palette" : Self.directory }
  var socketPath: String { socketDirectory + "/v2.sock" }

  var identifier: String {
    #if IMK_BRIDGE_TESTS
    switch self {
    case .studio: "app.momonga.test.studio"
    case .ime: "app.momonga.test.ime"
    case .palette: "app.momonga.test.palette"
    }
    #else
    switch self {
    case .studio: "app.momonga.studio"
    case .ime: "app.momonga.inputmethod.Momonga"
    case .palette: "app.momonga.inputmethod.DictationPalette"
    }
    #endif
  }

  private var binary: String {
    switch self {
    case .studio: "Momonga"
    case .ime: "MomongaIME"
    case .palette: "MomongaDictation"
    }
  }

  var executable: URL {
    #if IMK_BRIDGE_TESTS
    let base = switch self {
    case .studio: Self.root + "/Studio.app"
    case .ime: Self.root + "/IME.app"
    case .palette: Self.root + "/Palette.app"
    }
    #else
    let base = switch self {
    case .studio: "/Applications/小飞鼠.app"
    case .ime: NSHomeDirectory() + "/Library/Input Methods/Momonga.app"
    case .palette: NSHomeDirectory() + "/Library/Input Methods/MomongaDictation.app"
    }
    #endif
    return URL(fileURLWithPath: base + "/Contents/MacOS/" + binary)
  }

  private static func signature(_ code: SecCode) -> NSDictionary? {
    var binary: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopyStaticCode(code, [], &binary) == errSecSuccess, let binary,
          SecCodeCopySigningInformation(binary, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
    else { return nil }
    return info as NSDictionary?
  }

  private static let ownTeam: String? = {
    var code: SecCode?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          let info = signature(code), info[kSecCodeInfoIdentifier] != nil else { return nil }
    return info[kSecCodeInfoTeamIdentifier] as? String ?? ""
  }()

  func developerRequirement(team: String) -> SecRequirement? {
    let rule = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    var requirement: SecRequirement?
    guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess else { return nil }
    return requirement
  }

  static func matchesPanelVersion(_ remote: [String: Any], _ local: [String: Any]) -> Bool {
    ["CFBundleVersion", "CFBundleShortVersionString"].allSatisfy { key in
      guard let value = local[key] as? String, !value.isEmpty else { return false }
      return remote[key] as? String == value
    }
  }

  func accepts(_ fd: Int32) -> Bool {
    var uid = uid_t(), gid = gid_t()
    var token = audit_token_t()
    var length = socklen_t(MemoryLayout.size(ofValue: token))
    guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
          getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
          length == MemoryLayout.size(ofValue: token), let team = Self.ownTeam else { return false }
    let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
    var peer: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &peer) == errSecSuccess, let peer,
          let info = Self.signature(peer),
          info[kSecCodeInfoIdentifier] as? String == identifier,
          let path = info[kSecCodeInfoMainExecutable] as? URL,
          (info[kSecCodeInfoTeamIdentifier] as? String ?? "") == team else { return false }
    var requirement: SecRequirement?
    if !team.isEmpty {
      // Developer ID builds verify Team ID + Bundle ID + Apple Generic chain + binary name,
      // allowing ~/Applications or renamed app installs while rejecting any other binary.
      guard path.lastPathComponent == binary else { return false }
      if self == .palette {
        // An older panel can still be running after an update. Reject it before sending any text.
        guard path.resolvingSymlinksInPath().path == executable.resolvingSymlinksInPath().path,
              let remote = info[kSecCodeInfoPList] as? [String: Any], let local = Bundle.main.infoDictionary,
              Self.matchesPanelVersion(remote, local) else { return false }
      }
      requirement = developerRequirement(team: team)
      guard requirement != nil else { return false }
    } else {
      // Local ad-hoc builds have no certificate chain. Require the running
      // executable's path and code hash to match the one installed in the expected bundle.
      guard path.resolvingSymlinksInPath().path == executable.resolvingSymlinksInPath().path else { return false }
      var installed: SecStaticCode?
      var signedInfo: CFDictionary?
      guard SecStaticCodeCreateWithPath(executable as CFURL, [], &installed) == errSecSuccess, let installed,
            SecCodeCopySigningInformation(installed, [], &signedInfo) == errSecSuccess,
            let hash = (signedInfo as NSDictionary?)?[kSecCodeInfoUnique] as? Data,
            hash == info[kSecCodeInfoUnique] as? Data else { return false }
    }
    return SecCodeCheckValidity(peer, [], requirement) == errSecSuccess
  }
}

final class IMKSocket: @unchecked Sendable {
  private let fd: Int32
  private let lock = NSLock()
  private var cancelled = false
  static let maxFrame = 256 * 1024
  enum Failure: Error {
    case connect(Int32)
    case peerAuth
    case sendTimeout
    case readTimeout
    case peerClosed
    case cancelled
    case framing

    var detailCode: String {
      switch self {
      case .connect(let err):
        switch err {
        case ENOENT: return "connect_enoent"
        case ECONNREFUSED: return "connect_econnrefused"
        case ETIMEDOUT: return "connect_etimedout"
        default: return "connect_errno_\(err)"
        }
      case .peerAuth: return "peer_auth_rejected"
      case .sendTimeout: return "send_timeout"
      case .readTimeout: return "read_timeout"
      case .peerClosed: return "peer_closed"
      case .cancelled: return "client_cancelled"
      case .framing: return "framing_error"
      }
    }
  }

  init(_ fd: Int32 = socket(AF_UNIX, SOCK_STREAM, 0)) throws {
    guard fd >= 0 else { throw Failure.connect(errno) }
    var one: Int32 = 1
    guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0
    else {
      let err = errno
      close(fd)
      throw Failure.connect(err)
    }
    self.fd = fd
  }

  deinit { close(fd) }
  func cancel() {
    lock.withLock {
      cancelled = true
      shutdown(fd, SHUT_RDWR)
    }
  }

  var connected: Bool {
    var byte: UInt8 = 0
    return Self.probeConnection { recv(fd, &byte, 1, MSG_PEEK) }
  }

  // One frame per connection. Once the frame has been consumed, EOF means
  // the requester abandoned its write. Keep the descriptor alive until teardown.
  func cancelOnDisconnect(_ downstream: IMKSocket) -> DispatchSourceRead {
    let watch = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
    watch.setEventHandler { [self] in
      if !connected { downstream.cancel() }
    }
    watch.setCancelHandler { [self] in _ = self }
    watch.resume()
    return watch
  }

  static func probeConnection(_ peek: () -> Int) -> Bool {
    while true {
      let rc = peek()
      if rc < 0 && errno == EINTR { continue }
      return rc < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
    }
  }

  private func address(_ endpoint: IMKEndpoint, _ operation: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
    var addr = sockaddr_un()
    let bytes = Array(endpoint.socketPath.utf8) + [UInt8(0)]
    guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw Failure.framing }
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
    return withUnsafePointer(to: addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation($0, socklen_t(addr.sun_len)) }
    }
  }

  private func wait(for event: Int32, until deadline: TimeInterval, timeoutFailure: Failure) throws {
    while true {
      if lock.withLock({ cancelled }) { throw Failure.cancelled }
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      guard remaining > 0 else { throw timeoutFailure }
      var item = pollfd(fd: fd, events: Int16(event), revents: 0)
      let timeoutMs = max(1, Int32(min(3000.0, ceil(remaining * 1000))))
      let rc = poll(&item, 1, timeoutMs)
      if rc < 0 && errno == EINTR { continue }
      if rc == 0 { continue }
      if rc == 1, item.revents & Int16(event) != 0 { return }
      if lock.withLock({ cancelled }) { throw Failure.cancelled }
      throw Failure.peerClosed
    }
  }

  func send<T: Encodable>(_ message: T, until deadline: TimeInterval) throws {
    let data: Data
    do {
      data = try JSONEncoder().encode(message)
    } catch {
      throw Failure.framing
    }
    guard data.count <= Self.maxFrame else { throw Failure.framing }
    var size = UInt32(data.count).bigEndian
    var frame = withUnsafeBytes(of: &size) { Data($0) }
    frame.append(data)
    try frame.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        try wait(for: POLLOUT, until: deadline, timeoutFailure: .sendTimeout)
        let count = Darwin.send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
        if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
        guard count > 0 else {
          if lock.withLock({ cancelled }) { throw Failure.cancelled }
          throw Failure.peerClosed
        }
        offset += count
      }
    }
  }

  func read<T: Decodable>(until deadline: TimeInterval) throws -> T {
    func bytes(_ size: Int) throws -> Data {
      var data = Data(count: size)
      try data.withUnsafeMutableBytes { raw in
        var offset = 0
        while offset < size {
          try wait(for: POLLIN, until: deadline, timeoutFailure: .readTimeout)
          let n = recv(fd, raw.baseAddress!.advanced(by: offset), size - offset, 0)
          if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
          guard n > 0 else {
            if lock.withLock({ cancelled }) { throw Failure.cancelled }
            throw Failure.peerClosed
          }
          offset += n
        }
      }
      return data
    }
    let size = try bytes(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).bigEndian) }
    guard size > 0, size <= Self.maxFrame else { throw Failure.framing }
    let payload = try bytes(size)
    do {
      return try JSONDecoder().decode(T.self, from: payload)
    } catch {
      throw Failure.framing
    }
  }

  func exchange(_ request: IMKRequest, endpoint: IMKEndpoint = .ime, timeout: TimeInterval? = nil,
                onSent: () -> Void = {}) throws -> IMKReply {
    guard endpoint.allows(request.operation) else { throw Failure.peerAuth }
    let connectStart = ProcessInfo.processInfo.systemUptime
    let deadline = timeout.map { min(request.deadline, connectStart + $0) } ?? request.deadline
    // Preparing an authorized palette may launch its process. Give only this
    // handshake the remaining startup budget, reserving time for IMK activation.
    let launching = endpoint == .palette && request.operation == .prepare
    let connectDeadline = min(deadline, launching ? request.deadline - 0.6 : connectStart + 0.6)
    var pendingConnect = false
    var lastConnectErrno: Int32 = 0
    while true {
      var retryBackoff = false
      try lock.withLock {
        guard !cancelled else { throw Failure.cancelled }
        let rc = try address(endpoint) { connect(fd, $0, $1) }
        if rc == 0 { return }
        let err = errno
        if err == EINTR || err == EAGAIN || err == ENOENT || err == ECONNREFUSED {
          lastConnectErrno = err
          retryBackoff = true
          return
        }
        guard err == EINPROGRESS else { throw Failure.connect(err) }
        pendingConnect = true
      }
      if !retryBackoff { break }
      let now = ProcessInfo.processInfo.systemUptime
      guard now < connectDeadline else {
        throw Failure.connect(lastConnectErrno != 0 ? lastConnectErrno : ETIMEDOUT)
      }
      let stepEnd = min(connectDeadline, now + 0.03)
      while ProcessInfo.processInfo.systemUptime < stepEnd {
        if lock.withLock({ cancelled }) { throw Failure.cancelled }
        usleep(10_000)
      }
    }
    if pendingConnect {
      try wait(for: POLLOUT, until: connectDeadline, timeoutFailure: .connect(ETIMEDOUT))
      var err: Int32 = 0
      var len = socklen_t(MemoryLayout<Int32>.size)
      guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 else { throw Failure.connect(errno) }
      guard err == 0 else { throw Failure.connect(err) }
    }
    guard endpoint.accepts(fd) else { throw Failure.peerAuth }
    try send(request, until: deadline)
    // Only a complete frame can be dispatched by the receiver.
    onSent()
    return try read(until: deadline)
  }

  static func listenForRequests(
    endpoint: IMKEndpoint = .ime,
    _ handler: @escaping (IMKRequest, IMKSocket, @escaping (IMKReply) -> Void) -> Void
  ) throws -> DispatchSourceRead {
    guard let caller = endpoint.caller else { throw Failure.peerAuth }
    let dir = endpoint.socketDirectory
    guard mkdir(dir, 0o700) == 0 || errno == EEXIST else { throw Failure.connect(errno) }
    let directory = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { throw Failure.connect(errno) }
    var started = false
    defer { if !started { close(directory) } }
    var st = stat()
    guard fstat(directory, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o077 == 0,
          flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw Failure.connect(errno == 0 ? EACCES : errno) }
    let sock = try IMKSocket()
    if lstat(endpoint.socketPath, &st) == 0 {
      guard st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFSOCK else { throw Failure.connect(EACCES) }
      _ = unlinkat(directory, "v2.sock", 0)
    }
    guard try sock.address(endpoint, { bind(sock.fd, $0, $1) }) == 0 else { throw Failure.connect(errno) }
    guard listen(sock.fd, 16) == 0 else { throw Failure.connect(errno) }
    let queue = DispatchQueue(label: "app.momonga.imk.accept")
    let source = DispatchSource.makeReadSource(fileDescriptor: sock.fd, queue: queue)
    let slots = DispatchSemaphore(value: 8)
    source.setEventHandler {
      let fd = accept(sock.fd, nil, nil)
      guard fd >= 0 else { return }
      guard slots.wait(timeout: .now()) == .success else { close(fd); return }
      DispatchQueue.global(qos: .userInitiated).async {
        defer { slots.signal() }
        let timeout = ProcessInfo.processInfo.systemUptime + 3.5
        guard let peer = try? IMKSocket(fd), caller.accepts(fd),
              let request: IMKRequest = try? peer.read(until: timeout),
              request.valid, endpoint.allows(request.operation) else { return }
        DispatchQueue.main.async {
          handler(request, peer) { response in
            DispatchQueue.global(qos: .userInitiated).async {
              let replyDeadline = max(request.deadline, ProcessInfo.processInfo.systemUptime + 0.5)
              try? peer.send(response, until: replyDeadline)
            }
          }
        }
      }
    }
    source.setCancelHandler {
      // Keep `sock` alive until cancellation completes so `fd` closes strictly after dispatch teardown.
      _ = sock
      _ = unlinkat(directory, "v2.sock", 0)
      close(directory)
    }
    started = true
    source.resume()
    return source
  }
}
