// Queues a prompt for the process that runs session main, or runs it here when none does, as
// `bindings/ts/examples/inbox.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(providers: [
    anthropic(
      .init(
        apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
        baseUrl: environment["ANTHROPIC_BASE_URL"]))
  ]))

let answer = try await client.inbox.send(.init(prompt: "ping", requestId: "r1", sessionId: "main"))
print(answer)
if ["unowned", "withdrawn", "lost"].contains(answer) {
  let session = try await client.session.create(.init(id: "main", inbox: true))
  let request = try await session.send(.init(prompt: "ping", requestId: "r1"))
  let finished = try await session.wait(requestId: request.requestId)
  print(finished.result?.ok?.message ?? "nil")
}

await client.dispose()
