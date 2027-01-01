import Foundation
import SQLite3

/// Where sessions keep their logs, as `Store` in TypeScript: append-only scopes of text rows.
/// `append` writes rows at `expected`, the scope's length, and throws `Store.ConflictError` when
/// another writer appended first. `read` returns at most `limit` rows from position `from`.
public struct Store: Sendable {
  /// The immutable lease identity for writes to a root and all its children.
  public struct Fence: Sendable {
    /// The root inbox scope.
    public let scope: String
    /// The random id that took the lease, unchanged across renewals.
    public let owner: String

    /// Binds the acquisition id to its root inbox.
    public init(owner: String, scope: String) {
      self.owner = owner
      self.scope = scope
    }

    /// Check the latest lease row inside the append transaction. Zero releases the lease.
    public func check(_ row: String?) throws {
      guard let row, let lease = try? JSON.parse(row), lease["lease"] == .string(owner),
        let until = lease["until"]?.number, until > 0
      else { throw FenceError() }
    }
  }

  /// An append no longer belongs to the latest lease.
  public struct FenceError: ZeptosError {
    public let name = "Store.FenceError"
    public let shortMessage = "The session no longer holds the inbox lease."

    /// Reports a lost fence from a custom store.
    public init() {}
  }

  /// Appends `rows` to `scope` at position `expected`.
  public let append: @ZeptosActor @Sendable (String, Int, [String]) async throws -> Void
  /// Checks the inbox fence and appends in one transaction, when the store supports it.
  public let appendFenced: AppendFenced?
  /// The target scope, expected position, rows and root inbox fence.
  public typealias AppendFenced = @ZeptosActor @Sendable (String, Int, [String], Fence) async throws
    -> Void
  /// Passes on the rows of a scope from a position on, in order, until the signal aborts or the
  /// connection ends, for a store that reports each row that lands. A batch without rows says that
  /// the connection stands. @default nil, so zeptos reads the scope every 100 ms
  public let follow: Follow?
  /// The scope, the position to start at, what ends it, and what hears each batch.
  public typealias Follow = @ZeptosActor @Sendable (
    String, Int, AbortSignal, @ZeptosActor ([String]) async throws -> Void
  ) async throws -> Void
  /// The longest row the store takes. A session refuses a prompt whose files make a longer one,
  /// where the append would close the session. @default nil, so any length
  public let maxRowBytes: Int?
  /// Reads at most `limit` rows of `scope` from position `from`.
  public let read: @ZeptosActor @Sendable (String, Int, Int) async throws -> [String]
  /// Queues a command in a session's inbox on the server, which writes the row, and returns the
  /// row's position plus one, or nil when the inbox is full. The last argument counts the inbox's
  /// rows the sender read: a prompt whose request stands past them is not queued again.
  public let send: Send?
  /// The session id, the command, and the rows read.
  public typealias Send = @ZeptosActor @Sendable (String, String, Int?) async throws -> Int?
  /// The store for one session's scopes and those of its agents, when it needs the session's name.
  public let session: (@ZeptosActor @Sendable (String) -> Store)?
  /// Reads the latest row per node at the canonical log length.
  public let treeSnapshot: ReadTree?
  /// Asks the server to run a session that no process runs.
  public let wake: (@ZeptosActor @Sendable (String) async throws -> Void)?
  /// A snapshot reader for a single tree scope.
  public typealias ReadTree = @ZeptosActor @Sendable (String) async throws -> TreeSnapshot

  /// A projection of the tree log in node order.
  public struct TreeSnapshot: Sendable {
    /// The next append position in the original log, not the number of nodes.
    public let count: Int
    /// The latest canonical row of each node, in ascending node order.
    public let rows: [String]

    /// Pairs the projection with the length it covers.
    public init(count: Int, rows: [String]) {
      self.count = count
      self.rows = rows
    }
  }

  /// Custom stores can supply a transactional append alongside the ordinary operations.
  public static func from(
    append: @escaping @ZeptosActor @Sendable (String, Int, [String]) async throws -> Void,
    appendFenced: AppendFenced? = nil, follow: Follow? = nil, maxRowBytes: Int? = nil,
    read: @escaping @ZeptosActor @Sendable (String, Int, Int) async throws -> [String],
    send: Send? = nil, session: (@ZeptosActor @Sendable (String) -> Store)? = nil,
    treeSnapshot: ReadTree? = nil,
    wake: (@ZeptosActor @Sendable (String) async throws -> Void)? = nil
  ) -> Store {
    Store(
      append: append, appendFenced: appendFenced, follow: follow, maxRowBytes: maxRowBytes,
      read: read, send: send, session: session, treeSnapshot: treeSnapshot, wake: wake)
  }

  /// Only the session uses this view. The inbox keeps the original store for lease changes.
  func scoped(_ fence: Fence?) -> Store {
    guard let fence, let appendFenced else { return self }
    return Store.from(append: { try await appendFenced($0, $1, $2, fence) },
      maxRowBytes: maxRowBytes, read: read, treeSnapshot: treeSnapshot)
  }

  private static func builtIn(
    append: @escaping @ZeptosActor @Sendable (String, Int, [String], Fence?) async throws -> Void,
    read: @escaping @ZeptosActor @Sendable (String, Int, Int) async throws -> [String],
    treeSnapshot: @escaping @ZeptosActor @Sendable (String) async throws -> TreeSnapshot?
  ) -> Store {
    let raw = from(append: { try await append($0, $1, $2, nil) }, read: read)
    return from(append: raw.append, appendFenced: { try await append($0, $1, $2, $3) }, read: read,
      treeSnapshot: { scope in
        if let indexed = try await treeSnapshot(scope) { return indexed }
        // A legacy writer can leave a gap. Never advance the sentinel over it.
        let rows = try await Session.readAll(raw, scope)
        var latest: [UInt32: String] = [:]
        for row in rows {
          guard let node = treeNode(row) else {
            throw BaseError("The saved agent tree is corrupt.")
          }
          latest[node] = row
        }
        let ordered = latest.sorted { $0.key < $1.key }.map { $0.value }
        return TreeSnapshot(count: rows.count, rows: ordered)
      })
  }

  // SQLite and Postgres both accept numbered dollar parameters. Node -1 commits the length last.
  private static let treeTable = "CREATE TABLE IF NOT EXISTS zeptos_tree_index ("
    + "scope TEXT NOT NULL, node INTEGER NOT NULL, position INTEGER NOT NULL, "
    + "PRIMARY KEY (scope, node))"
  private static let treeUpsert = "INSERT INTO zeptos_tree_index (scope, node, position) "
    + "SELECT $1, $2, $3 WHERE $4 = 0 OR EXISTS (SELECT 1 FROM zeptos_tree_index "
    + "WHERE scope = $1 AND node = -1 AND position = $4) "
    + "ON CONFLICT (scope, node) DO UPDATE SET position = excluded.position"
  private static let treeQuery = "SELECT CASE WHEN i.node = -1 THEN CAST(i.position AS TEXT) "
    + "ELSE r.row END AS value FROM zeptos_tree_index i LEFT JOIN zeptos_rows r "
    + "ON r.scope = i.scope AND r.position = i.position WHERE i.scope = $1 AND "
    + "(SELECT position FROM zeptos_tree_index WHERE scope = $1 AND node = -1) = "
    + "(SELECT MAX(position) + 1 FROM zeptos_rows WHERE scope = $1) ORDER BY i.node"

  private static func treeNode(_ row: String) -> UInt32? {
    guard let record = try? JSON.parse(row), let value = record["node"]?.number else { return nil }
    return UInt32(exactly: value)
  }

  /// Skip the entire batch on an invalid node. The stale length forces full recovery.
  private static func positions(_ scope: String, _ expected: Int, _ rows: [String])
    -> [(Int, Int)]
  {
    guard scope.hasPrefix("tree/"), !rows.isEmpty, expected <= Int(Int32.max) - rows.count
    else { return [] }
    var updates: [(Int, Int)] = []
    for (offset, row) in rows.enumerated() {
      guard let node = treeNode(row), node <= Int32.max else { return [] }
      updates.append((Int(node), expected + offset))
    }
    updates.append((-1, expected + rows.count))
    return updates
  }

  private static func snapshot(_ values: [String]) -> TreeSnapshot? {
    guard let first = values.first, let count = Int(first) else { return nil }
    return TreeSnapshot(count: count, rows: Array(values.dropFirst()))
  }

  /// Reads committed root or child events without opening a session or taking its lease.
  @ZeptosActor public static func history(
    _ store: Store, sessionId: String, after: Int = 0, limit: Int = 100
  ) async throws -> Session.History {
    try await store.page(sessionId, after, limit, child: nil, partial: nil)
  }

  @ZeptosActor func page(_ id: String, _ after: Int, _ limit: Int, child: Bool?, partial: Bool?)
    async throws -> Session.History
  {
    guard after >= 0 else {
      throw Session.InvalidOptionError(option: "after", reason: "needs a nonnegative integer")
    }
    guard (1...500).contains(limit) else {
      throw Session.InvalidOptionError(option: "limit", reason: "needs an integer from 1 to 500")
    }
    let rows = try await read("log/\(id)", after, limit + 1)
    // A root may use the prefix verbatim. Only a named child prompt has an admission.
    let mapChild: Bool
    if let child { mapChild = child }
    else { mapChild = try await read("child/\(id)", 0, 1).count > 0 }
    let incomplete: Bool
    if let partial { incomplete = partial }
    else { incomplete = try await read("partial/\(id)", 0, 1).count > 0 }
    let events = try rows.prefix(limit).map { row in
      let wire = try JSON.parse(row)
      return mapChild ? ChildLog.event(wire) : Event.fromWire(wire)
    }
    return Session.History(events: events, hasMore: rows.count > limit, next: after + events.count,
      partial: incomplete)
  }

  /// A store in this process's memory, which ends with it.
  @ZeptosActor public static func memory() -> Store {
    let scopes = MemoryScopes()
    return builtIn(
      append: { scope, expected, rows, fence in
        if let fence {
          try fence.check(scopes.rows[fence.scope]?.last { $0.hasPrefix(#"{"lease":"#) })
        }
        let actual = scopes.rows[scope]?.count ?? 0
        if actual != expected {
          throw ConflictError(actual: actual, expected: expected, scope: scope)
        }
        if expected == 0 || scopes.index[scope]?[-1] == expected {
          for (node, position) in positions(scope, expected, rows) {
            scopes.index[scope, default: [:]][node] = position
          }
        }
        scopes.rows[scope, default: []] += rows
      },
      read: { scope, from, limit in
        let rows = scopes.rows[scope] ?? []
        guard from < rows.count else { return [] }
        return Array(rows[from..<min(rows.count, from + limit)])
      },
      treeSnapshot: { scope in
        guard let index = scopes.index[scope], let rows = scopes.rows[scope],
          index[-1] == rows.count
        else { return nil }
        let latest = index.sorted { $0.key < $1.key }.dropFirst().map { rows[$0.value] }
        return TreeSnapshot(count: rows.count, rows: latest)
      })
  }

  /// A store in a SQLite database the caller opened with the system's SQLite, as `Store.sqlite`
  /// takes a `node:sqlite` database. It sets a 5,000 ms busy timeout and WAL mode, as the Zig
  /// SDK's store does (`bindings/zig/sdk/sqlite3.zig`), and creates the `zeptos_rows` table.
  @ZeptosActor public static func sqlite(_ database: OpaquePointer) throws -> Store {
    let db = SQLiteDatabase(handle: database)
    try db.exec("PRAGMA busy_timeout = 5000")
    // SQLite refuses the switch to WAL at once while another process writes or switches, and skips
    // the busy timeout. `BEGIN IMMEDIATE` does wait, so each new attempt first waits there.
    for attempt in 1... {
      do {
        try db.exec("PRAGMA journal_mode = WAL")
        break
      } catch let error as SQLiteError where error.code == SQLITE_BUSY && attempt < 64 {
        try db.exec("BEGIN IMMEDIATE")
        try db.exec("COMMIT")
      }
    }
    try db.exec(
      "CREATE TABLE IF NOT EXISTS zeptos_rows (scope TEXT NOT NULL, position INTEGER NOT NULL, "
        + "row TEXT NOT NULL, PRIMARY KEY (scope, position)) WITHOUT ROWID")
    try db.exec(treeTable)
    return builtIn(
      append: { scope, expected, rows, fence in
        try db.exec("BEGIN IMMEDIATE")
        do {
          if let fence {
            try fence.check(db.query(
              "SELECT row FROM zeptos_rows WHERE scope = ? AND substr(row, 1, 9) = '{\"lease\":' "
                + "ORDER BY position DESC LIMIT 1", [.text(fence.scope)]).first)
          }
          let actual = try db.query(
            "SELECT COALESCE(MAX(position) + 1, 0) FROM zeptos_rows WHERE scope = ?", [.text(scope)]
          ).first.flatMap { Int($0) } ?? 0
          if actual != expected {
            throw ConflictError(actual: actual, expected: expected, scope: scope)
          }
          for (i, row) in rows.enumerated() {
            _ = try db.query(
              "INSERT INTO zeptos_rows (scope, position, row) VALUES (?, ?, ?)",
              [.text(scope), .int(expected + i), .text(row)])
          }
          for (node, position) in positions(scope, expected, rows) {
            _ = try db.query(treeUpsert, [.text(scope), .int(node), .int(position), .int(expected)])
          }
          try db.exec("COMMIT")
        } catch {
          try? db.exec("ROLLBACK")
          throw error
        }
      },
      read: { scope, from, limit in
        try db.query(
          "SELECT row FROM zeptos_rows WHERE scope = ? AND position >= ? ORDER BY position LIMIT ?",
          [.text(scope), .int(from), .int(limit)])
      },
      treeSnapshot: { scope in snapshot(try db.query(treeQuery, [.text(scope)])) })
  }

  /// Create both tables under the same lock, including on a database with only the log.
  @ZeptosActor private static func prepare(_ client: Postgres.Client) async throws {
    let found = try await client.query(
      "SELECT to_regclass('zeptos_rows') IS NOT NULL AND "
        + "to_regclass('zeptos_tree_index') IS NOT NULL AS found", [])
    if found.first?["found"] == "true" || found.first?["found"] == "t" { return }
    _ = try await client.query("BEGIN", [])
    do {
      _ = try await client.query("SELECT pg_advisory_xact_lock(hashtext('zeptos_rows'))", [])
      _ = try await client.query(
        "CREATE TABLE IF NOT EXISTS zeptos_rows (scope TEXT NOT NULL, position BIGINT NOT NULL, "
          + "row TEXT NOT NULL, PRIMARY KEY (scope, position))", [])
      _ = try await client.query(treeTable, [])
      _ = try await client.query("COMMIT", [])
    } catch {
      _ = try? await client.query("ROLLBACK", [])
      throw error
    }
  }

  /// A store in Postgres through a pool the caller supplies. Each append locks its scope.
  @ZeptosActor public static func postgres(_ pool: Postgres.Pool) -> Store {
    let ready = PostgresReady()
    func using<Value: Sendable>(_ body: (Postgres.Client) async throws -> Value) async throws -> Value {
      let client = try await pool.connect()
      defer { client.release() }
      return try await body(client)
    }
    func schema() async throws {
      if ready.done { return }
      try await using { try await prepare($0) }
      ready.done = true
    }
    return builtIn(
      append: { scope, expected, rows, fence in
        try await schema()
        try await using { client in
          _ = try await client.query("BEGIN ISOLATION LEVEL READ COMMITTED", [])
          do {
            if let fence { try await lockInbox(client, fence) }
            _ = try await client.query("SELECT pg_advisory_xact_lock(hashtext($1))", [.text(scope)])
            let result = try await client.query(
              "SELECT COALESCE(MAX(position) + 1, 0) AS length FROM zeptos_rows WHERE scope = $1",
              [.text(scope)])
            let actual = Int(result.first?["length"] ?? "") ?? 0
            if actual != expected {
              throw ConflictError(actual: actual, expected: expected, scope: scope)
            }
            for (i, row) in rows.enumerated() {
              _ = try await client.query(
                "INSERT INTO zeptos_rows (scope, position, row) VALUES ($1, $2, $3)",
                [.text(scope), .int(expected + i), .text(row)])
            }
            for (node, position) in positions(scope, expected, rows) {
              _ = try await client.query(treeUpsert,
                [.text(scope), .int(node), .int(position), .int(expected)])
            }
            _ = try await client.query("COMMIT", [])
          } catch {
            _ = try? await client.query("ROLLBACK", [])
            throw error
          }
        }
      },
      read: { scope, from, limit in
        try await schema()
        return try await using { client in
          try await client.query(
            "SELECT row FROM zeptos_rows WHERE scope = $1 AND position >= $2 ORDER BY position "
              + "LIMIT $3", [.text(scope), .int(from), .int(limit)]
          ).map { $0["row"] ?? "" }
        }
      },
      treeSnapshot: { scope in
        try await schema()
        return try await using { client in
          let result = try await client.query(treeQuery, [.text(scope)])
          return snapshot(result.map { $0["value"] ?? "" })
        }
      })
  }

  /// Lock the inbox before the target. A separate statement reads the winner after a wait.
  @ZeptosActor private static func lockInbox(_ client: Postgres.Client, _ fence: Fence)
    async throws
  {
    _ = try await client.query("SELECT pg_advisory_xact_lock(hashtext($1))", [.text(fence.scope)])
    let rows = try await client.query(
      "SELECT row FROM zeptos_rows WHERE scope = $1 AND left(row, 9) = '{\"lease\":' "
        + "ORDER BY position DESC LIMIT 1", [.text(fence.scope)])
    try fence.check(rows.first?["row"])
  }

  /// Types of `postgres`.
  public enum Postgres {
    /// A query parameter.
    public enum Value: Sendable {
      case int(Int)
      case text(String)
    }

    /// The pool `postgres` takes, which a Postgres client library adapts.
    public protocol Pool: Sendable {
      /// A client from the pool.
      @ZeptosActor func connect() async throws -> Client
    }

    /// A pooled client.
    public protocol Client: Sendable {
      /// Runs `text` with `values` and returns each row's columns as text.
      @ZeptosActor func query(_ text: String, _ values: [Value]) async throws -> [[String: String]]
      /// Returns the client to the pool.
      @ZeptosActor func release()
    }
  }

  /// What `append` throws when the scope's length is not `expected`.
  public struct ConflictError: ZeptosError {
    public let name = "Store.ConflictError"
    public let shortMessage: String

    /// The error for `scope`, which has `actual` rows where the writer expected `expected`.
    public init(actual: Int, expected: Int, scope: String) {
      shortMessage = "The scope \"\(scope)\" has \(actual) rows, not \(expected)."
    }
  }
}

@ZeptosActor private final class MemoryScopes {
  var index: [String: [Int: Int]] = [:]
  var rows: [String: [String]] = [:]
}

@ZeptosActor private final class PostgresReady {
  var done = false
}

/// A SQLite error code and its message.
struct SQLiteError: Error, CustomStringConvertible {
  let code: Int32
  let message: String
  var description: String { message }
}

/// The system SQLite's C API over one open database.
@ZeptosActor final class SQLiteDatabase {
  enum Param {
    case int(Int)
    case text(String)
  }

  let handle: OpaquePointer

  init(handle: OpaquePointer) { self.handle = handle }

  private func fail(_ code: Int32) -> SQLiteError {
    SQLiteError(code: code, message: String(cString: sqlite3_errmsg(handle)))
  }

  func exec(_ sql: String) throws {
    let code = sqlite3_exec(handle, sql, nil, nil, nil)
    if code != SQLITE_OK { throw fail(code) }
  }

  /// Runs `sql` with `params` and returns the first column of each row as text.
  func query(_ sql: String, _ params: [Param]) throws -> [String] {
    var statement: OpaquePointer?
    let prepared = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
    if prepared != SQLITE_OK { throw fail(prepared) }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (index, param) in params.enumerated() {
      switch param {
      case let .int(value): sqlite3_bind_int64(statement, Int32(index + 1), Int64(value))
      case let .text(value):
        // The explicit byte length keeps a NUL inside the row, which -1 would end it at.
        value.withCString {
          _ = sqlite3_bind_text(statement, Int32(index + 1), $0, Int32(value.utf8.count), transient)
        }
      }
    }
    var rows: [String] = []
    while true {
      let step = sqlite3_step(statement)
      if step == SQLITE_DONE { return rows }
      if step != SQLITE_ROW { throw fail(step) }
      let count = Int(sqlite3_column_bytes(statement, 0))
      let text = sqlite3_column_text(statement, 0)
      rows.append(
        text.map { String(decoding: UnsafeBufferPointer(start: $0, count: count), as: UTF8.self) }
          ?? "")
    }
  }
}
