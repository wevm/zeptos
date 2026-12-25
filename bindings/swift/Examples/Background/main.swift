// The model starts a command in the background, and each tool result and message prints, as
// `bindings/ts/examples/background.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
// The default plugins give each session a workspace in the current directory.
let client = try await Client.create(
  .init(providers: [
    anthropic(
      .init(
        apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
        baseUrl: environment["ANTHROPIC_BASE_URL"]))
  ]))

// The model starts the background job with a direct Bash call, so Code Mode is off.
let session = try await client.session.create(.init(orchestration: "direct"))

let request = try await session.send(.init(prompt: "Run the slow check in the background"))
for try await event in try await session.events(.init(requestId: request.requestId)) {
  switch event.payload {
  case let .toolResult(_, _, status, tool): print("\(tool) \(status)")
  case let .assistantMessage(text): print(text.text)
  default: break
  }
}

await client.dispose()
