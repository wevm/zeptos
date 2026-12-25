// A plugin with a namespace on the client and on each session, as
// `bindings/ts/examples/plugin.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

/// The actions `notes` adds to each session.
struct SessionNotes: Sendable {
  let title: @ZeptosActor @Sendable () -> String
}

/// The actions `notes` adds to the client.
struct ClientNotes: Sendable {
  let open: @ZeptosActor @Sendable () -> Int
}

let notes = Plugin.from(
  id: "notes",
  actions: { context in SessionNotes(title: { "Session \(context.session.id)" }) },
  clientActions: { context in ClientNotes(open: { context.client.sessions.count }) })

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(
    plugins: [notes],
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

let session = try await client.session.create(.init(id: "main"))

let title = await session.actions("notes", as: SessionNotes.self)!.title()
let open = await client.actions("notes", as: ClientNotes.self)!.open()
print("\(title), \(open) open")

let finished = try await session.wait(
  requestId: try await session.send(.init(prompt: "ping")).requestId)
print(finished.result?.ok?.message ?? "nil")
await client.dispose()
