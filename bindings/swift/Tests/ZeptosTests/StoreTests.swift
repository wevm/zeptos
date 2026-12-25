import Foundation
import PostgresWire
import SQLite3
import Testing
import Zeptos

@Suite struct StoreHistory {
  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func treeRecoveryKeepsTheCanonicalCursor() async throws {
    try await Self.recoverTree(Store.memory())
    var db: OpaquePointer?
    try #require(sqlite3_open(":memory:", &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    let store = try Store.sqlite(db!)
    try await Self.recoverTree(store)

    // A legacy writer appends the same node again without touching the index.
    let legacy = "INSERT INTO zeptos_rows SELECT scope, 4, row FROM zeptos_rows "
      + "WHERE scope = 'tree/root' AND position = 3 AND EXISTS "
      + "(SELECT 1 FROM zeptos_tree_index WHERE scope = 'tree/root' AND node = -1 AND position = 4)"
    try #require(sqlite3_exec(db, legacy, nil, nil, nil) == SQLITE_OK)
    try #require(sqlite3_changes(db) == 1)
    let snapshot = try #require(store.treeSnapshot)
    let stale = try await snapshot("tree/root")
    #expect(stale.count == 5)
    #expect(stale.rows.count == 3)
    try await store.append("tree/root", 5, stale.rows)
    let mixed = try await snapshot("tree/root")
    #expect(mixed.count == 8)
    #expect(mixed.rows == stale.rows)
    // The indexed prefix still ends at four. Only a full read can cross the gap.
    let check = "UPDATE zeptos_tree_index SET position = position "
      + "WHERE scope = 'tree/root' AND node = -1 AND position = 4"
    try #require(sqlite3_exec(db, check, nil, nil, nil) == SQLITE_OK)
    #expect(sqlite3_changes(db) == 1)
  }

  @ZeptosActor static func recoverTree(_ store: Store) async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "script", record: nil)
    defer { mock.close() }
    let client = try Client.create(.init(
      plugins: [try workspace(.init(root: "."))],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: store))
    let options = Session.CreateOptions(id: "root", maxDepth: 1, orchestration: "direct")
    let session = try await client.session.create(options)
    for name in ["first", "second"] {
      _ = try await session.child.create(requestId: name, mode: .foreground)
    }
    try session.child.close(id: 1)
    try await session.settle()
    let nodes = session.child.list()
    await session.dispose()

    let rows = try await store.read("tree/root", 0, 10)
    try #require(rows.count == 3)
    let snapshot = try #require(store.treeSnapshot)
    let tree = try await snapshot("tree/root")
    #expect(tree.count == 3)
    #expect(tree.rows == [rows[2], rows[1]])
    let resumed = try await client.session.create(options)
    #expect(resumed.child.list() == nodes)
    let next = try await resumed.child.create(requestId: "third", mode: .foreground)
    #expect(next.id == 3)
    #expect(try await store.read("tree/root", 3, 2).count == 1)
    await client.dispose()
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func inspectAfterDisposal() async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "script", record: nil)
    defer { mock.close() }
    let store = Store.memory()
    let client = try Client.create(.init(
      plugins: [try workspace(.init(root: "."))],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: store))
    let session = try await client.session.create(.init(maxDepth: 1))
    let child = try await session.child.create(requestId: "job", prompt: "Say hello.")
    try await session.settle()
    let before = try await session.child.history(id: child.id)
    _ = try await session.child.send(id: child.id, prompt: "Again.", requestId: "go")
    try await session.settle()
    let live = try await session.child.history(id: child.id, after: before.next)
    await client.dispose()

    let page = try await Store.history(store, sessionId: child.sessionId, after: before.next, limit: 1)
    #expect(page.events.first?.requestId == "go")
    #expect(page.next == before.next + 1)
    #expect(page.hasMore)
    #expect(!page.partial)
    let tail = try await Store.history(store, sessionId: child.sessionId, after: page.next)
    #expect(page.events + tail.events == live.events)
    #expect(tail.next == live.next)
    try await store.append("partial/\(child.sessionId)", 0, ["true"])
    let end = try await Store.history(store, sessionId: child.sessionId, after: tail.next)
    #expect(end.partial)
    #expect(end.events.isEmpty)
    #expect(end.next == tail.next)
    #expect(mock.refused.isEmpty)
  }
}

/// The cases of `describe('postgres')` in `bindings/ts/src/Store.test.ts`, on the same server
/// (`ZEPTOS_POSTGRES_URL`) and the same fixture, through `PostgresWire` where TypeScript uses `pg`.
@Suite(.serialized) struct Postgres {
  @Test(.timeLimit(.minutes(1)))
  func treeRecoveryKeepsTheCanonicalCursor() async throws {
    try await withDatabase { pool in
      try await StoreHistory.recoverTree(Store.postgres(try pool()))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSessionResumesFromTheDatabaseInANewClient() async throws {
    try await withDatabase { pool in
      let mock = try Scenario.Mock(fixture: "anthropic/two-turns.json", mode: "replay", record: nil)
      defer { mock.close() }
      let providers = [anthropic(.init(apiKey: "sk-replay", baseUrl: mock.url))]
      let options = Session.CreateOptions(id: "s", model: "claude-opus-5-5", orchestration: "direct")
      let first = try await Client.create(
        .init(providers: providers, store: await Store.postgres(try pool())))
      let session = try await first.session.create(options)
      _ = try await session.wait(
        requestId: try await session.send(.init(prompt: "hi", requestId: "r0")).requestId)
      await first.dispose()

      let second = try await Client.create(
        .init(providers: providers, store: await Store.postgres(try pool())))
      let resumed = try await second.session.create(options)
      let next = try await resumed.wait(
        requestId: try await resumed.send(.init(prompt: "again", requestId: "r1")).requestId)
      #expect(next.result?.ok?.message == "Hello again.")
      await second.dispose()
      #expect(mock.refused.isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func eightStoresCreateTheTableOnceAndOneOfEightRacingAppendsWins() async throws {
    try await withDatabase { pool in
      var stores: [Store] = []
      for _ in 0..<8 { stores.append(await Store.postgres(try pool())) }
      // The schema races first, then the appends race on a table that exists.
      let created = await outcomes(stores) { store, _ in _ = try await store.read("log/s", 0, 1) }
      #expect(created == Array(repeating: "fulfilled", count: 8))
      let appended = await outcomes(stores) { store, i in
        try await store.append("log/s", 0, ["from \(i)"])
      }
      #expect(appended.filter { $0 == "fulfilled" }.count == 1)
      for outcome in appended where outcome != "fulfilled" {
        #expect(outcome == "Store.ConflictError: The scope \"log/s\" has 1 rows, not 0.")
      }

      let (a, b) = (stores[0], stores[1])
      try await b.append("log/s", 1, ["two", "three"])
      try await a.append("log/t", 0, ["elsewhere"])
      let winner = try await a.read("log/s", 0, 1)
      #expect(try await b.read("log/s", 0, 10) == winner + ["two", "three"])
      #expect(try await b.read("log/s", 1, 1) == ["two"])
      #expect(try await b.read("log/t", 0, 10) == ["elsewhere"])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anAppendThatWaitedForAnotherWriterConflictsUnderRepeatableRead() async throws {
    try await withDatabase { pool in
      let holder = try pool()
      let control = try await holder.connect()
      let name = try await control.query("SELECT current_database() AS name", [])[0]["name"] ?? ""
      _ = try await control.query(
        "ALTER DATABASE \(name) SET default_transaction_isolation = 'repeatable read'", [])
      // The store's pool connects after the change, so its append starts under the new default.
      let store = await Store.postgres(try pool())
      try await store.append("log/s", 0, ["first"])

      // Another writer holds the scope's lock while the store's append waits for it, then
      // commits a row. Under the database's default, the waiting append would read the length
      // from a snapshot taken before that commit, and insert a duplicate position.
      let other = try await holder.connect()
      _ = try await other.query("BEGIN", [])
      _ = try await other.query("SELECT pg_advisory_xact_lock(hashtext('log/s'))", [])
      let appending = Task { @ZeptosActor in
        do {
          try await store.append("log/s", 1, ["late"])
          return "appended"
        } catch let error as any ZeptosError {
          return "\(error.name): \(error.shortMessage)"
        } catch { return "\(error)" }
      }
      var waiting = 0
      for _ in 0..<500 where waiting != 1 {
        let rows = try await control.query(
          "SELECT COUNT(*) AS n FROM pg_locks WHERE NOT granted", [])
        waiting = Int(rows.first?["n"] ?? "") ?? 0
        if waiting != 1 { try await Task.sleep(for: .milliseconds(10)) }
      }
      #expect(waiting == 1)
      _ = try await other.query(
        "INSERT INTO zeptos_rows (scope, position, row) VALUES ('log/s', 1, 'won')", [])
      _ = try await other.query("COMMIT", [])
      await other.release()
      await control.release()

      #expect(await appending.value == "Store.ConflictError: The scope \"log/s\" has 2 rows, not 1.")
      #expect(try await store.read("log/s", 0, 10) == ["first", "won"])
    }
  }

  /// Runs `body` on each store at once, and returns `fulfilled` or the error of each, in order.
  func outcomes(_ stores: [Store], _ body: @escaping @Sendable (Store, Int) async throws -> Void)
    async -> [String]
  {
    await withTaskGroup(of: (Int, String).self) { group in
      for (i, store) in stores.enumerated() {
        group.addTask {
          do {
            try await body(store, i)
            return (i, "fulfilled")
          } catch let error as any ZeptosError {
            return (i, "\(error.name): \(error.shortMessage)")
          } catch { return (i, "\(error)") }
        }
      }
      var all = Array(repeating: "", count: stores.count)
      for await (i, outcome) in group { all[i] = outcome }
      return all
    }
  }

  /// Runs `body` on a new database of the `ZEPTOS_POSTGRES_URL` server, with a factory of pools on
  /// it, and drops the database after.
  func withDatabase(_ body: (() throws -> PostgresPool) async throws -> Void) async throws {
    guard let url = ProcessInfo.processInfo.environment["ZEPTOS_POSTGRES_URL"] else {
      Issue.record("Set ZEPTOS_POSTGRES_URL to a Postgres server the suite may create databases on.")
      return
    }
    let name = "zeptos_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let admin = try PostgresPool(url)
    let control = try await admin.connect()
    _ = try await control.query("CREATE DATABASE \(name)", [])
    var parts = URLComponents(string: url)!
    parts.path = "/\(name)"
    let database = parts.string!
    let pools = Pools()
    do {
      try await body {
        let pool = try PostgresPool(database)
        pools.add(pool)
        return pool
      }
    } catch {
      pools.end()
      _ = try? await control.query("DROP DATABASE \(name)", [])
      admin.end()
      throw error
    }
    pools.end()
    _ = try await control.query("DROP DATABASE \(name)", [])
    admin.end()
  }

  /// The pools one test opened, which it ends before it drops the database.
  final class Pools: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [PostgresPool] = []

    func add(_ pool: PostgresPool) {
      lock.lock()
      all.append(pool)
      lock.unlock()
    }

    func end() {
      lock.lock()
      let ending = all
      lock.unlock()
      for pool in ending { pool.end() }
    }
  }
}
