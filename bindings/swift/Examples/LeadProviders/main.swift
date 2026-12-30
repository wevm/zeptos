// Claude may start agents on each provider of the client, here GPT, as
// `bindings/ts/examples/lead-providers.ts` does. `ANTHROPIC_BASE_URL` and `OPENAI_BASE_URL` point
// it at other origins.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(providers: [
    anthropic(
      .init(
        apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
        baseUrl: environment["ANTHROPIC_BASE_URL"])),
    openai(
      .init(
        apiKey: environment["OPENAI_API_KEY"].map { .value($0) },
        baseUrl: environment["OPENAI_BASE_URL"])),
  ]))

let session = try await client.session.create(.init(maxDepth: 1))

await session.on(.request) { request in
  if let ok = request.result?.ok { print(ok.message) }
}

// The model reads the providers and their models from its `spawn_agent` tool.
_ = try await session.send(.init(prompt: "Have GPT say hello"))
try await session.settle()

for child in await session.child.list() {
  print("agent \(child.id): \(child.model) from \(child.provider) on \(child.harness)")
}

await client.dispose()
