// A process that holds a session's inbox lease on a SQLite store, for `InboxTests.swift`, as
// `bindings/ts/test/InboxOwner.ts` does for `src/Inbox.test.ts`: it creates session `s1` with
// `inbox` on the database at the first argument, with the lease the second argument names in ms,
// against the replay server at `REPLAY_URL`, prints `ready`, and serves until it is killed.
import Foundation
import SQLite3
import Zeptos

let arguments = CommandLine.arguments
var database: OpaquePointer?
guard sqlite3_open(arguments[1], &database) == SQLITE_OK, let database else { exit(1) }
let client = try await Client.create(
  .init(
    providers: [
      anthropic(
        .init(apiKey: "fixture", baseUrl: ProcessInfo.processInfo.environment["REPLAY_URL"]))
    ],
    store: try await Store.sqlite(database)))
_ = try await client.session.create(.init(id: "s1", inbox: true, leaseMs: Int(arguments[2])))
print("ready")
fflush(stdout)
while true { try await Task.sleep(nanoseconds: 1_000_000_000) }
