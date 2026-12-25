// Serves a hand on a loopback port and runs a session whose tool calls execute there, as
// `bindings/ts/examples/hand-listen.ts` does. `OPENAI_BASE_URL` points the session at another
// origin, such as the replay server its test starts.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment

// Serve a hand on a loopback port, and run a session whose tool calls execute there.
let server = try await HandServer.create(.init(listen: "127.0.0.1:0", name: "h1", token: "secret"))
let port = await server.address?.port ?? 0

let client = try await Client.create(
  .init(
    plugins: [try hand(.init(token: "secret", url: "ws://127.0.0.1:\(port)"))],
    providers: [
      openai(
        .init(
          apiKey: environment["OPENAI_API_KEY"].map { .value($0) },
          baseUrl: environment["OPENAI_BASE_URL"]))
    ]))

let session = try await client.session.create(
  .init(harness: "codex", model: "gpt-6.1-sol", orchestration: "direct"))

let request = try await session.send(.init(prompt: "Say hi from the hand"))
for try await event in try await session.events(.init(requestId: request.requestId)) {
  if case let .toolResult(_, _, status, tool) = event.payload { print("\(tool) \(status)") }
}
let finished = try await session.wait(requestId: request.requestId)
print(finished.result?.ok?.message ?? "")

await client.dispose()
await server.close()
