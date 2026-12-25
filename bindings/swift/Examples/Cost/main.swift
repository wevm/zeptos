// Prints an answer and what it cost at the provider's list price, as
// `bindings/ts/examples/cost.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))
let session = try await client.session.create(.init(model: "claude-opus-5-5"))

let request = try await session.send(.init(prompt: "ping"))
let finished = try await session.wait(requestId: request.requestId)
if let ok = finished.result?.ok {
  print("\(ok.message)\n$\(ok.usage.costUsd ?? 0)")
}

await client.dispose()
