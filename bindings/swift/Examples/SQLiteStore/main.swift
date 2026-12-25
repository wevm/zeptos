// Sessions in a SQLite file, which a later client resumes, as `bindings/ts/examples/sqlite.ts`
// does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import SQLite3
import Zeptos

let environment = ProcessInfo.processInfo.environment
var database: OpaquePointer?
guard sqlite3_open(CommandLine.arguments.dropFirst().first ?? "agent.db", &database) == SQLITE_OK,
  let database
else { exit(1) }
let providers = [
  anthropic(
    .init(
      apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
      baseUrl: environment["ANTHROPIC_BASE_URL"]))
]
let client = try await Client.create(
  .init(providers: providers, store: try await Store.sqlite(database)))

let session = try await client.session.create(.init(id: "main"))

let hello = try await session.wait(
  requestId: try await session.send(.init(prompt: "Say hello")).requestId)

// The events as the engine wrote them.
let log = try await client.store.read("log/main", 0, 100)
print("\(hello.result?.ok?.message ?? "nil")\nlogged: \(log.count)")
await client.dispose()

// A new client on the same database: the session goes on where it stopped.
let later = try await Client.create(
  .init(providers: client.providers, store: try await Store.sqlite(database)))
let resumed = try await later.session.create(.init(id: "main"))
let again = try await resumed.wait(
  requestId: try await resumed.send(.init(prompt: "Say it again")).requestId)
print(again.result?.ok?.message ?? "nil")
await later.dispose()
sqlite3_close(database)
