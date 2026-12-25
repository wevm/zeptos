// The model may start agents one level deep, each a session of its own, as
// `bindings/ts/examples/agents.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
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

let session = try await client.session.create(.init(maxDepth: 1))

await session.on(.request) { request in
  if let ok = request.result?.ok { print(ok.message) }
}

_ = try await session.send(.init(prompt: "Have a helper say hello"))

// `settle` returns once no agent runs, so each completion's request has ended.
try await session.settle()

for child in await session.child.list() {
  if child.status == "completed" { try await session.child.retain(id: child.id) }
  print("agent \(child.id) (\(child.mode.rawValue), depth \(child.depth)): \(child.status)")
}

await client.dispose()

// Another client on the same store resumes the session with its tree, and sends nothing.
let again = try await Client.create(.init(providers: client.providers, store: client.store))
let resumed = try await again.session.create(.init(id: await session.id, maxDepth: 1))
for child in await resumed.child.list() {
  print("restored agent \(child.id) (\(child.mode.rawValue)): \(child.status)")
}
await again.dispose()
