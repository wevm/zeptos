// A smaller context window, and a summary on demand, as `bindings/ts/examples/compact.ts` does.
// `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(
    // Compaction is due at the window less 33,000 tokens.
    compaction: .init(windowTokens: 200_000),
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

let session = try await client.session.create()

let request = try await session.send(.init(prompt: "Say hello"))

print("while running: \(try await session.compact())")
let finished = try await session.wait(requestId: request.requestId)
print(finished.result?.ok?.message ?? "")
print("after: \(try await session.compact())")

await client.dispose()
