import Foundation
import Testing

@testable import Zeptos

/// The Swift hand server against `zeptos hand` and the recorded hand exchanges, as
/// `bindings/ts/src/hand/HandServer.test.ts` checks TypeScript's: native `zeptos exec` drives it as
/// it drives `zeptos hand` and must send the model the same requests, and the probes of
/// `tests/golden/hand-*` must get the replies the golden holds, after naming the workspace,
/// tasks, and machine facts, as the native test in `bindings/zig/host/hand_server.zig` names them.
@Suite(.serialized) struct HandServers {
  static let repository = resolved(Scenario.root.path)

  /// A WebSocket to `port` with the bearer as a subprotocol.
  @ZeptosActor final class Brain {
    let socket: URLSessionWebSocketTask

    init(port: Int) {
      socket = URLSession.shared.webSocketTask(
        with: URL(string: "ws://127.0.0.1:\(port)/")!, protocols: ["bearer", "t"])
      socket.maximumMessageSize = 4 << 20
      socket.resume()
    }

    func send(_ text: String) async throws { try await socket.send(.string(text)) }

    func next() async throws -> String {
      while true {
        if case let .string(text) = try await socket.receive() { return text }
      }
    }
  }

  /// Sends a probe's steps to a Swift hand server in `workspace` and compares each reply,
  /// charge included, with the one the golden holds, as `probe` in `bindings/zig/host/hand_server.zig`.
  @ZeptosActor static func probe(
    _ dir: String, _ name: String, workspace: String, pricing: String? = nil
  ) async throws {
    let oracle = "\(repository)/tests/golden/\(dir)"
    let steps = try String(contentsOfFile: "\(oracle)/\(name).steps.jsonl", encoding: .utf8)
      .split(separator: "\n").map { try JSON.parse(String($0)) }
    let replies = try String(contentsOfFile: "\(oracle)/\(name).replies.jsonl", encoding: .utf8)
      .split(separator: "\n").map(String.init)
    let server = try await HandServer.create(
      .init(listen: "127.0.0.1:0", name: "h1", pricing: pricing, root: workspace, token: "t"))
    let brain = Brain(port: server.address!.port)
    var got: [String] = []
    var want: [String] = []
    var read = 0
    for step in steps {
      try await brain.send(step["send"]!.text)
      var replied: [String] = []
      for _ in 0..<(step["wait"]?.int ?? 1) {
        while true {
          let text = try await brain.next()
          // A cell's callbacks to the brain's host tools go out as the replies do.
          if text.contains(#""type":"reply""#) || text.contains(#""type":"callback"#) {
            replied.append(text)
            break
          }
        }
      }
      // The replies a step waits for come in the order their calls end, which concurrent calls
      // race for, so both sides are compared in id order.
      got += replied.sorted { replyId($0) < replyId($1) }
      want += replies[read..<min(replies.count, read + replied.count)].sorted {
        replyId($0) < replyId($1)
      }
      read += replied.count
    }
    brain.socket.cancel()
    await server.close()
    #expect(read == replies.count)
    let mine = try got.map { [try normal($0, workspace), charge($0)] }
    let theirs = try want.map { [try normal($0, "/tmp/selhw"), charge($0)] }
    #expect(mine == theirs, "\(dir)/\(name)")
  }

  /// The request id a reply frame starts with, as `{"type":"reply","id":N`.
  static func replyId(_ text: String) -> Int {
    guard let range = text.range(of: #""id":"#) else { return 0 }
    return Int(text[range.upperBound...].prefix { $0.isNumber }) ?? 0
  }

  /// A charge, compared as bytes, since its number is written as serde_json writes it.
  static func charge(_ text: String) -> String {
    guard let at = text.range(of: #","charge":"#) else { return "" }
    return String(text[at.lowerBound...])
  }

  static func normal(_ text: String, _ dir: String) throws -> String {
    nameFacts(try JSON.parse(nameTimes(nameTasks(text.replacingOccurrences(of: dir, with: "<w>")))))
      .text
  }

  /// Names a background task's directory and id in a reply's text, as `nameTasks` does.
  static func nameTasks(_ text: String) -> String {
    var tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp"
    if tmp.count > 1 && tmp.hasSuffix("/") { tmp.removeLast() }
    var named = text.replacingOccurrences(of: "/tmp/zeptos/local/tasks/", with: "<tasks>/")
      .replacingOccurrences(of: "\(tmp)/zeptos/h1/tasks/", with: "<tasks>/")
    for marker in ["with ID: ", "<tasks>/", "<task-id>"] {
      var from = named.startIndex
      while let found = named.range(of: marker, range: from..<named.endIndex) {
        let start = found.upperBound
        guard let end = named.index(start, offsetBy: 9, limitedBy: named.endIndex) else { break }
        named.replaceSubrange(start..<end, with: "<task>")
        from = start
      }
    }
    return named
  }

  /// Names the elapsed times a cell's text states, as `nameTimes` does.
  static func nameTimes(_ text: String) -> String {
    var named = text
    for (open, close) in [("Wall time ", " seconds"), ("running for ", " s")] {
      var from = named.startIndex
      while let found = named.range(of: open, range: from..<named.endIndex) {
        let start = found.upperBound
        guard let end = named.range(of: close, range: start..<named.endIndex) else { break }
        named.replaceSubrange(start..<end.lowerBound, with: "<t>")
        from = start
      }
    }
    return named
  }

  /// Names the machine facts of a reply value, as `nameFacts` does. Arrays stay as they are.
  static func nameFacts(_ value: JSON) -> JSON {
    guard case let .object(entries) = value else { return value }
    return .object(
      entries.map { key, v -> (String, JSON) in
        if key == "structured_result", v["stdout"] != nil { return (key, .null) }
        if key == "wall_time_seconds" { return (key, "<seconds>") }
        if key == "chunk_id" { return (key, "<chunk>") }
        if key == "Err", let text = v.string, text.hasPrefix("remote frame of "),
          let tail = text.range(of: " bytes exceeds")
        {
          return (key, .string("remote frame of <n>\(text[tail.lowerBound...])"))
        }
        if key == "output_prefix" || key == "output", let text = v.string,
          text.hasPrefix("Chunk ID: ")
        {
          let lines = text.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
          let rest = lines.count == 3 ? "\n" + lines[2] : ""
          return (key, .string("Chunk ID: <chunk>\nWall time: <seconds> seconds\(rest)"))
        }
        return (key, nameFacts(v))
      })
  }

  /// A fresh directory, resolved.
  static func temporary(_ prefix: String) throws -> String {
    let path = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return resolved(path)
  }

  /// `path` resolved as the workspace resolves it, with `realpath`, which keeps `/private`.
  static func resolved(_ path: String) -> String {
    guard let real = realpath(path, nil) else { return path }
    defer { free(real) }
    return String(cString: real)
  }

  /// Every request in `record`, with the session, the directories, the date, and machine
  /// facts named.
  static func sent(_ record: String, _ dirs: [(String, String)]) throws -> [String] {
    let names = try FileManager.default.contentsOfDirectory(atPath: record).sorted {
      Int($0.dropFirst(4).dropLast(5)) ?? 0 < Int($1.dropFirst(4).dropLast(5)) ?? 0
    }
    return try names.map { name in
      let data = try Data(contentsOf: URL(fileURLWithPath: "\(record)/\(name)"))
      let entry = try JSON.parse([UInt8](data))
      var body = entry["body"]?.string ?? ""
      // A Responses request names the session in its cache key, and a Messages one in its
      // metadata.
      let parsed = try JSON.parse(body)
      let session =
        parsed["prompt_cache_key"]?.string
        ?? parsed["metadata"]?["user_id"]?.string.flatMap { try? JSON.parse($0) }?["session_id"]?
        .string ?? ""
      body = body.replacingOccurrences(of: session, with: "<session>")
      for (label, dir) in dirs { body = body.replacingOccurrences(of: dir, with: label) }
      return Scenario.undated(body)
        .replacingOccurrences(
          of: "<timezone>[^<]*</timezone>", with: "<timezone><tz></timezone>",
          options: .regularExpression)
        .replacingOccurrences(
          of: "Chunk ID: [0-9a-f]+", with: "Chunk ID: <chunk>", options: .regularExpression)
        .replacingOccurrences(
          of: "Wall time: [0-9.]+ seconds", with: "Wall time: <seconds> seconds",
          options: .regularExpression)
    }
  }

  /// Runs native `zeptos exec` with `args` on the codex `exec_command` fixture, with a fresh hand
  /// directory, and returns the requests it sent.
  @ZeptosActor static func brain(
    _ args: @ZeptosActor (String) async throws -> [String],
    stop: @ZeptosActor () async -> Void = {}
  ) async throws -> [String] {
    let work = try temporary("zeptos-brain-")
    let handDir = try temporary("zeptos-hand-")
    let record = try temporary("zeptos-hand-rec-")
    defer {
      for dir in [work, handDir, record] { try? FileManager.default.removeItem(atPath: dir) }
    }
    let mock = try Scenario.Mock(fixture: "zeptos/codex-exec-echo.json", mode: "replay", record: record)
    defer { mock.close() }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "\(repository)/zig-out/bin/zeptos")
    process.arguments =
      ["exec", "--orchestration", "direct", "--ephemeral", "-m", "custom-gpt"]
      + (try await args(handDir)) + ["say hi"]
    process.currentDirectoryURL = URL(fileURLWithPath: work)
    process.environment = [
      "HOME": work, "PATH": "\(repository)/zig-out/bin:/usr/bin:/bin",
      "ZEPTOS_OPENAI_API_KEY": "sk-test", "ZEPTOS_OPENAI_BASE_URL": mock.url, "ZEPTOS_RUNNER_TOKEN": "t",
    ]
    let stdout = Pipe()
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    try process.run()
    let output = try await Self.finish(process, stdout)
    await stop()
    #expect(process.terminationStatus == 0)
    #expect(String(decoding: output, as: UTF8.self) == "Done.\n")
    return try sent(record, [("<hand-workdir>", handDir), ("<workdir>", work)])
  }

  /// Starts `zeptos hand --listen` in `dir` with bearer `t`, and returns its URL and the process.
  static func nativeHand(_ dir: String) throws -> (url: String, process: Process) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "\(repository)/zig-out/bin/zeptos")
    process.arguments = [
      "hand", "--listen", "127.0.0.1:0", "--name", "h1", "--token", "t", "-C", dir,
    ]
    let stderr = Pipe()
    process.standardError = stderr
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    var line: [UInt8] = []
    while true {
      let byte = stderr.fileHandleForReading.readData(ofLength: 1)
      if byte.isEmpty || byte.first == 10 { break }
      line.append(byte.first!)
    }
    let text = String(decoding: line, as: UTF8.self)
    let address = text.range(of: "listening on ").map { String(text[$0.upperBound...]) } ?? ""
    return ("ws://\(address.split(separator: " ").first ?? "")", process)
  }

  /// A connection to `url` that sends half an upgrade request and then nothing, open until the
  /// caller closes the descriptor it returns.
  static func idle(_ url: String) throws -> Int32 {
    let port = URLComponents(string: url)?.port ?? 0
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port).bigEndian)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard connected == 0 else { throw BaseError("connect failed") }
    let half = Array("GET / HTTP/1.1\r\n".utf8)
    _ = half.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
    return fd
  }

  @Test(.timeLimit(.minutes(2)))
  func overAWebSocketZcSendsWhatItSendsWithZcHand() async throws {
    // Each hand first takes a connection that never finishes its upgrade request, which must
    // not hold the brain back.
    final class Held: @unchecked Sendable {
      var fd: Int32 = -1
      var process: Process?
      var server: HandServer?
    }
    let held = Held()
    let zeptosSent = try await Self.brain(
      { dir in
        let native = try Self.nativeHand(dir)
        held.process = native.process
        held.fd = try Self.idle(native.url)
        return ["--runner-connect", native.url]
      },
      stop: {
        close(held.fd)
        held.process?.terminate()
        if let process = held.process { _ = try? await Self.detached { process.waitUntilExit() } }
      })
    let swiftSent = try await Self.brain(
      { dir in
        let server = try await HandServer.create(
          .init(listen: "127.0.0.1:0", name: "h1", root: dir, token: "t"))
        held.server = server
        let url = "ws://127.0.0.1:\(server.address!.port)"
        held.fd = try Self.idle(url)
        return ["--runner-connect", url]
      },
      stop: {
        close(held.fd)
        await held.server?.close()
      })
    #expect(swiftSent == zeptosSent)
    #expect(
      swiftSent.first?.contains(
        "Hands ready for this session: h1 (workspace <hand-workdir>, 12 tools).") == true)
    #expect(swiftSent.count > 1 && swiftSent[1].contains("Process exited with code 0"))
  }

  @Test(.timeLimit(.minutes(2)))
  func overStdioZcSendsWhatItSendsWithZcHandStdio() async throws {
    let zeptos = "\(Self.repository)/zig-out/bin/zeptos"
    let example = "\(Self.repository)/bindings/swift/.build/debug/HandServe"
    let zeptosSent = try await Self.brain { dir in
      ["--hand", "\(zeptos) hand --stdio --name zeptos -C \(dir)"]
    }
    let swiftSent = try await Self.brain { dir in ["--hand", "cd \(dir) && \(example)"] }
    #expect(swiftSent == zeptosSent)
    #expect(swiftSent.first?.contains("Hands ready for this session: zeptos (workspace") == true)
  }

  @Test(.timeLimit(.minutes(2)))
  func answersAsTheGoldensRecord() async throws {
    for (dir, name) in [
      ("hand-selected-tools", "idle"), ("hand-selected-tools", "busy"),
      ("hand-job-notices", "wait"), ("hand-job-notices", "join"), ("hand-frame-limit", "big"),
      ("hand-exec-cut", "cut"), ("hand-read-room", "read"), ("hand-exec-forms", "forms"),
      ("hand-kept-bound", "bound"), ("hand-kept-bound", "session"),
    ] {
      try await Self.probe(dir, name, workspace: Self.repository)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func pricingChargesAsTheGoldenRecords() async throws {
    // The pricing probe writes files its rules name, so it runs in a directory of its own.
    let dir = try Self.temporary("zeptos-priced-")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let rules = try String(
      contentsOfFile: "\(Self.repository)/tests/golden/hand-pricing/rules.json", encoding: .utf8)
    try await Self.probe("hand-pricing", "pricing", workspace: dir, pricing: rules)
  }

  @Test(.timeLimit(.minutes(1)))
  func reportsThePathsACallWrote() async throws {
    let dir = try Self.temporary("zeptos-written-")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    try await Self.probe("hand-written", "written", workspace: dir)
  }

  @Test(.timeLimit(.minutes(2)))
  func runsCellsAsTheGoldensRecord() async throws {
    let dir = try Self.temporary("zeptos-cells-")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    for name in ["run", "cancel", "callback", "cap", "background"] {
      try await Self.probe("hand-cells", name, workspace: dir)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func refusesAWrongCredential() async throws {
    let server = try await HandServer.create(.init(listen: "127.0.0.1:0", token: "t"))
    let outcomes = Outcomes()
    await server.on(.session) { outcomes.list.append($0.outcome) }
    let port = await server.address!.port
    #expect(
      try await Self.upgrade(port, "Authorization: Bearer wrong\r\n")
        == "HTTP/1.1 401 Unauthorized\r\ncontent-length: 25\r\n\r\ninvalid runner credential")
    #expect(
      try await Self.upgrade(port, "Sec-WebSocket-Protocol: bearer, wrong\r\n")
        == "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: "
        + "websocket\r\nSec-WebSocket-Accept: "
        + "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\nSec-WebSocket-Protocol: "
        + "bearer\r\n\r\n\u{88}\u{1b}\u{03}\u{f0}invalid runner credential")
    await server.close()
    #expect(await outcomes.list == [.refused, .refused])
  }

  /// The outcomes a server's `session` listener heard, on the actor the listener runs on.
  @ZeptosActor final class Outcomes { var list: [HandServer.Outcome] = [] }

  /// Sends an upgrade request with `header` and returns every byte until the server closes, as
  /// Latin-1.
  static func upgrade(_ port: Int, _ header: String) async throws -> String {
    try await detached {
      let fd = try request(port, header)
      defer { close(fd) }
      return read(fd, until: nil)
    }
  }

  /// Runs `body`, which blocks on sockets, on a thread of its own. A blocking read on the
  /// cooperative pool can hold the threads the server needs to answer it.
  static func detached<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { done in
      Thread.detachNewThread { done.resume(with: Result { try body() }) }
    }
  }

  /// What `process` writes to `stdout` until it exits, read and waited for on a thread of its own.
  static func finish(_ process: Process, _ stdout: Pipe) async throws -> Data {
    try await detached {
      let output = stdout.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      return output
    }
  }

  /// A socket that sent an upgrade request with `header`. The caller closes it.
  static func request(_ port: Int, _ header: String) throws -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port).bigEndian)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard connected == 0 else {
      close(fd)
      throw BaseError("connect failed")
    }
    let request = Array(
      ("GET / HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n"
        + "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        + "\(header)\r\n").utf8)
    _ = request.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
    return fd
  }

  /// The upgrade head and the first catalog frame can arrive in the same socket read.
  static func read(_ fd: Int32, until: String?) -> String {
    var got: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 4096)
    let end = until.map { Array($0.utf8) }
    while true {
      let n = Darwin.read(fd, &buffer, buffer.count)
      if n <= 0 { break }
      got += buffer[..<n]
      if let end, let range = got.firstRange(of: end) {
        got.removeSubrange(range.upperBound...)
        break
      }
    }
    return String(got.map { Character(Unicode.Scalar($0)) })
  }

  /// One brain is served and `maxUpgrades` upgraded brains wait for it, so the server closes the
  /// next connection unanswered, as `zeptos hand` bounds its queue.
  @Test(.timeLimit(.minutes(1)))
  func closesAConnectionWhileMaxUpgradesBrainsWait() async throws {
    let server = try await HandServer.create(.init(listen: "127.0.0.1:0", token: "t"))
    let port = await server.address!.port
    var brains: [Int32] = []
    for _ in 0..<9 {
      let fd = try Self.request(port, "Authorization: Bearer t\r\n")
      brains.append(fd)
      let head = try await Self.detached { Self.read(fd, until: "\r\n\r\n") }
      #expect(head.hasPrefix("HTTP/1.1 101 "))
    }
    #expect(try await Self.upgrade(port, "Authorization: Bearer t\r\n") == "")
    for fd in brains { close(fd) }
    await server.close()
  }

  @Test(.timeLimit(.minutes(1)))
  func refusesTheOptionsZcHandRefuses() async throws {
    let cases: [HandServer.CreateOptions] = [
      .init(), .init(listen: "127.0.0.1:0", stdio: true, token: "t"),
      .init(listen: "127.0.0.1:0"), .init(listen: "localhost:7000", token: "t"),
      .init(listen: "10.0.0.1:7000", token: "t"),
      .init(listen: "127.0.0.1:0", pricing: "{", token: "t"),
    ]
    var reasons: [String] = []
    for options in cases {
      do {
        let server = try await HandServer.create(options)
        await server.close()
        reasons.append("started")
      } catch let error as HandServer.InvalidOptionError {
        reasons.append(error.reason.rawValue)
      }
    }
    #expect(
      reasons == [
        "listen-or-stdio", "listen-or-stdio", "token", "address", "not-loopback", "pricing",
      ])
  }
}
