import Darwin
import Foundation
import Security

/// One request per mutually authenticated local connection. All deadlines use
/// the host's monotonic clock, which is shared across the two processes.
struct IMKRequest: Codable {
  enum Operation: String, Codable { case prepare, preview, commit, restore, claimMenuToggle }
  let operation: Operation
  let session: UUID
  var issued = ProcessInfo.processInfo.systemUptime
  var pid: pid_t = 0
  var bundle = ""
  var switchNow = false
  var text = ""

  var deadline: TimeInterval { issued + (operation == .preview ? 0.8 : 2.4) }
  var valid: Bool {
    let now = ProcessInfo.processInfo.systemUptime
    return issued <= now && now < deadline
  }
}

struct IMKReply: Codable {
  var ok = true
  var reason = ""
  var previousInputSource = ""
  var activationMs = 0

  static func failure(_ reason: String) -> Self { Self(ok: false, reason: reason) }
}

enum IMKEndpoint {
  case studio, ime

  #if IMK_BRIDGE_TESTS
  static let root = IMKTestEnvironment.root
  static let directory = root + "/ipc"
  static let legacy = root + "/legacy"
  #else
  static let directory = "/tmp/app.momonga.imk-\(getuid())"
  static let legacy = "/tmp/momonga-imk-bridge-\(getuid())"
  #endif
  static let path = directory + "/v2.sock"

  var identifier: String {
    #if IMK_BRIDGE_TESTS
    self == .studio ? "app.momonga.test.studio" : "app.momonga.test.ime"
    #else
    self == .studio ? "app.momonga.studio" : "app.momonga.inputmethod.Momonga"
    #endif
  }

  var executable: URL {
    #if IMK_BRIDGE_TESTS
    let base = Self.root + (self == .studio ? "/Studio.app" : "/IME.app")
    #else
    let base = self == .studio ? "/Applications/小飞鼠.app" : NSHomeDirectory() + "/Library/Input Methods/Momonga.app"
    #endif
    return URL(fileURLWithPath: base + "/Contents/MacOS/" + (self == .studio ? "Momonga" : "MomongaIME"))
  }

  // Clean only files created by the retired JSON bridge. Work relative to
  // the open directory to avoid following a substituted path.
  static func removeLegacyFiles() {
    let fd = open(legacy, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return }
    guard let dir = fdopendir(fd) else { close(fd); return }
    defer { closedir(dir) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_uid == getuid() else { return }
    _ = fchmod(fd, 0o700)
    while let entry = readdir(dir) {
      let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
        String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
      }
      let transaction = (name.hasPrefix("req-") || name.hasPrefix("res-")) &&
        name.hasSuffix(".json") && UUID(uuidString: String(name.dropFirst(4).dropLast(5))) != nil
      if transaction || name == "marked.json" { _ = unlinkat(fd, name, 0) }
    }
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
      let expectedBinary = self == .studio ? "Momonga" : "MomongaIME"
      guard path.lastPathComponent == expectedBinary else { return false }
      let rule = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
      guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess else { return false }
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
  private static let maxFrame = 256 * 1024
  enum Failure: Error { case transport }

  init(_ fd: Int32 = socket(AF_UNIX, SOCK_STREAM, 0)) throws {
    guard fd >= 0 else { throw Failure.transport }
    var one: Int32 = 1
    guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0
    else { close(fd); throw Failure.transport }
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
    return recv(fd, &byte, 1, MSG_PEEK) < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
  }

  private func address(_ operation: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
    var addr = sockaddr_un()
    let bytes = Array(IMKEndpoint.path.utf8) + [UInt8(0)]
    guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { throw Failure.transport }
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
    return withUnsafePointer(to: addr) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation($0, socklen_t(addr.sun_len)) }
    }
  }

  private func wait(for event: Int32, until deadline: TimeInterval) throws {
    while true {
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      guard remaining > 0 else { throw Failure.transport }
      var item = pollfd(fd: fd, events: Int16(event), revents: 0)
      let timeoutMs = max(1, Int32(min(3000.0, ceil(remaining * 1000))))
      let rc = poll(&item, 1, timeoutMs)
      if rc < 0 && errno == EINTR { continue }
      guard rc == 1, item.revents & Int16(event) != 0 else { throw Failure.transport }
      return
    }
  }

  func send<T: Encodable>(_ message: T, until deadline: TimeInterval) throws {
    let data = try JSONEncoder().encode(message)
    guard data.count <= Self.maxFrame else { throw Failure.transport }
    var size = UInt32(data.count).bigEndian
    var frame = withUnsafeBytes(of: &size) { Data($0) }
    frame.append(data)
    try frame.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        try wait(for: POLLOUT, until: deadline)
        let count = Darwin.send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
        if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
        guard count > 0 else { throw Failure.transport }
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
          try wait(for: POLLIN, until: deadline)
          let n = recv(fd, raw.baseAddress!.advanced(by: offset), size - offset, 0)
          if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
          guard n > 0 else { throw Failure.transport }
          offset += n
        }
      }
      return data
    }
    let size = try bytes(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).bigEndian) }
    guard size > 0, size <= Self.maxFrame else { throw Failure.transport }
    return try JSONDecoder().decode(T.self, from: bytes(size))
  }

  func exchange(_ request: IMKRequest, timeout: TimeInterval? = nil) throws -> IMKReply {
    let deadline = timeout.map { min(request.deadline, ProcessInfo.processInfo.systemUptime + $0) } ?? request.deadline
    var pendingConnect = false
    try lock.withLock {
      guard !cancelled else { throw Failure.transport }
      let rc = try address { connect(fd, $0, $1) }
      if rc != 0 {
        guard errno == EINPROGRESS || errno == EAGAIN else { throw Failure.transport }
        pendingConnect = true
      }
    }
    if pendingConnect {
      try wait(for: POLLOUT, until: deadline)
      var err: Int32 = 0
      var len = socklen_t(MemoryLayout<Int32>.size)
      guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0, err == 0 else { throw Failure.transport }
    }
    guard IMKEndpoint.ime.accepts(fd) else { throw Failure.transport }
    try send(request, until: deadline)
    return try read(until: deadline)
  }

  static func listenForRequests(
    _ handler: @escaping (IMKRequest, IMKSocket, @escaping (IMKReply) -> Void) -> Void
  ) throws -> DispatchSourceRead {
    let dir = IMKEndpoint.directory
    guard mkdir(dir, 0o700) == 0 || errno == EEXIST else { throw Failure.transport }
    let directory = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { throw Failure.transport }
    var started = false
    defer { if !started { close(directory) } }
    var st = stat()
    guard fstat(directory, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o077 == 0,
          flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw Failure.transport }
    let sock = try IMKSocket()
    if lstat(IMKEndpoint.path, &st) == 0 {
      guard st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFSOCK else { throw Failure.transport }
      _ = unlinkat(directory, "v2.sock", 0)
    }
    guard try sock.address({ bind(sock.fd, $0, $1) }) == 0 else { throw Failure.transport }
    guard listen(sock.fd, 8) == 0 else { throw Failure.transport }
    let queue = DispatchQueue(label: "app.momonga.imk.accept")
    let source = DispatchSource.makeReadSource(fileDescriptor: sock.fd, queue: queue)
    let slots = DispatchSemaphore(value: 8)
    source.setEventHandler {
      let fd = accept(sock.fd, nil, nil)
      guard fd >= 0 else { return }
      guard slots.wait(timeout: .now()) == .success else { close(fd); return }
      DispatchQueue.global(qos: .userInitiated).async {
        defer { slots.signal() }
        let timeout = ProcessInfo.processInfo.systemUptime + 2.4
        guard let peer = try? IMKSocket(fd), IMKEndpoint.studio.accepts(fd),
              let request: IMKRequest = try? peer.read(until: timeout), request.valid else { return }
        DispatchQueue.main.async {
          handler(request, peer) { response in
            DispatchQueue.global(qos: .userInitiated).async {
              try? peer.send(response, until: request.deadline)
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
