// One session on Anthropic, and one request with its answer streamed to stdout, as
// `bindings/ts/examples/ping.ts` does. `ANTHROPIC_BASE_URL` points it at another origin, such as
// the replay server its test starts.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment

// A client on Anthropic, with the key from the environment.
let client = try await Client.create(
  .init(
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

let session = try await client.session.create()

// The answer streams to stdout as each delta arrives.
let request = try await session.send(.init(prompt: "Explain what a monad is"))
for try await event in try await session.events(.init(requestId: request.requestId)) {
  if case let .assistantDelta(delta) = event.payload {
    FileHandle.standardOutput.write(Data(delta.text.utf8))
  }
}

print()
await client.dispose()
