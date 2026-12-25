// Sessions in Postgres, which a later client resumes, as `bindings/ts/examples/postgres.ts`
// does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import PostgresWire
import Zeptos

let environment = ProcessInfo.processInfo.environment
let url = CommandLine.arguments.dropFirst().first ?? environment["DATABASE_URL"] ?? ""
// Any driver adapts `Store.Postgres.Pool`. This one ships with the examples.
let pool = try PostgresPool(url)
let providers = [
  anthropic(
    .init(
      apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
      baseUrl: environment["ANTHROPIC_BASE_URL"]))
]
let id = UUID().uuidString.lowercased()

let first = try await Client.create(.init(providers: providers, store: await Store.postgres(pool)))
let session = try await first.session.create(.init(id: id))
let hello = try await session.wait(
  requestId: try await session.send(.init(prompt: "Say hello")).requestId)
print(hello.result?.ok?.message ?? "nil")
await first.dispose()

// A new client on the same database: the session goes on where it stopped.
let second = try await Client.create(.init(providers: providers, store: await Store.postgres(pool)))
let resumed = try await second.session.create(.init(id: id))
let again = try await resumed.wait(
  requestId: try await resumed.send(.init(prompt: "Say it again")).requestId)
print(again.result?.ok?.message ?? "nil")
await second.dispose()
pool.end()
