import Foundation
import Testing

@testable import Zeptos

/// The `hand()` plugin against native `zeptos exec`, as `bindings/ts/src/plugins/hand.test.ts`
/// checks TypeScript's: the codex fixture's `exec_command` call runs on a real `zeptos hand`, over a
/// WebSocket to `zeptos hand --listen` and over the stdio of `zeptos hand --stdio`, once through the Swift
/// host and once through `zeptos exec`, and both must send the model the same requests. Drops, link
/// cuts, and a lost ack go through `Relay`, the proxy the TypeScript test runs in Node.
@Suite(.serialized) struct HandPlugins {
  init() { Scenario.pin() }

  static let repository = HandServers.repository
  static let zeptos = "\(repository)/zig-out/bin/zeptos"

  /// The directories and mock URL one run hands its body.
  struct Run {
    let baseUrl: String
    let handDir: String
    let work: String
  }

  /// Runs `body` against `zeptos-mock` on `fixture`, with a fresh hand directory unless `shared`
  /// names one the caller keeps, and returns the requests the mock recorded.
  @ZeptosActor static func run(
    fixture: String = "zeptos/codex-exec-echo.json", shared: String? = nil,
    _ body: @ZeptosActor (Run) async throws -> Void
  ) async throws -> [String] {
    let work = try HandServers.temporary("zeptos-brain-")
    let handDir = try shared ?? HandServers.temporary("zeptos-hand-")
    let record = try HandServers.temporary("zeptos-hand-rec-")
    defer {
      for dir in [work, record] + (shared == nil ? [handDir] : []) {
        try? FileManager.default.removeItem(atPath: dir)
      }
    }
    let mock = try Scenario.Mock(fixture: fixture, mode: "replay", record: record)
    try await body(Run(baseUrl: mock.url, handDir: handDir, work: work))
    mock.close()
    return try HandServers.sent(record, [("<hand-workdir>", handDir), ("<workdir>", work)])
      .map(namedTimes)
  }

  /// A cell's header and its running calls state times its clock measured.
  static func namedTimes(_ body: String) -> String {
    body
      .replacingOccurrences(
        of: "Wall time [0-9.]+ seconds", with: "Wall time <seconds> seconds",
        options: .regularExpression)
      .replacingOccurrences(
        of: "running for [0-9.]+ s", with: "running for <seconds> s", options: .regularExpression)
  }

  /// `zeptos exec` with `args` in `work`, which must print the fixture's answer and exit 0. Direct
  /// calls by default. Its exit status comes from the termination handler, so a proxy in this
  /// process forwards the hand's frames while `zeptos` runs.
  @ZeptosActor static func native(
    _ args: [String], _ run: Run, claude: Bool = false, orchestration: String = "direct"
  ) async throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: zeptos)
    process.arguments =
      ["exec", "--orchestration", orchestration, "--ephemeral"]
      + (claude ? ["--harness", "claude", "-m", "custom-claude"] : ["-m", "custom-gpt"])
      + args + ["say hi"]
    process.currentDirectoryURL = URL(fileURLWithPath: run.work)
    // The test's own environment, as `native` in `hand.test.ts` passes Node's, so both hosts
    // report the same shell.
    var environment = ProcessInfo.processInfo.environment
    environment["ZEPTOS_ANTHROPIC_BASE_URL"] = nil
    environment["ZEPTOS_RUNNER_TOKEN"] = "t"
    if claude {
      environment["ZEPTOS_ANTHROPIC_API_KEY"] = "sk-test"
      environment["ZEPTOS_ANTHROPIC_BASE_URL"] = run.baseUrl
    } else {
      environment["ZEPTOS_OPENAI_API_KEY"] = "sk-test"
      environment["ZEPTOS_OPENAI_BASE_URL"] = run.baseUrl
    }
    process.environment = environment
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    let exited = Future<Int32>()
    process.terminationHandler = { process in
      let status = process.terminationStatus
      Task { @ZeptosActor in exited.resolve(status) }
    }
    try process.run()
    let output = Task {
      try await HandServers.detached { stdout.fileHandleForReading.readDataToEndOfFile() }
    }
    let errors = Task {
      try await HandServers.detached { stderr.fileHandleForReading.readDataToEndOfFile() }
    }
    let out = try await output.value
    let err = try await errors.value
    let status = await exited.value
    #expect(status == 0, "\(String(decoding: err, as: UTF8.self))")
    #expect(String(decoding: out, as: UTF8.self) == "Done.\n")
  }

  /// One Swift session with `plugins` that sends the prompt and must complete, with direct calls
  /// unless `orchestration` says otherwise.
  @ZeptosActor static func swift(
    _ plugins: [Plugin], _ run: Run, claude: Bool = false, defaults: [Plugin]? = nil,
    orchestration: String = "direct"
  ) async throws {
    let provider =
      claude
      ? anthropic(.init(apiKey: "sk-test", baseUrl: run.baseUrl))
      : openai(.init(apiKey: "sk-test", baseUrl: run.baseUrl))
    let client = try Client.create(
      .init(defaults: defaults, plugins: plugins, providers: [provider]))
    let session = try await client.session.create(
      .init(
        harness: claude ? "claude" : "codex", model: claude ? "custom-claude" : "custom-gpt",
        orchestration: orchestration))
    let finished = try await session.wait(
      requestId: try await session.send(.init(prompt: "say hi")).requestId)
    #expect(finished.status == .completed, "\(finished.result?.error ?? "")")
    await client.dispose()
  }

  /// Expects `got` to equal `want`, and reports only where they first differ, since each
  /// request holds the whole system prompt.
  static func same(
    _ got: [String], _ want: [String], sourceLocation: SourceLocation = #_sourceLocation
  ) {
    guard got != want else { return }
    let index = Array(zip(got, want)).firstIndex { $0 != $1 } ?? min(got.count, want.count)
    guard index < got.count, index < want.count else {
      Issue.record("\(got.count) entries, want \(want.count)", sourceLocation: sourceLocation)
      return
    }
    let a = Array(got[index].utf8)
    let b = Array(want[index].utf8)
    let at = Array(zip(a, b)).firstIndex { $0 != $1 } ?? min(a.count, b.count)
    let window = { (bytes: [UInt8]) in
      String(decoding: bytes[max(0, at - 80)..<min(bytes.count, at + 120)], as: UTF8.self)
    }
    Issue.record(
      "entry \(index) differs at byte \(at):\n got: \(window(a))\nwant: \(window(b))",
      sourceLocation: sourceLocation)
  }

  /// Polls `condition` every 10 ms for up to 10 s.
  @ZeptosActor static func until(_ condition: () throws -> Bool) async throws -> Bool {
    for _ in 0..<1000 {
      if try condition() { return true }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    return false
  }

  static func read(_ path: String) -> String {
    (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
  }

  static func port(_ url: String) -> Int { Int(url.split(separator: ":").last ?? "") ?? 0 }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  @ZeptosActor func runsCallsBesideEachOtherAndHoldsTheNextTurnBehindThem(_ cancel: Bool)
    async throws
  {
    _ = try await Self.run(fixture: "zeptos/cell-hand-queue.json") { run in
      let gate = "\(run.handDir)/gate"
      let frames = "\(run.work)/frames"
      let actions = { Set(Self.read("\(run.handDir)/actions").split(separator: "\n")) }
      try #require(mkfifo(gate, 0o600) == 0)
      let fd = Darwin.open(gate, O_RDWR | O_NONBLOCK)
      try #require(fd >= 0)
      defer { Darwin.close(fd) }
      let command = "tee \(frames) | \(Self.zeptos) hand --stdio -C \(run.handDir)"
      let store = Store.memory()
      let client = try Client.create(
        .init(
          plugins: [try hand(.init(command: command, root: run.work))],
          providers: [openai(.init(apiKey: "sk-test", baseUrl: run.baseUrl))], store: store))
      let session = try await client.session.create(.init(harness: "codex", model: "custom-gpt"))
      let request = try await session.send(.init(prompt: "go"))
      // The gate still holds A, so B ran beside it.
      #expect(try await Self.until { actions() == ["A", "B"] })
      if cancel {
        _ = try await session.cancel(requestId: request.requestId)
        #expect(try await session.wait(requestId: request.requestId).status == .cancelled)
        // The next turn's call waits for the first turn's end on the hand, which waits for A.
        let next = try await session.send(.init(prompt: "again"))
        var intents = 0
        for _ in 0..<1000 where intents < 3 {
          let rows = try await store.read("journal/\(session.id)", 0, 64)
          intents = rows.count { row in
            let bytes = [UInt8](Data(base64Encoded: row) ?? Data())
            return bytes.count > 13 && bytes[12] == 0 && bytes[13] == 4
          }
          try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(intents == 3)
        _ = try await session.cancel(requestId: next.requestId)
        _ = try await session.wait(requestId: next.requestId)
      }
      #expect(Darwin.write(fd, "go\n", 3) == 3)
      if !cancel {
        #expect(try await session.wait(requestId: request.requestId).status == .completed)
      }
      let count = { (part: String) in
        Self.read(frames).components(separatedBy: part).count - 1
      }
      #expect(try await Self.until { count(#""CancelTurn""#) == (cancel ? 2 : 1) })
      // A call canceled before the hand could take it never goes out.
      #expect(count(#""operation":{"Call""#) == (cancel ? 2 : 3))
      #expect(actions().contains("C") == !cancel)
      await client.dispose()
    }
  }

  /// A TLS server on `localhost` in front of the server on `target`, as `gateway` in
  /// `hand.test.ts`: it answers 401 without `authorization: Bearer org`, and passes the header on.
  /// It prints its port, then a line for each upgrade it lets through.
  static let gateway = """
    import re, socket, ssl, sys, threading
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(sys.argv[1], sys.argv[2])
    server = socket.create_server(("127.0.0.1", 0))
    print(server.getsockname()[1], flush=True)

    def serve(raw):
        try:
            client = context.wrap_socket(raw, server_side=True)
            head = b""
            while b"\\r\\n\\r\\n" not in head:
                head += client.recv(1)
            if not re.search(rb"(?im)^authorization: Bearer org\\r$", head):
                client.sendall(b"HTTP/1.1 401 Unauthorized\\r\\ncontent-length: 0\\r\\n\\r\\n")
                return client.close()
            print("upgrade", flush=True)
            up = socket.create_connection(("127.0.0.1", int(sys.argv[3])))
            up.sendall(head)
            def pump(a, b):
                try:
                    while data := a.recv(65536):
                        b.sendall(data)
                except OSError:
                    pass
                for s in (up, client):
                    try: s.shutdown(socket.SHUT_RDWR)
                    except OSError: pass
            threading.Thread(target=pump, args=(client, up), daemon=True).start()
            pump(up, client)
        except OSError:
            raw.close()

    while True:
        threading.Thread(target=serve, args=(server.accept()[0],), daemon=True).start()
    """

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aPrivateAddressTakesItsOwnSignInAndADroppedLinkResumes() async throws {
    let dir = try HandServers.temporary("zeptos-cert-")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let certificate = "\(dir)/cert.pem"
    let made = Process()
    made.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    made.arguments =
      ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=localhost"]
      + ["-addext", "subjectAltName=DNS:localhost", "-addext", "extendedKeyUsage=serverAuth"]
      + ["-keyout", "\(dir)/key.pem", "-out", certificate]
    made.standardError = FileHandle.nullDevice
    try made.run()
    made.waitUntilExit()
    try #require(made.terminationStatus == 0)

    let requests = try await Self.run(fixture: "zeptos/codex-exec-drop.json") { run in
      let listener = try HandServers.nativeHand(run.handDir)
      defer { listener.process.terminate() }
      let relay = try Relay(target: Self.port(listener.url))
      defer { relay.close() }
      let log = "\(dir)/log"
      let front = Process()
      front.executableURL = URL(fileURLWithPath: "/usr/bin/env")
      front.arguments = [
        "python3", "-u", "-c", Self.gateway, certificate, "\(dir)/key.pem",
        "\(Self.port(relay.url))",
      ]
      FileManager.default.createFile(atPath: log, contents: nil)
      front.standardOutput = FileHandle(forWritingAtPath: log)
      try front.run()
      defer { front.terminate() }
      try #require(try await Self.until { Self.read(log).contains("\n") })
      let port = Self.read(log).split(separator: "\n")[0]
      let upgrades = { Self.read(log).components(separatedBy: "upgrade").count - 1 }
      let plugin = { (caFile: String?, authorization: String, token: String) in
        try hand(
          .init(
            caFile: caFile, headers: ["Authorization": authorization], root: run.work,
            token: token, url: "wss://localhost:\(port)/hand"))
      }

      for (caFile, authorization, token) in [
        (nil, "Bearer org", "t"), (certificate, "Bearer other", "t"),
        (certificate, "Bearer org", "org-not-hand"),
      ] {
        let client = try Client.create(
          .init(
            plugins: [try plugin(caFile, authorization, token)],
            providers: [openai(.init(apiKey: "sk-test", baseUrl: run.baseUrl))]))
        let error = await #expect(throws: Hand.AttachError.self) {
          _ = try await client.session.create(.init(harness: "codex", model: "custom-gpt"))
        }
        #expect(error?.reason == "refused")
        await client.dispose()
      }
      #expect(upgrades() == 1)
      #expect(throws: BaseError.self) { try plugin(nil, "a\r\nb: c", "t") }

      relay.dropOnce(at: "\(run.handDir)/started", then: nil)
      try await Self.swift([try plugin(certificate, "Bearer org", "t")], run)
      #expect(upgrades() == 3)
      #expect(Self.read("\(run.handDir)/runs") == "run\n")
    }
    #expect(requests.count == 2 && requests[1].contains("done\\n"))
  }

  /// A connection the test opens and drops, as an app's own socket to a hand.
  @ZeptosActor final class Opened: Hand.Socket {
    let socket: HandSocket

    init(port: Int) async throws {
      socket = HandSocket(
        host: "127.0.0.1", port: UInt16(port), tls: nil,
        request: "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer t\r\n")
      try await socket.upgrade()
    }

    func close() { socket.close(abort: true) }
    func receive() async throws -> String { try await socket.next() }
    func send(_ text: String) async throws { socket.send(text) }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func runsCallsOverAConnectionTheHostOpensAndOpensAnotherAfterADrop() async throws {
    let requests = try await Self.run(fixture: "zeptos/codex-exec-drop.json") { run in
      let listener = try HandServers.nativeHand(run.handDir)
      defer { listener.process.terminate() }
      var seen: [String] = []
      var sockets: [Opened] = []
      let client = try Client.create(
        .init(
          plugins: [
            try hand(
              .init(
                connect: { sessionId in
                  seen.append(sessionId)
                  sockets.append(try await Opened(port: Self.port(listener.url)))
                  return sockets.last!
                }, root: run.work))
          ],
          providers: [openai(.init(apiKey: "sk-test", baseUrl: run.baseUrl))]))
      let session = try await client.session.create(
        .init(harness: "codex", model: "custom-gpt", orchestration: "direct"))
      let request = try await session.send(.init(prompt: "say hi"))
      let started = "\(run.handDir)/started"
      #expect(try await Self.until { FileManager.default.fileExists(atPath: started) })
      sockets[0].close()
      let finished = try await session.wait(requestId: request.requestId)
      #expect(finished.status == .completed, "\(finished.result?.error ?? "")")
      #expect(seen == [session.id, session.id])
      #expect(Self.read("\(run.handDir)/runs") == "run\n")
      await client.dispose()
    }
    #expect(requests.last?.contains("done\\n") == true)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func queuesCloudLocalThenTheCloudDefaultOnOneSession() async throws {
    let requests = try await Self.run(fixture: "zeptos/hand-turns.json") { run in
      let command = { (dir: String) in
        "echo start >> \(dir)/starts; tee -a \(dir)/frames | \(Self.zeptos) hand --stdio -C \(dir)"
      }
      let client = try Client.create(
        .init(
          plugins: [
            try hand(.init(command: command(run.handDir), id: "cloud")),
            try hand(.init(command: command(run.work), id: "local")),
          ],
          providers: [openai(.init(apiKey: "sk-test", baseUrl: run.baseUrl))]))
      let session = try await client.session.create(
        .init(hand: "cloud", harness: "codex", model: "custom-gpt", orchestration: "direct"))
      for dir in [run.handDir, run.work] {
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir) == [])
      }
      let turns = [
        try await session.send(.init(prompt: "first")),
        try await session.send(.init(hand: "local", prompt: "second")),
        try await session.send(.init(prompt: "third")),
      ]
      for turn in turns {
        let finished = try await session.wait(requestId: turn.requestId)
        #expect(finished.status == .completed, "\(finished.result?.error ?? "")")
      }
      for dir in [run.handDir, run.work] { #expect(Self.read("\(dir)/starts") == "start\n") }
      // Only the first turn ends on cloud before its second call.
      let frames = Self.read("\(run.handDir)/frames")
      let before = frames.components(separatedBy: "call_zcEcho3")[0]
      #expect(before.components(separatedBy: "CancelTurn").count - 1 == 1)
      await client.dispose()
    }
    #expect(requests.count == 6)
    for (turn, dir) in ["<hand-workdir>", "<workdir>", "<hand-workdir>"].enumerated() {
      for request in requests[(turn * 2)..<(turn * 2 + 2)] {
        let cwd = request.matches(of: /<cwd>.*?<\/cwd>/).last.map { String($0.output) }
        #expect(cwd == "<cwd>\(dir)</cwd>")
        let selected = request.matches(of: /Selected hand: \w+/).last.map { String($0.output) }
        #expect(selected == (turn == 1 ? "Selected hand: local" : "Selected hand: cloud"))
      }
      #expect(
        requests[turn * 2 + 1].contains("\(dir)\\nvisit\\n\(turn == 2 ? "visit\\n" : "")"))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func resumesTheInterruptedAndQueuedHandBeforeUsingANewDefault() async throws {
    let root = try HandServers.temporary("zeptos-hand-resume-")
    defer { try? FileManager.default.removeItem(atPath: root) }
    let ids = ["cloud", "local", "other"]
    for id in ids {
      try FileManager.default.createDirectory(atPath: "\(root)/\(id)", withIntermediateDirectories: true)
    }
    let plugins = try ids.map { id in
      try hand(.init(command: "\(Self.zeptos) hand --stdio -C \(root)/\(id)", id: id))
    }
    let store = Store.memory()
    let cut = Store.memory()
    var first = ""
    var second = ""
    _ = try await Self.run(fixture: "zeptos/hand-turns.json") { run in
      let client = try Client.create(
        .init(
          plugins: plugins, providers: [openai(.init(apiKey: "sk-test", baseUrl: run.baseUrl))],
          store: store))
      let session = try await client.session.create(
        .init(
          hand: "cloud", harness: "codex", id: "s", model: "custom-gpt", orchestration: "direct"))
      first = try await session.send(.init(hand: "local", prompt: "one")).requestId
      second = try await session.send(.init(prompt: "two")).requestId
      // Keep only the journal at the return from send. Neither event log nor later writes survive.
      let prefix = try await store.read("journal/s", 0, 32)
      #expect(prefix.count >= 2)
      try await cut.append("journal/s", 0, prefix)
      // A steer onto a turn whose hand differs from the running one is a conflict.
      for refused in [
        { _ = try await session.steer(requestId: second) },
        { _ = try await session.send(.init(hand: "cloud", prompt: "stop", steer: true)) },
      ] as [@ZeptosActor () async throws -> Void] {
        do {
          try await refused()
          Issue.record("the steer was accepted")
        } catch let error as Session.CommandError {
          #expect(error.code == "conflict")
        }
      }
      _ = try await session.wait(requestId: first)
      _ = try await session.wait(requestId: second)
      await session.dispose()
      await client.dispose()
    }

    _ = try await Self.run(fixture: "zeptos/hand-turns.json") { replay in
      let client = try Client.create(
        .init(
          plugins: plugins,
          providers: [openai(.init(apiKey: "sk-test", baseUrl: replay.baseUrl))], store: cut))
      let resumed = try await client.session.create(
        .init(
          hand: "other", harness: "codex", id: "s", model: "custom-gpt", orchestration: "direct"))
      #expect(resumed.get(requestId: second)?.status == .queued)
      #expect(try await resumed.wait(requestId: first).status == .completed)
      #expect(try await resumed.wait(requestId: second).status == .completed)
      let third = try await resumed.send(.init(prompt: "three"))
      _ = try await resumed.wait(requestId: third.requestId)
      for id in ids {
        #expect(Self.read("\(root)/\(id)/visits") == (id == "other" ? "visit\n" : "visit\nvisit\n"))
      }
      await client.dispose()
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func cancelsAPendingHandshakeAndNeverFallsBackAfterAnAttachFailure() async throws {
    let requests = try await Self.run { run in
      let client = try Client.create(
        .init(
          plugins: [
            try hand(.init(command: "\(Self.zeptos) hand --stdio -C \(run.handDir)", id: "local")),
            try hand(.init(command: "touch \(run.work)/waiting; cat >/dev/null", id: "slow")),
            try hand(.init(command: "exit 1", id: "broken")),
          ],
          providers: [openai(.init(apiKey: "sk-test", baseUrl: run.baseUrl))]))
      let session = try await client.session.create(
        .init(hand: "local", harness: "codex", model: "custom-gpt", orchestration: "direct"))
      let pending = try await session.send(.init(hand: "slow", prompt: "cancel"))
      #expect(
        try await Self.until {
          FileManager.default.fileExists(atPath: "\(run.work)/waiting")
        })
      _ = try await session.cancel(requestId: pending.requestId)
      #expect(try await session.wait(requestId: pending.requestId).status == .cancelled)

      let failed = try await session.send(.init(hand: "broken", prompt: "no fallback"))
      #expect(try await session.wait(requestId: failed.requestId).status == .failed)
      let local = try await session.send(.init(prompt: "say hi"))
      #expect(try await session.wait(requestId: local.requestId).status == .completed)
      await client.dispose()
    }
    #expect(requests.count == 2)
    #expect(requests.first?.contains("<cwd><hand-workdir></cwd>") == true)
    #expect(requests.first?.contains("no fallback") == false)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func rejectsAmbiguousUnknownAndIncompatibleHandChoicesBeforeAttachment()
    async throws
  {
    let command = "\(Self.zeptos) hand --stdio"
    let cloud = try hand(.init(command: command, id: "cloud"))
    let local = try hand(.init(command: command, id: "local"))
    let providers = [openai(.init(apiKey: "sk-test"))]
    let message = { (error: any Error) in (error as? any ZeptosError)?.message ?? "" }
    #expect {
      _ = try Client.create(.init(plugins: [cloud, cloud], providers: providers))
    } throws: { message($0).contains("hand:cloud") }
    #expect {
      _ = try Client.create(
        .init(plugins: [cloud, try hand(.init(command: command))], providers: providers))
    } throws: { message($0).contains("a description on each hand") }
    #expect {
      let own = try hand(.init(command: command))
      _ = try Client.create(.init(plugins: [own, own], providers: providers))
    } throws: { message($0).contains("an id on each hand") }

    let client = try Client.create(.init(plugins: [cloud, local], providers: providers))
    await #expect { _ = try await client.session.create() } throws: {
      message($0).contains("default")
    }
    await #expect { _ = try await client.session.create(.init(hand: "other")) } throws: {
      message($0).contains("names no hand")
    }
    await #expect {
      _ = try await client.session.create(.init(hand: "local", harness: "plain", maxDepth: 1))
    } throws: { message($0).contains("with the hand plugin") }
    await #expect {
      _ = try await client.session.create(
        .init(deadline: Date(timeIntervalSince1970: 1), hand: "local"))
    } throws: { message($0).contains("deadline") }
    await #expect {
      let apart = try hand(.init(cells: .hand, command: command, id: "local"))
      let mixed = try Client.create(.init(plugins: [cloud, apart], providers: providers))
      _ = try await mixed.session.create(.init(hand: "cloud"))
    } throws: { message($0).contains("needs the same `cells` on every hand") }
    await #expect {
      let seeded = try Client.create(
        .init(
          plugins: [
            try hand(.init(cells: .hand, command: command, workspace: "/w")),
            sandbox(.init(files: ["/workspace/a": [97]])),
          ], providers: providers))
      _ = try await seeded.session.create()
    } throws: { message($0).contains("takes no `files` or `image`") }
    let session = try await client.session.create(.init(hand: "cloud"))
    await #expect { _ = try await session.send(.init(hand: "other", prompt: "pwd")) } throws: {
      message($0).contains("names no hand")
    }
    await client.dispose()
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func overAWebSocketSendsWhatZcExecRunnerConnectSends() async throws {
    let zeptosSent = try await Self.run { run in
      let listener = try HandServers.nativeHand(run.handDir)
      defer { listener.process.terminate() }
      try await Self.native(["--runner-connect", listener.url], run)
    }
    let swiftSent = try await Self.run { run in
      let listener = try HandServers.nativeHand(run.handDir)
      defer { listener.process.terminate() }
      // The hand replaces the default workspace, so the requests match zeptos's.
      try await Self.swift([try hand(.init(root: run.work, token: "t", url: listener.url))], run)
    }
    Self.same(swiftSent, zeptosSent)
    #expect(
      swiftSent.first?.contains(
        "Hands ready for this session: h1 (workspace <hand-workdir>, 12 tools).") == true)
    #expect(swiftSent.count > 1 && swiftSent[1].contains("Process exited with code 0"))
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func overStdioSendsWhatZcExecHandSends() async throws {
    let command = { (dir: String) in "\(Self.zeptos) hand --stdio --name h1 -C \(dir)" }
    let zeptosSent = try await Self.run { run in
      try await Self.native(["--hand", command(run.handDir)], run)
    }
    let swiftSent = try await Self.run { run in
      try await Self.swift([try hand(.init(command: command(run.handDir), root: run.work))], run)
    }
    Self.same(swiftSent, zeptosSent)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [[], ["bash"]] as [[String]])
  @ZeptosActor func deniesDirectBashLocally(allowedTools: [String]) async throws {
    let requests = try await Self.run(fixture: "zeptos/bash-echo.json") { run in
      let command = "tee \(run.work)/frames | \(Self.zeptos) hand --stdio -C \(run.handDir)"
      let plugin = try hand(.init(allowedTools: allowedTools, command: command, root: run.work))
      try await Self.swift([plugin], run, claude: true)
      let frames = try String(contentsOfFile: "\(run.work)/frames", encoding: .utf8)
      #expect(!frames.contains(#"{"Call":{"#))
    }
    let next = try #require(requests.dropFirst().first)
    #expect(next.contains("Tool not allowed by this hand."))
    #expect(next.contains(#""is_error":true"#))
  }

  @Test(.timeLimit(.minutes(1)), arguments: [nil, "cloud"] as [String?])
  @ZeptosActor func checksEachNestedCallBeforeDispatch(id: String?) async throws {
    let requests = try await Self.run(fixture: "zeptos/claude-cell.json") { run in
      let command = "tee \(run.work)/frames | \(Self.zeptos) hand --stdio -C \(run.handDir)"
      let plugin = try hand(.init(
        allowedTools: ["Bash", "exec", "wait", "write"], command: command, id: id, root: run.work))
      try await Self.swift([plugin], run, claude: true, orchestration: "code-mode")
      let frames = Self.read("\(run.work)/frames")
      #expect(!frames.contains(#"{"Execute":{"#))
      #expect(!frames.contains(#"{"Wait":{"#))
      #expect(frames.contains(#"{"Call":{"name":"Bash""#))
      for name in ["Write", "Edit", "Read"] {
        #expect(!frames.contains("\"name\":\"\(name)\""))
      }
      #expect(!FileManager.default.fileExists(atPath: "\(run.handDir)/notes.txt"))
    }
    let next = try #require(requests.dropFirst().first)
    #expect(next.contains("Tool not allowed by this hand."))
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func keepsCodeModeCellsOnTheBrain() async throws {
    let command = { (dir: String) in
      "tee -a \(dir).frames | \(Self.zeptos) hand --stdio --name h1 -C \(dir)"
    }
    var frames: [String] = []
    let keep = { (dir: String) in
      frames.append(Self.read("\(dir).frames"))
      try? FileManager.default.removeItem(atPath: "\(dir).frames")
    }
    let fixture = "zeptos/codex-cell-wait.json"
    let zeptosSent = try await Self.run(fixture: fixture) { run in
      try await Self.native(["--hand", command(run.handDir)], run, orchestration: "code-mode")
      keep(run.handDir)
    }
    let swiftSent = try await Self.run(fixture: fixture) { run in
      try await Self.swift(
        [try hand(.init(command: command(run.handDir), root: run.work))], run,
        orchestration: "code-mode")
      keep(run.handDir)
    }
    Self.same(swiftSent, zeptosSent)
    #expect(frames.count == 2)
    for sent in frames {
      #expect(!sent.contains(#"{"Execute":{"#))
      #expect(!sent.contains(#"{"Wait":{"#))
      #expect(sent.contains(#"{"Call":{"name":"exec_command""#))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func cellsOnTheHandSendTheModelWhatCellsHereSend() async throws {
    var frames: [String] = []
    func sent(_ cells: Hand.Options.Cells) async throws -> [String] {
      try await Self.run(fixture: "zeptos/codex-cell-wait.json") { run in
        let log = "\(run.handDir).frames"
        let command = "tee -a \(log) | \(Self.zeptos) hand --stdio --name h1 -C \(run.handDir)"
        try await Self.swift(
          [try hand(.init(cells: cells, command: command, root: run.work))], run,
          orchestration: "code-mode")
        frames.append(Self.read(log))
        try? FileManager.default.removeItem(atPath: log)
      }
    }
    let brain = try await sent(.brain)
    Self.same(try await sent(.hand), brain)
    try #require(frames.count == 2)
    #expect(!frames[0].contains(#"{"CellStep":{"#))
    #expect(frames[1].contains(#"{"CellStep":{"#))
    #expect(frames[1].contains(#"{"Call":{"name":"exec_command""#))
  }

  /// A client on `mock` whose hand in `work` runs the scripts and logs each frame it reads.
  @ZeptosActor private static func onHand(
    _ work: String, _ mock: Scenario.Mock, store: Store? = nil
  ) throws -> Client {
    let command = "tee -a \(work)/frames | \(zeptos) hand --stdio -C \(work)"
    return try Client.create(
      .init(
        plugins: [try hand(.init(cells: .hand, command: command, root: work))],
        providers: [anthropic(.init(apiKey: "sk-test", baseUrl: mock.url))], store: store))
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func answersAMessageWhileAScriptComputesOnTheHandAndDropsTheScript() async throws {
    let work = try HandServers.temporary("zeptos-hand-")
    defer { try? FileManager.default.removeItem(atPath: work) }
    // The script is `while (true) {}`, which runs until its fuel ends or the hand does.
    let mock = try Scenario.Mock(fixture: "zeptos/hand-cell-busy.json", mode: "script", record: nil)
    defer { mock.close() }
    let client = try Self.onHand(work, mock)
    let session = try await client.session.create(.init(model: "custom-claude"))
    let frames = { Self.read("\(work)/frames") }
    _ = try await session.send(.init(prompt: "start", requestId: "r1"))
    #expect(try await Self.until { frames().contains(#"{"CellStep":{"#) })
    _ = try await session.send(
      .init(prompt: "what are you doing", requestId: "r2", steer: true))
    // `Done.` would answer a script that ended first.
    #expect(try await session.wait(requestId: "r1").result?.ok?.message == "Steered.")
    // It names no operation, so the next turn's script does not wait behind this one.
    let drop = #/\{"CellDrop":\{"session_id":"[^"]+","run":\d+\}\}/#
    #expect(try await Self.until { frames().contains(drop) })
    // The turn's end reaches the hand too, so the next turn does not wait for the script.
    #expect(try await Self.until { frames().contains("CancelTurn") })
    #expect(frames().components(separatedBy: #"{"CellStep":"#).count == 2)
    await client.dispose()
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func thawsAScriptOnAnotherHandFromASnapshotLongerThanAFrame() async throws {
    // The script fills 1,200,000 bytes with random numbers, and waits on `sleep 30`.
    let work = try HandServers.temporary("zeptos-hand-")
    let record = try HandServers.temporary("zeptos-hand-rec-")
    defer { for dir in [work, record] { try? FileManager.default.removeItem(atPath: dir) } }
    let mock = try Scenario.Mock(
      fixture: "zeptos/hand-cell-thaw.json", mode: "script", record: record)
    defer { mock.close() }
    let store = Store.memory()
    let first = try Self.onHand(work, mock, store: store)
    let session = try await first.session.create(.init(id: "s1", model: "custom-claude"))
    var called = false
    session.on(.events) { events in
      for event in events {
        if case .toolCall(_, _, _, tool: "Bash") = event.payload { called = true }
      }
    }
    _ = try await session.send(.init(prompt: "go", requestId: "r1"))
    #expect(try await Self.until { called })
    await first.dispose()

    let second = try Self.onHand(work, mock, store: store)
    let again = try await second.session.create(.init(id: "s1", model: "custom-claude"))
    #expect(try await again.wait(requestId: "r1").result?.ok?.message == "Done.")
    let last = try HandServers.sent(record, []).last ?? ""
    // The Park-Miller generator from seed 1 reaches 1,323,815,419 at step 300,000.
    #expect(last.contains("state 300000 1323815419 48271 cut"))
    #expect(Self.read("\(work)/frames").contains(#""more":true"#))
    // The command never ran a second time.
    #expect(Self.read("\(work)/runs").utf8.count <= "run\n".utf8.count)
    await second.dispose()
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func failsAScriptOnAnOlderHandAndNeverRunsItHere() async throws {
    let sent = try await Self.run(fixture: "zeptos/codex-cell-pwd.json") { run in
      // The renamed operation is one the hand does not know, as `CellStep` is to an older one.
      let command =
        "sed -l 's/\"CellStep\"/\"Unheard\"/' | \(Self.zeptos) hand --stdio -C \(run.handDir)"
      try await Self.swift(
        [try hand(.init(cells: .hand, command: command, root: run.work))], run,
        orchestration: "code-mode")
    }
    try #require(sent.count == 2)
    #expect(sent[1].contains("Update zeptos on the hand."))
  }

  // Frame 0 of the brain is its `ack`, and frame 0 of the hand its catalog. A cut at the brain's
  // step keeps it from the hand, and a cut at the hand's reply loses a report that the hand holds.
  @Test(.timeLimit(.minutes(1)), arguments: [
    Relay.Cut(frame: 1, from: "brain"), .init(frame: 1, from: "hand"),
    .init(frame: 2, from: "hand"), .init(frame: 3, from: "hand"),
  ])
  @ZeptosActor func aScriptGoesOnAfterItsLinkDrops(_ cut: Relay.Cut) async throws {
    let sent = try await Self.run(fixture: "zeptos/codex-cell-pwd.json") { run in
      let listener = try HandServers.nativeHand(run.handDir)
      let relay = try Relay(target: Self.port(listener.url), cuts: [cut])
      defer {
        relay.close()
        listener.process.terminate()
      }
      try await Self.swift(
        [try hand(.init(cells: .hand, root: run.work, token: "t", url: relay.url))], run,
        orchestration: "code-mode")
    }
    try #require(sent.count == 2)
    #expect(sent[1].contains("Script completed"))
    #expect(sent[1].contains("<hand-workdir>"))
  }

  @Test(.timeLimit(.minutes(1)), arguments: [nil, "cloud"] as [String?])
  @ZeptosActor func sendsOnlyWorkspaceCallsToTheHand(id: String?)
    async throws
  {
    let command = { (dir: String) in
      "tee -a \(dir).frames | \(Self.zeptos) hand --stdio --name h1 -C \(dir)"
    }
    var frames: [String] = []
    let keep = { (dir: String) in
      frames.append(Self.read("\(dir).frames"))
      try? FileManager.default.removeItem(atPath: "\(dir).frames")
    }
    let fixture = "zeptos/claude-cell.json"
    let zeptosSent = try await Self.run(fixture: fixture) { run in
      try await Self.native(
        ["--hand", command(run.handDir)], run, claude: true, orchestration: "code-mode")
      keep(run.handDir)
    }
    let swiftSent = try await Self.run(fixture: fixture) { run in
      try await Self.swift(
        [try hand(.init(command: command(run.handDir), id: id, root: run.work))], run,
        claude: true, orchestration: "code-mode")
      keep(run.handDir)
    }
    Self.same(swiftSent, zeptosSent)
    // The cell's `pwd` printed the hand's workspace, where it wrote notes.txt.
    #expect(swiftSent.count > 1 && swiftSent[1].contains("<hand-workdir>/notes.txt"))
    #expect(frames.count == 2)
    for sent in frames {
      #expect(!sent.contains(#"{"Execute":{"#))
      for name in ["Bash", "Write", "Edit", "Read"] {
        #expect(sent.contains("{\"Call\":{\"name\":\"\(name)\""))
      }
      // The Claude tools keep their own caps, so the hand cuts nothing.
      #expect(sent.contains(#""output_token_budget":18446744073709551615"#))
      #expect(!sent.contains(#""output_token_budget":2500"#))
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  @ZeptosActor func runsATreesCellsHereAndCallsOnItsHand(named: Bool) async throws {
    // The `cell-agents-drives-bound.json` fixture: two agents' cells run Bash. Agent 1 holds the
    // file `a-busy` for 5 s, and agent 2 submits `PAR1ALLEL` when it finds it 0.5 s in, else
    // `SER1IAL`. The hand runs the Claude tools one at a time, so agent 2's check waits for
    // agent 1's sleep.
    let work = try HandServers.temporary("zeptos-brain-")
    let handDir = try HandServers.temporary("zeptos-hand-")
    defer {
      for dir in [work, handDir, "\(handDir).frames"] {
        try? FileManager.default.removeItem(atPath: dir)
      }
    }
    let mock = try Scenario.Mock(
      fixture: "zeptos/cell-agents-drives-bound.json", mode: "script", record: nil)
    let cloud = "\(Self.zeptos) hand --stdio -C \(work)"
    let local = "tee -a \(handDir).frames | \(Self.zeptos) hand --stdio --name h1 -C \(handDir)"
    defer { mock.close() }
    let client = try Client.create(
      .init(
        plugins: (named ? [try hand(.init(command: cloud, id: "cloud"))] : [])
          + [try hand(.init(allowedTools: named ? ["Bash"] : nil, command: local,
            id: named ? "local" : nil, root: work))],
        providers: [anthropic(.init(apiKey: "sk-test", baseUrl: mock.url))]))
    let session = try await client.session.create(
      .init(hand: named ? "cloud" : nil, maxDepth: 2, model: "custom-claude"))
    var messages: [String] = []
    session.on(.request) { request in
      if let message = request.result?.ok?.message { messages.append(message) }
    }
    var texts: [String] = []
    var steers = 0
    session.on(.events) { events in
      for event in events {
        if case .assistantMessage(let text) = event.payload { texts.append(text.text) }
        if event.type == "run.steered" { steers += 1 }
      }
    }
    _ = try await session.send(
      .init(hand: named ? "local" : nil, prompt: "ping", requestId: "r1"))
    try await session.settle()
    let frames = Self.read("\(handDir).frames")

    // Each completion starts a turn of the root, or joins the one that runs. The two arrive in
    // either order. The root answers `Serial.` only to agent 2's `SER1IAL`.
    #expect(messages.count + steers == 3)
    #expect(texts.contains("Serial."))
    #expect(!texts.contains("Parallel."))
    // The cells call the agent tools, which only the brain serves, so none ran on the hand.
    #expect(!frames.contains(#"{"Execute":{"#))
    #expect(frames.components(separatedBy: #"{"Call":{"name":"Bash""#).count - 1 == 2)
    #expect(!frames.contains(#""output_token_budget":2500"#))
    let nodes = session.tree().nodes.dropFirst().map { [$0.prompt, $0.status] }
    #expect(nodes == [["Task A.", "completed"], ["Task B.", "completed"]])
    await client.dispose()
  }

  @Test(.timeLimit(.minutes(1)), arguments: [Hand.Options.Cells.brain, .hand])
  @ZeptosActor func givesEachAgentAHandWhoseCommandReadsTheAgentsSession(
    cells: Hand.Options.Cells
  ) async throws {
    // The same fixture. Two hands in one folder run the agents' calls side by side, so agent 2 finds
    // `a-busy` and submits `PAR1ALLEL`.
    let work = try HandServers.temporary("zeptos-hand-")
    defer {
      for path in [work, "\(work).started"] { try? FileManager.default.removeItem(atPath: path) }
    }
    let mock = try Scenario.Mock(
      fixture: "zeptos/cell-agents-drives-bound.json", mode: "script", record: nil)
    defer { mock.close() }
    let command =
      "echo \"agent=${ZEPTOS_AGENT_SESSION-root} $$\" >> \(work).started; "
      + "exec \(Self.zeptos) hand --stdio -C \(work)"
    let client = try Client.create(
      .init(
        plugins: [
          try hand(
            .init(
              cells: cells, command: command, idleMs: 20, root: work, scope: .isolate,
              workspace: work))
        ],
        providers: [anthropic(.init(apiKey: "sk-test", baseUrl: mock.url))]))
    let session = try await client.session.create(.init(maxDepth: 2, model: "custom-claude"))
    var texts: [String] = []
    session.on(.events) { events in
      for event in events {
        if case .assistantMessage(let text) = event.payload { texts.append(text.text) }
      }
    }
    _ = try await session.send(.init(prompt: "ping", requestId: "r1"))
    try await session.settle()
    #expect(texts.contains("Parallel."))
    #expect(!texts.contains("Serial."))
    // Only the agents call Bash, so the root's hand starts only for its scripts.
    let started = Self.read("\(work).started").split(separator: "\n").map(String.init)
    let agents =
      session.tree().nodes.dropFirst().map { "agent=\($0.sessionId)" }
      + (cells == .hand ? ["agent=root"] : [])
    let names = started.compactMap { $0.split(separator: " ").first.map(String.init) }
    #expect(names.sorted() == agents.sorted())
    // Each agent's hand ends after its idle turn, while the session stays open.
    for line in started {
      let pid = try #require(line.split(separator: " ").last.flatMap { pid_t($0) })
      let deadline = ContinuousClock.now + .seconds(5)
      while kill(pid, 0) == 0, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      #expect(kill(pid, 0) != 0)
    }
    await client.dispose()
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func runsACommandOnASecondHandForAnAgentSavedWithoutIt() async throws {
    // `hand-offload-agents.json`, as "an agent saved without a second hand runs a command there,
    // with its own hand's files" in `bindings/zig/sdk/test.zig`.
    let dir = try HandServers.temporary("zeptos-hands-")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let made = Process()
    made.executableURL = URL(filePath: "/bin/sh")
    made.arguments = [
      "-c",
      "cd \(dir) && git init -q work && cd work && "
        + "git -c user.name=a -c user.email=a@b commit -q --allow-empty -m one && "
        + "git clone -q . ../mac",
    ]
    try made.run()
    made.waitUntilExit()
    #expect(made.terminationStatus == 0)
    let mock = try Scenario.Mock(
      fixture: "zeptos/hand-offload-agents.json", mode: "script", record: nil)
    defer { mock.close() }
    let store = Store.memory()
    let open = { (plugins: [Plugin]) in
      try Client.create(
        .init(
          plugins: plugins,
          providers: [anthropic(.init(apiKey: "sk-test", baseUrl: mock.url))], store: store))
    }
    let own = try hand(
      .init(
        command: "echo \"agent=${ZEPTOS_AGENT_SESSION-root}\" >> \(dir)/started; "
          + "exec \(Self.zeptos) hand --stdio -C \(dir)/work",
        root: dir, scope: .isolate, workspace: "\(dir)/work"))
    let mac = try hand(
      .init(
        command: "echo $$ >> \(dir)/mac-started; exec \(Self.zeptos) hand --stdio -C \(dir)/mac",
        description: "A Mac with Xcode.", id: "mac", idleMs: 20, root: dir,
        workspace: "\(dir)/mac"))
    let options = Session.CreateOptions(id: "s1", maxDepth: 2, model: "custom-claude")
    let first = try open([own])
    let saved = try await first.session.create(options)
    _ = try await saved.send(.init(prompt: "start", requestId: "r1"))
    try await saved.settle()
    await first.dispose()

    // The order of the two hands does not matter.
    let second = try open([mac, own])
    let session = try await second.session.create(options)
    // No turn runs on a hand that only takes commands.
    await #expect(throws: Session.InvalidOptionError.self) {
      _ = try await session.send(.init(hand: "mac", prompt: "x"))
    }
    // The command outlives the session's own turn.
    _ = try await session.wait(
      requestId: try await session.send(.init(prompt: "build it", requestId: "r2")).requestId)
    try Data().write(to: URL(filePath: "\(dir)/release"))
    try await session.settle()
    for file in ["mac/draft", "mac/built", "work/built"] {
      #expect(Self.read("\(dir)/\(file)") == "words\n")
    }
    // Only the agent's own hand gave the files, once in each process of the session.
    let line = "agent=\(session.tree().nodes[1].sessionId)\n"
    #expect(Self.read("\(dir)/started") == line + line)
    // The second hand ends after its idle time, with no turn of the session to end it.
    let pid = try #require(pid_t(Self.read("\(dir)/mac-started").dropLast()))
    let deadline = ContinuousClock.now + .seconds(5)
    while kill(pid, 0) == 0, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(kill(pid, 0) != 0)
    await second.dispose()
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func sendsTheRecordedFramesToAHandThatPlaysTheGoldensHandSide() async throws {
    // The golden's frames, with machine facts named (`tests/golden/README.md`). The close frame
    // is the WebSocket's, which the stdio transport does not send.
    let golden = try String(
      contentsOfFile: "\(Self.repository)/tests/golden/hand-direct-exec/frames.jsonl",
      encoding: .utf8)
    let lines = try golden.split(separator: "\n").map { try JSON.parse(String($0)) }
    let frames = { (side: String) in
      lines.filter { $0["from"]?.string == side && $0["frame"] != nil }.map { $0["frame"]!.text }
    }
    let want = frames("brain")
    let peer = try HandPeer(frames("hand"))
    defer { peer.close() }
    var id = ""
    _ = try await Self.run { run in
      let client = try Client.create(
        .init(
          plugins: [try hand(.init(command: peer.command, root: run.work))],
          providers: [openai(.init(apiKey: "sk-test", baseUrl: run.baseUrl))]))
      let opened = try await client.session.create(
        .init(harness: "codex", model: "custom-gpt", orchestration: "direct"))
      id = opened.id
      let finished = try await opened.wait(
        requestId: try await opened.send(.init(prompt: "say hi")).requestId)
      #expect(finished.status == .completed, "\(finished.result?.error ?? "")")
      await client.dispose()
    }
    let got = peer.received()
    let hostContext =
      got.count > 1
      ? (got[1].firstMatch(of: /"host_context":"([^"]+)"/).map { String($0.output.1) } ?? "") : ""
    // The golden holds each frame parsed and written again, so each frame here is too. Request
    // ids count up from a random first id, named `<id-N>` in order.
    let ids = got.compactMap { $0.firstMatch(of: /^\{"type":"request","id":(\d+),/) }
      .map { String($0.output.1) }
    #expect(ids.compactMap { UInt64($0) }.map { $0 - UInt64(ids[0])! } == [0, 1])
    let named = try got.map { line in
      var text = try JSON.parse(line).text
        .replacingOccurrences(of: id, with: "<session_id-1>")
        .replacingOccurrences(of: hostContext, with: "<host_context-1>")
      for (index, value) in ids.enumerated() {
        let name = "\"<id-\(index + 1)>\""
        text = text.replacingOccurrences(of: "\"id\":\(value),", with: "\"id\":\(name),")
          .replacingOccurrences(of: "\"ids\":[\(value)]", with: "\"ids\":[\(name)]")
      }
      return text
    }
    Self.same(named, want)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aSecondTurnRunsItsCallOnTheHandAfterTheFirstTurnEndedThere() async throws {
    let requests = try await Self.run(fixture: "zeptos/codex-exec-twice.json") { run in
      let listener = try HandServers.nativeHand(run.handDir)
      defer { listener.process.terminate() }
      let client = try Client.create(
        .init(
          plugins: [try hand(.init(root: run.work, token: "t", url: listener.url))],
          providers: [openai(.init(apiKey: "sk-test", baseUrl: run.baseUrl))]))
      let session = try await client.session.create(
        .init(harness: "codex", model: "custom-gpt", orchestration: "direct"))
      // The plugin's listener comes first, so once this one sees a turn end, the plugin has
      // queued its `CancelTurn`.
      var ended = 0
      session.on(.events) { events in
        ended += events.filter { $0.type == "run.completed" }.count
      }
      for (i, prompt) in ["say hi", "say hi again"].enumerated() {
        let finished = try await session.wait(
          requestId: try await session.send(.init(prompt: prompt)).requestId)
        #expect(finished.status == .completed, "\(finished.result?.error ?? "")")
        #expect(try await Self.until { ended > i })
      }
      await client.dispose()
    }
    // The second turn's call came back from the hand, after the first turn's `CancelTurn`.
    #expect(requests.count == 4)
    // Its output is the hand's, as the first turn's was: the last request holds both.
    let outputs = { (body: String) in body.components(separatedBy: "hi\\n").count - 1 }
    #expect(requests.count == 4 && requests[3].contains("call_zcEcho2"))
    #expect(requests.count == 4 && outputs(requests[3]) == 2 * outputs(requests[1]))
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func anIdleSessionAnswersTheHeartbeatAndItsNextCallRunsOnTheHand() async throws {
    let requests = try await Self.run(fixture: "zeptos/codex-exec-twice.json") { run in
      // Six heartbeat periods pass between the turns, while no request is pending.
      let server = try await HandServer.create(
        .init(heartbeatMs: 100, listen: "127.0.0.1:0", name: "h1", root: run.handDir, token: "t"))
      let client = try Client.create(
        .init(
          plugins: [
            try hand(
              .init(root: run.work, token: "t", url: "ws://127.0.0.1:\(server.address!.port)"))
          ],
          providers: [openai(.init(apiKey: "sk-test", baseUrl: run.baseUrl))]))
      let session = try await client.session.create(
        .init(harness: "codex", model: "custom-gpt", orchestration: "direct"))
      for prompt in ["say hi", "say hi again"] {
        let finished = try await session.wait(
          requestId: try await session.send(.init(prompt: prompt)).requestId)
        #expect(finished.status == .completed, "\(finished.result?.error ?? "")")
        try await Task.sleep(nanoseconds: 600_000_000)
      }
      await client.dispose()
      await server.close()
    }
    // A link the heartbeat dropped would answer the second call `so it did not run`.
    #expect(requests.count == 4 && requests[3].contains("call_zcEcho2"))
    #expect(requests.count == 4 && !requests[3].contains("did not run"))
    let outputs = { (body: String) in body.components(separatedBy: "hi\\n").count - 1 }
    #expect(requests.count == 4 && outputs(requests[3]) == 2 * outputs(requests[1]))
  }

  /// A brain that runs one turn against the hand at `url`.
  typealias Brain = @ZeptosActor (String, Run) async throws -> Void

  static let zeptosBrain: Brain = { url, run in try await native(["--runner-connect", url], run) }
  static let swiftBrain: Brain = { url, run in
    try await swift([try hand(.init(root: run.work, token: "t", url: url))], run)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  @ZeptosActor func aConnectionThatDropsMidCallAsZcExecDoes(restart: Bool) async throws {
    // One brain through a proxy that drops once the call started, with the call's run count.
    let dropped = { (brain: Brain) async throws -> [String] in
      var runs = ""
      let requests = try await Self.run(fixture: "zeptos/codex-exec-drop.json") { run in
        let first = try HandServers.nativeHand(run.handDir)
        // A restarted hand is another process on the same directory, with its own runtime.
        let second = restart ? try HandServers.nativeHand(run.handDir) : nil
        let relay = try Relay(target: Self.port(first.url))
        relay.dropOnce(at: "\(run.handDir)/started", then: second.map { Self.port($0.url) })
        defer {
          relay.close()
          first.process.terminate()
          second?.process.terminate()
        }
        try await brain(relay.url, run)
        runs = Self.read("\(run.handDir)/runs")
      }
      return requests + [runs]
    }
    let zeptosRun = try await dropped(Self.zeptosBrain)
    let swiftRun = try await dropped(Self.swiftBrain)
    Self.same(swiftRun, zeptosRun)
    // The call ran once, and its outcome is its output, or unknown on a restarted hand.
    #expect(zeptosRun.last == "run\n")
    #expect(
      zeptosRun.count > 2
        && zeptosRun[1].contains(restart ? "its outcome is unknown and it was not retried" : "done\\n"))
  }

  /// Where a link cut falls, and the outcome it leaves the call.
  struct CutCase: Sendable, CustomTestStringConvertible {
    let cut: Relay.Cut
    let dispatched: Bool
    var testDescription: String {
      "\(cut.from) frame \(cut.frame) after \(cut.bytes) bytes"
    }
  }

  // The brain sends the opening `ack`, then the request, then the reply's `ack`, and the hand
  // sends the catalog, then the reply. The outcome of each cut follows from what reached the hand.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      CutCase(cut: .init(frame: 1, from: "brain"), dispatched: false),
      CutCase(cut: .init(bytes: 100, frame: 1, from: "brain"), dispatched: false),
      CutCase(cut: .init(frame: 1, from: "hand"), dispatched: true),
      CutCase(cut: .init(bytes: 100, frame: 1, from: "hand"), dispatched: true),
      CutCase(cut: .init(frame: 2, from: "brain"), dispatched: true),
    ])
  @ZeptosActor func aLinkCutEndsTheCallAsZcExecDoes(_ cut: CutCase) async throws {
    // One brain through the cut, with the call's run count.
    let cutRun = { (brain: Brain) async throws -> [String] in
      var runs = ""
      let requests = try await Self.run(fixture: "zeptos/codex-exec-drop.json") { run in
        let listener = try HandServers.nativeHand(run.handDir)
        let relay = try Relay(target: Self.port(listener.url), cuts: [cut.cut])
        defer {
          relay.close()
          listener.process.terminate()
        }
        try await brain(relay.url, run)
        runs = Self.read("\(run.handDir)/runs")
      }
      return requests + [runs]
    }
    let zeptosRun = try await cutRun(Self.zeptosBrain)
    let swiftRun = try await cutRun(Self.swiftBrain)
    Self.same(swiftRun, zeptosRun)
    #expect(zeptosRun.last == (cut.dispatched ? "run\n" : ""))
    #expect(zeptosRun.count > 2 && zeptosRun[1].contains(cut.dispatched ? "done\\n" : "so it did not run"))
  }

  @Test(.timeLimit(.minutes(2)))
  @ZeptosActor func aLinkCutInsideAnyPartOfAFrameTwiceInARowRunsACallAtMostOnce() async throws {
    // A frame starts with two bytes, two of its length and, from the brain, four of its mask.
    let inside = [1, 2, 3, 4, 7, 8, 9, -1]
    let request = { Relay.Cut(bytes: $0, frame: 1, from: "brain") }
    let reply = { Relay.Cut(bytes: $0, frame: 1, from: "hand") }
    let sent = request(.max)
    var cases: [(cuts: [Relay.Cut], ran: Bool)] = []
    cases += inside.map { ([request($0)], false) }
    cases += inside.map { ([reply($0)], true) }
    cases += [([sent], true), ([reply(.max)], true)]
    // The second connection ends in its catalog, in the `resume`, or in the reply to it.
    cases += [([sent, .init(bytes: 1000, frame: 0, from: "hand")], true)]
    cases += [0, 1, -1, .max].map { ([sent, request($0)], true) }
    cases += [0, 1, -1].map { ([sent, reply($0)], true) }
    // Neither connection brought the hand the whole request, which goes out only once.
    cases += [([request(-1), request(0)], false)]

    for (cuts, ran) in cases {
      var runs = ""
      let requests = try await Self.run(fixture: "zeptos/codex-exec-drop.json") { run in
        let listener = try HandServers.nativeHand(run.handDir)
        let relay = try Relay(target: Self.port(listener.url), cuts: cuts)
        defer {
          relay.close()
          listener.process.terminate()
        }
        try await Self.swiftBrain(relay.url, run)
        runs = Self.read("\(run.handDir)/runs")
      }
      #expect(runs == (ran ? "run\n" : ""), "\(cuts)")
      #expect(
        requests.count > 1 && requests[1].contains(ran ? "done\\n" : "so it did not run"), "\(cuts)")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aBrainThatDialsTheHandAfterAnotherLostAnAckReadsItsOwnCallsReply()
    async throws
  {
    // Two brains, one after the other, on one hand: the first loses its ack, the second runs a
    // new call.
    let twice = { (brain: Brain) async throws -> [[String]] in
      let handDir = try HandServers.temporary("zeptos-hand-")
      let listener = try HandServers.nativeHand(handDir)
      // The brain's frames are the opening `ack`, the request, and the reply's `ack`.
      let relay = try Relay(
        target: Self.port(listener.url), cuts: [.init(frame: 2, from: "brain")])
      defer {
        relay.close()
        listener.process.terminate()
        try? FileManager.default.removeItem(atPath: handDir)
      }
      let first = try await Self.run(fixture: "zeptos/codex-exec-drop.json", shared: handDir) {
        try await brain(relay.url, $0)
      }
      let second = try await Self.run(fixture: "zeptos/codex-exec-echo.json", shared: handDir) {
        try await brain(listener.url, $0)
      }
      return [first, [Self.read("\(handDir)/runs")], second]
    }
    let zeptosRun = try await twice(Self.zeptosBrain)
    let swiftRun = try await twice(Self.swiftBrain)
    Self.same(swiftRun.flatMap { $0 }, zeptosRun.flatMap { $0 })
    // The first call ran once and its output reached the model. The second brain's call read
    // its own output, not the reply the hand still keeps for the first.
    #expect(zeptosRun[1] == ["run\n"])
    #expect(zeptosRun[0].count > 1 && zeptosRun[0][1].contains("done\\n"))
    #expect(zeptosRun[2].count > 1 && zeptosRun[2][1].contains("hi\\n"))
    #expect(zeptosRun[2].count > 1 && !zeptosRun[2][1].contains("done\\n"))
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aCellsCallToAPluginToolThatRunsLongerThanTheHeartbeatGetsItsAnswer()
    async throws
  {
    let requests = try await Self.run(fixture: "zeptos/codex-cell-tool.json") { run in
      // Four heartbeat periods pass while the tool runs, and the brain answers each ping.
      let server = try await HandServer.create(
        .init(
          cells: true, heartbeatMs: 150, listen: "127.0.0.1:0", name: "h1", root: run.handDir,
          token: "t"))
      let weather = tools(
        .init(
          // The tool itself runs for 600 ms, four heartbeat periods.
          call: { _ in
            try await Task.sleep(nanoseconds: 600_000_000)
            return "Sunny, 21 C"
          },
          definitions: [
            .init(
              description: "Returns the weather in a city.", effect: "none",
              inputSchema: try JSON.parse(
                #"{"properties":{"city":{"type":"string"}},"type":"object"}"#),
              name: "weather")
          ]))
      try await Self.swift(
        [
          try hand(
            .init(root: run.work, token: "t", url: "ws://127.0.0.1:\(server.address!.port)")),
          weather,
        ], run, orchestration: "code-mode")
      await server.close()
    }
    // A dropped connection would have ended the cell with CALL_CANCELLED instead.
    #expect(requests.count > 1 && requests[1].contains("Sunny, 21 C"))
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func withoutThePluginTheSessionNamesNoHandAndTheCallHasNoTool() async throws {
    let sent = try await Self.run { run in try await Self.swift([], run, defaults: []) }
    #expect(sent.first?.contains("Hands ready") == false)
    #expect(sent.count > 1 && sent[1].contains("No tool named exec_command is available."))
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func refusesThePlainHarnessABearerRefusalAndNoRuntimeId()
    async throws
  {
    let handDir = try HandServers.temporary("zeptos-hand-")
    let listener = try HandServers.nativeHand(handDir)
    defer {
      listener.process.terminate()
      try? FileManager.default.removeItem(atPath: handDir)
    }
    let providers = [openai(.init(apiKey: "sk-test", baseUrl: "http://127.0.0.1:9"))]
    let client = try Client.create(
      .init(plugins: [try hand(.init(token: "t", url: listener.url))], providers: providers))
    await #expect {
      _ = try await client.session.create(.init(harness: "plain", model: "custom"))
    } throws: {
      ($0 as? Session.InvalidOptionError)?.message
        == "The option `harness` cannot be `plain` with the hand plugin."
    }
    // The refused session closed its connection, so the hand serves the next brain.
    let session = try await client.session.create(.init(harness: "codex", model: "custom-gpt"))
    await client.dispose()
    #expect(session.status == .closed)

    let wrong = try Client.create(
      .init(plugins: [try hand(.init(token: "wrong", url: listener.url))], providers: providers))
    await #expect { _ = try await wrong.session.create(.init(harness: "codex")) } throws: {
      ($0 as? Hand.AttachError)?.reason == "refused"
    }

    // A catalog without `runtime_id` could not show that the hand restarted (H3).
    let catalog = #"{"type":"catalog","definitions":[],"name":"h","resumable":true}"#
    let nameless = try Client.create(
      .init(
        plugins: [
          try hand(.init(command: "printf '%s\\n' '\(catalog)'; cat >/dev/null", root: handDir))
        ], providers: providers))
    await #expect { _ = try await nameless.session.create(.init(harness: "codex")) } throws: {
      ($0 as? Hand.AttachError)?.reason == "bad-frame"
    }
  }
}

/// The hand side of `tests/golden/hand-direct-exec` over the stdio transport, played from its
/// recorded frames through two FIFOs, as `bindings/ts/test/HandPeer.ts` plays it: it sends the
/// recorded catalog, answers each request with the next recorded reply under the request's id,
/// and keeps each frame of the brain.
final class HandPeer: @unchecked Sendable {
  let command: String
  private let dir: String
  private let lock = NSLock()
  private var lines: [String] = []
  private let done = DispatchSemaphore(value: 0)

  init(_ frames: [String]) throws {
    dir = try HandServers.temporary("zeptos-peer-")
    for name in ["in", "out"] { mkfifo("\(dir)/\(name)", 0o600) }
    // The brain ends its input and then signals the group, so the `cat`s ignore SIGTERM, as
    // `HandPeer.ts` does, and forward the last frames before they end at the end of input.
    command = "trap '' TERM; cat \(dir)/out & exec cat > \(dir)/in"
    Thread.detachNewThread { [self] in serve(frames) }
  }

  private func serve(_ frames: [String]) {
    defer { done.signal() }
    let output = open("\(dir)/out", O_WRONLY)
    let input = fopen("\(dir)/in", "r")
    guard output >= 0, let input else { return }
    defer {
      Darwin.close(output)
      fclose(input)
    }
    let send = { (line: String) in
      let bytes = Array((line + "\n").utf8)
      _ = bytes.withUnsafeBufferPointer { write(output, $0.baseAddress, $0.count) }
    }
    send(frames[0])
    var replies = frames.dropFirst()
    var line: UnsafeMutablePointer<CChar>?
    var capacity = 0
    defer { free(line) }
    while getline(&line, &capacity, input) > 0, let line {
      let text = String(cString: line).trimmingCharacters(in: .newlines)
      lock.lock()
      lines.append(text)
      lock.unlock()
      guard let request = try? JSON.parse(text), request["type"]?.string == "request",
        let reply = replies.popFirst()
      else { continue }
      // `"<id-N>"` marks where the hand put the request's id.
      let id = request["id"].map { String(Int64($0.int ?? 0)) } ?? ""
      send(reply.replacingOccurrences(of: #""<id-\d+>""#, with: id, options: .regularExpression))
    }
  }

  /// The brain's frames, one a line, after the brain closed its end.
  func received() -> [String] {
    _ = done.wait(timeout: .now() + 10)
    lock.lock()
    defer { lock.unlock() }
    return lines
  }

  func close() { try? FileManager.default.removeItem(atPath: dir) }
}

/// A TCP proxy to a hand's port, as a network between brain and hand. `dropOnce` ends every
/// connection once a file exists, as a network that drops would, and may move later connections
/// to another port. `cuts` ends connection `n` at `cuts[n]`: frame `frame` from `from`, counted from
/// 0 after the upgrade, of which `bytes` still pass. A negative count leaves that many bytes out.
/// Later connections pass every frame.
final class Relay: @unchecked Sendable {
  struct Cut: Sendable {
    var bytes = 0
    let frame: Int
    let from: String

    /// How many bytes of a frame of `size` bytes pass.
    func passing(_ size: Int) -> Int { bytes < 0 ? size + bytes : min(size, bytes) }
  }

  let url: String
  private let listener: Int32
  private var cuts: [Cut]
  private let lock = NSLock()
  private var target: Int
  private var open: Set<Int32> = []
  private var closed = false

  init(target: Int, cuts: [Cut] = []) throws {
    self.target = target
    self.cuts = cuts
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = Relay.address(0)
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bound == 0, Darwin.listen(fd, 16) == 0 else { throw BaseError("relay bind") }
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
    }
    listener = fd
    url = "ws://127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
    Thread.detachNewThread { [self] in accepting() }
  }

  static func address(_ port: Int) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port).bigEndian)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return address
  }

  /// Ends every open connection once `path` exists, and sends later ones to `then` if set.
  func dropOnce(at path: String, then: Int?) {
    Thread.detachNewThread { [self] in
      while !isClosed && !FileManager.default.fileExists(atPath: path) { usleep(2_000) }
      lock.lock()
      if let then { target = then }
      for fd in open { shutdown(fd, SHUT_RDWR) }
      lock.unlock()
    }
  }

  private var isClosed: Bool {
    lock.lock()
    defer { lock.unlock() }
    return closed
  }

  private func accepting() {
    while !isClosed {
      var poller = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
      guard poll(&poller, 1, 20) > 0 else { continue }
      let client = accept(listener, nil, nil)
      guard client >= 0 else { continue }
      lock.lock()
      let port = target
      let cutting = cuts.isEmpty ? nil : cuts.removeFirst()
      lock.unlock()
      let up = socket(AF_INET, SOCK_STREAM, 0)
      var address = Relay.address(port)
      let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          connect(up, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      var one: Int32 = 1
      for fd in [client, up] {
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
      }
      lock.lock()
      open.formUnion([client, up])
      lock.unlock()
      guard connected == 0 else {
        end(client, up)
        continue
      }
      Thread.detachNewThread { [self] in
        pump(client, up, cut: cutting?.from == "brain" ? cutting : nil)
      }
      Thread.detachNewThread { [self] in
        pump(up, client, cut: cutting?.from == "hand" ? cutting : nil)
      }
    }
  }

  private func end(_ a: Int32, _ b: Int32) {
    lock.lock()
    for fd in [a, b] { shutdown(fd, SHUT_RDWR) }
    lock.unlock()
  }

  private static func send(_ fd: Int32, _ bytes: ArraySlice<UInt8>) {
    var at = bytes.startIndex
    while at < bytes.endIndex {
      let wrote = bytes[at...].withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
      if wrote <= 0 { return }
      at += wrote
    }
  }

  /// Forwards `from` to `to`: the upgrade head, then whole frames, each counted before it goes
  /// on, so `cut` can end the link at one.
  private func pump(_ from: Int32, _ to: Int32, cut: Cut?) {
    defer { end(from, to) }
    var input: [UInt8] = []
    var upgraded = false
    var index = 0
    var buffer = [UInt8](repeating: 0, count: 64 << 10)
    while true {
      let count = buffer.withUnsafeMutableBufferPointer { read(from, $0.baseAddress, $0.count) }
      if count <= 0 { return }
      guard let cut else {
        Relay.send(to, buffer[0..<count])
        continue
      }
      input += buffer[0..<count]
      if !upgraded {
        guard let end = Relay.headEnd(input) else { continue }
        Relay.send(to, input[0..<end])
        input.removeFirst(end)
        upgraded = true
      }
      while let size = Relay.frameSize(input) {
        if index == cut.frame {
          Relay.send(to, input[0..<cut.passing(size)])
          return
        }
        index += 1
        Relay.send(to, input[0..<size])
        input.removeFirst(size)
      }
    }
  }

  /// The length of the HTTP head through its blank line, once it arrived.
  static func headEnd(_ input: [UInt8]) -> Int? {
    guard input.count >= 4 else { return nil }
    for at in 0...(input.count - 4)
    where input[at] == 13 && input[at + 1] == 10 && input[at + 2] == 13 && input[at + 3] == 10 {
      return at + 4
    }
    return nil
  }

  /// The size of the WebSocket frame that `input` starts with, once all of it arrived.
  static func frameSize(_ input: [UInt8]) -> Int? {
    guard input.count >= 2 else { return nil }
    let short = Int(input[1] & 0x7f)
    let masked = input[1] & 0x80 != 0
    let at = short == 126 ? 4 : (short == 127 ? 10 : 2)
    guard input.count >= at else { return nil }
    let length = (2..<at).reduce(at == 2 ? short : 0) { ($0 << 8) | Int(input[$1]) }
    let size = at + (masked ? 4 : 0) + length
    return input.count >= size ? size : nil
  }

  func close() {
    lock.lock()
    closed = true
    for fd in open { shutdown(fd, SHUT_RDWR) }
    lock.unlock()
    Darwin.close(listener)
  }
}
