// One request of a session kept in a SQLite file, for `SqliteTests.swift`, as
// `bindings/ts/test/StoreSession.ts` and `zig-out/bin/zeptos-store-session` run it: it opens session
// SESSION on FILE with `Store.sqlite` and the workspace plugin at the working directory, against
// the replay server at `ZEPTOS_ANTHROPIC_BASE_URL`, sends PROMPT as REQUEST, which returns the request
// the file already holds, and runs until the session settles, with `--max-depth` until no agent
// runs either. It prints each of the session's tool results as `tool <status>: <result>` and each
// request that ends as `<status> <message>`.
//
// Usage: `SqliteSession [--max-depth N] FILE SESSION REQUEST PROMPT`
import Foundation
import SQLite3
import Zeptos

var arguments = Array(CommandLine.arguments.dropFirst())
let maxDepth = arguments.first == "--max-depth" ? Int(arguments[1]) ?? 0 : 0
if maxDepth > 0 { arguments.removeFirst(2) }
let (file, id, requestId, prompt) = (arguments[0], arguments[1], arguments[2], arguments[3])
var database: OpaquePointer?
guard sqlite3_open(file, &database) == SQLITE_OK, let database else { exit(1) }
let store = try await Store.sqlite(database)
// The log rows of earlier processes, which this one does not print.
let before = try await store.read("log/\(id)", 0, Int.max).count
let client = try await Client.create(
  .init(
    plugins: [try workspace(.init(root: FileManager.default.currentDirectoryPath))],
    providers: [
      anthropic(
        .init(
          apiKey: "fixture",
          baseUrl: ProcessInfo.processInfo.environment["ZEPTOS_ANTHROPIC_BASE_URL"]))
    ], store: store))
let session = try await client.session.create(
  .init(
    id: id, maxDepth: maxDepth > 0 ? maxDepth : nil, model: "custom-claude",
    orchestration: "direct"))
_ = try await session.send(.init(prompt: prompt, requestId: requestId))
try await session.settle()
// The log holds what the session published since it opened, a resumed turn's events included.
for row in try await store.read("log/\(id)", before, Int.max) {
  let event = Event.fromWire(try JSON.parse(row))
  if case let .toolResult(_, result, status, _) = event.payload {
    print("tool \(status): \(result)")
  }
  if ["run.completed", "run.failed", "result"].contains(event.type) {
    let request = await session.get(requestId: event.requestId)
    let text = request?.result?.ok?.message ?? request?.result?.error ?? ""
    print("\(request?.status.rawValue ?? "") \(text)")
  }
}
fflush(stdout)
await client.dispose()
