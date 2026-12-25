// Runs the second request on another model, with the whole conversation, as
// `bindings/ts/examples/switch.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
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

let session = try await client.session.create(.init(model: "claude-opus-5-5"))

let first = try await session.send(.init(prompt: "Run the slow check", requestId: "first"))

// Once the first request runs a tool, switch the model and queue the second.
for try await event in try await session.events(.init(requestId: first.requestId)) {
  if case .toolCall = event.payload { break }
}

try await session.settings(.init(model: "claude-sonnet-5-5"))
let second = try await session.send(.init(prompt: "Then summarize it", requestId: "second"))

for request in [first, second] {
  let finished = try await session.wait(requestId: request.requestId)
  let ok = finished.result?.ok
  print("\(finished.requestId): \(ok?.model ?? "nil"): \(ok?.message ?? "nil")")
}

await client.dispose()
