import Foundation
import PostgresWire
import SQLite3
import Testing
import Zeptos

@Suite struct InboxFencing {
  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func memoryAndSQLiteRejectStaleWrites() async throws {
    try await Self.takeover(Store.memory())
    var database: OpaquePointer?
    try #require(sqlite3_open(":memory:", &database) == SQLITE_OK)
    defer { sqlite3_close(database) }
    try await Self.takeover(Store.sqlite(database!))
  }

  @Test(.timeLimit(.minutes(1)))
  func postgresRejectsStaleWrites() async throws {
    try await Postgres().withDatabase { pool in
      try await Self.takeover(Store.postgres(try pool()))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func stopsItsCallBeforeTheLeaseEndsAlthoughTheStoreNeverAnswers() async throws {
    let work = "\(NSTemporaryDirectory())zeptos-inbox-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: work) }
    let mock = try Scenario.Mock(fixture: "zeptos/crash-pid.json", mode: "script", record: nil)
    defer { mock.close() }
    let memory = Store.memory()
    let append = try #require(memory.appendFenced)
    let network = Network()
    let store = Store.from(
      append: {
        try await network.reach()
        try await memory.append($0, $1, $2)
      },
      appendFenced: {
        try await network.reach()
        try await append($0, $1, $2, $3)
      },
      read: {
        try await network.reach()
        return try await memory.read($0, $1, $2)
      })
    let client = try Client.create(.init(
      plugins: [try workspace(.init(root: work))],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: store))
    let leaseMs = 2000
    let session = try await client.session.create(
      .init(
        id: "s1", inbox: true, leaseMs: leaseMs, model: "custom-claude", orchestration: "direct"))
    _ = try await session.send(.init(prompt: "go", requestId: "r1"))
    // `echo $$ > pid; sleep 30`.
    let pidFile = "\(work)/pid"
    #expect(try await SQLite.until { HandPlugins.read(pidFile).hasSuffix("\n") })
    let pid = try #require(
      Int32(HandPlugins.read(pidFile).trimmingCharacters(in: .whitespacesAndNewlines)))
    try #require(pid > 0)
    network.down = true
    // Another process may take the lease this long after its last row.
    let gone = try await SQLite.until(ms: leaseMs) { !SQLite.alive(pid) }
    if !gone { kill(-pid, SIGKILL) }
    #expect(gone)
    await client.dispose()
  }

  /// A network that swallows each call once it is down, and fails it after 20 s.
  @ZeptosActor private final class Network {
    var down = false

    func reach() async throws {
      if !down { return }
      try await Task.sleep(nanoseconds: 20_000_000_000)
      throw CancellationError()
    }
  }

  @ZeptosActor private static func takeover(_ store: Store) async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "script", record: nil)
    defer { mock.close() }
    let append = try #require(store.appendFenced)
    for id in ["root", "parent", "released"] {
      let inbox = "inbox/\(id)"
      let target = id == "root" ? "journal/" : "child/"
      let successor = #"{"lease":"successor","until":4102444800000,"open":[]}"#
      // Commit the takeover after the host checks its term but before the store takes its lock.
      let racing = Store.from(append: store.append, appendFenced: { scope, expected, rows, fence in
        if scope.hasPrefix(target) && expected == 0 {
          let release = #"{"lease":"\#(fence.owner)","until":0,"open":[]}"#
          try await store.append(inbox, 2, [id == "released" ? release : successor])
        }
        try await append(scope, expected, rows, fence)
      }, read: store.read)
      let client = try Client.create(.init(
        plugins: [try workspace(.init(root: "."))],
        providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: racing))
      let session = try await client.session.create(.init(id: id, maxDepth: 1))
      // A non-lease row must not hide the current owner from a valid tree append.
      try await store.append(inbox, 1, [#"{"withdraw":1}"#])
      let chat = try await session.child.create(requestId: "chat", mode: .foreground)
      do {
        if id == "root" {
          _ = try await session.send(.init(prompt: "Never run.", requestId: "late"))
          try await session.settle()
        } else {
          _ = try await session.child.send(id: chat.id, prompt: "Never run.", requestId: "late")
        }
        Issue.record("The old owner accepted a write after takeover.")
      } catch is Session.ClosedError {}
      await client.dispose()
      let tail = try await store.read(inbox, 2, 2)
      #expect(tail.count == 1)
      if id != "released" { #expect(tail == [successor]) }
      for scope in ["journal/\(id)", "child/\(chat.sessionId)", "journal/\(chat.sessionId)"] {
        #expect(try await store.read(scope, 0, 1).isEmpty)
      }
    }
    #expect(mock.refused.isEmpty)
  }
}

/// The cross-process case of `describe('send')` in `bindings/ts/src/Inbox.test.ts`: on one SQLite
/// file, a message to an owner that died holding its lease is `withdrawn`. The in-process cases
/// run on every binding as the `inbox-*` differential cases.
@Suite struct InboxProcesses {
  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aMessageToAnOwnerThatDiedHoldingItsLeaseIsWithdrawn() async throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("zeptos-inbox-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("store.db").path
    let mock = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "replay", record: nil)
    defer { mock.close() }

    let child = Process()
    child.executableURL = Scenario.root.appendingPathComponent(
      "bindings/swift/.build/debug/InboxOwner")
    child.arguments = [file, "600"]
    child.environment = ProcessInfo.processInfo.environment.merging(["REPLAY_URL": mock.url]) {
      $1
    }
    let output = Pipe()
    child.standardOutput = output
    try child.run()
    defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
    // A child that stalls before `ready` is killed after 10 s, which ends its stdout and the read.
    let pid = child.processIdentifier
    let line = await withTaskGroup(of: String?.self) { group in
      group.addTask {
        await withCheckedContinuation { continuation in
          output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            handle.readabilityHandler = nil
            continuation.resume(returning: String(decoding: data, as: UTF8.self))
          }
        }
      }
      group.addTask {
        try? await Task.sleep(nanoseconds: 10_000_000_000)
        if !Task.isCancelled { kill(pid, SIGKILL) }
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
    try #require(line == "ready\n")

    var database: OpaquePointer?
    #expect(sqlite3_open(file, &database) == SQLITE_OK)
    defer { sqlite3_close(database) }
    let store = try await Store.sqlite(database!)
    let client = try await Client.create(
      .init(providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: store))

    #expect(
      try await client.inbox.send(.init(prompt: "ping", requestId: "r1", sessionId: "s1"))
        == "queued")
    // The owner runs it to its end in its own process.
    var completed = false
    for _ in 0..<500 where !completed {
      completed = try await store.read("log/s1", 0, 1000).contains {
        $0.contains(#""run.completed""#)
      }
      if !completed { try await Task.sleep(nanoseconds: 20_000_000) }
    }
    #expect(completed)

    // The owner dies without releasing, so its lease ends within 600 ms.
    kill(child.processIdentifier, SIGKILL)
    while child.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
    let started = Date()
    #expect(
      try await client.inbox.send(.init(prompt: "ping", requestId: "r2", sessionId: "s1"))
        == "withdrawn")
    #expect(Date().timeIntervalSince(started) < 2)
    // The lease is free, so this process takes it.
    let session = try await client.session.create(.init(id: "s1", inbox: true))
    await session.dispose()
    await client.dispose()
  }
}

/// `cancel, steer, and move reach the session that holds the lease` in
/// `bindings/ts/src/Inbox.test.ts`.
@Suite struct InboxCommands {
  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func cancelSteerAndMoveReachTheOwnerWithItsAnswers() async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "replay", record: nil)
    defer { mock.close() }
    let store = Store.memory()
    let providers = [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))]
    let owner = try Client.create(.init(providers: providers, store: store))
    let sender = try Client.create(.init(providers: providers, store: store))

    // Before an owner, nothing is queued.
    #expect(try await sender.inbox.cancel(.init(requestId: "r2", sessionId: "s1")) == "unowned")
    let session = try await owner.session.create(.init(id: "s1", inbox: true))
    #expect(
      try await sender.inbox.send(.init(prompt: "ping", requestId: "r2", sessionId: "s1"))
        == "queued")
    _ = try await session.wait(requestId: "r2")
    // The owner answers for a request it no longer has queued or running.
    #expect(try await sender.inbox.cancel(.init(requestId: "r3", sessionId: "s1")) == "not-queued")
    let steered = try await sender.inbox.steer(.init(requestId: "r3", sessionId: "s1"))
    #expect(steered == "not-queued" || steered == "not-running")
    #expect(
      try await sender.inbox.move(.init(before: "r2", requestId: "r3", sessionId: "s1"))
        == "not-queued")
    await owner.dispose()
    await sender.dispose()
  }
}
