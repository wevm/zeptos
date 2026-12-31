import Foundation
import SQLite3
import Testing

@testable import Zeptos

/// The SQLite cases of `bindings/ts/src/Store.test.ts`: a session on `Store.sqlite` resumes from
/// its file in a new client, two stores on one file refuse a second append at the same length,
/// four processes append to one new file at once, and a session or agent tree one binding wrote
/// and was killed during resumes in either binding. The `SqliteSession` executable runs it on this
/// package, and `zig-out/bin/zeptos-store-session` on the Zig SDK, as `test/StoreSession.ts` does
/// for TypeScript.
@Suite(.serialized) struct SQLite {
  static let repository = HandServers.repository

  /// A fresh directory with a database path in it, removed after `body`.
  @ZeptosActor static func withFile(_ body: @ZeptosActor (String) async throws -> Void)
    async throws
  {
    let dir = try HandServers.temporary("zeptos-store-")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    try await body("\(dir)/agent.db")
  }

  /// A store on its own connection to `file`.
  @ZeptosActor static func store(_ file: String) throws -> Store {
    var database: OpaquePointer?
    guard sqlite3_open(file, &database) == SQLITE_OK, let database else {
      throw BaseError("sqlite3_open failed")
    }
    return try Store.sqlite(database)
  }

  /// A child process whose exit the termination handler reports, with its output.
  final class Child: @unchecked Sendable {
    let process = Process()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let lock = NSLock()
    private var status: Int32?

    /// Starts `path` with the test's environment plus `environment`, or with `replacing` in
    /// place of the test's.
    init(
      _ path: String, _ args: [String], cwd: String, environment: [String: String],
      replacing: [String: String]? = nil
    ) throws {
      process.executableURL = URL(fileURLWithPath: path)
      process.arguments = args
      process.currentDirectoryURL = URL(fileURLWithPath: cwd)
      process.environment = (replacing ?? ProcessInfo.processInfo.environment)
        .merging(environment) { $1 }
      process.standardOutput = stdout
      process.standardError = stderr
      process.terminationHandler = { [self] process in
        lock.lock()
        status = process.terminationStatus
        lock.unlock()
      }
      try process.run()
    }

    var exited: Bool { code != nil }

    /// The exit status, once the child exited.
    var code: Int32? {
      lock.lock()
      defer { lock.unlock() }
      return status
    }

    func kill() { Darwin.kill(process.processIdentifier, SIGKILL) }

    /// Waits up to `ms` for the exit, then kills the child, so a hung resume fails its test
    /// without outliving it. Returns the exit status, or nil after the kill, and the output.
    func finish(ms: Int) async throws -> (code: Int32?, stdout: String, stderr: String) {
      // Each read blocks a thread of its own, not one of the cooperative pool's few.
      let out = Task { [stdout] in
        try await HandServers.detached { stdout.fileHandleForReading.readDataToEndOfFile() }
      }
      let err = Task { [stderr] in
        try await HandServers.detached { stderr.fileHandleForReading.readDataToEndOfFile() }
      }
      var waited = 0
      while !exited && waited < ms {
        try await Task.sleep(nanoseconds: 10_000_000)
        waited += 10
      }
      let timedOut = !exited
      if timedOut { kill() }
      let output = String(decoding: try await out.value, as: UTF8.self)
      let errors = String(decoding: try await err.value, as: UTF8.self)
      while !exited { try await Task.sleep(nanoseconds: 10_000_000) }
      return (timedOut ? nil : code, output, errors)
    }
  }

  /// Starts session `s1` on `file` in `binding`'s process, in `cwd`, against the replay server at
  /// `url`, with request `r1` and the prompt `go` unless the arguments name others.
  static func session(
    _ binding: String, file: String, cwd: String, url: String, flags: [String] = [],
    request: (id: String, prompt: String) = ("r1", "go")
  ) throws -> Child {
    let path =
      binding == "zig"
      ? "\(repository)/zig-out/bin/zeptos-store-session"
      : "\(repository)/bindings/swift/.build/debug/SqliteSession"
    return try Child(
      path, flags + [file, "s1", request.id, request.prompt], cwd: cwd,
      environment: ["ZEPTOS_ANTHROPIC_BASE_URL": url])
  }

  /// Polls `condition` every 20 ms for up to `ms`.
  @ZeptosActor static func until(ms: Int = 10_000, _ condition: () async throws -> Bool)
    async throws -> Bool
  {
    for _ in 0..<(ms / 20) {
      if try await condition() { return true }
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    return try await condition()
  }

  /// Whether process `pid` is still alive.
  static func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aSessionResumesFromItsFileInANewClient() async throws {
    try await Self.withFile { file in
      let record = try HandServers.temporary("zeptos-store-rec-")
      defer { try? FileManager.default.removeItem(atPath: record) }
      let mock = try Scenario.Mock(
        fixture: "anthropic/two-turns.json", mode: "replay", record: record)
      let providers = [anthropic(.init(apiKey: "sk-replay", baseUrl: mock.url))]
      let first = try Client.create(.init(providers: providers, store: try Self.store(file)))
      let session = try await first.session.create(.init(id: "s", model: "claude-opus-5-5"))
      let done = try await session.wait(
        requestId: try await session.send(.init(prompt: "hi", requestId: "r0")).requestId)
      #expect(done.result?.ok?.message == "Hello from zeptos.")
      let encoder = JSONEncoder()
      let decoder = JSONDecoder()
      let saved = try encoder.encode(done)
      #expect(try JSON.parse(saved)["request_id"]?.string == "r0")
      #expect(try decoder.decode(Session.Request.self, from: saved) == done)
      let nodes = session.tree().nodes
      #expect(try decoder.decode([Tree.Node].self, from: encoder.encode(nodes)) == nodes)
      // A node as 0.5.12 wrote it, before nodes named their harness, model, and provider.
      let earlier = #"{"depth":1,"id":2,"mode":"background","parent":0,"prompt":"hi","# +
        #""session":"s/2","status":"running"}"#
      let node = try decoder.decode(Tree.Node.self, from: Data(earlier.utf8))
      #expect([node.harness, node.model, node.provider] == ["", "", ""])
      #expect(node.id == 2 && node.parentId == 0 && node.sessionId == "s/2")

      // Compare with the engine's own rows. A matching pair of codecs can both omit a field.
      let rows = try await first.store.read("log/s", 0, 100)
      #expect(!rows.isEmpty)
      for row in rows {
        let event = Event.fromWire(try JSON.parse(row))
        let data = try encoder.encode(event)
        let original = try JSONSerialization.jsonObject(with: Data(row.utf8)) as! NSDictionary
        #expect(try original.isEqual(JSONSerialization.jsonObject(with: data)))
        #expect(try decoder.decode(Event.self, from: data) == event)
      }
      await first.dispose()

      let second = try Client.create(.init(providers: providers, store: try Self.store(file)))
      let resumed = try await second.session.create(.init(id: "s", model: "claude-opus-5-5"))
      let next = try await resumed.wait(
        requestId: try await resumed.send(.init(prompt: "again", requestId: "r1")).requestId)
      #expect(next.result?.ok?.message == "Hello again.")
      await second.dispose()
      mock.close()

      // The resumed session's request carries the first turn, which only the file held.
      let body = try JSON.parse(try Workspaces.recorded(record)[1])
      var texts: [[String]] = []
      if case let .array(messages)? = body["messages"] {
        for message in messages {
          guard case let .array(blocks)? = message["content"] else { continue }
          let wanted = ["again", "Hello from zeptos.", "hi"]
          for block in blocks {
            if let text = block["text"]?.string, wanted.contains(text) {
              texts.append([message["role"]?.string ?? "", text])
            }
          }
        }
      }
      #expect(texts == [["user", "hi"], ["assistant", "Hello from zeptos."], ["user", "again"]])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aSecondStoreOnTheFileRefusesAnAppendAtALengthItNoLongerHas() async throws {
    try await Self.withFile { file in
      let a = try Self.store(file)
      let b = try Self.store(file)
      try await a.append("log/s", 0, ["one", "two"])
      await #expect {
        try await b.append("log/s", 0, ["other"])
      } throws: {
        ($0 as? Store.ConflictError)?.message == #"The scope "log/s" has 2 rows, not 0."#
      }
      try await b.append("log/s", 2, ["three"])
      try await b.append("log/t", 0, ["elsewhere"])
      #expect(try await a.read("log/s", 0, 10) == ["one", "two", "three"])
      #expect(try await a.read("log/s", 1, 1) == ["two"])
      #expect(try await a.read("log/t", 0, 10) == ["elsewhere"])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aStoreOpensOnceAnotherConnectionEndsItsWrite() async throws {
    try await Self.withFile { file in
      var other: OpaquePointer?
      #expect(sqlite3_open(file, &other) == SQLITE_OK)
      #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
      nonisolated(unsafe) let held = other
      // `Store.sqlite` blocks this actor, so a thread ends the write.
      Thread.detachNewThread {
        usleep(300_000)
        sqlite3_exec(held, "COMMIT", nil, nil, nil)
        sqlite3_close(held)
      }
      let store = try Self.store(file)
      try await store.append("log/s", 0, ["one"])
      #expect(try await store.read("log/s", 0, 10) == ["one"])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func fourProcessesOpenOneNewFileAndAppendAtOnceEachWaitingForTheOthers()
    async throws
  {
    try await Self.withFile { file in
      // Each append holds the file's write lock while it commits, so another process's
      // `BEGIN IMMEDIATE` finds it held. Without a busy timeout it throws SQLITE_BUSY at once.
      let scopes = ["log/a", "log/b", "log/c", "log/d"]
      let writers = try scopes.map { scope in
        try Child(
          "\(Self.repository)/bindings/swift/.build/debug/SqliteWriter", [file, scope, "300"],
          cwd: NSTemporaryDirectory(), environment: [:])
      }
      for writer in writers {
        let (code, _, stderr) = try await writer.finish(ms: 20_000)
        #expect(code == 0)
        #expect(stderr == "")
      }
      // The writers left the file in WAL mode, which a plain connection reads before any store.
      var plain: OpaquePointer?
      sqlite3_open(file, &plain)
      var statement: OpaquePointer?
      sqlite3_prepare_v2(plain, "PRAGMA journal_mode", -1, &statement, nil)
      sqlite3_step(statement)
      let mode = String(cString: sqlite3_column_text(statement, 0))
      sqlite3_finalize(statement)
      sqlite3_close(plain)
      #expect(mode == "wal")
      let store = try Self.store(file)
      let rows = (0..<300).map { "row \($0)" }
      for scope in scopes { #expect(try await store.read(scope, 0, 1000) == rows) }
    }
  }

  /// The pairs of a writer and a resumer this suite runs. `Store.test.ts` runs the TypeScript
  /// pairs.
  static let pairs = [("zig", "swift"), ("swift", "zig"), ("swift", "swift")]

  @Test(.timeLimit(.minutes(1)), arguments: pairs)
  @ZeptosActor func aSessionOneBindingWroteAndWasKilledDuringResumesInEither(
    writer: String, resumer: String
  ) async throws {
    try await Self.withFile { file in
      let work = "\((file as NSString).deletingLastPathComponent)/work"
      try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
      let mock = try Scenario.Mock(fixture: "zeptos/crash-pid.json", mode: "replay", record: nil)
      defer { mock.close() }

      // The writer is killed once the Bash call's intent is stored and the command wrote its
      // pid, while `sleep 30` runs.
      let first = try Self.session(writer, file: file, cwd: work, url: mock.url)
      // The store reads the journal while the writer appends from its own process.
      let store = try Self.store(file)
      let count = { try await store.read("journal/s1", 0, 1000).count }
      #expect(try await Self.until { try await count() >= 3 })
      #expect(try await count() == 3)
      let pidFile = "\(work)/pid"
      #expect(try await Self.until { HandPlugins.read(pidFile).hasSuffix("\n") })
      // A pid of 0 or less would name this test's own process group in `kill`.
      let pid = try #require(
        Int32(HandPlugins.read(pidFile).trimmingCharacters(in: .whitespacesAndNewlines)))
      try #require(pid > 0)
      first.kill()
      _ = try await first.finish(ms: 5_000)
      // The command's group dies with its host, before the resume. A group that outlives it is
      // killed, so a failure leaves no process behind.
      let gone = try await Self.until(ms: 2_000) { !Self.alive(pid) }
      if !gone { kill(-pid, SIGKILL) }
      #expect(gone)

      let second = try Self.session(resumer, file: file, cwd: work, url: mock.url)
      let (code, stdout, stderr) = try await second.finish(ms: 20_000)
      #expect(code == 0)
      #expect(stderr == "")
      #expect(
        stdout
          == "tool failed: The host crashed while this tool call ran, so its outcome is unknown. "
          + "Check what it did before you run it again.\ncompleted Done.\n")
      // The interrupted record, the model call's intent and reply, and the finished record.
      #expect(try await count() == 7)
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: pairs)
  @ZeptosActor func anAgentTreeOneBindingWroteAndWasKilledDuringResumesInEither(
    writer: String, resumer: String
  ) async throws {
    try await Self.withFile { file in
      // The root spawns a lead, the lead spawns a worker and naps in Bash, and the worker's Bash
      // call touches `started` and sleeps, where the writer is killed, as in `Tree.test.ts`.
      // After the resume, the worker's completion steers into the lead's second nap.
      let dir = (file as NSString).deletingLastPathComponent
      let work = "\(dir)/work"
      let record = "\(dir)/record"
      for path in [work, record] {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
      }
      let flags = ["--max-depth", "2"]
      let crash = try Scenario.Mock(fixture: "zeptos/agents-crash.json", mode: "script", record: nil)
      let first = try Self.session(
        writer, file: file, cwd: work, url: crash.url, flags: flags, request: ("r1", "ping"))
      #expect(
        try await Self.until(ms: 20_000) {
          FileManager.default.fileExists(atPath: "\(work)/started")
        })
      first.kill()
      _ = try await first.finish(ms: 5_000)
      crash.close()

      let mock = try Scenario.Mock(
        fixture: "zeptos/agents-crash-resume.json", mode: "script", record: record)
      let second = try Self.session(
        resumer, file: file, cwd: work, url: mock.url, flags: flags, request: ("r2", "next"))
      let (code, stdout, stderr) = try await second.finish(ms: 20_000)
      mock.close()

      let bodies = try Workspaces.recorded(record)
      // The most times one request names the agent's completion.
      let naming = { (id: Int) in
        bodies.map {
          $0.components(separatedBy: #"<agent_completion agent_id=\"\#(id)\""#).count - 1
        }.max() ?? 0
      }
      #expect(naming(1) == 1)
      #expect(naming(2) == 1)
      #expect(code == 0)
      #expect(bodies.count == 8)
      #expect(stderr == "")
      #expect(stdout == "completed Next.\ncompleted Done.\n")
    }
  }
}
